import Foundation

/// What one drive keeps on this Mac: which files are downloaded, how big they are,
/// when they were last used, which items the user asked to keep, and the size limit.
public struct CacheState: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var size: Int64
        public var lastUsed: Date
        /// macOS refused to remove it because it's inside a kept-downloaded folder.
        /// Such files don't count toward the limit (cleared when anything is un-kept).
        public var keptByFolder: Bool

        public init(size: Int64, lastUsed: Date, keptByFolder: Bool = false) {
            self.size = size
            self.lastUsed = lastUsed
            self.keptByFolder = keptByFolder
        }
    }

    /// nil means no limit.
    public var limitBytes: Int64?
    public var entries: [String: Entry] = [:]
    /// Items (files or folders) the user chose "Keep Downloaded" for.
    public var pinned: Set<String> = []
    /// Items whose keep-downloaded state changed and must be re-sent to macOS.
    public var pendingRefresh: Set<String> = []

    public init(limitBytes: Int64? = nil) {
        self.limitBytes = limitBytes
    }

    /// Everything this drive has downloaded.
    public var downloadedBytes: Int64 {
        entries.values.reduce(0) { $0 + $1.size }
    }

    /// What counts toward the limit: kept items are excluded.
    public var countedBytes: Int64 {
        entries.reduce(0) { total, pair in
            isKept(pair.key, pair.value) ? total : total + pair.value.size
        }
    }

    /// Files to remove, least recently used first, until what's counted fits the limit.
    /// Kept items and `protecting` (e.g. the file being opened right now) are never chosen.
    public func evictionPlan(protecting: Set<String> = []) -> [String] {
        guard let limit = limitBytes else { return [] }
        var excess = countedBytes - limit
        guard excess > 0 else { return [] }
        let candidates = entries
            .filter { !isKept($0.key, $0.value) && !protecting.contains($0.key) }
            .sorted { ($0.value.lastUsed, $0.key) < ($1.value.lastUsed, $1.key) }
        var plan: [String] = []
        for (id, entry) in candidates where excess > 0 {
            plan.append(id)
            excess -= entry.size
        }
        return plan
    }

    /// Every download that may be removed (not kept), least recently used first.
    public func removablePlan(protecting: Set<String> = []) -> [String] {
        entries
            .filter { !isKept($0.key, $0.value) && !protecting.contains($0.key) }
            .sorted { ($0.value.lastUsed, $0.key) < ($1.value.lastUsed, $1.key) }
            .map(\.key)
    }

    private func isKept(_ id: String, _ entry: Entry) -> Bool {
        entry.keptByFolder || pinned.contains(id)
    }

    // MARK: - Changes

    public mutating func recordDownload(id: String, size: Int64, at date: Date = Date()) {
        entries[id] = Entry(size: size, lastUsed: date)
    }

    public mutating func touch(id: String, at date: Date = Date()) {
        guard var entry = entries[id] else { return }
        entry.lastUsed = max(entry.lastUsed, date)
        entries[id] = entry
    }

    public mutating func remove(ids: some Sequence<String>) {
        for id in ids {
            entries[id] = nil
            pinned.remove(id)
        }
    }

    public mutating func setPinned(_ ids: [String], _ keep: Bool) {
        for id in ids {
            if keep { pinned.insert(id) } else { pinned.remove(id) }
            pendingRefresh.insert(id)
        }
        if !keep {
            // A folder may have stopped being kept: let its files count again.
            for id in entries.keys { entries[id]?.keptByFolder = false }
        }
    }
}

/// Stores a drive's `CacheState` as JSON in the app-group folder. The app and the
/// extension both use it, so every change takes a file lock and re-reads from disk.
public final class DownloadCache: @unchecked Sendable {
    private let file: LockedJSONFile<CacheState>

    public init(url: URL) {
        file = LockedJSONFile(url: url, empty: CacheState())
    }

    public static func forDomain(_ domainIdentifier: String) throws -> DownloadCache {
        DownloadCache(url: try fileURL(for: domainIdentifier))
    }

    static func fileURL(for domainIdentifier: String) throws -> URL {
        try LockedJSONFile<CacheState>.url(folder: "Cache", domainIdentifier: domainIdentifier)
    }

    /// Removes the drive's record (when the drive is removed).
    public static func delete(domainIdentifier: String) {
        guard let url = try? fileURL(for: domainIdentifier) else { return }
        LockedJSONFile(url: url, empty: CacheState()).delete()
    }

    public func read() -> CacheState {
        file.read()
    }

    @discardableResult
    public func update<T>(_ body: (inout CacheState) throws -> T) throws -> T {
        try file.update(body)
    }
}

public enum CacheActions {
    /// Finder actions declared in the extension's Info.plist (NSExtensionFileProviderActions).
    public static let keepDownloaded = "app.clouddrive.keep-downloaded"
    public static let stopKeeping = "app.clouddrive.stop-keeping-downloaded"
    /// The `userInfo` key Finder's action rules look at.
    public static let userInfoKey = "keepDownloaded"
}

public enum WebLinkActions {
    /// Finder actions declared in the extension's Info.plist (NSExtensionFileProviderActions).
    public static let copyLink = "app.clouddrive.copy-link"
    public static let openInBrowser = "app.clouddrive.open-in-browser"
    /// Set in `userInfo` on items known to have no web page (e.g. test drives), which
    /// hides both actions. Items listed before web links existed don't have it, so
    /// the actions show for them and look the link up when chosen.
    public static let noWebLinkKey = "noWebLink"
}
