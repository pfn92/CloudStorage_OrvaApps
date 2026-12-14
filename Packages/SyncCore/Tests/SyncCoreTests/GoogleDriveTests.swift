import Foundation
import Testing
@testable import SyncCore

@Suite struct GoogleDriveMappingTests {
    let root = "0AROOT"

    private func file(
        _ id: String = "f1", name: String = "a.txt", mime: String = "text/plain",
        parents: [String]? = ["0AROOT"], trashed: Bool? = false
    ) -> DriveFile {
        DriveFile(id: id, name: name, mimeType: mime, parents: parents, size: "42",
                  createdTime: Date(timeIntervalSince1970: 1), modifiedTime: Date(timeIntervalSince1970: 2),
                  md5Checksum: "abc", headRevisionId: "rev1", version: "7", trashed: trashed)
    }

    @Test func mapsRegularFileUnderRoot() throws {
        let item = try #require(GoogleDriveMapping.cloudItem(from: file(), rootID: root))
        #expect(item.parentID == CloudItem.rootID)
        #expect(item.size == 42 && !item.isFolder && !item.isReadOnly)
        #expect(item.contentVersion == "abc" && item.metadataVersion == "7")
    }

    @Test func keepsNestedParent() throws {
        let item = try #require(GoogleDriveMapping.cloudItem(from: file(parents: ["folderX"]), rootID: root))
        #expect(item.parentID == "folderX")
    }

    @Test func mapsFolder() throws {
        let item = try #require(GoogleDriveMapping.cloudItem(
            from: file(name: "Docs", mime: GoogleDriveMapping.folderMimeType), rootID: root))
        #expect(item.isFolder && item.contentVersion == "0")
    }

    @Test func googleDocBecomesReadOnlyDocx() throws {
        let item = try #require(GoogleDriveMapping.cloudItem(
            from: file(name: "Plan", mime: "application/vnd.google-apps.document"), rootID: root))
        #expect(item.name == "Plan.docx" && item.isReadOnly)
    }

    @Test func keepsWebLink() throws {
        var doc = file(name: "Plan", mime: "application/vnd.google-apps.document")
        doc.webViewLink = "https://docs.google.com/document/d/f1/edit"
        let item = try #require(GoogleDriveMapping.cloudItem(from: doc, rootID: root))
        #expect(item.webURL?.absoluteString == "https://docs.google.com/document/d/f1/edit")
        #expect(GoogleDriveMapping.cloudItem(from: file(), rootID: root)?.webURL == nil)
    }

    @Test func skipsUnsupportedTrashedAndOrphans() {
        #expect(GoogleDriveMapping.cloudItem(from: file(mime: "application/vnd.google-apps.form"), rootID: root) == nil)
        #expect(GoogleDriveMapping.cloudItem(from: file(mime: "application/vnd.google-apps.shortcut"), rootID: root) == nil)
        #expect(GoogleDriveMapping.cloudItem(from: file(trashed: true), rootID: root) == nil)
        #expect(GoogleDriveMapping.cloudItem(from: file(parents: nil), rootID: root) == nil)
        #expect(GoogleDriveMapping.cloudItem(from: file(root), rootID: root) == nil)
    }

    @Test func replacesSlashInNames() throws {
        let item = try #require(GoogleDriveMapping.cloudItem(from: file(name: "a/b.txt"), rootID: root))
        #expect(item.name == "a:b.txt")
    }

    @Test func dedupesDuplicateNames() {
        let items = ["x.txt", "X.txt", "x.txt", "y"].enumerated().map {
            CloudItem(id: "\($0.offset)", parentID: "root", name: $0.element, isFolder: false)
        }
        let names = GoogleDriveProvider.dedupeNames(items).map(\.name)
        #expect(names == ["x.txt", "X (2).txt", "x (3).txt", "y"])
    }

    @Test func dedupeIgnoresListingOrder() {
        let older = CloudItem(id: "b", parentID: "root", name: "a.txt", isFolder: false, created: Date(timeIntervalSince1970: 1))
        let newer = CloudItem(id: "a", parentID: "root", name: "a.txt", isFolder: false, created: Date(timeIntervalSince1970: 2))
        for order in [[older, newer], [newer, older]] {
            let named = Dictionary(uniqueKeysWithValues: GoogleDriveProvider.dedupeNames(order).map { ($0.id, $0.name) })
            #expect(named == ["b": "a.txt", "a": "a (2).txt"])
        }
    }

    @Test func dedupeNeverTakesARealName() {
        let items = [
            CloudItem(id: "1", parentID: "root", name: "a.txt", isFolder: false, created: Date(timeIntervalSince1970: 1)),
            CloudItem(id: "2", parentID: "root", name: "a.txt", isFolder: false, created: Date(timeIntervalSince1970: 2)),
            CloudItem(id: "3", parentID: "root", name: "a (2).txt", isFolder: false, created: Date(timeIntervalSince1970: 3)),
        ]
        #expect(GoogleDriveProvider.dedupeNames(items).map(\.name) == ["a.txt", "a (3).txt", "a (2).txt"])
    }

    @Test func dedupedNameChangesMetadataVersion() {
        let items = (1...2).map {
            CloudItem(id: "\($0)", parentID: "root", name: "a.txt", isFolder: false,
                      created: Date(timeIntervalSince1970: Double($0)), metadataVersion: "7")
        }
        let result = GoogleDriveProvider.dedupeNames(items)
        #expect(result[0].metadataVersion == "7")
        #expect(result[1].metadataVersion != "7")
    }

    @Test func mapsChecksum() throws {
        let item = try #require(GoogleDriveMapping.cloudItem(from: file(), rootID: root))
        #expect(item.checksumMD5 == "abc")
    }

    @Test func decodesDriveJSON() throws {
        let json = #"""
        {"files":[{"id":"1","name":"a.txt","mimeType":"text/plain","parents":["0AROOT"],"size":"10",
                   "createdTime":"2026-12-14T10:15:30.123Z","modifiedTime":"2026-12-14T10:15:31Z","version":"3"}],
         "nextPageToken":"p2"}
        """#
        let list = try GoogleDriveMapping.makeDecoder().decode(DriveFileList.self, from: Data(json.utf8))
        #expect(list.files.count == 1 && list.nextPageToken == "p2")
        #expect(list.files[0].createdTime != nil && list.files[0].modifiedTime != nil)
    }
}

@Suite struct GoogleOAuthTests {
    let config = GoogleOAuthConfig(clientID: "123-abc.apps.googleusercontent.com")

    @Test func redirectUsesReversedClientID() {
        #expect(config.redirectScheme == "com.googleusercontent.apps.123-abc")
        #expect(config.redirectURI == "com.googleusercontent.apps.123-abc:/oauth2redirect")
    }

    @Test func authURLHasPKCEAndScope() throws {
        let request = GoogleOAuth.makeAuthRequest(config: config)
        let items = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems)
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        #expect(value("code_challenge_method") == "S256")
        #expect(value("code_challenge")?.isEmpty == false)
        #expect(value("scope") == GoogleOAuth.scope)
        #expect(value("state") == request.state)
        #expect(request.codeVerifier.count >= 43)
    }

    @Test func extractsCodeAndChecksState() throws {
        let ok = URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?state=s1&code=c1")!
        #expect(try GoogleOAuth.authorizationCode(from: ok, expectedState: "s1") == "c1")
        #expect(throws: CloudError.self) {
            try GoogleOAuth.authorizationCode(from: ok, expectedState: "other")
        }
        let denied = URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?error=access_denied&state=s1")!
        #expect(throws: CloudError.self) {
            try GoogleOAuth.authorizationCode(from: denied, expectedState: "s1")
        }
    }

    @Test func formEncodingEscapes() {
        let body = String(decoding: GoogleOAuth.formEncode(["b": "x y", "a": "1/2"]), as: UTF8.self)
        #expect(body == "a=1%2F2&b=x%20y")
    }
}
