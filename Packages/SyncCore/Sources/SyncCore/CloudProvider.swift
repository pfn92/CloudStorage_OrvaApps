import Foundation

/// A file or folder as a cloud service describes it.
///
/// Every provider (Google Drive, OneDrive, Dropbox, S3, …) maps its own API objects
/// to this one shape, so the File Provider extension never needs to know which
/// cloud it is talking to.
public struct CloudItem: Codable, Hashable, Sendable {
    /// The ID of the top-level folder of every drive.
    public static let rootID = "root"

    /// Stable ID that survives renames and moves (never a path).
    public var id: String
    public var parentID: String
    public var name: String
    public var isFolder: Bool
    public var size: Int64
    public var created: Date
    public var modified: Date
    /// Changes whenever the file's bytes change (a counter, checksum or revision ID).
    public var contentVersion: String
    /// Changes whenever name or location change.
    public var metadataVersion: String
    /// Can be opened but not edited in place (e.g. Google Docs, exported as .docx).
    public var isReadOnly: Bool
    /// MD5 of the file's bytes, when the cloud reports one (Google Drive does).
    public var checksumMD5: String?
    /// Where the item opens in a web browser, when the cloud has one (Google Drive does).
    public var webURL: URL?
    /// What the cloud lets this account do with the item. Items in your own drive allow
    /// everything; shared items may not (e.g. a file someone shared with you to view).
    public var canRename: Bool
    public var canDelete: Bool
    public var canMove: Bool
    /// Folders only: new files and folders may be put in it.
    public var canAddChildren: Bool

    public init(
        id: String,
        parentID: String,
        name: String,
        isFolder: Bool,
        size: Int64 = 0,
        created: Date = Date(),
        modified: Date = Date(),
        contentVersion: String = "1",
        metadataVersion: String = "1",
        isReadOnly: Bool = false,
        checksumMD5: String? = nil,
        webURL: URL? = nil,
        canRename: Bool = true,
        canDelete: Bool = true,
        canMove: Bool = true,
        canAddChildren: Bool = true
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.isFolder = isFolder
        self.size = size
        self.created = created
        self.modified = modified
        self.contentVersion = contentVersion
        self.metadataVersion = metadataVersion
        self.isReadOnly = isReadOnly
        self.checksumMD5 = checksumMD5
        self.webURL = webURL
        self.canRename = canRename
        self.canDelete = canDelete
        self.canMove = canMove
        self.canAddChildren = canAddChildren
    }

    private enum CodingKeys: String, CodingKey {
        case id, parentID, name, isFolder, size, created, modified, contentVersion, metadataVersion, isReadOnly, checksumMD5, webURL
        case canRename, canDelete, canMove, canAddChildren
    }

    /// Also reads stores written by milestone 1, where versions were integers.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func version(_ key: CodingKeys) throws -> String {
            if let int = try? c.decode(Int.self, forKey: key) { return String(int) }
            return try c.decode(String.self, forKey: key)
        }
        id = try c.decode(String.self, forKey: .id)
        parentID = try c.decode(String.self, forKey: .parentID)
        name = try c.decode(String.self, forKey: .name)
        isFolder = try c.decode(Bool.self, forKey: .isFolder)
        size = try c.decode(Int64.self, forKey: .size)
        created = try c.decode(Date.self, forKey: .created)
        modified = try c.decode(Date.self, forKey: .modified)
        contentVersion = try version(.contentVersion)
        metadataVersion = try version(.metadataVersion)
        isReadOnly = try c.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false
        checksumMD5 = try c.decodeIfPresent(String.self, forKey: .checksumMD5)
        webURL = try c.decodeIfPresent(URL.self, forKey: .webURL)
        canRename = try c.decodeIfPresent(Bool.self, forKey: .canRename) ?? true
        canDelete = try c.decodeIfPresent(Bool.self, forKey: .canDelete) ?? true
        canMove = try c.decodeIfPresent(Bool.self, forKey: .canMove) ?? true
        canAddChildren = try c.decodeIfPresent(Bool.self, forKey: .canAddChildren) ?? true
    }
}

/// What changed in the cloud since a cursor (Google Drive "changes", OneDrive "delta",
/// Dropbox "list_folder/continue" all fit this shape).
public struct ChangeSet: Sendable {
    public var updated: [CloudItem]
    public var deletedIDs: [String]
    public var newCursor: String
    public var hasMore: Bool

    public init(updated: [CloudItem], deletedIDs: [String], newCursor: String, hasMore: Bool) {
        self.updated = updated
        self.deletedIDs = deletedIDs
        self.newCursor = newCursor
        self.hasMore = hasMore
    }
}

public enum CloudError: Error, Equatable, Sendable {
    case notFound(id: String)
    case nameCollision(name: String)
    case notAFolder(id: String)
    case isAFolder(id: String)
    case invalidName(String)
    case invalidMove(String)
    case cursorExpired
    case unauthorized
    case offline
    case quotaExceeded
    case server(String)
    case misconfigured(String)
}

/// One implementation per cloud service. Keep these small: all caching, queueing
/// and conflict logic lives outside providers so every cloud gets it for free.
public protocol CloudProvider: Sendable {
    var displayName: String { get }

    func item(id: String) async throws -> CloudItem
    func children(of folderID: String) async throws -> [CloudItem]

    /// Downloads a file's bytes to `localURL` and returns the item as of that download.
    func download(id: String, to localURL: URL) async throws -> CloudItem

    func createFolder(name: String, parentID: String) async throws -> CloudItem
    /// Uploads a new file.
    func upload(name: String, parentID: String, from localURL: URL) async throws -> CloudItem
    /// Replaces the bytes of an existing file.
    func update(id: String, contentsFrom localURL: URL) async throws -> CloudItem
    /// Renames and/or moves. Pass nil for whatever is not changing.
    func move(id: String, newName: String?, newParentID: String?) async throws -> CloudItem
    /// Deletes an item (folders recursively).
    func delete(id: String) async throws

    /// Opaque position in the cloud's change feed.
    func currentCursor() async throws -> String
    func changes(since cursor: String) async throws -> ChangeSet
}
