import Foundation

/// What happened when edits made on this Mac were saved to the cloud.
public enum SaveOutcome: Sendable, Equatable {
    /// The cloud copy now has this Mac's edits (or already had the same bytes).
    case saved(CloudItem)
    /// The file also changed in the cloud since this Mac last had it. The cloud copy is
    /// left as it is, and this Mac's edits were uploaded next to it as `copy`.
    case conflict(current: CloudItem, copy: CloudItem)
    /// The file was deleted in the cloud while it was edited here. This Mac's edits were
    /// uploaded as `copy` so they aren't lost.
    case deletedInCloud(copy: CloudItem)
}

public enum ConflictNaming {
    /// "Report.docx" → "Report (conflicted copy 2026-12-14 15.30).docx".
    public static func copyName(for name: String, at date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let tag = " (conflicted copy \(formatter.string(from: date)))"

        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        // ".env" has no real extension; "archive.tar.gz" keeps only ".gz" outside, which is fine.
        guard !ext.isEmpty, !base.isEmpty else { return name + tag }
        return base + tag + "." + ext
    }
}

extension CloudProvider {
    /// Saves a file edited on this Mac without overwriting changes made elsewhere.
    ///
    /// `baseContentVersion` is the cloud version this Mac's copy was based on. If the cloud
    /// has moved on since then (someone edited the file on another device), the cloud copy
    /// is kept and these edits are uploaded as a "conflicted copy" next to it.
    ///
    /// - Parameters:
    ///   - name, parentID: where the file is on this Mac, used if it's gone from the cloud.
    public func saveContents(
        id: String,
        name: String,
        parentID: String,
        from localURL: URL,
        baseContentVersion: String?,
        now: Date = Date()
    ) async throws -> SaveOutcome {
        let current: CloudItem
        do {
            current = try await item(id: id)
        } catch CloudError.notFound {
            let copy = try await uploadCopy(name: name, parentID: parentID, from: localURL, at: now)
            return .deletedInCloud(copy: copy)
        }

        if baseContentVersion == nil || baseContentVersion == current.contentVersion {
            return .saved(try await update(id: id, contentsFrom: localURL))
        }
        // Both sides changed, but maybe to the same bytes (e.g. the same file saved twice).
        if let md5 = current.checksumMD5,
           (try? Self.md5(of: localURL).caseInsensitiveCompare(md5)) == .orderedSame {
            return .saved(current)
        }
        let copy = try await uploadCopy(name: current.name, parentID: current.parentID, from: localURL, at: now)
        return .conflict(current: current, copy: copy)
    }

    /// Uploads into `parentID`, or the top of the drive if that folder is gone too.
    private func uploadCopy(name: String, parentID: String, from localURL: URL, at date: Date) async throws -> CloudItem {
        let copyName = ConflictNaming.copyName(for: name, at: date)
        do {
            return try await upload(name: copyName, parentID: parentID, from: localURL)
        } catch CloudError.notFound, CloudError.invalidMove {
            // The folder is gone, or takes no new files (e.g. "Shared with me"): keep the copy at the top.
            return try await upload(name: copyName, parentID: CloudItem.rootID, from: localURL)
        }
    }
}
