import Foundation

/// Google OAuth settings. The client is an "iOS" type OAuth client: it has no
/// secret and redirects to a custom URL scheme (the reversed client ID), which
/// works with ASWebAuthenticationSession on macOS.
public struct GoogleOAuthConfig: Sendable {
    public let clientID: String

    public init(clientID: String) {
        self.clientID = clientID
    }

    /// Reads `GoogleClientID` from Info.plist (set from config.local at build time).
    public static func fromBundle(_ bundle: Bundle = .main) throws -> GoogleOAuthConfig {
        guard
            let id = bundle.object(forInfoDictionaryKey: "GoogleClientID") as? String,
            id.hasSuffix(".apps.googleusercontent.com")
        else {
            throw CloudError.misconfigured("GOOGLE_CLIENT_ID is not set in config.local")
        }
        return GoogleOAuthConfig(clientID: id)
    }

    /// "123-abc.apps.googleusercontent.com" → "com.googleusercontent.apps.123-abc"
    public var redirectScheme: String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    public var redirectURI: String { "\(redirectScheme):/oauth2redirect" }
}

public enum GoogleOAuth {
    /// Full Drive access, needed to see files this app didn't create.
    public static let scope = "https://www.googleapis.com/auth/drive"

    static let revokeEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!

    public typealias AuthRequest = OAuthFlow.AuthRequest

    public static func client(_ config: GoogleOAuthConfig) -> OAuthClient {
        OAuthClient(
            serviceName: "Google",
            clientID: config.clientID,
            redirectScheme: config.redirectScheme,
            redirectURI: config.redirectURI,
            authEndpoint: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
            tokenEndpoint: URL(string: "https://oauth2.googleapis.com/token")!,
            scope: scope,
            extraAuthParameters: ["access_type": "offline", "prompt": "consent select_account"],
            sendsScopeOnRefresh: false
        )
    }

    public static func makeAuthRequest(config: GoogleOAuthConfig) -> AuthRequest {
        OAuthFlow.makeAuthRequest(client(config))
    }

    public static func authorizationCode(from callback: URL, expectedState: String) throws -> String {
        try OAuthFlow.authorizationCode(from: callback, expectedState: expectedState, serviceName: "Google")
    }

    public static func exchange(code: String, verifier: String, config: GoogleOAuthConfig) async throws -> OAuthTokens {
        try await OAuthFlow.exchange(code: code, verifier: verifier, client: client(config))
    }

    public static func refresh(_ tokens: OAuthTokens, config: GoogleOAuthConfig) async throws -> OAuthTokens {
        try await OAuthFlow.refresh(tokens, client: client(config))
    }

    /// Best effort: tells Google to forget this app's access (used when removing a drive).
    public static func revoke(_ token: String) async {
        var request = URLRequest(url: revokeEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncode(["token": token])
        _ = try? await URLSession.shared.data(for: request)
    }

    static func formEncode(_ form: [String: String]) -> Data {
        OAuthFlow.formEncode(form)
    }
}
