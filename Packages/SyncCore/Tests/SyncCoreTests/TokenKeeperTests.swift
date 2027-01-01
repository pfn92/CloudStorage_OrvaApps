import Foundation
import os
import Testing
@testable import SyncCore

@Suite struct TokenKeeperTests {
    /// Stands in for the Keychain item the app and the extension share.
    private final class Store: Sendable {
        private let lock: OSAllocatedUnfairLock<OAuthTokens?>
        init(_ tokens: OAuthTokens?) { lock = .init(initialState: tokens) }
        var tokens: OAuthTokens? {
            get { lock.withLock { $0 } }
            set { lock.withLock { $0 = newValue } }
        }
    }

    private func tokens(_ name: String, expiresIn seconds: TimeInterval) -> OAuthTokens {
        OAuthTokens(accessToken: "access-\(name)", refreshToken: "refresh-\(name)", expiresAt: Date().addingTimeInterval(seconds))
    }

    /// Refreshing fails for "refresh-old", as it does once the service ends a sign-in.
    private func makeKeeper(_ store: Store) -> TokenKeeper {
        let renewed = tokens("renewed", expiresIn: 3600)
        return TokenKeeper(load: { store.tokens }, save: { store.tokens = $0 }, refresh: {
            if $0.refreshToken == "refresh-old" { throw CloudError.unauthorized }
            return renewed
        })
    }

    @Test func picksUpNewSignInAfterOldOneWasRevoked() async throws {
        let store = Store(tokens("old", expiresIn: -10))
        let keeper = makeKeeper(store)
        await #expect(throws: CloudError.self) { try await keeper.accessToken(forceRefresh: false) }

        store.tokens = tokens("new", expiresIn: 3600) // the app signs in again
        #expect(try await keeper.accessToken(forceRefresh: false) == "access-new")
    }

    @Test func refreshesNewSignInIfItHasExpiredToo() async throws {
        let store = Store(tokens("old", expiresIn: -10))
        let keeper = makeKeeper(store)
        await #expect(throws: CloudError.self) { try await keeper.accessToken(forceRefresh: false) }

        store.tokens = tokens("new", expiresIn: -10)
        #expect(try await keeper.accessToken(forceRefresh: false) == "access-renewed")
        #expect(store.tokens?.accessToken == "access-renewed")
    }

    @Test func keepsValidTokens() async throws {
        let keeper = makeKeeper(Store(tokens("valid", expiresIn: 3600)))
        #expect(try await keeper.accessToken(forceRefresh: false) == "access-valid")
    }
}
