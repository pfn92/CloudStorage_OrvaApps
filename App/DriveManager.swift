import AppKit
import FileProvider
import os
import ServiceManagement
import SyncCore
import UserNotifications

/// Adds, removes and inspects drives (File Provider domains).
@MainActor
final class DriveManager: ObservableObject {
    @Published private(set) var drives: [NSFileProviderDomain] = []
    @Published private(set) var isBusy = false
    /// Shown while waiting for the user to finish signing in in the browser.
    @Published private(set) var statusMessage: String?
    @Published var lastError: String?
    /// Per drive: what's downloaded and the size limit (keyed by domain identifier).
    @Published private(set) var cacheStates: [String: CacheState] = [:]
    /// Drives whose sign-in expired or was revoked (domain identifiers). They don't
    /// sync until the user signs in again.
    @Published private(set) var signedOut: Set<String> = []
    /// Whether CloudDrive starts when you log in, so drives keep syncing after a restart.
    @Published private(set) var opensAtLogin = false
    /// macOS wants the user to allow CloudDrive in Login Items before it can start at login.
    @Published private(set) var loginItemNeedsApproval = false
    /// Per drive: transfers in progress, last sync and failures, as the extension
    /// reports them (keyed by domain identifier).
    @Published private(set) var activity: [String: SyncActivity] = [:]

    /// Choices in each drive's "Storage limit" menu; nil means no limit.
    static let limitChoices: [Int64?] = ([nil, 1, 5, 10, 25, 50] as [Int64?]).map { $0.map { $0 * 1_000_000_000 } }

    /// False until GOOGLE_CLIENT_ID is set in config.local and the app is rebuilt.
    let isGoogleConfigured = (try? GoogleOAuthConfig.fromBundle()) != nil
    /// False until MICROSOFT_CLIENT_ID is set in config.local and the app is rebuilt.
    let isMicrosoftConfigured = (try? MicrosoftOAuthConfig.fromBundle()) != nil

    private let browserSignIn = BrowserSignIn.shared
    private let log = Logger(subsystem: Log.subsystem, category: "app")

    /// How often cloud drives are checked for changes made on other devices.
    /// macOS doesn't poll a File Provider on its own, so the app does it.
    static let syncInterval: Duration = .seconds(60)
    /// Sign-ins are checked every this many sync ticks (and at launch and after sleep).
    private static let signInCheckEvery = 5
    private var syncTimer: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var activityObserver: Int32?
    /// Failures already announced (or present when the app started), per drive.
    private var announcedFailures: [String: Set<String>] = [:]
    private let launchDate = Date()

    init() {
        setUpLaunchAtLogin()
        activityObserver = SyncActivityStore.observeChanges { [weak self] in
            // Delivered on the main queue.
            MainActor.assumeIsolated { self?.loadActivity() }
        }
        Task {
            await refresh()
            await checkSignIns()
        }
        startSyncTimer()
    }

    /// Something needs the user: a drive is signed out, switched off, or has changes that didn't sync.
    var needsAttention: Bool {
        !signedOut.isEmpty || drives.contains(where: isTurnedOff)
            || activity.values.contains { !$0.failures.isEmpty }
    }

    /// Any drive is uploading or downloading right now.
    var isTransferring: Bool {
        activity.values.contains { $0.isTransferring() }
    }

    func kind(of domain: NSFileProviderDomain) -> ProviderKind? {
        DriveDomain.kind(of: domain.identifier.rawValue)
    }

    func refresh() async {
        do {
            drives = try await NSFileProviderManager.domains()
                .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            loadCacheStates()
            loadActivity()
        } catch {
            report("Couldn't list drives", error)
        }
    }

    // MARK: - Adding drives

    /// Adds a drive backed by the simulated cloud (handy for testing without an account).
    func addTestDrive() async {
        let existing = Set(drives.map(\.displayName))
        var n = 1
        while existing.contains("Test Cloud \(n)") { n += 1 }
        await addDomain(id: DriveDomain.makeIdentifier(kind: .simulated), name: "Test Cloud \(n)")
    }

    /// Signs in to Google, stores the tokens, and mounts "Google Drive (you@gmail.com)".
    func addGoogleDrive() async {
        await addCloudDrive(.googleDrive, label: "Google Drive") { tokens in
            try await GoogleDriveProvider.accountEmail(accessToken: tokens.accessToken)
        }
    }

    /// Signs in to Microsoft, stores the tokens, and mounts "OneDrive (you@outlook.com)".
    func addOneDrive() async {
        await addCloudDrive(.oneDrive, label: "OneDrive") { tokens in
            try await OneDriveProvider.accountEmail(accessToken: tokens.accessToken)
        }
    }

    private func addCloudDrive(
        _ kind: ProviderKind, label: String, email: (OAuthTokens) async throws -> String
    ) async {
        log.info("Connect \(label, privacy: .public) clicked")
        await busy {
            guard let client = try kind.oauthClient() else { return }
            statusMessage = "Finish signing in in your web browser…"
            let tokens = try await browserSignIn.signIn(client)
            statusMessage = "Connecting…"
            let email = try await email(tokens)
            let name = "\(label) (\(email))"
            guard !drives.contains(where: { $0.displayName == name }) else {
                throw CloudError.misconfigured("\(email) is already connected")
            }
            let id = DriveDomain.makeIdentifier(kind: kind)
            try TokenStore.save(tokens, account: id)
            if await !addDomain(id: id, name: name) {
                TokenStore.delete(account: id)
            }
        }
    }

    /// Signs in again for a drive whose access expired or was revoked.
    func reconnect(_ domain: NSFileProviderDomain) async {
        await busy {
            guard let client = try kind(of: domain)?.oauthClient() else { return }
            statusMessage = "Finish signing in in your web browser…"
            let tokens = try await browserSignIn.signIn(client)
            try TokenStore.save(tokens, account: domain.identifier.rawValue)
            try await NSFileProviderManager(for: domain)?.signalErrorResolved(NSFileProviderError(.notAuthenticated))
            signedOut.remove(domain.identifier.rawValue)
            lastError = nil
            await syncNow(domain)
        }
    }

    // MARK: - Sign-in health

    func isSignedOut(_ domain: NSFileProviderDomain) -> Bool {
        signedOut.contains(domain.identifier.rawValue)
    }

    /// Makes one small request per cloud drive to find sign-ins that expired or were
    /// revoked (Google ends sign-ins after 7 days while an OAuth app is in "Testing").
    /// Without this a drive just stops syncing with nothing to say why.
    func checkSignIns() async {
        for domain in drives where kind(of: domain)?.usesOAuth == true && domain.userEnabled {
            let id = domain.identifier.rawValue
            do {
                let provider = try ProviderFactory.makeProvider(domainIdentifier: id, displayName: domain.displayName)
                _ = try await provider.currentCursor()
                signedOut.remove(id)
            } catch CloudError.unauthorized {
                if signedOut.insert(id).inserted {
                    log.notice("\(id, privacy: .public) is signed out")
                    await notifySignedOut(domain)
                }
            } catch {
                // Offline or a server hiccup: says nothing about the sign-in.
                log.debug("sign-in check of \(id, privacy: .public) inconclusive: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func notifySignedOut(_ domain: NSFileProviderDomain) async {
        await notify(
            id: "signedOut.\(domain.identifier.rawValue)",
            title: "\(domain.displayName) stopped syncing",
            body: "\(kind(of: domain)?.serviceName ?? "The cloud service") signed CloudDrive out. Click the CloudDrive icon in the menu bar and choose Sign In."
        )
    }

    private func notify(id: String, title: String, body: String) async {
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    // MARK: - Sync status

    func activity(for domain: NSFileProviderDomain) -> SyncActivity? {
        activity[domain.identifier.rawValue]
    }

    /// Hides the drive's failure reports (a change that fails again is reported again).
    func dismissFailures(for domain: NSFileProviderDomain) {
        try? SyncActivityStore.forDomain(domain.identifier.rawValue).dismissFailures()
        loadActivity()
    }

    /// Reads what each drive's extension reported, and announces new failures.
    func loadActivity() {
        var states: [String: SyncActivity] = [:]
        for domain in drives {
            let id = domain.identifier.rawValue
            guard let store = try? SyncActivityStore.forDomain(id) else { continue }
            let state = store.read()
            states[id] = state
            announceNewFailures(state.failures, in: domain)
        }
        if states != activity { activity = states }
    }

    /// One notification per batch of new failures. Failures from before the app
    /// started are shown in the menu but not announced again.
    private func announceNewFailures(_ failures: [String: SyncActivity.Failure], in domain: NSFileProviderDomain) {
        let id = domain.identifier.rawValue
        let keys = Set(failures.map { "\($0.key)@\($0.value.date.timeIntervalSince1970)" })
        let seen = announcedFailures[id] ?? []
        announcedFailures[id] = keys
        let new = failures
            .filter { !seen.contains("\($0.key)@\($0.value.date.timeIntervalSince1970)") && $0.value.date >= launchDate }
            .map(\.value)
            .sorted { $0.date < $1.date }
        guard let first = new.first else { return }
        log.notice("\(new.count) new sync failure(s) in \(id, privacy: .public)")
        let title = new.count == 1
            ? "A change in \(domain.displayName) didn't sync"
            : "\(new.count) changes in \(domain.displayName) didn't sync"
        var body = first.message
        if new.count > 1 { body += " (and \(new.count - 1) more)" }
        body += ". Details are in the CloudDrive menu."
        Task { await notify(id: "failure.\(id).\(first.date.timeIntervalSince1970)", title: title, body: body) }
    }

    // MARK: - Open at login

    /// Turns "open at login" on the first time CloudDrive runs: a sync app that isn't
    /// running doesn't sync. The user can switch it off in the menu.
    private func setUpLaunchAtLogin() {
        let key = "didSetUpLaunchAtLogin"
        if !UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.set(true, forKey: key)
            setOpensAtLogin(true)
        } else {
            readLoginItemStatus()
        }
    }

    func setOpensAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            report(on ? "Couldn't turn on Open at Login" : "Couldn't turn off Open at Login", error)
        }
        readLoginItemStatus()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private func readLoginItemStatus() {
        let status = SMAppService.mainApp.status
        opensAtLogin = status == .enabled || status == .requiresApproval
        loginItemNeedsApproval = status == .requiresApproval
    }

    // MARK: - Managing drives

    func remove(_ domain: NSFileProviderDomain) async {
        do {
            try await NSFileProviderManager.remove(domain)
            await ProviderFactory.deleteLocalData(domainIdentifier: domain.identifier.rawValue)
            lastError = nil
        } catch {
            report("Couldn't remove \(domain.displayName)", error)
        }
        await refresh()
    }

    /// macOS keeps a new drive switched off until the user turns it on in System
    /// Settings. While it's off the extension never runs and the folder can't be opened.
    func isTurnedOff(_ domain: NSFileProviderDomain) -> Bool {
        !domain.userEnabled
    }

    /// Opens System Settings → General → Login Items & Extensions, where drives are turned on.
    func openExtensionSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
    }

    func reveal(_ domain: NSFileProviderDomain) async {
        await refresh()
        let current = drives.first { $0.identifier == domain.identifier } ?? domain
        if isTurnedOff(current) {
            lastError = "\(domain.displayName) is turned off. In System Settings → General → Login Items & Extensions → File Providers, turn on CloudDrive."
            openExtensionSettings()
            return
        }
        guard let manager = NSFileProviderManager(for: domain) else { return }
        do {
            let url = try await manager.getUserVisibleURL(for: .rootContainer)
            NSWorkspace.shared.open(url)
        } catch {
            report("Couldn't open \(domain.displayName)", error)
        }
    }

    /// Asks macOS to check the cloud for changes now (it also checks on its own).
    func syncNow(_ domain: NSFileProviderDomain) async {
        do {
            try await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
        } catch {
            report("Couldn't sync \(domain.displayName)", error)
        }
    }

    /// Pretends another device added a file in the simulated cloud.
    func simulateCloudChange(_ domain: NSFileProviderDomain) async {
        do {
            let provider = try ProviderFactory.makeProvider(
                domainIdentifier: domain.identifier.rawValue,
                displayName: domain.displayName
            )
            let stamp = Date().formatted(.dateTime.hour().minute().second())
                .replacingOccurrences(of: ":", with: ".")
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data("Added from the cloud at \(stamp)\n".utf8).write(to: temp)
            defer { try? FileManager.default.removeItem(at: temp) }

            _ = try await provider.upload(name: "From cloud \(stamp).txt", parentID: CloudItem.rootID, from: temp)
            await syncNow(domain)
            lastError = nil
        } catch {
            report("Couldn't simulate change", error)
        }
    }

    // MARK: - Storage limit

    func cacheState(for domain: NSFileProviderDomain) -> CacheState? {
        cacheStates[domain.identifier.rawValue]
    }

    /// Sets the most this drive may keep downloaded, and frees space right away if needed.
    func setLimit(_ bytes: Int64?, for domain: NSFileProviderDomain) async {
        do {
            try DownloadCache.forDomain(domain.identifier.rawValue).update { $0.limitBytes = bytes }
            loadCacheStates()
            await CacheEnforcer.enforce(domain: domain)
            loadCacheStates()
            lastError = nil
        } catch {
            report("Couldn't change the storage limit", error)
        }
    }

    /// Frees all the space this drive uses, except items marked Keep Downloaded.
    /// Files stay listed in Finder and download again when opened. Files that are open
    /// or have edits not yet uploaded are skipped.
    func removeDownloads(for domain: NSFileProviderDomain) async {
        await CacheEnforcer.enforce(domain: domain, removeAll: true)
        loadCacheStates()
    }

    private func loadCacheStates() {
        var states: [String: CacheState] = [:]
        for domain in drives {
            let id = domain.identifier.rawValue
            if let cache = try? DownloadCache.forDomain(id) { states[id] = cache.read() }
        }
        cacheStates = states
    }

    /// Keeps the record accurate (downloads removed in Finder, files macOS fetched on its
    /// own) and enforces each drive's limit. Cheap when a drive is under its limit.
    private func maintainCaches() async {
        for domain in drives where domain.userEnabled {
            await CacheEnforcer.enforce(domain: domain)
        }
        loadCacheStates()
    }

    // MARK: - Background sync

    private func startSyncTimer() {
        syncTimer = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.syncInterval)
                guard let self else { return }
                tick += 1
                await self.syncCloudDrives()
                await self.maintainCaches()
                self.loadActivity()
                if tick % Self.signInCheckEvery == 0 { await self.checkSignIns() }
            }
        }
        // After sleep the timer may be far behind: check right away.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.syncCloudDrives()
                await self?.checkSignIns()
            }
        }
    }

    /// Asks the extension to fetch changes for every drive backed by a real cloud.
    /// Test drives are skipped: their changes are signalled when they're made.
    private func syncCloudDrives() async {
        for domain in drives where kind(of: domain)?.usesOAuth == true {
            do {
                try await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
            } catch {
                // Not shown in the menu: the next tick retries, and auth problems
                // surface through the extension as "Sign in again".
                log.notice("background sync of \(domain.identifier.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func addDomain(id: String, name: String) async -> Bool {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(id), displayName: name)
        defer { Task { await refresh() } }
        do {
            try await NSFileProviderManager.add(domain)
            log.info("added domain \(id, privacy: .public)")
            lastError = nil
            return true
        } catch {
            report("Couldn't add \(name)", error)
            return false
        }
    }

    /// Stops waiting for a browser sign-in the user abandoned.
    func cancelSignIn() {
        browserSignIn.cancel()
    }

    private func busy(_ work: () async throws -> Void) async {
        isBusy = true
        lastError = nil
        defer {
            isBusy = false
            statusMessage = nil
        }
        do {
            try await work()
        } catch is BrowserSignIn.Cancelled {
            log.info("sign-in cancelled")
        } catch {
            report("Sign-in", error)
        }
    }

    private func report(_ message: String, _ error: Error) {
        log.error("\(message, privacy: .public): \(String(describing: error), privacy: .public)")
        if case CloudError.misconfigured(let detail) = error {
            lastError = "\(message): \(detail)"
        } else {
            lastError = "\(message): \(error.localizedDescription)"
        }
    }
}
