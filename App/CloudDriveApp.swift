import SwiftUI

@main
struct CloudDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var drives = DriveManager()

    var body: some Scene {
        // The icon gets a warning badge when a drive needs you (signed out or switched off).
        MenuBarExtra("CloudDrive", systemImage: drives.needsAttention ? "exclamationmark.icloud" : "externaldrive.badge.icloud") {
            MenuView()
                .environmentObject(drives)
        }
        .menuBarExtraStyle(.window)
    }
}
