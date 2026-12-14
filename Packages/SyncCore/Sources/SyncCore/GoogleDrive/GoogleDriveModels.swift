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
    /// Set for items in a shared drive.
    var driveId: String?
    /// Set for items someone shared with this account.
    var sharedWithMeTime: Date?
    var capabilities: Capabilities?

    /// What this account may do with the file. Missing values mean yes.
    struct Capabilities: Decodable, Sendable {
        var canEdit: Bool?
        var canRename: Bool?
        var canTrash: Bool?
        var canAddChildren: Bool?
        var canMoveItemWithinDrive: Bool?
    }

    /// Requested on every call so each response can be turned into a CloudItem.
    static let fields = "id,name,mimeType,parents,size,createdTime,modifiedTime,md5Checksum,headRevisionId,version,trashed,webViewLink,"
        + "driveId,sharedWithMeTime,capabilities(canEdit,canRename,canTrash,canAddChildren,canMoveItemWithinDrive)"
}

/// A shared drive (formerly Team Drive) this account is a member of.
struct SharedDrive: Decodable, Sendable, Equatable {
    struct Capabilities: Decodable, Sendable, Equatable {
        var canAddChildren: Bool?
    }

    var id: String
    var name: String
    var createdTime: Date?
    var capabilities: Capabilities?

    static let fields = "id,name,createdTime,capabilities(canAddChildren)"
}

struct SharedDriveList: Decodable {
    var drives: [SharedDrive]
    var nextPageToken: String?
}

struct DriveFileList: Decodable {
    var files: [DriveFile]
    var nextPageToken: String?
}

struct DriveChangeList: Decodable {
    struct Change: Decodable {
        /// "file", or "drive" when a shared drive was added, renamed or left.
        var changeType: String?
        var fileId: String?
        var removed: Bool?
        var file: DriveFile?
        var driveId: String?
        var drive: SharedDrive?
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

    // MARK: Shared with me and shared drives

    /// Folders CloudDrive adds at the top of the drive. They aren't Drive files, so
    /// their IDs can't clash with Drive's.
    static let sharedWithMeID = "@sharedWithMe"
    static let sharedDrivesID = "@sharedDrives"

    static func isVirtual(_ id: String) -> Bool {
        id == sharedWithMeID || id == sharedDrivesID
    }

    static func virtualFolder(_ id: String) -> CloudItem {
        let sharedWithMe = id == sharedWithMeID
        return CloudItem(
            id: id,
            parentID: CloudItem.rootID,
            name: sharedWithMe ? "Shared with me" : "Shared drives",
            isFolder: true,
            // Oldest of all, so a real folder with the same name is the one renamed " (2)".
            created: Date(timeIntervalSince1970: 0),
            modified: Date(timeIntervalSince1970: 0),
            contentVersion: "0",
            metadataVersion: "0",
            webURL: URL(string: sharedWithMe ? "https://drive.google.com/drive/shared-with-me" : "https://drive.google.com/drive/shared-drives"),
            canRename: false,
            canDelete: false,
            canMove: false,
            canAddChildren: false
        )
    }

    /// A shared drive appears as a folder inside "Shared drives".
    static func cloudItem(from drive: SharedDrive) -> CloudItem {
        let name = drive.name.replacingOccurrences(of: "/", with: ":")
        let created = drive.createdTime ?? Date(timeIntervalSince1970: 0)
        return CloudItem(
            id: drive.id,
            parentID: sharedDrivesID,
            name: name,
            isFolder: true,
            created: created,
            modified: created,
            contentVersion: "0",
            metadataVersion: name,
            webURL: URL(string: "https://drive.google.com/drive/folders/\(drive.id)"),
            canRename: false,
            canDelete: false,
            canMove: false,
            canAddChildren: drive.capabilities?.canAddChildren ?? true
        )
    }

    static func isGoogleNative(_ mimeType: String) -> Bool {
        mimeType.hasPrefix(googleAppsPrefix) && mimeType != folderMimeType
    }

    /// Returns nil for things that can't be shown as a file in Finder: trashed items,
    /// items with no place in the tree, shortcuts, Forms, Sites, etc.
    ///
    /// Items shared with this account whose folder it can't see go in "Shared with me".
    /// Items whose folder it can see go in that folder, so nothing appears twice.
    static func cloudItem(from file: DriveFile, rootID: String) -> CloudItem? {
        if file.trashed == true { return nil }
        if file.id == rootID { return nil }
        let parentID: String
        var canMove = file.capabilities?.canMoveItemWithinDrive ?? true
        if let rawParent = file.parents?.first {
            parentID = rawParent == rootID ? CloudItem.rootID : rawParent
        } else if file.sharedWithMeTime != nil {
            parentID = sharedWithMeID
            canMove = false // it lives in someone else's drive
        } else {
            return nil
        }

        let isFolder = file.mimeType == folderMimeType
        var name = file.name
        var readOnly = false
        if !isFolder && file.capabilities?.canEdit == false {
            readOnly = true // shared with this account to view or comment only
        }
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
            parentID: parentID,
            name: name,
            isFolder: isFolder,
            size: Int64(file.size ?? "") ?? 0,
            created: file.createdTime ?? Date(timeIntervalSince1970: 0),
            modified: file.modifiedTime ?? file.createdTime ?? Date(timeIntervalSince1970: 0),
            contentVersion: isFolder ? "0" : (file.md5Checksum ?? file.headRevisionId ?? version),
            metadataVersion: version,
            isReadOnly: readOnly,
            checksumMD5: file.md5Checksum,
            webURL: file.webViewLink.flatMap(URL.init(string:)),
            canRename: file.capabilities?.canRename ?? true,
            canDelete: file.capabilities?.canTrash ?? true,
            canMove: canMove,
            canAddChildren: !isFolder || (file.capabilities?.canAddChildren ?? true)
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
