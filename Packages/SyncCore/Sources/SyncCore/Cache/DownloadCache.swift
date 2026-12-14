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
    private let url: URL
    private var lockURL: URL { url.appendingPathExtension("lock") }

    public init(url: URL) {
        self.url = url
    }

    public static func forDomain(_ domainIdentifier: String) throws -> DownloadCache {
        DownloadCache(url: try fileURL(for: domainIdentifier))
    }

    static func fileURL(for domainIdentifier: String) throws -> URL {
        let folder = try SharedContainer.url().appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(domainIdentifier).json")
    }

    /// Removes the drive's record (when the drive is removed).
    public static func delete(domainIdentifier: String) {
        guard let url = try? fileURL(for: domainIdentifier) else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("lock"))
    }

    public func read() -> CacheState {
        (try? locked { try load() }) ?? CacheState()
    }

    @discardableResult
    public func update<T>(_ body: (inout CacheState) throws -> T) throws -> T {
        try locked {
            var state = try load()
            let result = try body(&state)
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
            return result
        }
    }

    private func load() throws -> CacheState {
        guard let data = try? Data(contentsOf: url) else { return CacheState() }
        return (try? JSONDecoder().decode(CacheState.self, from: data)) ?? CacheState()
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw CloudError.misconfigured("Cannot open lock file at \(lockURL.path)") }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

public enum CacheActions {
    /// Finder actions declared in the extension's Info.plist (NSExtensionFileProviderActions).
    public static let keepDownloaded = "app.clouddrive.keep-downloaded"
    public static let stopKeeping = "app.clouddrive.stop-keeping-downloaded"
    /// The `userInfo` key Finder's action rules look at.
    public static let userInfoKey = "keepDownloaded"
}
