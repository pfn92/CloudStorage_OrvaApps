import CryptoKit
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

    static let authEndpoint = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    static let revokeEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!

    /// Everything needed to start sign-in and later finish it.
    public struct AuthRequest: Sendable {
        public let url: URL
        public let codeVerifier: String
        public let state: String
    }

    /// Builds the sign-in URL with PKCE (no client secret needed).
    public static func makeAuthRequest(config: GoogleOAuthConfig) -> AuthRequest {
        let verifier = randomURLSafeString(byteCount: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded()
        let state = randomURLSafeString(byteCount: 16)

        var components = URLComponents(url: authEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "client_id", value: config.clientID),
            .init(name: "redirect_uri", value: config.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent select_account"),
        ]
        return AuthRequest(url: components.url!, codeVerifier: verifier, state: state)
    }

    /// Pulls the authorization code out of the redirect, checking `state`.
    public static func authorizationCode(from callback: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        if let error = value("error") {
            throw CloudError.misconfigured("Google sign-in failed: \(error)")
        }
        guard value("state") == expectedState else {
            throw CloudError.misconfigured("Google sign-in failed: state mismatch")
        }
        guard let code = value("code"), !code.isEmpty else {
            throw CloudError.misconfigured("Google sign-in failed: no authorization code")
        }
        return code
    }

    public static func exchange(code: String, verifier: String, config: GoogleOAuthConfig) async throws -> OAuthTokens {
        let response = try await postToken([
            "client_id": config.clientID,
            "code": code,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": config.redirectURI,
        ])
        guard let refresh = response.refresh_token else {
            throw CloudError.misconfigured("Google did not return a refresh token")
        }
        return OAuthTokens(
            accessToken: response.access_token,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(TimeInterval(response.expires_in))
        )
    }

    public static func refresh(_ tokens: OAuthTokens, config: GoogleOAuthConfig) async throws -> OAuthTokens {
        let response = try await postToken([
            "client_id": config.clientID,
            "refresh_token": tokens.refreshToken,
            "grant_type": "refresh_token",
        ])
        return OAuthTokens(
            accessToken: response.access_token,
            refreshToken: response.refresh_token ?? tokens.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(response.expires_in))
        )
    }

    /// Best effort: tells Google to forget this app's access (used when removing a drive).
    public static func revoke(_ token: String) async {
        var request = URLRequest(url: revokeEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncode(["token": token])
        _ = try? await URLSession.shared.data(for: request)
    }

    // MARK: - Helpers

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Int
        let refresh_token: String?
    }

    private struct TokenError: Decodable {
        let error: String
        let error_description: String?
    }

    private static func postToken(_ form: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncode(form)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw CloudError.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) {
            return try JSONDecoder().decode(TokenResponse.self, from: data)
        }
        let err = try? JSONDecoder().decode(TokenError.self, from: data)
        if err?.error == "invalid_grant" {
            // Refresh token revoked or expired: the user must sign in again.
            throw CloudError.unauthorized
        }
        throw CloudError.server("Token request failed (\(status)): \(err?.error_description ?? err?.error ?? "unknown")")
    }

    static func formEncode(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(form
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
            .utf8)
    }

    static func randomURLSafeString(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64URLEncoded()
    }
}

extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
