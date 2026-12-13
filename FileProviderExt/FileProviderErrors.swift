import FileProvider
import SyncCore

/// Translates provider errors into errors macOS knows how to handle
/// (retry later, ask to sign in, rename on collision, …).
enum FileProviderErrors {
    static func map(_ error: Error) -> Error {
        guard let cloud = error as? CloudError else { return error }
        switch cloud {
        case .notFound:
            return NSFileProviderError(.noSuchItem)
        case .nameCollision:
            return NSFileProviderError(.filenameCollision)
        case .cursorExpired:
            return NSFileProviderError(.syncAnchorExpired)
        case .unauthorized:
            return NSFileProviderError(.notAuthenticated)
        case .offline, .server:
            // macOS keeps the change and retries later, e.g. once back online.
            return NSFileProviderError(.serverUnreachable)
        case .quotaExceeded:
            return NSFileProviderError(.insufficientQuota)
        case .notAFolder, .isAFolder, .invalidName, .invalidMove, .misconfigured:
            return NSError(domain: NSCocoaErrorDomain, code: NSFileWriteInvalidFileNameError, userInfo: [
                NSLocalizedDescriptionKey: String(describing: cloud),
            ])
        }
    }
}
