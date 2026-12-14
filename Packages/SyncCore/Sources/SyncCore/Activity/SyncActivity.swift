import Foundation
import notify

/// What a drive is doing right now and how its syncing went. The extension writes it;
/// the menu shows it ("Uploading 3 files…", "Synced 2 minutes ago") and the app sends
/// a notification for each new failure.
public struct SyncActivity: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case upload, download }

    public struct Transfer: Codable, Sendable, Equatable {
        public var kind: Kind
        public var name: String
        public var started: Date
        /// The extension process doing it. Transfers left by an earlier process are stale.
        public var processID: Int32
    }

    public struct Failure: Codable, Sendable, Equatable {
        public var name: String
        /// e.g. "Couldn't upload Report.pdf: Google Drive storage is full."
        public var message: String
        public var date: Date
    }

    /// Transfers in progress, by token.
    public var transfers: [String: Transfer] = [:]
    /// Last time the drive reached its cloud successfully.
    public var lastSynced: Date?
    /// The cloud couldn't be reached last time it was tried.
    public var isOffline = false
    /// Changes that failed in a way retrying won't fix, by item. Cleared when the item
    /// syncs, or when the user dismisses them.
    public var failures: [String: Failure] = [:]

    public init() {}

    /// A transfer this old was left behind by an extension that was stopped.
    static let staleAfter: TimeInterval = 12 * 3600

    public func activeTransfers(now: Date = Date()) -> [Transfer] {
        transfers.values.filter { now.timeIntervalSince($0.started) < Self.staleAfter }
    }

    public func isTransferring(now: Date = Date()) -> Bool {
        !activeTransfers(now: now).isEmpty
    }

    /// One line for the menu, e.g. "Uploading 3 files…" or "Synced 2 minutes ago".
    public func status(now: Date = Date()) -> String {
        let active = activeTransfers(now: now)
        let up = active.filter { $0.kind == .upload }.count
        let down = active.count - up
        switch (up, down) {
        case (0, 0): break
        case (_, 0): return "Uploading \(Self.files(up))…"
        case (0, _): return "Downloading \(Self.files(down))…"
        default: return "Uploading \(Self.files(up)), downloading \(down)…"
        }
        if isOffline {
            return lastSynced.map { "Offline · last synced \(Self.ago($0, now: now))" } ?? "Offline"
        }
        guard let lastSynced else { return "Not synced yet" }
        return "Synced \(Self.ago(lastSynced, now: now))"
    }

    private static func files(_ n: Int) -> String {
        n == 1 ? "1 file" : "\(n) files"
    }

    static func ago(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        formatter.locale = Locale(identifier: "en_US")
        return formatter.localizedString(for: date, relativeTo: now)
    }

    // MARK: - Failures

    /// Whether a failed change is worth telling the user about. Being offline, signed
    /// out (which has its own warning), name clashes macOS resolves by renaming, and
    /// items already gone are not: macOS retries or settles those by itself.
    public static func isWorthReporting(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let cloud = error as? CloudError {
            switch cloud {
            case .offline, .unauthorized, .notFound, .nameCollision, .cursorExpired:
                return false
            case .quotaExceeded, .server, .invalidName, .invalidMove, .notAFolder, .isAFolder, .misconfigured:
                return true
            }
        }
        let ns = error as NSError
        return !(ns.domain == NSCocoaErrorDomain && ns.code == NSUserCancelledError)
    }

    /// e.g. "Couldn't upload Report.pdf: storage is full."
    public static func failureMessage(action: String, name: String, error: Error) -> String {
        let reason: String
        switch error as? CloudError {
        case .quotaExceeded: reason = "storage is full"
        case .server(let message): reason = message
        case .invalidName(let name): reason = "the name \"\(name)\" isn't allowed"
        case .invalidMove(let detail): reason = detail
        case .notAFolder: reason = "the destination isn't a folder"
        case .isAFolder: reason = "it's a folder"
        case .misconfigured(let detail): reason = detail
        default: reason = error.localizedDescription
        }
        return "Couldn't \(action) \(name): \(reason)"
    }
}

/// Stores a drive's `SyncActivity` in the app-group folder and tells the app when it
/// changes (with a Darwin notification, which works across the sandbox).
public final class SyncActivityStore: @unchecked Sendable {
    private let file: LockedJSONFile<SyncActivity>

    public init(url: URL) {
        file = LockedJSONFile(url: url, empty: SyncActivity())
    }

    public static func forDomain(_ domainIdentifier: String) throws -> SyncActivityStore {
        SyncActivityStore(url: try LockedJSONFile<SyncActivity>.url(folder: "Activity", domainIdentifier: domainIdentifier))
    }

    public static func delete(domainIdentifier: String) {
        try? forDomain(domainIdentifier).file.delete()
    }

    public func read() -> SyncActivity {
        file.read()
    }

    /// Changes the record and lets the app know. Failures to write are ignored: the
    /// status is informational and never blocks syncing.
    public func update(_ body: (inout SyncActivity) -> Void) {
        try? file.update(body)
        Self.postChange()
    }

    // MARK: - Used by the extension

    /// Forgets transfers of earlier extension processes (stopped mid-transfer).
    public func dropTransfers(notFrom processID: Int32) {
        update { $0.transfers = $0.transfers.filter { $0.value.processID == processID } }
    }

    /// Records a transfer starting; pass the token to `finish`.
    public func begin(_ kind: SyncActivity.Kind, name: String, now: Date = Date()) -> String {
        let token = UUID().uuidString
        update {
            $0.transfers[token] = .init(kind: kind, name: name, started: now, processID: getpid())
        }
        return token
    }

    /// Records the end of an operation that talked to the cloud. `failureKey` names the
    /// item for failure reports (nil for operations whose failures aren't reported).
    public func finish(
        _ token: String?,
        failureKey: String?,
        name: String,
        action: String,
        error: Error?,
        now: Date = Date()
    ) {
        update { activity in
            if let token { activity.transfers[token] = nil }
            if let error {
                if (error as? CloudError) == .offline { activity.isOffline = true }
                if let failureKey, SyncActivity.isWorthReporting(error) {
                    activity.failures[failureKey] = .init(
                        name: name,
                        message: SyncActivity.failureMessage(action: action, name: name, error: error),
                        date: now
                    )
                }
            } else {
                activity.lastSynced = now
                activity.isOffline = false
                if let failureKey { activity.failures[failureKey] = nil }
            }
        }
    }

    /// Records a check for cloud changes.
    public func checked(error: Error?, now: Date = Date()) {
        update { activity in
            if let error {
                if (error as? CloudError) == .offline { activity.isOffline = true }
            } else {
                activity.lastSynced = now
                activity.isOffline = false
            }
        }
    }

    // MARK: - Used by the app

    public func dismissFailures() {
        update { $0.failures = [:] }
    }

    /// Calls `handler` on the main queue whenever any drive's activity changes.
    /// Returns a token to keep; nil if the app group isn't set up.
    public static func observeChanges(_ handler: @escaping @Sendable () -> Void) -> Int32? {
        guard let name = changeNotificationName else { return nil }
        var token: Int32 = 0
        let status = notify_register_dispatch(name, &token, .main) { _ in handler() }
        return status == NOTIFY_STATUS_OK ? token : nil
    }

    /// Prefixed with the app group, which is what the sandbox lets both sides use.
    private static var changeNotificationName: String? {
        SharedContainer.appGroupIdentifier.map { "\($0).activity" }
    }

    private static func postChange() {
        guard let name = changeNotificationName else { return }
        notify_post(name)
    }
}
