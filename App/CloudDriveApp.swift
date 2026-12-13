import SwiftUI

@main
struct CloudDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var drives = DriveManager()

    var body: some Scene {
        MenuBarExtra("CloudDrive", systemImage: "externaldrive.badge.icloud") {
            MenuView()
                .environmentObject(drives)
        }
        .menuBarExtraStyle(.window)
    }
}
