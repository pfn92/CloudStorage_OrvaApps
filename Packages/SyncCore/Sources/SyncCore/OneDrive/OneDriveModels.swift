import Foundation

/// The subset of a Microsoft Graph `driveItem` we use.
struct GraphItem: Decodable, Sendable {
    /// A facet whose presence is what matters (e.g. `deleted`, `root`).
    struct Facet: Decodable, Sendable {}

    struct FileFacet: Decodable, Sendable {
        var mimeType: String?
    }

    struct ParentReference: Decodable, Sendable {
        var id: String?
        var driveId: String?
    }

    var id: String
    var name: String?
    var size: Int64?
    var createdDateTime: Date?
    var lastModifiedDateTime: Date?
    var eTag: String?
    /// Changes only when the file's bytes change.
    var cTag: String?
    var file: FileFacet?
    var folder: Facet?
    var parentReference: ParentReference?
    var deleted: Facet?
    var root: Facet?
    /// A shortcut to an item in someone else's drive ("Add to My files").
    var remoteItem: Facet?
    /// e.g. a OneNote notebook: not a plain file or folder.
    var package: Facet?
    var webUrl: String?
    /// Pre-signed link to the bytes; only on single-item requests.
    var downloadURL: String?

    enum CodingKeys: String, CodingKey {
        case id, name, size, createdDateTime, lastModifiedDateTime, eTag, cTag, file, folder
        case parentReference, deleted, root, remoteItem, package, webUrl
        case downloadURL = "@microsoft.graph.downloadUrl"
    }

    /// Requested on listings so each item can be turned into a CloudItem.
    static let select = "id,name,size,createdDateTime,lastModifiedDateTime,eTag,cTag,file,folder,parentReference,deleted,root,remoteItem,package,webUrl"
}

/// A page of items: children of a folder, or a page of the delta (change) feed.
struct GraphItemPage: Decodable {
    var value: [GraphItem]
    var nextLink: String?
    var deltaLink: String?

    enum CodingKeys: String, CodingKey {
        case value
        case nextLink = "@odata.nextLink"
        case deltaLink = "@odata.deltaLink"
    }
}

struct GraphErrorResponse: Decodable {
    struct Body: Decodable {
        var code: String?
        var message: String?
    }

    var error: Body
}

struct GraphUploadSession: Decodable {
    var uploadUrl: String
}

/// Converts between OneDrive's view of files and ours.
enum OneDriveMapping {
    /// Returns nil for things that can't be shown as a file in Finder: deleted items,
    /// the root itself, shortcuts to other people's files, OneNote notebooks.
    static func cloudItem(from item: GraphItem, rootID: String) -> CloudItem? {
        if item.deleted != nil || item.root != nil || item.id == rootID { return nil }
        if item.remoteItem != nil || item.package != nil { return nil }
        guard let rawName = item.name, let parent = item.parentReference?.id else { return nil }
        let isFolder = item.folder != nil
        guard isFolder || item.file != nil else { return nil }

        let created = item.createdDateTime ?? Date(timeIntervalSince1970: 0)
        return CloudItem(
            id: item.id,
            parentID: parent == rootID ? CloudItem.rootID : parent,
            // OneDrive doesn't allow "/" or ":" in names, but be safe for Finder.
            name: rawName.replacingOccurrences(of: "/", with: ":"),
            isFolder: isFolder,
            size: isFolder ? 0 : (item.size ?? 0),
            created: created,
            modified: item.lastModifiedDateTime ?? created,
            contentVersion: isFolder ? "0" : (item.cTag ?? item.eTag ?? "0"),
            metadataVersion: item.eTag ?? "0",
            webURL: item.webUrl.flatMap(URL.init(string:))
        )
    }

    /// Graph returns times like "2026-12-14T10:15:30.123Z" or without fractions.
    static func makeDecoder() -> JSONDecoder {
        GoogleDriveMapping.makeDecoder()
    }

    /// A name as one URL path segment, e.g. for `/items/{parent}:/{name}:/content`.
    static func pathSegment(_ name: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
    }
}
