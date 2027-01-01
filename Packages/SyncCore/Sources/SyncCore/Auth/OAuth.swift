import CryptoKit
import Foundation

/// One sign-in service (Google, Microsoft, …): a public OAuth client with no
/// secret, signing in with PKCE and redirecting back to a custom URL scheme.
public struct OAuthClient: Sendable {
    /// Shown in errors, e.g. "Microsoft sign-in failed: access_denied".
    public let serviceName: String
    public let clientID: String
    /// The URL scheme the browser redirects to; registered in the app's Info.plist.
    public let redirectScheme: String
    public let redirectURI: String
    public let authEndpoint: URL
    public let tokenEndpoint: URL
    public let scope: String
    /// Extra parameters for the sign-in page (e.g. Google's `access_type=offline`).
    public let extraAuthParameters: [String: String]
    /// Microsoft wants the scope again on every refresh; Google doesn't.
    public let sendsScopeOnRefresh: Bool
}

/// The OAuth steps every service shares.
public enum OAuthFlow {
    /// Everything needed to start sign-in and later finish it.
    public struct AuthRequest: Sendable {
        public let url: URL
        public let codeVerifier: String
        public let state: String
    }

    /// Builds the sign-in URL with PKCE (no client secret needed).
    public static func makeAuthRequest(_ client: OAuthClient) -> AuthRequest {
        let verifier = randomURLSafeString(byteCount: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded()
        let state = randomURLSafeString(byteCount: 16)

        var components = URLComponents(url: client.authEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "client_id", value: client.clientID),
            .init(name: "redirect_uri", value: client.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: client.scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ] + client.extraAuthParameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return AuthRequest(url: components.url!, codeVerifier: verifier, state: state)
    }

    /// Pulls the authorization code out of the redirect, checking `state`.
    public static func authorizationCode(from callback: URL, expectedState: String, serviceName: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        if let error = value("error") {
            let detail = value("error_description").map { ": \($0)" } ?? ""
            throw CloudError.misconfigured("\(serviceName) sign-in failed: \(error)\(detail)")
        }
        guard value("state") == expectedState else {
            throw CloudError.misconfigured("\(serviceName) sign-in failed: state mismatch")
        }
        guard let code = value("code"), !code.isEmpty else {
            throw CloudError.misconfigured("\(serviceName) sign-in failed: no authorization code")
        }
        return code
    }

    public static func exchange(code: String, verifier: String, client: OAuthClient) async throws -> OAuthTokens {
        let response = try await postToken([
            "client_id": client.clientID,
            "code": code,
            "code_verifier": verifier,
            "grant_type": "authorization_code",
            "redirect_uri": client.redirectURI,
        ], client: client)
        guard let refresh = response.refresh_token else {
            throw CloudError.misconfigured("\(client.serviceName) did not return a refresh token")
        }
        return OAuthTokens(
            accessToken: response.access_token,
            refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(TimeInterval(response.expires_in))
        )
    }

    /// Gets a new access token. Some services (Microsoft) also return a new refresh
    /// token each time, which replaces the old one.
    public static func refresh(_ tokens: OAuthTokens, client: OAuthClient) async throws -> OAuthTokens {
        var form = [
            "client_id": client.clientID,
            "refresh_token": tokens.refreshToken,
            "grant_type": "refresh_token",
        ]
        if client.sendsScopeOnRefresh { form["scope"] = client.scope }
        let response = try await postToken(form, client: client)
        return OAuthTokens(
            accessToken: response.access_token,
            refreshToken: response.refresh_token ?? tokens.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(response.expires_in))
        )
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

    private static func postToken(_ form: [String: String], client: OAuthClient) async throws -> TokenResponse {
        var request = URLRequest(url: client.tokenEndpoint)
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
        if err?.error == "invalid_grant" || err?.error == "interaction_required" {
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

/// Keeps one account's tokens: loads them from the Keychain, refreshes them when
/// they expire (one refresh at a time), and saves new ones.
actor TokenKeeper {
    private let load: @Sendable () throws -> OAuthTokens?
    private let save: @Sendable (OAuthTokens) throws -> Void
    private let refresh: @Sendable (OAuthTokens) async throws -> OAuthTokens
    private var tokens: OAuthTokens?
    private var refreshTask: Task<OAuthTokens, Error>?

    init(account: String, client: OAuthClient) {
        self.init(
            load: { try TokenStore.load(account: account) },
            save: { try TokenStore.save($0, account: account) },
            refresh: { try await OAuthFlow.refresh($0, client: client) }
        )
    }

    init(
        load: @escaping @Sendable () throws -> OAuthTokens?,
        save: @escaping @Sendable (OAuthTokens) throws -> Void,
        refresh: @escaping @Sendable (OAuthTokens) async throws -> OAuthTokens
    ) {
        self.load = load
        self.save = save
        self.refresh = refresh
    }

    func accessToken(forceRefresh: Bool) async throws -> String {
        if tokens == nil {
            tokens = try load()
        }
        // Before refreshing for any reason, look for tokens the app saved since (after
        // "Sign In…"). The ones in memory may be revoked, and refreshing those fails.
        if forceRefresh || tokens?.isExpired == true, let stored = try? load(), stored != tokens {
            tokens = stored
            if !stored.isExpired { return stored.accessToken }
        }
        guard let current = tokens else { throw CloudError.unauthorized }
        if !forceRefresh && !current.isExpired { return current.accessToken }

        if let refreshTask { return try await refreshTask.value.accessToken }
        let refresh = self.refresh
        let task = Task { try await refresh(current) }
        refreshTask = task
        defer { refreshTask = nil }
        let fresh = try await task.value
        tokens = fresh
        try? save(fresh)
        return fresh.accessToken
    }
}
