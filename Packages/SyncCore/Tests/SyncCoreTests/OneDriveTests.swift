import Foundation
import Testing
@testable import SyncCore

@Suite struct OneDriveMappingTests {
    let root = "ROOT!1"

    private func item(
        _ id: String = "A!1", name: String? = "a.txt", parent: String? = "ROOT!1", folder: Bool = false
    ) -> GraphItem {
        GraphItem(
            id: id, name: name, size: 42,
            createdDateTime: Date(timeIntervalSince1970: 1), lastModifiedDateTime: Date(timeIntervalSince1970: 2),
            eTag: "etag1", cTag: "ctag1",
            file: folder ? nil : .init(mimeType: "text/plain"), folder: folder ? .init() : nil,
            parentReference: .init(id: parent, driveId: "d"),
            webUrl: "https://onedrive.live.com/?id=\(id)"
        )
    }

    @Test func mapsFileUnderRoot() throws {
        let mapped = try #require(OneDriveMapping.cloudItem(from: item(), rootID: root))
        #expect(mapped.parentID == CloudItem.rootID && mapped.name == "a.txt" && !mapped.isFolder)
        #expect(mapped.size == 42 && mapped.contentVersion == "ctag1" && mapped.metadataVersion == "etag1")
        #expect(mapped.webURL?.absoluteString == "https://onedrive.live.com/?id=A!1")
        #expect(mapped.canRename && mapped.canDelete && !mapped.isReadOnly)
    }

    @Test func mapsNestedFolder() throws {
        let mapped = try #require(OneDriveMapping.cloudItem(from: item(parent: "F!9", folder: true), rootID: root))
        #expect(mapped.isFolder && mapped.parentID == "F!9" && mapped.size == 0 && mapped.contentVersion == "0")
    }

    @Test func skipsWhatFinderCantShow() {
        var deleted = item(); deleted.deleted = .init()
        var shortcut = item(); shortcut.remoteItem = .init()
        var notebook = item(); notebook.package = .init()
        #expect(OneDriveMapping.cloudItem(from: deleted, rootID: root) == nil)
        #expect(OneDriveMapping.cloudItem(from: shortcut, rootID: root) == nil)
        #expect(OneDriveMapping.cloudItem(from: notebook, rootID: root) == nil)
        #expect(OneDriveMapping.cloudItem(from: item(root), rootID: root) == nil)
        #expect(OneDriveMapping.cloudItem(from: item(parent: nil), rootID: root) == nil)
    }

    @Test func decodesGraphJSON() throws {
        let json = """
        {"value":[
          {"id":"A!1","name":"Report.pdf","size":10,"createdDateTime":"2026-12-14T10:15:30Z",
           "lastModifiedDateTime":"2026-12-14T10:15:30.123Z","eTag":"\\"{e},2\\"","cTag":"\\"c:{e},3\\"",
           "file":{"mimeType":"application/pdf","hashes":{"quickXorHash":"x"}},
           "parentReference":{"id":"ROOT!1","driveId":"d"},"webUrl":"https://1drv.ms/b/abc",
           "@microsoft.graph.downloadUrl":"https://dl.example/abc"},
          {"id":"B!2","deleted":{"state":"deleted"},"parentReference":{"id":"ROOT!1"}}
        ],
        "@odata.deltaLink":"https://graph.microsoft.com/v1.0/me/drive/root/delta?token=xyz"}
        """
        let page = try OneDriveMapping.makeDecoder().decode(GraphItemPage.self, from: Data(json.utf8))
        #expect(page.value.count == 2 && page.nextLink == nil)
        #expect(page.deltaLink?.hasSuffix("token=xyz") == true)
        #expect(page.value[0].downloadURL == "https://dl.example/abc")
        #expect(page.value[1].deleted != nil)
        let mapped = try #require(OneDriveMapping.cloudItem(from: page.value[0], rootID: root))
        #expect(mapped.name == "Report.pdf" && mapped.contentVersion == "\"c:{e},3\"")
    }

    @Test func mapsErrors() {
        let url = URL(string: "https://graph.microsoft.com/v1.0/me/drive/items/X")!
        func body(_ code: String) -> Data { Data(#"{"error":{"code":"\#(code)","message":"m"}}"#.utf8) }
        #expect(OneDriveProvider.error(status: 409, body: body("nameAlreadyExists"), url: url) == .nameCollision(name: ""))
        #expect(OneDriveProvider.error(status: 507, body: Data(), url: url) == .quotaExceeded)
        #expect(OneDriveProvider.error(status: 403, body: body("quotaLimitReached"), url: url) == .quotaExceeded)
        #expect(OneDriveProvider.error(status: 404, body: Data(), url: url) == .notFound(id: "X"))
        #expect(OneDriveProvider.error(status: 410, body: Data(), url: url) == .cursorExpired)
        #expect(OneDriveProvider.error(status: 400, body: body("invalidRequest"), url: url) == .server("m"))
    }

    @Test func pathsAndNames() {
        #expect(OneDriveProvider.itemPath(CloudItem.rootID) == "/me/drive/root")
        #expect(OneDriveProvider.itemPath("A!1") == "/me/drive/items/A!1")
        #expect(OneDriveMapping.pathSegment("My file #1.txt") == "My%20file%20%231.txt")
        #expect(OneDriveProvider.chunkSize % (320 * 1024) == 0)
    }
}

@Suite struct MicrosoftOAuthTests {
    let config = MicrosoftOAuthConfig(clientID: "11111111-2222-3333-4444-555555555555")

    @Test func redirectUsesMsalScheme() {
        #expect(config.redirectURI == "msal11111111-2222-3333-4444-555555555555://auth")
    }

    @Test func authURLAsksForOfflineFileAccess() throws {
        let request = OAuthFlow.makeAuthRequest(config.client)
        let components = try #require(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        func value(_ name: String) -> String? { components.queryItems?.first { $0.name == name }?.value }
        #expect(components.host == "login.microsoftonline.com")
        #expect(value("scope")?.contains("offline_access") == true)
        #expect(value("scope")?.contains("Files.ReadWrite.All") == true)
        #expect(value("code_challenge_method") == "S256")
        #expect(config.client.sendsScopeOnRefresh)
    }

    @Test func rejectsBadClientID() {
        let bundleless = Bundle(for: BundleToken.self)
        #expect(throws: CloudError.self) { try MicrosoftOAuthConfig.fromBundle(bundleless) }
    }

    @Test func callbackErrorsNameTheService() {
        let denied = URL(string: "msalx://auth?error=access_denied&error_description=User%20cancelled&state=s")!
        #expect(throws: CloudError.misconfigured("Microsoft sign-in failed: access_denied: User cancelled")) {
            try OAuthFlow.authorizationCode(from: denied, expectedState: "s", serviceName: "Microsoft")
        }
    }
}

private final class BundleToken {}
