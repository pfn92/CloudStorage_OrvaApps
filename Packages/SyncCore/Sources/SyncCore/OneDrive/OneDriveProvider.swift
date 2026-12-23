import Foundation
import os

/// OneDrive (personal, or work and school) through the Microsoft Graph API.
///
/// - Deletes move items to the OneDrive recycle bin, so mistakes can be undone on onedrive.com.
/// - Files over 4 MB upload in 10 MB pieces through an upload session, streamed from disk.
/// - Changes from other devices come from the delta feed; its link is the sync cursor.
public final class OneDriveProvider: CloudProvider, @unchecked Sendable {
    public let displayName: String

    private let tokens: TokenKeeper
    private let state = State()
    private let session: URLSession
    private let decoder = OneDriveMapping.makeDecoder()
    private let log = Logger(subsystem: Log.subsystem, category: "onedrive")

    private static let api = "https://graph.microsoft.com/v1.0"
    /// Graph's limit for a single-request upload.
    static let smallUploadLimit: Int64 = 4 * 1024 * 1024
    /// Upload pieces must be a multiple of 320 KiB: this is 10 MiB.
    static let chunkSize = 320 * 1024 * 32

    /// - Parameter account: Keychain account holding this drive's tokens (the domain identifier).
    public init(account: String, displayName: String, config: MicrosoftOAuthConfig) {
        self.displayName = displayName
        tokens = TokenKeeper(account: account, client: config.client)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    /// Caches the real ID and web address of the drive's root.
    private actor State {
        var root: (id: String, webURL: URL?)?
        func setRoot(_ id: String, _ webURL: URL?) { root = (id, webURL) }
    }

    // MARK: - Account

    /// Used once after sign-in to name the drive, e.g. "OneDrive (me@outlook.com)".
    public static func accountEmail(accessToken: String) async throws -> String {
        var request = URLRequest(url: URL(string: "\(api)/me?$select=mail,userPrincipalName")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CloudError.unauthorized }
        struct Me: Decodable { let mail: String?; let userPrincipalName: String? }
        let me = try JSONDecoder().decode(Me.self, from: data)
        guard let email = me.mail ?? me.userPrincipalName else {
            throw CloudError.server("Microsoft didn't return an email address")
        }
        return email
    }

    // MARK: - Reading

    public func item(id: String) async throws -> CloudItem {
        if id == CloudItem.rootID {
            let root = try await rootInfo()
            return CloudItem(id: CloudItem.rootID, parentID: CloudItem.rootID, name: displayName, isFolder: true,
                             contentVersion: "0", metadataVersion: "0", webURL: root.webURL)
        }
        let item: GraphItem = try await getJSON(Self.itemPath(id), query: [.init(name: "$select", value: GraphItem.select)])
        return try await mapped(item)
    }

    public func children(of folderID: String) async throws -> [CloudItem] {
        let rootID = try await rootInfo().id
        var items: [CloudItem] = []
        var page: GraphItemPage = try await getJSON("\(Self.itemPath(folderID))/children", query: [
            .init(name: "$select", value: GraphItem.select),
            .init(name: "$top", value: "1000"),
        ])
        while true {
            items += page.value.compactMap { OneDriveMapping.cloudItem(from: $0, rootID: rootID) }
            guard let next = page.nextLink else { break }
            page = try await getJSON(next)
        }
        return items
    }

    public func download(id: String, to localURL: URL) async throws -> CloudItem {
        // A single-item request carries a pre-signed download link, fetched without our token.
        let graphItem: GraphItem = try await getJSON(Self.itemPath(id))
        let item = try await mapped(graphItem)
        guard !item.isFolder else { throw CloudError.isAFolder(id: id) }
        guard let link = graphItem.downloadURL.flatMap(URL.init(string:)) else {
            throw CloudError.server("OneDrive gave no download link for \(item.name)")
        }
        let temp: URL
        let response: URLResponse
        do {
            (temp, response) = try await session.download(for: URLRequest(url: link))
        } catch let error as URLError where error.code != .cancelled {
            throw CloudError.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw CloudError.server("Download of \(item.name) failed (HTTP \(status))")
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: localURL.path) { try fm.removeItem(at: localURL) }
        try fm.moveItem(at: temp, to: localURL)
        return item
    }

    // MARK: - Writing

    public func createFolder(name: String, parentID: String) async throws -> CloudItem {
        let body: [String: Any] = [
            "name": name,
            "folder": [String: Any](),
            "@microsoft.graph.conflictBehavior": "fail",
        ]
        let item: GraphItem = try await sendJSON("POST", "\(Self.itemPath(parentID))/children", body: body)
        return try await mapped(item)
    }

    public func upload(name: String, parentID: String, from localURL: URL) async throws -> CloudItem {
        let target = "\(Self.itemPath(parentID)):/\(OneDriveMapping.pathSegment(name)):"
        return try await mapped(try await uploadContents(
            from: localURL,
            simplePath: "\(target)/content",
            sessionPath: "\(target)/createUploadSession",
            conflictBehavior: "fail"
        ))
    }

    public func update(id: String, contentsFrom localURL: URL) async throws -> CloudItem {
        try await mapped(try await uploadContents(
            from: localURL,
            simplePath: "\(Self.itemPath(id))/content",
            sessionPath: "\(Self.itemPath(id))/createUploadSession",
            conflictBehavior: "replace"
        ))
    }

    public func move(id: String, newName: String?, newParentID: String?) async throws -> CloudItem {
        var body: [String: Any] = [:]
        if let newName { body["name"] = newName }
        if let newParentID {
            let parent = newParentID == CloudItem.rootID ? try await rootInfo().id : newParentID
            body["parentReference"] = ["id": parent]
        }
        let item: GraphItem = try await sendJSON("PATCH", Self.itemPath(id), body: body)
        return try await mapped(item)
    }

    /// Moves to the OneDrive recycle bin rather than deleting forever.
    public func delete(id: String) async throws {
        _ = try await request("DELETE", Self.itemPath(id))
    }

    // MARK: - Change feed

    /// A delta link for "now": later calls return only what changed after it.
    public func currentCursor() async throws -> String {
        let page: GraphItemPage = try await getJSON("/me/drive/root/delta", query: [.init(name: "token", value: "latest")])
        guard let link = page.deltaLink ?? page.nextLink else {
            throw CloudError.server("OneDrive delta response had no link")
        }
        return link
    }

    public func changes(since cursor: String) async throws -> ChangeSet {
        let rootID = try await rootInfo().id
        let page: GraphItemPage
        do {
            page = try await getJSON(cursor)
        } catch CloudError.notFound {
            throw CloudError.cursorExpired
        }
        var updated: [CloudItem] = []
        var deleted: [String] = []
        for item in page.value where item.id != rootID && item.root == nil {
            if item.deleted == nil, let mapped = OneDriveMapping.cloudItem(from: item, rootID: rootID) {
                updated.append(mapped)
            } else {
                // Deleted, or became something Finder doesn't show.
                deleted.append(item.id)
            }
        }
        guard let next = page.nextLink ?? page.deltaLink else {
            throw CloudError.server("OneDrive delta response had no link")
        }
        return ChangeSet(updated: updated, deletedIDs: deleted, newCursor: next, hasMore: page.nextLink != nil)
    }

    // MARK: - Helpers

    /// Graph's address for an item; the root has its own.
    static func itemPath(_ id: String) -> String {
        id == CloudItem.rootID ? "/me/drive/root" : "/me/drive/items/\(id)"
    }

    private func rootInfo() async throws -> (id: String, webURL: URL?) {
        if let root = await state.root { return root }
        let root: GraphItem = try await getJSON("/me/drive/root", query: [.init(name: "$select", value: "id,webUrl")])
        let webURL = root.webUrl.flatMap(URL.init(string:))
        await state.setRoot(root.id, webURL)
        return (root.id, webURL)
    }

    /// Maps an item from a response; if the response left out what's needed, asks again.
    private func mapped(_ item: GraphItem) async throws -> CloudItem {
        let rootID = try await rootInfo().id
        if let mapped = OneDriveMapping.cloudItem(from: item, rootID: rootID) { return mapped }
        let full: GraphItem = try await getJSON(Self.itemPath(item.id), query: [.init(name: "$select", value: GraphItem.select)])
        guard let mapped = OneDriveMapping.cloudItem(from: full, rootID: rootID) else {
            throw CloudError.notFound(id: item.id)
        }
        return mapped
    }

    /// Small files go in one request; bigger ones in pieces through an upload session.
    private func uploadContents(
        from fileURL: URL, simplePath: String, sessionPath: String, conflictBehavior: String
    ) async throws -> GraphItem {
        let size = (try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size <= Self.smallUploadLimit {
            let data = try await request(
                "PUT", simplePath,
                query: [.init(name: "@microsoft.graph.conflictBehavior", value: conflictBehavior)],
                uploadFrom: fileURL
            )
            return try decoder.decode(GraphItem.self, from: data)
        }
        let uploadSession: GraphUploadSession = try await sendJSON("POST", sessionPath, body: [
            "item": ["@microsoft.graph.conflictBehavior": conflictBehavior],
        ])
        guard let uploadURL = URL(string: uploadSession.uploadUrl) else {
            throw CloudError.server("OneDrive returned a bad upload address")
        }
        return try await uploadChunks(to: uploadURL, from: fileURL, size: size)
    }

    /// Sends the file in pieces. The upload address is pre-signed: no token is sent.
    private func uploadChunks(to uploadURL: URL, from fileURL: URL, size: Int64) async throws -> GraphItem {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var offset: Int64 = 0
        while offset < size {
            try Task.checkCancellation()
            let length = min(Int64(Self.chunkSize), size - offset)
            try handle.seek(toOffset: UInt64(offset))
            guard let chunk = try handle.read(upToCount: Int(length)), Int64(chunk.count) == length else {
                throw CloudError.server("The file changed while it was uploading")
            }
            var request = URLRequest(url: uploadURL)
            request.httpMethod = "PUT"
            request.setValue("bytes \(offset)-\(offset + length - 1)/\(size)", forHTTPHeaderField: "Content-Range")

            var attempt = 0
            while true {
                let data: Data
                let response: URLResponse
                do {
                    (data, response) = try await session.upload(for: request, from: chunk)
                } catch let error as URLError where error.code != .cancelled {
                    throw CloudError.offline
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 202 { break } // piece accepted, send the next
                if status == 200 || status == 201 { return try decoder.decode(GraphItem.self, from: data) }
                let retryable = status == 429 || ((500...599).contains(status) && status != 507)
                if retryable && attempt < 3 {
                    attempt += 1
                    try await Task.sleep(for: .seconds(Self.retryDelay(response as? HTTPURLResponse, attempt: attempt)))
                    continue
                }
                throw Self.error(status: status, body: data, url: uploadURL)
            }
            offset += length
        }
        throw CloudError.server("OneDrive didn't confirm the upload")
    }

    private func getJSON<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try decoder.decode(T.self, from: try await request("GET", path, query: query))
    }

    private func sendJSON<T: Decodable>(_ method: String, _ path: String, body: [String: Any]) async throws -> T {
        try decoder.decode(T.self, from: try await request(method, path, json: body))
    }

    /// One Graph call with our token: a path under v1.0, or a full link from Graph
    /// (next page, delta). Refreshes the token once on 401 and backs off when throttled.
    private func request(
        _ method: String,
        _ pathOrURL: String,
        query: [URLQueryItem] = [],
        json: [String: Any]? = nil,
        uploadFrom fileURL: URL? = nil
    ) async throws -> Data {
        guard var url = URL(string: pathOrURL.hasPrefix("https://") ? pathOrURL : Self.api + pathOrURL) else {
            throw CloudError.server("Bad OneDrive address")
        }
        if !query.isEmpty { url.append(queryItems: query) }
        let body = try json.map { try JSONSerialization.data(withJSONObject: $0) }

        var refreshed = false
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(try await tokens.accessToken(forceRefresh: false))", forHTTPHeaderField: "Authorization")
            if let body {
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            if fileURL != nil {
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            }

            let data: Data
            let response: URLResponse
            do {
                if let fileURL {
                    (data, response) = try await session.upload(for: request, fromFile: fileURL)
                } else {
                    (data, response) = try await session.data(for: request)
                }
            } catch let error as URLError where error.code != .cancelled {
                log.notice("network error: \(error.code.rawValue)")
                throw CloudError.offline
            }

            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if (200..<300).contains(status) { return data }
            if status == 401 && !refreshed {
                refreshed = true
                _ = try await tokens.accessToken(forceRefresh: true)
                continue
            }
            if (status == 429 || ((500...599).contains(status) && status != 507)) && attempt < 4 {
                attempt += 1
                let delay = Self.retryDelay(http, attempt: attempt)
                log.notice("retrying after \(status) in \(delay, format: .fixed(precision: 1))s")
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            throw Self.error(status: status, body: data, url: url)
        }
    }

    /// Graph's Retry-After when it sends one, otherwise exponential backoff.
    private static func retryDelay(_ response: HTTPURLResponse?, attempt: Int) -> Double {
        if let header = response?.value(forHTTPHeaderField: "Retry-After"), let seconds = Double(header) {
            return min(seconds, 60)
        }
        return pow(2.0, Double(attempt)) * 0.5 + Double.random(in: 0...0.5)
    }

    static func error(status: Int, body: Data, url: URL) -> CloudError {
        let graph = try? JSONDecoder().decode(GraphErrorResponse.self, from: body)
        let code = graph?.error.code ?? ""
        let message = graph?.error.message ?? "HTTP \(status)"
        switch status {
        case 401: return .unauthorized
        case 404: return .notFound(id: url.lastPathComponent)
        case 409 where code == "nameAlreadyExists": return .nameCollision(name: "")
        case 410: return .cursorExpired // the delta link is too old
        case 507: return .quotaExceeded
        case _ where code == "quotaLimitReached" || code == "insufficientStorage": return .quotaExceeded
        default: return .server(message)
        }
    }
}
