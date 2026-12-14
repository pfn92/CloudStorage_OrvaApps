import FileProvider
import os
import UniformTypeIdentifiers

extension NSFileProviderItemIdentifier {
    /// Maps our "root" ID to the system's root container and back.
    public init(cloudID: String) {
        self = cloudID == CloudItem.rootID ? .rootContainer : NSFileProviderItemIdentifier(cloudID)
    }

    public var cloudID: String {
        self == .rootContainer ? CloudItem.rootID : rawValue
    }
}

/// Keeps a drive under its size limit by turning the least recently used downloads
/// back into placeholders. They stay listed in Finder and download again when opened.
/// Used by both the app (timer, limit changes) and the extension (after downloads).
public enum CacheEnforcer {
    private static let log = Logger(subsystem: Log.subsystem, category: "cache")

    /// Brings the record in line with what macOS actually has on disk, then removes
    /// downloads until the drive fits its limit (or every download that isn't kept,
    /// when `removeAll` is set). Returns the bytes freed.
    @discardableResult
    public static func enforce(domain: NSFileProviderDomain, protecting: Set<String> = [], removeAll: Bool = false) async -> Int64 {
        guard domain.userEnabled,
              let manager = NSFileProviderManager(for: domain),
              let cache = try? DownloadCache.forDomain(domain.identifier.rawValue)
        else { return 0 }

        await reconcile(cache: cache, manager: manager, protecting: protecting)
        let state = cache.read()
        let plan = removeAll ? state.removablePlan(protecting: protecting) : state.evictionPlan(protecting: protecting)
        guard !plan.isEmpty else { return 0 }

        var freed: Int64 = 0
        for id in plan {
            let size = cache.read().entries[id]?.size ?? 0
            do {
                try await manager.evictItem(identifier: NSFileProviderItemIdentifier(cloudID: id))
                try? cache.update { $0.entries[id] = nil }
                freed += size
            } catch let error as NSError where error.domain == NSFileProviderErrorDomain
                && (error.code == NSFileProviderError.Code.nonEvictable.rawValue
                    || error.code == NSFileProviderError.Code.nonEvictableChildren.rawValue) {
                // Inside a kept-downloaded folder: stop counting it.
                try? cache.update { $0.entries[id]?.keptByFolder = true }
            } catch let error as NSError where error.domain == NSFileProviderErrorDomain
                && error.code == NSFileProviderError.Code.noSuchItem.rawValue {
                try? cache.update { $0.entries[id] = nil }
            } catch {
                // Open in an app, or has edits not yet uploaded: try again next time.
                log.debug("couldn't remove download \(id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        log.info("freed \(freed) bytes in \(domain.identifier.rawValue, privacy: .public)")
        return freed
    }

    /// Adds downloads the record doesn't know about (made before this feature, or by
    /// macOS on its own) and drops ones that are gone (e.g. Finder's "Remove Download").
    public static func reconcile(domain: NSFileProviderDomain) async {
        guard domain.userEnabled,
              let manager = NSFileProviderManager(for: domain),
              let cache = try? DownloadCache.forDomain(domain.identifier.rawValue)
        else { return }
        await reconcile(cache: cache, manager: manager, protecting: [])
    }

    private static func reconcile(cache: DownloadCache, manager: NSFileProviderManager, protecting: Set<String>) async {
        guard let items = try? await materializedItems(manager) else { return }
        let files = items.filter { $0.contentType?.conforms(to: .folder) != true }
        // macOS only lists folders in some versions: then there's nothing to learn.
        guard !files.isEmpty else { return }

        let onDisk = Dictionary(files.map { ($0.itemIdentifier.cloudID, $0) }, uniquingKeysWith: { a, _ in a })
        try? cache.update { state in
            for id in state.entries.keys where onDisk[id] == nil && !protecting.contains(id) {
                state.entries[id] = nil
            }
            for (id, item) in onDisk where state.entries[id] == nil {
                let used = (item.lastUsedDate ?? nil) ?? (item.contentModificationDate ?? nil) ?? .distantPast
                state.entries[id] = .init(size: item.documentSize??.int64Value ?? 0, lastUsed: used)
            }
        }
    }

    /// Everything macOS has downloaded for this drive.
    private static func materializedItems(_ manager: NSFileProviderManager) async throws -> [NSFileProviderItem] {
        let enumerator = manager.enumeratorForMaterializedItems()
        defer { enumerator.invalidate() }
        var all: [NSFileProviderItem] = []
        var page = NSFileProviderPage(Data())
        while true {
            let (items, next) = try await withCheckedThrowingContinuation { continuation in
                enumerator.enumerateItems(for: Collector(continuation), startingAt: page)
            }
            all += items
            guard let next else { return all }
            page = next
        }
    }

    private final class Collector: NSObject, NSFileProviderEnumerationObserver {
        private var items: [NSFileProviderItem] = []
        private var continuation: CheckedContinuation<([NSFileProviderItem], NSFileProviderPage?), Error>?

        init(_ continuation: CheckedContinuation<([NSFileProviderItem], NSFileProviderPage?), Error>) {
            self.continuation = continuation
        }

        func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
            items += updatedItems
        }

        func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
            continuation?.resume(returning: (items, nextPage))
            continuation = nil
        }

        func finishEnumeratingWithError(_ error: Error) {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}
