import AppKit
import os
import SyncCore

/// Runs a cloud service's sign-in (Google, Microsoft) in the user's default web browser.
///
/// 1. Opens the service's sign-in page in the browser (the app never sees the password).
/// 2. After "Allow", the service redirects to the app's URL scheme with `?code=…`
///    (e.g. `com.googleusercontent.apps.<id>:/oauth2redirect` or `msal<id>://auth`).
/// 3. macOS hands that URL to CloudDrive (schemes registered in Info.plist), and
///    `AppDelegate` passes it to `handle(_:)`, which finishes the sign-in.
///
/// A browser is used instead of an in-app sheet because a menu bar app has no
/// window to attach a sheet to: the panel closes and the sheet is cancelled.
@MainActor
final class BrowserSignIn {
    struct Cancelled: Error {}

    static let shared = BrowserSignIn()

    private var pending: (continuation: CheckedContinuation<URL, Error>, scheme: String)?
    private let log = Logger(subsystem: Log.subsystem, category: "signin")

    var isWaiting: Bool { pending != nil }

    func signIn(_ client: OAuthClient) async throws -> OAuthTokens {
        cancel()
        let request = OAuthFlow.makeAuthRequest(client)
        log.info("opening \(client.serviceName, privacy: .public) sign-in in the browser (redirect scheme \(client.redirectScheme, privacy: .public))")

        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            pending = (continuation, client.redirectScheme.lowercased())
            if !NSWorkspace.shared.open(request.url) {
                pending = nil
                continuation.resume(throwing: CloudError.misconfigured("Couldn't open your web browser"))
            }
        }
        log.info("received \(client.serviceName, privacy: .public) sign-in callback")
        NSApp.activate(ignoringOtherApps: true)

        let code = try OAuthFlow.authorizationCode(from: callback, expectedState: request.state, serviceName: client.serviceName)
        let tokens = try await OAuthFlow.exchange(code: code, verifier: request.codeVerifier, client: client)
        log.info("\(client.serviceName, privacy: .public) sign-in complete")
        return tokens
    }

    /// Called for every URL macOS opens with this app. Returns true if it was ours.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard let pending else {
            log.notice("sign-in callback arrived but no sign-in is in progress")
            return false
        }
        guard url.scheme?.lowercased() == pending.scheme else {
            log.notice("ignored URL with scheme \(url.scheme ?? "nil", privacy: .public)")
            return false
        }
        self.pending = nil
        pending.continuation.resume(returning: url)
        return true
    }

    /// Abandons a sign-in that is waiting for the browser.
    func cancel() {
        guard let pending else { return }
        self.pending = nil
        pending.continuation.resume(throwing: Cancelled())
    }
}

/// Receives the redirect URL from macOS.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls { BrowserSignIn.shared.handle(url) }
        }
    }
}
