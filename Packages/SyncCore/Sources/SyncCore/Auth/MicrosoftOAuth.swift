import Foundation

/// Microsoft (OneDrive) sign-in settings. The client is an app registration in
/// Microsoft Entra with a "Mobile and desktop applications" redirect URI of
/// `msal<client ID>://auth`; it has no secret.
public struct MicrosoftOAuthConfig: Sendable {
    public let clientID: String

    public init(clientID: String) {
        self.clientID = clientID
    }

    /// Reads `MicrosoftClientID` from Info.plist (set from config.local at build time).
    public static func fromBundle(_ bundle: Bundle = .main) throws -> MicrosoftOAuthConfig {
        guard
            let id = bundle.object(forInfoDictionaryKey: "MicrosoftClientID") as? String,
            UUID(uuidString: id) != nil
        else {
            throw CloudError.misconfigured("MICROSOFT_CLIENT_ID is not set in config.local")
        }
        return MicrosoftOAuthConfig(clientID: id)
    }

    public var redirectScheme: String { "msal\(clientID.lowercased())" }
    public var redirectURI: String { "\(redirectScheme)://auth" }

    /// Files.ReadWrite.All: every file in your OneDrive (and files shared with you);
    /// User.Read: your email address, to name the drive; offline_access: stay signed in.
    public static let scope = "Files.ReadWrite.All User.Read offline_access"

    /// "common" accepts personal Microsoft accounts and work or school accounts.
    public var client: OAuthClient {
        OAuthClient(
            serviceName: "Microsoft",
            clientID: clientID,
            redirectScheme: redirectScheme,
            redirectURI: redirectURI,
            authEndpoint: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!,
            tokenEndpoint: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!,
            scope: Self.scope,
            extraAuthParameters: ["prompt": "select_account", "response_mode": "query"],
            sendsScopeOnRefresh: true
        )
    }
}
