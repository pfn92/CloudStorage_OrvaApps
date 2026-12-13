import AppKit
import os
import SyncCore

/// Runs Google sign-in in the user's default web browser.
///
/// 1. Opens Google's sign-in page in the browser (the app never sees the password).
/// 2. After "Allow", Google redirects to `com.googleusercontent.apps.<id>:/oauth2redirect?code=…`.
/// 3. macOS hands that URL to CloudDrive (scheme registered in Info.plist), and
///    `AppDelegate` passes it to `handle(_:)`, which finishes the sign-in.
///
/// A browser is used instead of an in-app sheet because a menu bar app has no
/// window to attach a sheet to: the panel closes and the sheet is cancelled.
@MainActor
final class GoogleSignIn {
    struct Cancelled: Error {}

    static let shared = GoogleSignIn()

    private var pending: CheckedContinuation<URL, Error>?
    private let log = Logger(subsystem: Log.subsystem, category: "google-signin")

    var isWaiting: Bool { pending != nil }

    func signIn(config: GoogleOAuthConfig) async throws -> OAuthTokens {
        cancel()
        let request = GoogleOAuth.makeAuthRequest(config: config)
        log.info("opening Google sign-in in the browser (redirect scheme \(config.redirectScheme, privacy: .public))")

        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            if !NSWorkspace.shared.open(request.url) {
                pending = nil
                continuation.resume(throwing: CloudError.misconfigured("Couldn't open your web browser"))
            }
        }
        log.info("received Google sign-in callback")
        NSApp.activate(ignoringOtherApps: true)

        let code = try GoogleOAuth.authorizationCode(from: callback, expectedState: request.state)
        let tokens = try await GoogleOAuth.exchange(code: code, verifier: request.codeVerifier, config: config)
        log.info("Google sign-in complete")
        return tokens
    }

    /// Called for every URL macOS opens with this app. Returns true if it was ours.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let expected = (try? GoogleOAuthConfig.fromBundle())?.redirectScheme.lowercased(),
              scheme == expected
        else {
            log.notice("ignored URL with scheme \(url.scheme ?? "nil", privacy: .public)")
            return false
        }
        guard let pending else {
            log.notice("Google callback arrived but no sign-in is in progress")
            return true
        }
        self.pending = nil
        pending.resume(returning: url)
        return true
    }

    /// Abandons a sign-in that is waiting for the browser.
    func cancel() {
        guard let pending else { return }
        self.pending = nil
        pending.resume(throwing: Cancelled())
    }
}

/// Receives the redirect URL from macOS.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls { GoogleSignIn.shared.handle(url) }
        }
    }
}
