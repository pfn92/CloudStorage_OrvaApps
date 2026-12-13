import Foundation

/// A fake "cloud" stored in a folder on this Mac.
///
/// It behaves like a real cloud API (stable IDs, versions, a change feed) so the
/// whole Finder integration can be built and tested before any real account is
/// connected. Both the app and the extension may open the same store, so every
/// operation takes a file lock and re-reads the index from disk.
public final class SimulatedCloudProvider: CloudProvider, @unchecked Sendable {
    public let displayName: String

    private let rootURL: URL
    private var indexURL: URL { rootURL.appendingPathComponent("index.json") }
    private var blobsURL: URL { rootURL.appendingPathComponent("blobs", isDirectory: true) }
    private var lockURL: URL { rootURL.appendingPathComponent(".lock") }

    /// Change-log entries kept before old cursors expire.
    static let maxLogEntries = 10_000

    struct Index: Codable {
        var nextSeq = 1
        var items: [String: CloudItem] = [:]
        var log: [LogEntry] = []
    }

    struct LogEntry: Codable {
        var seq: Int
        var id: String
    }

    public init(storageURL: URL, displayName: String, seedSampleFiles: Bool = true) throws {
        self.rootURL = storageURL
        self.displayName = displayName
        try FileManager.default.createDirectory(at: blobsURL, withIntermediateDirectories: true)
        try withIndex(write: true) { index in
            if index.items[CloudItem.rootID] == nil {
                index.items[CloudItem.rootID] = CloudItem(
                    id: CloudItem.rootID, parentID: CloudItem.rootID, name: displayName, isFolder: true
                )
                if seedSampleFiles { try seed(&index) }
            }
        }
    }

    // MARK: - Reading

    public func item(id: String) async throws -> CloudItem {
        try withIndex { index in try existing(id, in: index) }
    }

    public func children(of folderID: String) async throws -> [CloudItem] {
        try withIndex { index in
            try requireFolder(folderID, in: index)
            return index.items.values
                .filter { $0.parentID == folderID && $0.id != CloudItem.rootID }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    public func download(id: String, to localURL: URL) async throws -> CloudItem {
        try withIndex { index in
            let item = try existing(id, in: index)
            guard !item.isFolder else { throw CloudError.isAFolder(id: id) }
            let fm = FileManager.default
            if fm.fileExists(atPath: localURL.path) { try fm.removeItem(at: localURL) }
            try fm.copyItem(at: blobURL(id), to: localURL)
            return item
        }
    }

    // MARK: - Writing

    public func createFolder(name: String, parentID: String) async throws -> CloudItem {
        try withIndex(write: true) { index in
            try validate(name: name, parentID: parentID, excluding: nil, in: index)
            let item = CloudItem(id: UUID().uuidString, parentID: parentID, name: name, isFolder: true)
            index.items[item.id] = item
            record(item.id, in: &index)
            return item
        }
    }

    public func upload(name: String, parentID: String, from localURL: URL) async throws -> CloudItem {
        try withIndex(write: true) { index in
            try validate(name: name, parentID: parentID, excluding: nil, in: index)
            let id = UUID().uuidString
            try FileManager.default.copyItem(at: localURL, to: blobURL(id))
            let item = CloudItem(id: id, parentID: parentID, name: name, isFolder: false, size: try fileSize(localURL))
            index.items[id] = item
            record(id, in: &index)
            return item
        }
    }

    public func update(id: String, contentsFrom localURL: URL) async throws -> CloudItem {
        try withIndex(write: true) { index in
            var item = try existing(id, in: index)
            guard !item.isFolder else { throw CloudError.isAFolder(id: id) }
            let fm = FileManager.default
            let blob = blobURL(id)
            if fm.fileExists(atPath: blob.path) { try fm.removeItem(at: blob) }
            try fm.copyItem(at: localURL, to: blob)
            item.size = try fileSize(localURL)
            item.modified = Date()
            item.contentVersion = Self.bump(item.contentVersion)
            index.items[id] = item
            record(id, in: &index)
            return item
        }
    }

    public func move(id: String, newName: String?, newParentID: String?) async throws -> CloudItem {
        try withIndex(write: true) { index in
            guard id != CloudItem.rootID else { throw CloudError.invalidMove("The root folder cannot be moved") }
            var item = try existing(id, in: index)
            let name = newName ?? item.name
            let parentID = newParentID ?? item.parentID
            if parentID != item.parentID, isDescendant(parentID, of: id, in: index) {
                throw CloudError.invalidMove("A folder cannot be moved inside itself")
            }
            try validate(name: name, parentID: parentID, excluding: id, in: index)
            item.name = name
            item.parentID = parentID
            item.metadataVersion = Self.bump(item.metadataVersion)
            index.items[id] = item
            record(id, in: &index)
            return item
        }
    }

    public func delete(id: String) async throws {
        try withIndex(write: true) { index in
            guard id != CloudItem.rootID else { throw CloudError.invalidMove("The root folder cannot be deleted") }
            _ = try existing(id, in: index)
            for victim in subtree(of: id, in: index) {
                index.items[victim] = nil
                try? FileManager.default.removeItem(at: blobURL(victim))
                record(victim, in: &index)
            }
        }
    }

    // MARK: - Change feed

    public func currentCursor() async throws -> String {
        try withIndex { index in String(index.nextSeq - 1) }
    }

    public func changes(since cursor: String) async throws -> ChangeSet {
        try withIndex { index in
            guard let since = Int(cursor) else { throw CloudError.cursorExpired }
            if let oldest = index.log.first?.seq, since < oldest - 1 { throw CloudError.cursorExpired }

            var seen = Set<String>()
            var ids: [String] = []
            for entry in index.log where entry.seq > since && seen.insert(entry.id).inserted {
                ids.append(entry.id)
            }
            // Parents before children, so the system always knows where to put things.
            let updated = ids.compactMap { index.items[$0] }
                .sorted { depth(of: $0.id, in: index) < depth(of: $1.id, in: index) }
            let deleted = ids.filter { index.items[$0] == nil }
            return ChangeSet(updated: updated, deletedIDs: deleted, newCursor: String(index.nextSeq - 1), hasMore: false)
        }
    }

    // MARK: - Helpers

    private func withIndex<T>(write: Bool = false, _ body: (inout Index) throws -> T) throws -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw CloudError.misconfigured("Cannot open lock file at \(lockURL.path)") }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }

        var index = Index()
        if let data = try? Data(contentsOf: indexURL) {
            index = try JSONDecoder().decode(Index.self, from: data)
        }
        let result = try body(&index)
        if write {
            try JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
        }
        return result
    }

    private func blobURL(_ id: String) -> URL { blobsURL.appendingPathComponent(id) }

    private func existing(_ id: String, in index: Index) throws -> CloudItem {
        guard let item = index.items[id] else { throw CloudError.notFound(id: id) }
        return item
    }

    private func requireFolder(_ id: String, in index: Index) throws {
        guard try existing(id, in: index).isFolder else { throw CloudError.notAFolder(id: id) }
    }

    private func validate(name: String, parentID: String, excluding: String?, in index: Index) throws {
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { throw CloudError.invalidName(name) }
        try requireFolder(parentID, in: index)
        let clash = index.items.values.contains {
            $0.parentID == parentID && $0.id != excluding && $0.id != CloudItem.rootID
                && $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }
        if clash { throw CloudError.nameCollision(name: name) }
    }

    private func record(_ id: String, in index: inout Index) {
        index.log.append(LogEntry(seq: index.nextSeq, id: id))
        index.nextSeq += 1
        if index.log.count > Self.maxLogEntries {
            index.log.removeFirst(index.log.count - Self.maxLogEntries)
        }
    }

    private func subtree(of id: String, in index: Index) -> [String] {
        var result = [id]
        for child in index.items.values where child.parentID == id && child.id != CloudItem.rootID {
            result += subtree(of: child.id, in: index)
        }
        return result
    }

    private func isDescendant(_ candidate: String, of ancestor: String, in index: Index) -> Bool {
        var current = candidate
        while current != CloudItem.rootID {
            if current == ancestor { return true }
            guard let parent = index.items[current]?.parentID else { return false }
            current = parent
        }
        return ancestor == CloudItem.rootID
    }

    private func depth(of id: String, in index: Index) -> Int {
        var depth = 0
        var current = id
        while current != CloudItem.rootID, let parent = index.items[current]?.parentID, depth < 1_000 {
            depth += 1
            current = parent
        }
        return depth
    }

    private static func bump(_ version: String) -> String {
        String((Int(version) ?? 0) + 1)
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func seed(_ index: inout Index) throws {
        func folder(_ name: String, in parent: String) -> String {
            let item = CloudItem(id: UUID().uuidString, parentID: parent, name: name, isFolder: true)
            index.items[item.id] = item
            record(item.id, in: &index)
            return item.id
        }
        func file(_ name: String, in parent: String, _ text: String) throws {
            let id = UUID().uuidString
            let data = Data(text.utf8)
            try data.write(to: blobURL(id))
            index.items[id] = CloudItem(id: id, parentID: parent, name: name, isFolder: false, size: Int64(data.count))
            record(id, in: &index)
        }

        try file("Welcome.txt", in: CloudItem.rootID, """
            Welcome to CloudDrive!

            This drive is a simulated cloud stored inside the app's container.
            Try creating, renaming, moving and deleting files in Finder, then use
            "Simulate cloud change" in the menu bar to see changes arrive from the "cloud".
            """)
        let docs = folder("Documents", in: CloudItem.rootID)
        try file("Notes.md", in: docs, "# Notes\n\nEdit me in any app and save.\n")
        _ = folder("Projects", in: CloudItem.rootID)
    }
}
