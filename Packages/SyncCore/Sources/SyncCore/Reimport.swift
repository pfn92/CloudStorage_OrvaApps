import CryptoKit
import Foundation

extension CloudProvider {
    /// When macOS re-imports items it had already synced (for example after a reset),
    /// finds the cloud item a local one came from, so it isn't uploaded a second time.
    ///
    /// Folders match by name. Files match only when their bytes are identical, so a
    /// local edit is never swapped for the cloud copy. Read-only items (Google Docs
    /// shown as .docx) can't have been edited locally, so they match by name.
    ///
    /// - Parameters:
    ///   - contents: The local file (nil for folders).
    ///   - scratch: A folder for a temporary download, used when the cloud has no checksum.
    public func existingCopy(
        named name: String, in parentID: String, isFolder: Bool, contents: URL?, scratch: URL
    ) async throws -> CloudItem? {
        let siblings = try await children(of: parentID)
        guard let match = siblings.first(where: {
            $0.isFolder == isFolder && $0.name.compare(name, options: .caseInsensitive) == .orderedSame
        }) else { return nil }

        if isFolder || match.isReadOnly { return match }
        guard let contents else { return nil }

        let fm = FileManager.default
        let localSize = (try fm.attributesOfItem(atPath: contents.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard localSize == match.size else { return nil }

        if let md5 = match.checksumMD5 {
            return try Self.md5(of: contents).caseInsensitiveCompare(md5) == .orderedSame ? match : nil
        }
        // No checksum from this cloud: download and compare bytes.
        let copy = scratch.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: copy) }
        _ = try await download(id: match.id, to: copy)
        return fm.contentsEqual(atPath: copy.path, andPath: contents.path) ? match : nil
    }

    /// Streams the file, so large files aren't loaded into memory.
    static func md5(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
