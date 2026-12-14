import Foundation

/// The subset of a Drive v3 `File` resource we use.
struct DriveFile: Decodable, Sendable {
    var id: String
    var name: String
    var mimeType: String
    var parents: [String]?
    var size: String?
    var createdTime: Date?
    var modifiedTime: Date?
    var md5Checksum: String?
    var headRevisionId: String?
    var version: String?
    var trashed: Bool?
    var webViewLink: String?

    /// Requested on every call so each response can be turned into a CloudItem.
    static let fields = "id,name,mimeType,parents,size,createdTime,modifiedTime,md5Checksum,headRevisionId,version,trashed,webViewLink"
}

struct DriveFileList: Decodable {
    var files: [DriveFile]
    var nextPageToken: String?
}

struct DriveChangeList: Decodable {
    struct Change: Decodable {
        var fileId: String?
        var removed: Bool?
        var file: DriveFile?
    }

    var changes: [Change]
    var nextPageToken: String?
    var newStartPageToken: String?
}

struct DriveErrorResponse: Decodable {
    struct Body: Decodable {
        struct Reason: Decodable { var reason: String? }
        var code: Int?
        var message: String?
        var errors: [Reason]?
    }

    var error: Body

    var reasons: [String] { error.errors?.compactMap(\.reason) ?? [] }
}

/// Converts between Drive's view of files and ours.
enum GoogleDriveMapping {
    static let folderMimeType = "application/vnd.google-apps.folder"
    private static let googleAppsPrefix = "application/vnd.google-apps."

    /// Google Docs / Sheets / Slides / Drawings have no bytes of their own, so they are
    /// exported to an Office format (read-only) when opened.
    struct Export {
        let mimeType: String
        let fileExtension: String
    }

    static let exports: [String: Export] = [
        "application/vnd.google-apps.document": Export(
            mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", fileExtension: "docx"),
        "application/vnd.google-apps.spreadsheet": Export(
            mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", fileExtension: "xlsx"),
        "application/vnd.google-apps.presentation": Export(
            mimeType: "application/vnd.openxmlformats-officedocument.presentationml.presentation", fileExtension: "pptx"),
        "application/vnd.google-apps.drawing": Export(mimeType: "application/pdf", fileExtension: "pdf"),
    ]

    static func isGoogleNative(_ mimeType: String) -> Bool {
        mimeType.hasPrefix(googleAppsPrefix) && mimeType != folderMimeType
    }

    /// Returns nil for things that can't be shown as a file in Finder: trashed items,
    /// items outside My Drive (no parent), shortcuts, Forms, Sites, etc.
    static func cloudItem(from file: DriveFile, rootID: String) -> CloudItem? {
        if file.trashed == true { return nil }
        guard let rawParent = file.parents?.first else { return nil }
        if file.id == rootID { return nil }

        let isFolder = file.mimeType == folderMimeType
        var name = file.name
        var readOnly = false
        if isGoogleNative(file.mimeType) && !isFolder {
            guard let export = exports[file.mimeType] else { return nil }
            readOnly = true
            if !name.lowercased().hasSuffix("." + export.fileExtension) {
                name += "." + export.fileExtension
            }
        }
        // Finder can't show "/" in names; Drive allows it.
        name = name.replacingOccurrences(of: "/", with: ":")

        let version = file.version ?? "0"
        return CloudItem(
            id: file.id,
            parentID: rawParent == rootID ? CloudItem.rootID : rawParent,
            name: name,
            isFolder: isFolder,
            size: Int64(file.size ?? "") ?? 0,
            created: file.createdTime ?? Date(timeIntervalSince1970: 0),
            modified: file.modifiedTime ?? file.createdTime ?? Date(timeIntervalSince1970: 0),
            contentVersion: isFolder ? "0" : (file.md5Checksum ?? file.headRevisionId ?? version),
            metadataVersion: version,
            isReadOnly: readOnly,
            checksumMD5: file.md5Checksum,
            webURL: file.webViewLink.flatMap(URL.init(string:))
        )
    }

    /// Our IDs → Drive IDs ("root" is also an alias Drive understands).
    static func driveID(_ id: String) -> String { id }

    /// Drive returns times like "2026-12-14T10:15:30.123Z".
    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: string) { return date }
            let plain = ISO8601DateFormatter()
            if let date = plain.date(from: string) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(string)"))
        }
        return decoder
    }
}
