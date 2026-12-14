import FileProvider
import SyncCore
import UniformTypeIdentifiers

/// Presents a `CloudItem` to macOS.
final class FileProviderItem: NSObject, NSFileProviderItem {
    let cloudItem: CloudItem
    /// The user chose "Keep Downloaded" for this item.
    let isPinned: Bool
    private let lastUsed: Date?

    init(_ cloudItem: CloudItem, pinned: Bool = false, lastUsed: Date? = nil) {
        self.cloudItem = cloudItem
        self.isPinned = pinned
        self.lastUsed = lastUsed
    }

    /// Builds items with this drive's keep-downloaded and last-used state.
    convenience init(_ cloudItem: CloudItem, cache: CacheState?) {
        self.init(
            cloudItem,
            pinned: cache?.pinned.contains(cloudItem.id) ?? false,
            lastUsed: cache?.entries[cloudItem.id]?.lastUsed
        )
    }

    var itemIdentifier: NSFileProviderItemIdentifier { .init(cloudID: cloudItem.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { .init(cloudID: cloudItem.parentID) }
    var filename: String { cloudItem.name }

    var contentType: UTType {
        if cloudItem.isFolder { return .folder }
        let ext = (cloudItem.name as NSString).pathExtension
        return ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
    }

    var capabilities: NSFileProviderItemCapabilities {
        if cloudItem.id == CloudItem.rootID {
            return [.allowsContentEnumerating, .allowsAddingSubItems]
        }
        // What the cloud allows decides what Finder offers (shared items may allow little).
        let item = cloudItem
        var caps: NSFileProviderItemCapabilities
        if item.isFolder {
            caps = [.allowsContentEnumerating]
            if item.canAddChildren { caps.insert(.allowsAddingSubItems) }
            if item.canRename { caps.insert(.allowsRenaming) }
        } else {
            caps = [.allowsReading]
            // Read-only, e.g. a Google Doc shown as .docx or a file shared to view:
            // open, move or delete it, but not edit or rename.
            if !item.isReadOnly {
                caps.insert(.allowsWriting)
                if item.canRename { caps.insert(.allowsRenaming) }
            }
        }
        if item.canMove { caps.insert(.allowsReparenting) }
        if item.canDelete { caps.insert(.allowsDeleting) }
        // Lets Finder offer "Remove Download" once the item is synced. Kept items
        // stay put until the user chooses "Stop Keeping Downloaded".
        if !isPinned { caps.insert(.allowsEvicting) }
        return caps
    }

    var itemVersion: NSFileProviderItemVersion {
        // Keeping downloaded is part of the metadata, so macOS notices when it changes.
        let metadata = cloudItem.metadataVersion + (isPinned ? "+keep" : "")
        return NSFileProviderItemVersion(
            contentVersion: Data(cloudItem.contentVersion.utf8),
            metadataVersion: Data(metadata.utf8)
        )
    }

    /// Kept items download right away and are never removed; others download when
    /// opened and may be removed to stay under the drive's limit or when disk is low.
    var contentPolicy: NSFileProviderContentPolicy {
        if isPinned { return .downloadEagerlyAndKeepDownloaded }
        return cloudItem.id == CloudItem.rootID ? .downloadLazily : .inherited
    }

    /// Read by the rules that decide which of CloudDrive's Finder actions show
    /// (Keep Downloaded / Stop Keeping Downloaded, Copy Link / Open in Browser).
    var userInfo: [AnyHashable: Any]? {
        var info: [AnyHashable: Any] = [:]
        if isPinned { info[CacheActions.userInfoKey] = true }
        if cloudItem.webURL == nil { info[WebLinkActions.noWebLinkKey] = true }
        return info
    }

    var lastUsedDate: Date? { lastUsed }

    var documentSize: NSNumber? { cloudItem.isFolder ? nil : NSNumber(value: cloudItem.size) }
    var creationDate: Date? { cloudItem.created }
    var contentModificationDate: Date? { cloudItem.modified }
}
