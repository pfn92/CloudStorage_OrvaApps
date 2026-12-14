import Foundation
import Testing
@testable import SyncCore

@Suite struct SyncActivityTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    private func transfer(_ kind: SyncActivity.Kind, startedAgo: TimeInterval = 5) -> SyncActivity.Transfer {
        .init(kind: kind, name: "f", started: now.addingTimeInterval(-startedAgo), processID: 1)
    }

    @Test func statusLines() {
        var activity = SyncActivity()
        #expect(activity.status(now: now) == "Not synced yet")

        activity.lastSynced = now.addingTimeInterval(-20)
        #expect(activity.status(now: now) == "Synced just now")
        activity.lastSynced = now.addingTimeInterval(-120)
        #expect(activity.status(now: now) == "Synced 2 minutes ago")

        activity.isOffline = true
        #expect(activity.status(now: now) == "Offline · last synced 2 minutes ago")

        activity.transfers = ["a": transfer(.upload), "b": transfer(.upload), "c": transfer(.upload)]
        #expect(activity.status(now: now) == "Uploading 3 files…")
        activity.transfers = ["a": transfer(.download)]
        #expect(activity.status(now: now) == "Downloading 1 file…")
        activity.transfers = ["a": transfer(.upload), "b": transfer(.upload), "c": transfer(.download)]
        #expect(activity.status(now: now) == "Uploading 2 files, downloading 1…")
    }

    @Test func ignoresTransfersLeftBehind() {
        var activity = SyncActivity()
        activity.lastSynced = now.addingTimeInterval(-10)
        activity.transfers = ["old": transfer(.upload, startedAgo: 13 * 3600)]
        #expect(!activity.isTransferring(now: now))
        #expect(activity.status(now: now) == "Synced just now")
    }

    @Test func reportsOnlyFailuresRetryingWontFix() {
        #expect(SyncActivity.isWorthReporting(CloudError.quotaExceeded))
        #expect(SyncActivity.isWorthReporting(CloudError.server("Insufficient permissions")))
        #expect(!SyncActivity.isWorthReporting(CloudError.offline))
        #expect(!SyncActivity.isWorthReporting(CloudError.unauthorized))
        #expect(!SyncActivity.isWorthReporting(CloudError.nameCollision(name: "a")))
        #expect(!SyncActivity.isWorthReporting(CancellationError()))
        #expect(SyncActivity.failureMessage(action: "upload", name: "a.pdf", error: CloudError.quotaExceeded)
            == "Couldn't upload a.pdf: storage is full")
    }

    @Test func storeTracksTransfersAndFailures() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SyncActivityStore(url: dir.appendingPathComponent("a.json"))

        let token = store.begin(.upload, name: "a.pdf", now: now)
        #expect(store.read().transfers.count == 1)

        store.finish(token, failureKey: "id1", name: "a.pdf", action: "upload", error: CloudError.quotaExceeded, now: now)
        var state = store.read()
        #expect(state.transfers.isEmpty)
        #expect(state.failures["id1"]?.message == "Couldn't upload a.pdf: storage is full")
        #expect(state.lastSynced == nil)

        // Offline isn't reported, but shows in the status.
        store.finish(nil, failureKey: "id2", name: "b", action: "upload", error: CloudError.offline, now: now)
        state = store.read()
        #expect(state.failures["id2"] == nil && state.isOffline)

        // A later success clears the item's failure and the offline state.
        store.finish(nil, failureKey: "id1", name: "a.pdf", action: "upload", error: nil, now: now)
        state = store.read()
        #expect(state.failures.isEmpty && !state.isOffline && state.lastSynced == now)

        store.finish(nil, failureKey: "id3", name: "c", action: "delete", error: CloudError.server("No"), now: now)
        store.dismissFailures()
        #expect(store.read().failures.isEmpty)
    }

    @Test func dropsTransfersOfEarlierProcesses() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SyncActivityStore(url: dir.appendingPathComponent("a.json"))
        store.update { $0.transfers["old"] = .init(kind: .upload, name: "x", started: now, processID: -5) }
        _ = store.begin(.download, name: "y")
        store.dropTransfers(notFrom: getpid())
        #expect(store.read().transfers.values.map(\.name) == ["y"])
    }
}
