import SwiftUI

@main
struct CloudDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var drives = DriveManager()

    var body: some Scene {
        MenuBarExtra("CloudDrive", systemImage: menuBarIcon) {
            MenuView()
                .environmentObject(drives)
        }
        .menuBarExtraStyle(.window)
    }

    /// A warning when a drive needs you (signed out, switched off, a change didn't
    /// sync); sync arrows while files are moving; the drive icon otherwise.
    private var menuBarIcon: String {
        if drives.needsAttention { return "exclamationmark.icloud" }
        if drives.isTransferring { return "arrow.triangle.2.circlepath.icloud" }
        return "externaldrive.badge.icloud"
    }
}
