import Foundation
import os

/// Google Drive through the Drive v3 REST API: My Drive at the top, plus a
/// "Shared with me" folder and (for members of any) a "Shared drives" folder.
///
/// - Deletes move items to Google Drive's trash, so mistakes can be undone on drive.google.com.
/// - Google Docs/Sheets/Slides appear as read-only .docx/.xlsx/.pptx exports.
/// - Uploads use resumable sessions streamed from disk, so large files don't load into memory.
public final class GoogleDriveProvider: CloudProvider, @unchecked Sendable {
    public let displayName: String

    private let account: String
    private let config: GoogleOAuthConfig
    private let state = State()
    private let session: URLSession
    private let decoder = GoogleDriveMapping.makeDecoder()
    private let log = Logger(subsystem: Log.subsystem, category: "google-drive")

    /// CloudDrive's own folders at the top of the drive ("Shared with me", "Shared drives").
    /// Drives listed before they existed get them through `CacheState.pendingRefresh`.
    public static let addedFolderIDs = [GoogleDriveMapping.sharedWithMeID, GoogleDriveMapping.sharedDrivesID]

    private static let api = URL(string: "https://www.googleapis.com/drive/v3/")!
    private static let uploadAPI = URL(string: "https://www.googleapis.com/upload/drive/v3/")!

    /// - Parameter account: Keychain account holding this drive's tokens (the domain identifier).
    public init(account: String, displayName: String, config: GoogleOAuthConfig) {
        self.account = account
        self.displayName = displayName
        self.config = config
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    /// Serialises token refreshes and caches the real ID of "My Drive", the shared
    /// drives, and which shared drive each folder seen so far is in.
    private actor State {
        var tokens: OAuthTokens?
        var rootID: String?
        var sharedDrives: [SharedDrive]?
        /// Folder ID → shared drive ID ("" for folders outside shared drives).
        var folderDrives: [String: String] = [:]
        private var refreshTask: Task<OAuthTokens, Error>?

        func setRootID(_ id: String) { rootID = id }
        func setSharedDrives(_ drives: [SharedDrive]) { sharedDrives = drives }
        func setFolderDrive(_ folder: String, _ drive: String) { folderDrives[folder] = drive }

        func accessToken(account: String, config: GoogleOAuthConfig, forceRefresh: Bool) async throws -> String {
            if tokens == nil {
                tokens = try TokenStore.load(account: account)
            }
            if forceRefresh, let stored = try? TokenStore.load(account: account), stored != tokens {
                // The app saved new tokens (e.g. after "Sign in again"): use those.
                tokens = stored
                if !stored.isExpired { return stored.accessToken }
            }
            guard let current = tokens else { throw CloudError.unauthorized }
            if !forceRefresh && !current.isExpired { return current.accessToken }

            if let refreshTask { return try await refreshTask.value.accessToken }
            let task = Task { try await GoogleOAuth.refresh(current, config: config) }
            refreshTask = task
            defer { refreshTask = nil }
            let fresh = try await task.value
            tokens = fresh
            try? TokenStore.save(fresh, account: account)
            return fresh.accessToken
        }
    }

    // MARK: - Account

    /// Used once after sign-in to name the drive, e.g. "Google Drive (me@gmail.com)".
    public static func accountEmail(accessToken: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CloudError.unauthorized }
        struct About: Decodable { struct User: Decodable { let emailAddress: String }; let user: User }
        return try JSONDecoder().decode(About.self, from: data).user.emailAddress
    }

    // MARK: - Reading

    public func item(id: String) async throws -> CloudItem {
        if id == CloudItem.rootID {
            _ = try await rootID()
            return CloudItem(id: CloudItem.rootID, parentID: CloudItem.rootID, name: displayName, isFolder: true,
                             contentVersion: "0", metadataVersion: "0",
                             webURL: URL(string: "https://drive.google.com/drive/my-drive"))
        }
        if id == GoogleDriveMapping.sharedDrivesID, try await sharedDrives(fresh: true).isEmpty {
            throw CloudError.notFound(id: id) // shown only to members of a shared drive
        }
        if GoogleDriveMapping.isVirtual(id) {
            return GoogleDriveMapping.virtualFolder(id)
        }
        if let drive = try await sharedDrives(fresh: false).first(where: { $0.id == id }) {
            return try await withFinderName(GoogleDriveMapping.cloudItem(from: drive))
        }
        return try await resolved(try await fetchFile(id))
    }

    public func children(of folderID: String) async throws -> [CloudItem] {
        switch folderID {
        case GoogleDriveMapping.sharedDrivesID:
            return Self.dedupeNames(try await sharedDrives(fresh: true).map(GoogleDriveMapping.cloudItem(from:)))
        case GoogleDriveMapping.sharedWithMeID:
            // Only items whose folder this account can't see: the rest show in their folder.
            let shared = try await listFiles("sharedWithMe = true and trashed = false", inDrive: nil)
            return Self.dedupeNames(shared.filter { $0.parentID == GoogleDriveMapping.sharedWithMeID })
        default:
            var items = try await listFiles(
                "'\(GoogleDriveMapping.driveID(folderID))' in parents and trashed = false",
                inDrive: try await sharedDrive(containing: folderID)
            )
            if folderID == CloudItem.rootID {
                items.append(GoogleDriveMapping.virtualFolder(GoogleDriveMapping.sharedWithMeID))
                if try await !sharedDrives(fresh: true).isEmpty {
                    items.append(GoogleDriveMapping.virtualFolder(GoogleDriveMapping.sharedDrivesID))
                }
            }
            return Self.dedupeNames(items)
        }
    }

    /// Runs a files.list query across My Drive and shared items, or within one shared drive.
    private func listFiles(_ q: String, inDrive driveID: String?) async throws -> [CloudItem] {
        let root = try await rootID()
        var items: [CloudItem] = []
        var pageToken: String?
        repeat {
            var query: [URLQueryItem] = [
                .init(name: "q", value: q),
                .init(name: "fields", value: "nextPageToken,files(\(DriveFile.fields))"),
                .init(name: "pageSize", value: "1000"),
                .init(name: "orderBy", value: "folder,name"),
                .init(name: "includeItemsFromAllDrives", value: "true"),
            ]
            if let driveID {
                query += [.init(name: "corpora", value: "drive"), .init(name: "driveId", value: driveID)]
            }
            if let pageToken { query.append(.init(name: "pageToken", value: pageToken)) }
            let list: DriveFileList = try await getJSON("files", query: query)
            for file in list.files { await remember(file) }
            items += list.files.compactMap { GoogleDriveMapping.cloudItem(from: $0, rootID: root) }
            pageToken = list.nextPageToken
        } while pageToken != nil
        return items
    }

    /// The shared drives this account is a member of (cached unless `fresh`).
    private func sharedDrives(fresh: Bool) async throws -> [SharedDrive] {
        if !fresh, let cached = await state.sharedDrives { return cached }
        var drives: [SharedDrive] = []
        var pageToken: String?
        repeat {
            var query: [URLQueryItem] = [
                .init(name: "pageSize", value: "100"),
                .init(name: "fields", value: "nextPageToken,drives(\(SharedDrive.fields))"),
            ]
            if let pageToken { query.append(.init(name: "pageToken", value: pageToken)) }
            let list: SharedDriveList = try await getJSON("drives", query: query)
            drives += list.drives
            pageToken = list.nextPageToken
        } while pageToken != nil
        await state.setSharedDrives(drives)
        return drives
    }

    /// Which shared drive a folder is in (nil for My Drive and shared-with-me folders).
    /// Listing a shared drive's folders needs it.
    private func sharedDrive(containing folderID: String) async throws -> String? {
        if folderID == CloudItem.rootID { return nil }
        if let known = await state.folderDrives[folderID] { return known.isEmpty ? nil : known }
        if try await sharedDrives(fresh: false).contains(where: { $0.id == folderID }) {
            await state.setFolderDrive(folderID, folderID)
            return folderID
        }
        let file = try await fetchFile(folderID)
        await remember(file)
        return file.driveId
    }

    private func remember(_ file: DriveFile) async {
        if file.mimeType == GoogleDriveMapping.folderMimeType {
            await state.setFolderDrive(file.id, file.driveId ?? "")
        }
    }

    public func download(id: String, to localURL: URL) async throws -> CloudItem {
        let file = try await fetchFile(id)
        let item = try await resolved(file)
        guard !item.isFolder else { throw CloudError.isAFolder(id: id) }

        var url: URL
        if let export = GoogleDriveMapping.exports[file.mimeType] {
            url = Self.api.appendingPathComponent("files/\(id)/export")
            url.append(queryItems: [.init(name: "mimeType", value: export.mimeType)])
        } else {
            url = Self.api.appendingPathComponent("files/\(id)")
            url.append(queryItems: [.init(name: "alt", value: "media"), Self.allDrives])
        }
        let temp = try await send { token in
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return request
        } transport: { request in
            try await self.session.download(for: request)
        } errorBody: { tempURL in
            try? Data(contentsOf: tempURL)
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: localURL.path) { try fm.removeItem(at: localURL) }
        try fm.moveItem(at: temp, to: localURL)
        return item
    }

    // MARK: - Writing

    public func createFolder(name: String, parentID: String) async throws -> CloudItem {
        try Self.checkCanAdd(to: parentID)
        let body: [String: Any] = [
            "name": name,
            "mimeType": GoogleDriveMapping.folderMimeType,
            "parents": [GoogleDriveMapping.driveID(parentID)],
        ]
        let file: DriveFile = try await sendJSON("POST", "files", query: Self.fileFields, body: body)
        return try await resolved(file)
    }

    public func upload(name: String, parentID: String, from localURL: URL) async throws -> CloudItem {
        try Self.checkCanAdd(to: parentID)
        let metadata: [String: Any] = ["name": name, "parents": [GoogleDriveMapping.driveID(parentID)]]
        let file = try await resumableUpload(method: "POST", path: "files", metadata: metadata, from: localURL)
        return try await resolved(file)
    }

    public func update(id: String, contentsFrom localURL: URL) async throws -> CloudItem {
        let file = try await resumableUpload(method: "PATCH", path: "files/\(id)", metadata: [:], from: localURL)
        return try await resolved(file)
    }

    public func move(id: String, newName: String?, newParentID: String?) async throws -> CloudItem {
        var query: [URLQueryItem] = [.init(name: "fields", value: DriveFile.fields)]
        if let newParentID {
            try Self.checkCanAdd(to: newParentID)
            let current = try await fetchFile(id)
            guard current.parents?.isEmpty == false else {
                throw CloudError.invalidMove("Items shared with you stay in Shared with me")
            }
            query.append(.init(name: "addParents", value: GoogleDriveMapping.driveID(newParentID)))
            if let old = current.parents, !old.isEmpty {
                query.append(.init(name: "removeParents", value: old.joined(separator: ",")))
            }
        }
        var body: [String: Any] = [:]
        if let newName { body["name"] = newName }
        let file: DriveFile = try await sendJSON("PATCH", "files/\(id)", query: query, body: body)
        return try await resolved(file)
    }

    /// Moves to Google Drive's trash (recoverable for 30 days) rather than deleting forever.
    public func delete(id: String) async throws {
        let _: DriveFile = try await sendJSON("PATCH", "files/\(id)", query: Self.fileFields, body: ["trashed": true])
    }

    // MARK: - Change feed

    public func currentCursor() async throws -> String {
        struct Start: Decodable { let startPageToken: String }
        let start: Start = try await getJSON("changes/startPageToken", query: [.init(name: "fields", value: "startPageToken")])
        return start.startPageToken
    }

    public func changes(since cursor: String) async throws -> ChangeSet {
        let root = try await rootID()
        let list: DriveChangeList
        do {
            list = try await getJSON("changes", query: [
                .init(name: "pageToken", value: cursor),
                .init(name: "fields", value: "nextPageToken,newStartPageToken,"
                    + "changes(changeType,fileId,removed,file(\(DriveFile.fields)),driveId,drive(\(SharedDrive.fields)))"),
                .init(name: "pageSize", value: "1000"),
                .init(name: "includeRemoved", value: "true"),
                // My Drive, shared drives and files shared with this account.
                .init(name: "includeItemsFromAllDrives", value: "true"),
            ])
        } catch CloudError.notFound {
            throw CloudError.cursorExpired
        }

        var updated: [CloudItem] = []
        var deleted: [String] = []
        var touchedFolders: [String] = []
        func touch(_ folder: String) {
            if !touchedFolders.contains(folder) { touchedFolders.append(folder) }
        }
        var drivesChanged = false
        for change in list.changes {
            if change.changeType == "drive" {
                // Joined, renamed or left a shared drive.
                drivesChanged = true
                if change.removed == true, let driveID = change.driveId { deleted.append(driveID) }
                continue
            }
            guard let fileID = change.fileId ?? change.file?.id, fileID != root else { continue }
            if let file = change.file { await remember(file) }
            let item = change.removed == true ? nil : change.file.flatMap { GoogleDriveMapping.cloudItem(from: $0, rootID: root) }
            if let item {
                updated.append(item)
                touch(item.parentID)
            } else {
                deleted.append(fileID)
                if let parent = change.file?.parents?.first { touch(parent == root ? CloudItem.rootID : parent) }
            }
        }
        if drivesChanged {
            // Listing "Shared drives" again sends every drive with its Finder name.
            let drives = try await sharedDrives(fresh: true)
            if drives.isEmpty {
                deleted.append(GoogleDriveMapping.sharedDrivesID)
            } else {
                updated.append(GoogleDriveMapping.virtualFolder(GoogleDriveMapping.sharedDrivesID))
                touch(GoogleDriveMapping.sharedDrivesID)
            }
        }
        updated = await withFinderNames(updated, folders: touchedFolders)
        guard let next = list.nextPageToken ?? list.newStartPageToken else {
            throw CloudError.server("Drive changes response had no page token")
        }
        return ChangeSet(updated: updated, deletedIDs: deleted, newCursor: next, hasMore: list.nextPageToken != nil)
    }

    // MARK: - Helpers

    private func rootID() async throws -> String {
        if let cached = await state.rootID { return cached }
        struct Root: Decodable { let id: String }
        let root: Root = try await getJSON("files/root", query: [.init(name: "fields", value: "id")])
        await state.setRootID(root.id)
        return root.id
    }

    private static let fileFields = [URLQueryItem(name: "fields", value: DriveFile.fields)]
    /// Lets files and changes calls reach shared drives.
    private static let allDrives = URLQueryItem(name: "supportsAllDrives", value: "true")

    /// "Shared with me" and "Shared drives" are CloudDrive's own folders: nothing can be put in them.
    private static func checkCanAdd(to folderID: String) throws {
        if GoogleDriveMapping.isVirtual(folderID) {
            throw CloudError.invalidMove("Nothing can be added to \(GoogleDriveMapping.virtualFolder(folderID).name)")
        }
    }

    /// A shared drive with the name it has in "Shared drives" (two drives may share a name).
    private func withFinderName(_ item: CloudItem) async throws -> CloudItem {
        guard let listed = try? await children(of: item.parentID).first(where: { $0.id == item.id }) else { return item }
        return listed
    }

    private func fetchFile(_ id: String) async throws -> DriveFile {
        try await getJSON("files/\(id)", query: Self.fileFields)
    }

    /// Maps a Drive file and gives it the same Finder name `children(of:)` gives it,
    /// so a duplicate shown as "a (2).txt" never flips back to "a.txt".
    private func resolved(_ file: DriveFile) async throws -> CloudItem {
        let item = try await mapOrThrow(file)
        guard let siblings = try? await children(of: item.parentID),
              let listed = siblings.first(where: { $0.id == item.id }),
              listed.name != item.name
        else { return item }
        return Self.renamed(item, to: listed.name)
    }

    /// A change can rename a file's duplicates (one appears, one is trashed), so each
    /// folder a change touched is listed again and all its items are reported with
    /// their Finder names. Folders that can't be listed keep the raw names.
    private func withFinderNames(_ changed: [CloudItem], folders: [String]) async -> [CloudItem] {
        var listed: [String: CloudItem] = [:]
        var extra: [CloudItem] = []
        for folder in folders {
            guard let siblings = try? await children(of: folder) else { continue }
            for item in siblings {
                listed[item.id] = item
                extra.append(item)
            }
        }
        let changedIDs = Set(changed.map(\.id))
        return changed.map { listed[$0.id] ?? $0 } + extra.filter { !changedIDs.contains($0.id) }
    }

    private func mapOrThrow(_ file: DriveFile) async throws -> CloudItem {
        let root = try await rootID()
        guard let item = GoogleDriveMapping.cloudItem(from: file, rootID: root) else {
            throw CloudError.notFound(id: file.id)
        }
        return item
    }

    /// Drive allows two files with the same name in one folder; Finder doesn't.
    /// The oldest keeps its name; later ones get " (2)", " (3)" … before the extension.
    /// The order depends only on creation date and ID, never on how Drive sorted the
    /// listing, so an item always gets the same name. Real names win over made-up ones:
    /// if "a (2).txt" really exists, the second "a.txt" becomes "a (3).txt".
    static func dedupeNames(_ items: [CloudItem]) -> [CloudItem] {
        let groups = Dictionary(grouping: items.indices) { items[$0].name.lowercased() }
        var taken = Set(groups.keys)
        var result = items
        for key in groups.keys.sorted() {
            let group = groups[key]!.sorted { (items[$0].created, items[$0].id) < (items[$1].created, items[$1].id) }
            var n = 1
            for index in group.dropFirst() {
                let base = (items[index].name as NSString).deletingPathExtension
                let ext = (items[index].name as NSString).pathExtension
                var candidate: String
                repeat {
                    n += 1
                    candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
                } while !taken.insert(candidate.lowercased()).inserted
                result[index] = renamed(items[index], to: candidate)
            }
        }
        return result
    }

    /// A shown-as name is part of the metadata version, so macOS notices when it
    /// changes even though nothing changed in Drive.
    static func renamed(_ item: CloudItem, to name: String) -> CloudItem {
        var item = item
        item.name = name
        item.metadataVersion += "/" + name
        return item
    }

    private func getJSON<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try await sendJSON("GET", path, query: query, body: nil)
    }

    private func sendJSON<T: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]?
    ) async throws -> T {
        var url = Self.api.appendingPathComponent(path)
        var query = query
        if path.hasPrefix("files") || path.hasPrefix("changes") { query.append(Self.allDrives) }
        if !query.isEmpty { url.append(queryItems: query) }
        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }

        let data = try await send { token in
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let bodyData {
                request.httpBody = bodyData
                request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            }
            return request
        } transport: { request in
            try await self.session.data(for: request)
        } errorBody: { $0 }
        return try decoder.decode(T.self, from: data)
    }

    /// Two steps: open an upload session with the metadata, then stream the file to it.
    private func resumableUpload(method: String, path: String, metadata: [String: Any], from fileURL: URL) async throws -> DriveFile {
        var start = Self.uploadAPI.appendingPathComponent(path)
        start.append(queryItems: [
            .init(name: "uploadType", value: "resumable"),
            .init(name: "fields", value: DriveFile.fields),
            Self.allDrives,
        ])
        let metadataData = try JSONSerialization.data(withJSONObject: metadata)

        let sessionResponse: HTTPURLResponse = try await sendRaw { token in
            var request = URLRequest(url: start)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = metadataData
            return request
        }
        guard let location = sessionResponse.value(forHTTPHeaderField: "Location").flatMap(URL.init(string:)) else {
            throw CloudError.server("Drive did not return an upload session URL")
        }

        let data = try await send { token in
            var request = URLRequest(url: location)
            request.httpMethod = "PUT"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return request
        } transport: { request in
            try await self.session.upload(for: request, fromFile: fileURL)
        } errorBody: { $0 }
        return try decoder.decode(DriveFile.self, from: data)
    }

    private func sendRaw(_ build: @escaping (String) throws -> URLRequest) async throws -> HTTPURLResponse {
        var captured: HTTPURLResponse?
        _ = try await send(build) { request in
            let (data, response) = try await self.session.data(for: request)
            captured = response as? HTTPURLResponse
            return (data, response)
        } errorBody: { $0 }
        guard let captured else { throw CloudError.server("No response") }
        return captured
    }

    /// Sends a request with auth, refreshing the token once on 401 and backing off
    /// on rate limits and server errors. Maps failures to `CloudError`.
    private func send<T>(
        _ build: (String) throws -> URLRequest,
        transport: (URLRequest) async throws -> (T, URLResponse),
        errorBody: (T) -> Data?
    ) async throws -> T {
        var refreshed = false
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let token = try await state.accessToken(account: account, config: config, forceRefresh: false)
            let request = try build(token)

            let result: T
            let response: URLResponse
            do {
                (result, response) = try await transport(request)
            } catch let error as URLError where error.code != .cancelled {
                log.notice("network error: \(error.code.rawValue)")
                throw CloudError.offline
            }

            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) { return result }

            let body = errorBody(result)
            let driveError = body.flatMap { try? JSONDecoder().decode(DriveErrorResponse.self, from: $0) }
            let reasons = driveError?.reasons ?? []
            let message = driveError?.error.message ?? "HTTP \(status)"

            let rateLimited = status == 403
                && reasons.contains { $0 == "rateLimitExceeded" || $0.contains("RateLimitExceeded") }
            let retryable = status == 429 || (500...599).contains(status) || rateLimited

            switch status {
            case 401 where !refreshed:
                refreshed = true
                _ = try await state.accessToken(account: account, config: config, forceRefresh: true)
                continue
            case 401:
                throw CloudError.unauthorized
            case 403 where reasons.contains("storageQuotaExceeded"):
                throw CloudError.quotaExceeded
            case _ where retryable:
                attempt += 1
                guard attempt <= 4 else { throw CloudError.server(message) }
                let delay = pow(2.0, Double(attempt)) * 0.5 + Double.random(in: 0...0.5)
                log.notice("retrying after \(status) in \(delay, format: .fixed(precision: 1))s")
                try await Task.sleep(for: .seconds(delay))
                continue
            case 404:
                throw CloudError.notFound(id: request.url?.lastPathComponent ?? "")
            default:
                throw CloudError.server(message)
            }
        }
    }
}
