import FileProvider
import SwiftUI
import SyncCore

struct MenuView: View {
    @EnvironmentObject private var drives: DriveManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("CloudDrive").font(.headline)
                Spacer()
                if drives.isBusy { ProgressView().controlSize(.small) }
            }

            if drives.drives.isEmpty {
                Text("No drives yet. Connect Google Drive or OneDrive, or add a test drive to try things out.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(drives.drives, id: \.identifier.rawValue) { domain in
                    DriveRow(domain: domain)
                }
            }

            if let status = drives.statusMessage {
                HStack {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { drives.cancelSignIn() }
                }
            }

            if let error = drives.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            Divider()

            Button {
                Task { await drives.addGoogleDrive() }
            } label: {
                Label("Connect Google Drive…", systemImage: "plus.circle")
            }
            .disabled(!drives.isGoogleConfigured || drives.isBusy)
            .help(drives.isGoogleConfigured ? "Sign in with Google" : "Set GOOGLE_CLIENT_ID in config.local and rebuild")

            Button {
                Task { await drives.addOneDrive() }
            } label: {
                Label("Connect OneDrive…", systemImage: "plus.circle")
            }
            .disabled(!drives.isMicrosoftConfigured || drives.isBusy)
            .help(drives.isMicrosoftConfigured ? "Sign in with Microsoft" : "Set MICROSOFT_CLIENT_ID in config.local and rebuild")

            Toggle("Open at Login", isOn: Binding(
                get: { drives.opensAtLogin },
                set: { drives.setOpensAtLogin($0) }
            ))
            .toggleStyle(.checkbox)
            .help("Start CloudDrive when you log in, so your drives keep syncing")
            if drives.loginItemNeedsApproval {
                HStack {
                    Text("Allow CloudDrive in Login Items to finish.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Settings…") { drives.openLoginItemsSettings() }
                        .font(.caption)
                }
            }

            HStack {
                Button("Add Test Drive") {
                    Task { await drives.addTestDrive() }
                }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .buttonStyle(.borderless)
        .padding(14)
        .frame(width: 340)
        .task { await drives.refresh() }
    }
}

private struct DriveRow: View {
    @EnvironmentObject private var drives: DriveManager
    let domain: NSFileProviderDomain

    private var kind: ProviderKind? { drives.kind(of: domain) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            row
            if !drives.isTurnedOff(domain) && !drives.isSignedOut(domain), let activity = drives.activity(for: domain) {
                status(activity)
                failures(activity)
            }
            if let usage {
                Text(usage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 24)
            }
            if drives.isSignedOut(domain) {
                HStack {
                    Label("Signed out: not syncing", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Sign In…") { Task { await drives.reconnect(domain) } }
                        .font(.caption)
                        .disabled(drives.isBusy)
                }
                .padding(.leading, 24)
            }
            if drives.isTurnedOff(domain) {
                HStack {
                    Label("Turned off in System Settings", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Turn On…") { drives.openExtensionSettings() }
                        .font(.caption)
                        .help("General → Login Items & Extensions → File Providers → CloudDrive")
                }
                .padding(.leading, 24)
            }
        }
    }

    /// "Uploading 3 files…", "Synced 2 minutes ago", … (refreshed so the time stays right).
    private func status(_ activity: SyncActivity) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: 4) {
                if activity.isTransferring(now: context.date) {
                    ProgressView().controlSize(.mini)
                }
                Text(activity.status(now: context.date))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.leading, 24)
    }

    @ViewBuilder
    private func failures(_ activity: SyncActivity) -> some View {
        let failures = activity.failures.values.sorted { $0.date > $1.date }
        if let latest = failures.first {
            HStack(alignment: .firstTextBaseline) {
                Label(
                    failures.count == 1 ? latest.message : "\(failures.count) changes didn't sync. Latest: \(latest.message)",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .help(failures.map(\.message).joined(separator: "\n"))
                Spacer()
                Button("Dismiss") { drives.dismissFailures(for: domain) }
                    .font(.caption)
                    .help("Hide these. A change that fails again is shown again.")
            }
            .padding(.leading, 24)
        }
    }

    private var limit: Int64? { drives.cacheState(for: domain)?.limitBytes }

    /// e.g. "1.2 GB downloaded · limit 5 GB", or nil when nothing is downloaded and there's no limit.
    private var usage: String? {
        guard let state = drives.cacheState(for: domain) else { return nil }
        let used = state.downloadedBytes
        if used == 0 && state.limitBytes == nil { return nil }
        var text = "\(Self.bytes(used)) downloaded"
        if let limit = state.limitBytes { text += " · limit \(Self.bytes(limit))" }
        let kept = used - state.countedBytes
        if kept > 0 { text += " (\(Self.bytes(kept)) kept)" }
        return text
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private static func limitName(_ limit: Int64?) -> String {
        limit.map { bytes($0) } ?? "No limit"
    }

    private var row: some View {
        HStack {
            Image(systemName: kind == .simulated ? "externaldrive.fill.badge.icloud" : (kind == .oneDrive ? "cloud" : "globe"))
                .foregroundStyle(.tint)
            Text(domain.displayName)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                Task { await drives.reveal(domain) }
            } label: {
                Image(systemName: "folder")
            }
            .help("Open in Finder")

            Menu {
                Button("Sync now") { Task { await drives.syncNow(domain) } }
                Button("Remove Downloads") { Task { await drives.removeDownloads(for: domain) } }
                Menu("Storage limit") {
                    ForEach(DriveManager.limitChoices, id: \.self) { choice in
                        Button {
                            Task { await drives.setLimit(choice, for: domain) }
                        } label: {
                            if choice == limit {
                                Label(Self.limitName(choice), systemImage: "checkmark")
                            } else {
                                Text(Self.limitName(choice))
                            }
                        }
                    }
                }
                if kind == .simulated {
                    Button("Simulate cloud change") { Task { await drives.simulateCloudChange(domain) } }
                }
                if kind?.usesOAuth == true {
                    Button("Sign in again…") { Task { await drives.reconnect(domain) } }
                }
                if kind == .googleDrive {
                    Button("Open drive.google.com") {
                        NSWorkspace.shared.open(URL(string: "https://drive.google.com")!)
                    }
                }
                if kind == .oneDrive {
                    Button("Open onedrive.com") {
                        NSWorkspace.shared.open(URL(string: "https://onedrive.live.com")!)
                    }
                }
                Divider()
                Button("Remove drive", role: .destructive) {
                    Task { await drives.remove(domain) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}
