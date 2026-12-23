import Foundation

public enum Log {
    /// Every target logs under this subsystem; `./scripts/dev.sh logs` streams it.
    public static let subsystem = "app.clouddrive"
}

/// Which cloud a drive talks to. New services get a case here plus a provider.
public enum ProviderKind: String, CaseIterable, Sendable {
    case simulated
    case googleDrive
    case oneDrive
    // Coming next: dropbox

    public var usesOAuth: Bool { self != .simulated }

    /// The service's name, e.g. in "Google signed CloudDrive out".
    public var serviceName: String {
        switch self {
        case .simulated: "Test Cloud"
        case .googleDrive: "Google"
        case .oneDrive: "Microsoft"
        }
    }

    /// The sign-in settings for this kind of drive (nil for test drives).
    public func oauthClient(bundle: Bundle = .main) throws -> OAuthClient? {
        switch self {
        case .simulated: nil
        case .googleDrive: GoogleOAuth.client(try GoogleOAuthConfig.fromBundle(bundle))
        case .oneDrive: try MicrosoftOAuthConfig.fromBundle(bundle).client
        }
    }
}

/// Each drive in Finder is one File Provider domain. Its identifier encodes the
/// provider kind, e.g. "googleDrive.6F1C…", so the extension knows what to load.
/// The same identifier is the Keychain account for the drive's tokens.
public enum DriveDomain {
    public static func makeIdentifier(kind: ProviderKind) -> String {
        "\(kind.rawValue).\(UUID().uuidString)"
    }

    public static func kind(of identifier: String) -> ProviderKind? {
        guard let prefix = identifier.split(separator: ".").first else { return nil }
        return ProviderKind(rawValue: String(prefix))
    }
}

/// The app-group folder shared by the app and the extension.
public enum SharedContainer {
    public static var appGroupIdentifier: String? {
        Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String
    }

    public static func url() throws -> URL {
        guard
            let id = appGroupIdentifier,
            let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
        else {
            throw CloudError.misconfigured("App group container unavailable; check AppGroupIdentifier and entitlements")
        }
        return url
    }
}

public enum ProviderFactory {
    public static func makeProvider(domainIdentifier: String, displayName: String) throws -> any CloudProvider {
        switch DriveDomain.kind(of: domainIdentifier) {
        case .simulated:
            return try SimulatedCloudProvider(storageURL: simulatedStorageURL(for: domainIdentifier), displayName: displayName)
        case .googleDrive:
            return GoogleDriveProvider(account: domainIdentifier, displayName: displayName, config: try GoogleOAuthConfig.fromBundle())
        case .oneDrive:
            return OneDriveProvider(account: domainIdentifier, displayName: displayName, config: try MicrosoftOAuthConfig.fromBundle())
        case nil:
            throw CloudError.misconfigured("Unknown provider for domain \(domainIdentifier)")
        }
    }

    /// Removes everything kept on this Mac for a drive (called when the drive is removed):
    /// simulated-cloud files, and sign-in tokens (also revoked with Google).
    public static func deleteLocalData(domainIdentifier: String) async {
        DownloadCache.delete(domainIdentifier: domainIdentifier)
        SyncActivityStore.delete(domainIdentifier: domainIdentifier)
        switch DriveDomain.kind(of: domainIdentifier) {
        case .simulated:
            if let url = try? simulatedStorageURL(for: domainIdentifier), FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
        case .googleDrive:
            if let tokens = try? TokenStore.load(account: domainIdentifier) {
                await GoogleOAuth.revoke(tokens.refreshToken)
            }
            TokenStore.delete(account: domainIdentifier)
        case .oneDrive:
            // Microsoft has no endpoint to revoke one app's tokens; forgetting them is enough.
            TokenStore.delete(account: domainIdentifier)
        case nil:
            break
        }
    }

    static func simulatedStorageURL(for domainIdentifier: String) throws -> URL {
        try SharedContainer.url()
            .appendingPathComponent("SimulatedCloud", isDirectory: true)
            .appendingPathComponent(domainIdentifier, isDirectory: true)
    }
}
