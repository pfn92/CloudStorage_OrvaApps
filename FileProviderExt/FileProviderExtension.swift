import AppKit
import FileProvider
import os
import SyncCore
import UniformTypeIdentifiers

/// The "drive". macOS runs one instance per domain (one per connected account)
/// and calls these methods when Finder or any app touches files in it.
///
/// Because this is a *replicated* extension, macOS keeps the local copies, removes
/// them under disk pressure, and retries operations that fail while offline.
/// Our job is only to talk to the cloud.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction {
    private let domain: NSFileProviderDomain
    private let provider: (any CloudProvider)?
    /// Downloads, last-used dates, kept items and the size limit for this drive.
    private let cache: DownloadCache?
    private let cacheGate = CacheGate()
    /// What the menu shows: transfers in progress, last sync, failures.
    private let activity: SyncActivityStore?
    private let log = Logger(subsystem: Log.subsystem, category: "extension")

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        do {
            provider = try ProviderFactory.makeProvider(
                domainIdentifier: domain.identifier.rawValue,
                displayName: domain.displayName
            )
        } catch {
            provider = nil
            Logger(subsystem: Log.subsystem, category: "extension")
                .error("cannot start provider: \(String(describing: error), privacy: .public)")
        }
        cache = try? DownloadCache.forDomain(domain.identifier.rawValue)
        activity = try? SyncActivityStore.forDomain(domain.identifier.rawValue)
        super.init()
        activity?.dropTransfers(notFrom: getpid())
        if DriveDomain.kind(of: domain.identifier.rawValue) == .googleDrive {
            // macOS listed the top of older drives before "Shared with me" and "Shared
            // drives" existed: send them with the next changes (cheap, and harmless if known).
            try? cache?.update { $0.pendingRefresh.formUnion(GoogleDriveProvider.addedFolderIDs) }
        }
        log.info("started for domain \(domain.identifier.rawValue, privacy: .public)")
    }

    func invalidate() {
        log.info("invalidated")
    }

    // MARK: - Reading

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        if identifier == .trashContainer || identifier == .workingSet {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }
        let id = identifier.cloudID
        return perform("item \(id)", { try await $0.item(id: id) }) { result in
            switch result {
            case .success(let item): completionHandler(self.makeItem(item), nil)
            case .failure(let error): completionHandler(nil, error)
            }
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let id = itemIdentifier.cloudID
        let tempDir = temporaryDirectory()
        return perform("download \(id)", track: .init(kind: .download, name: id), { provider -> (URL, CloudItem) in
            let url = tempDir.appendingPathComponent(UUID().uuidString)
            let item = try await provider.download(id: id, to: url)
            return (url, item)
        }) { result in
            switch result {
            case .success(let (url, item)):
                self.recordDownload(id: id, at: url)
                completionHandler(url, self.makeItem(item), nil)
                // The new file may push the drive over its limit; never remove this one.
                self.enforceLimit(protecting: [id])
            case .failure(let error): completionHandler(nil, nil, error)
            }
        }
    }

    // MARK: - Writing

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let name = itemTemplate.filename
        let parentID = itemTemplate.parentItemIdentifier.cloudID
        let type = itemTemplate.contentType ?? .data
        let mayAlreadyExist = options.contains(.mayAlreadyExist)

        if type.conforms(to: .symbolicLink) || type.conforms(to: .aliasFile) {
            completionHandler(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
            return Progress()
        }

        let tempDir = temporaryDirectory()
        let isFolder = type.conforms(to: .folder)
        let track = Tracking(
            kind: isFolder ? nil : .upload, name: name, action: isFolder ? "create folder" : "upload",
            failureKey: "new:\(parentID)/\(name)"
        )
        return perform("create \(name)", track: track, { provider -> CloudItem in
            var source: URL?
            if !isFolder {
                if let url {
                    source = url
                } else {
                    let empty = tempDir.appendingPathComponent(UUID().uuidString)
                    try Data().write(to: empty)
                    source = empty
                }
            }
            // macOS is re-importing something it may already have synced (e.g. after a
            // reset). Reuse the cloud copy only if it's the same item; otherwise upload,
            // and a name clash comes back as a collision that macOS resolves by renaming.
            if mayAlreadyExist, let existing = try await provider.existingCopy(
                named: name, in: parentID, isFolder: isFolder, contents: source, scratch: tempDir
            ) {
                return existing
            }
            if let source {
                return try await provider.upload(name: name, parentID: parentID, from: source)
            }
            return try await provider.createFolder(name: name, parentID: parentID)
        }) { result in
            switch result {
            case .success(let item):
                // A file created on this Mac is already on disk.
                if let url, !item.isFolder { self.recordDownload(id: item.id, at: url) }
                completionHandler(self.makeItem(item), [], false, nil)
            case .failure(let error): completionHandler(nil, [], false, error)
            }
        }
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let id = item.itemIdentifier.cloudID
        let newName = changedFields.contains(.filename) ? item.filename : nil
        let newParentID = changedFields.contains(.parentItemIdentifier) ? item.parentItemIdentifier.cloudID : nil
        let contents = changedFields.contains(.contents) ? newContents : nil
        // macOS reports when a file is opened: that's what "least recently used" goes by.
        if changedFields.contains(.lastUsedDate) {
            let used = (item.lastUsedDate ?? nil) ?? Date()
            try? cache?.update { $0.touch(id: id, at: used) }
        }

        // The cloud version this Mac's copy was based on: if the cloud has moved on since,
        // both sides changed and this Mac's edits are kept as a conflicted copy.
        let baseContent = String(data: version.contentVersion, encoding: .utf8)
        let name = item.filename
        let parentID = item.parentItemIdentifier.cloudID
        // Only uploads, renames and moves are reported if they fail; other fields aren't stored.
        let track = Tracking(
            kind: contents != nil ? .upload : nil,
            name: name,
            action: contents != nil ? "upload" : "rename or move",
            failureKey: contents != nil || newName != nil || newParentID != nil ? id : nil
        )
        return perform("modify \(id)", track: track, { provider -> (CloudItem, conflict: Bool) in
            var conflict = false
            var result: CloudItem
            if let contents {
                switch try await provider.saveContents(
                    id: id, name: name, parentID: parentID, from: contents, baseContentVersion: baseContent
                ) {
                case .saved(let item):
                    result = item
                case .conflict(let current, let copy):
                    self.log.notice("conflict on \(id, privacy: .public): kept this Mac's edits as \(copy.id, privacy: .public)")
                    result = current
                    conflict = true
                case .deletedInCloud(let copy):
                    self.log.notice("\(id, privacy: .public) was deleted in the cloud: kept this Mac's edits as \(copy.id, privacy: .public)")
                    self.signalWorkingSet()
                    throw CloudError.notFound(id: id)
                }
            } else {
                result = try await provider.item(id: id)
            }
            if newName != nil || newParentID != nil {
                result = try await provider.move(id: id, newName: newName, newParentID: newParentID)
            }
            return (result, conflict)
        }) { result in
            switch result {
            // Other fields (tags, dates, xattrs) are accepted but not stored yet.
            case .success(let (item, conflict)):
                if conflict {
                    // Put the cloud's version back in place here, and show the copy.
                    completionHandler(self.makeItem(item), [], true, nil)
                    self.signalWorkingSet()
                } else {
                    if let contents { self.recordDownload(id: id, at: contents) }
                    completionHandler(self.makeItem(item), [], false, nil)
                }
            case .failure(let error): completionHandler(nil, [], false, error)
            }
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let id = identifier.cloudID
        return perform("delete \(id)", track: .init(name: "an item", action: "delete", failureKey: id), { provider in
            do {
                try await provider.delete(id: id)
            } catch CloudError.notFound {
                // Already gone in the cloud: that's what we wanted.
            }
        }) { result in
            switch result {
            case .success:
                try? self.cache?.update { $0.remove(ids: [id]) }
                completionHandler(nil)
            case .failure(let error): completionHandler(error)
            }
        }
    }

    // MARK: - Enumeration

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        guard let provider else { throw NSFileProviderError(.notAuthenticated) }
        return FileProviderEnumerator(container: containerItemIdentifier, provider: provider, cache: cache, activity: activity)
    }

    // MARK: - Keep Downloaded (Finder actions)

    func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let keep: Bool
        switch actionIdentifier.rawValue {
        case CacheActions.keepDownloaded: keep = true
        case CacheActions.stopKeeping: keep = false
        case WebLinkActions.copyLink:
            return withWebLinks(itemIdentifiers, completionHandler) { urls in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(urls.map(\.absoluteString).joined(separator: "\n"), forType: .string)
            }
        case WebLinkActions.openInBrowser:
            // A few at most: selecting a whole folder's files shouldn't open 200 tabs.
            return withWebLinks(itemIdentifiers, completionHandler) { urls in
                for url in urls.prefix(10) { NSWorkspace.shared.open(url) }
            }
        default:
            completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError))
            return Progress()
        }
        let ids = itemIdentifiers.map(\.cloudID)
        do {
            try cache?.update { $0.setPinned(ids, keep) }
        } catch {
            completionHandler(error)
            return Progress()
        }
        log.info("\(keep ? "keep" : "stop keeping", privacy: .public) downloaded: \(ids.count) item(s)")
        // Re-send the items so macOS applies the new policy (downloads them, or lets them go).
        signalWorkingSet()
        completionHandler(nil)
        if !keep { enforceLimit(protecting: []) }
        return Progress()
    }

    // MARK: - Web links (Finder actions)

    /// Looks up the items' web pages, then hands them to `use` on the main thread.
    private func withWebLinks(
        _ identifiers: [NSFileProviderItemIdentifier],
        _ completionHandler: @escaping (Error?) -> Void,
        use: @escaping @MainActor ([URL]) -> Void
    ) -> Progress {
        let ids = identifiers.map(\.cloudID)
        return perform("web links for \(ids.count) item(s)", { provider -> [URL] in
            var urls: [URL] = []
            for id in ids {
                if let url = try await provider.item(id: id).webURL { urls.append(url) }
            }
            guard !urls.isEmpty else { throw CloudError.misconfigured("This drive has no web pages to open.") }
            return urls
        }) { result in
            switch result {
            case .success(let urls):
                DispatchQueue.main.async {
                    use(urls)
                    completionHandler(nil)
                }
            case .failure(let error):
                completionHandler(error)
            }
        }
    }

    // MARK: - Download cache

    private func makeItem(_ item: CloudItem) -> FileProviderItem {
        FileProviderItem(item, cache: cache?.read())
    }

    private func recordDownload(id: String, at url: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        try? cache?.update { $0.recordDownload(id: id, size: size) }
    }

    /// Runs after the system has the new file; one run at a time per drive.
    private func enforceLimit(protecting: Set<String>) {
        let domain = self.domain
        let gate = cacheGate
        Task.detached(priority: .utility) {
            await gate.run { await CacheEnforcer.enforce(domain: domain, protecting: protecting) }
        }
    }

    // MARK: - Helpers

    /// Asks macOS to fetch changes now, e.g. so a new conflicted copy shows up.
    private func signalWorkingSet() {
        NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in }
    }

    /// How an operation shows up in the menu: as a transfer while it runs, and as a
    /// failure if it fails for a reason worth reporting.
    private struct Tracking {
        var kind: SyncActivity.Kind?
        var name: String
        var action = ""
        var failureKey: String?
    }

    /// Runs one cloud operation, wiring up progress, cancellation, error mapping and
    /// (when `track` is given) the sync status the menu shows.
    private func perform<T>(
        _ label: String,
        track: Tracking? = nil,
        _ work: @escaping (any CloudProvider) async throws -> T,
        completion: @escaping (Result<T, Error>) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard let provider else {
            completion(.failure(NSFileProviderError(.notAuthenticated)))
            return progress
        }
        let log = self.log
        let activity = track == nil ? nil : self.activity
        let token = track?.kind.flatMap { kind in activity?.begin(kind, name: track?.name ?? "") }
        let finish = { (error: Error?) in
            guard let track else { return }
            activity?.finish(token, failureKey: track.failureKey, name: track.name, action: track.action, error: error)
        }
        let task = Task {
            do {
                let value = try await work(provider)
                progress.completedUnitCount = 1
                log.debug("\(label, privacy: .public): ok")
                finish(nil)
                completion(.success(value))
            } catch {
                log.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                finish(error)
                completion(.failure(FileProviderErrors.map(error)))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    /// A scratch folder on the same volume as the system's copy, so downloads can be moved in cheaply.
    private func temporaryDirectory() -> URL {
        if let manager = NSFileProviderManager(for: domain), let url = try? manager.temporaryDirectoryURL() {
            return url
        }
        return FileManager.default.temporaryDirectory
    }
}

/// Makes sure only one cleanup runs at a time; a request made during a run
/// triggers one more run afterwards, so nothing is missed.
private actor CacheGate {
    private var running = false
    private var again = false

    func run(_ work: @Sendable () async -> Int64) async {
        if running { again = true; return }
        running = true
        repeat {
            again = false
            _ = await work()
        } while again
        running = false
    }
}
