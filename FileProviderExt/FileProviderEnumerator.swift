import FileProvider
import os
import SyncCore

/// Lists folder contents and reports cloud-side changes to macOS.
final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier
    private let provider: any CloudProvider
    private let cache: DownloadCache?
    private let activity: SyncActivityStore?
    private let log = Logger(subsystem: Log.subsystem, category: "enumerator")

    init(container: NSFileProviderItemIdentifier, provider: any CloudProvider, cache: DownloadCache?, activity: SyncActivityStore?) {
        self.container = container
        self.provider = provider
        self.cache = cache
        self.activity = activity
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        // The working set is kept up to date through enumerateChanges; trash is unsupported.
        if container == .workingSet || container == .trashContainer {
            observer.finishEnumerating(upTo: nil)
            return
        }
        let folderID = container.cloudID
        Task {
            do {
                let children = try await provider.children(of: folderID)
                let state = cache?.read()
                observer.didEnumerate(children.map { FileProviderItem($0, cache: state) })
                observer.finishEnumerating(upTo: nil)
            } catch {
                log.error("list \(folderID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                observer.finishEnumeratingWithError(FileProviderErrors.map(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        if container == .trashContainer {
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            return
        }
        let since = String(decoding: anchor.rawValue, as: UTF8.self)
        let container = self.container
        Task {
            do {
                let changes = try await provider.changes(since: since)
                var updated = changes.updated
                if container != .workingSet {
                    let parent = container.cloudID
                    updated = updated.filter { $0.parentID == parent }
                } else {
                    updated += await keepStateChanges(excluding: Set(updated.map(\.id)))
                }
                if !changes.deletedIDs.isEmpty {
                    try? cache?.update { $0.remove(ids: changes.deletedIDs) }
                }
                let state = cache?.read()
                if !updated.isEmpty {
                    observer.didUpdate(updated.map { FileProviderItem($0, cache: state) })
                }
                if !changes.deletedIDs.isEmpty {
                    observer.didDeleteItems(withIdentifiers: changes.deletedIDs.map { NSFileProviderItemIdentifier(cloudID: $0) })
                }
                log.debug("changes since \(since, privacy: .public): \(updated.count) updated, \(changes.deletedIDs.count) deleted")
                if container == .workingSet { activity?.checked(error: nil) }
                observer.finishEnumeratingChanges(upTo: Self.anchor(changes.newCursor), moreComing: changes.hasMore)
            } catch {
                if container == .workingSet { activity?.checked(error: error) }
                observer.finishEnumeratingWithError(FileProviderErrors.map(error))
            }
        }
    }

    /// Items the user just chose to keep (or stop keeping) downloaded. Nothing changed
    /// in the cloud, so they're re-sent here for macOS to pick up the new policy.
    private func keepStateChanges(excluding alreadySent: Set<String>) async -> [CloudItem] {
        guard let cache else { return [] }
        let pending = cache.read().pendingRefresh
        guard !pending.isEmpty else { return [] }
        var items: [CloudItem] = []
        var done: Set<String> = []
        for id in pending {
            if alreadySent.contains(id) {
                done.insert(id)
            } else if let item = try? await provider.item(id: id) {
                items.append(item)
                done.insert(id)
            } else {
                done.insert(id) // gone from the cloud: nothing to update
            }
        }
        try? cache.update { $0.pendingRefresh.subtract(done) }
        return items
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        Task {
            let cursor = try? await provider.currentCursor()
            completionHandler(cursor.map(Self.anchor))
        }
    }

    private static func anchor(_ cursor: String) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(cursor.utf8))
    }
}
