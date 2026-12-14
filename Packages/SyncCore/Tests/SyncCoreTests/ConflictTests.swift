import Foundation
import Testing
@testable import SyncCore

@Suite struct ConflictTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ConflictTests-\(UUID().uuidString)")
    private let when = Date(timeIntervalSince1970: 1_781_451_000) // 2026-06-14 15:30 UTC

    private func makeProvider() throws -> SimulatedCloudProvider {
        try SimulatedCloudProvider(storageURL: dir, displayName: "Test", seedSampleFiles: false)
    }

    private func tempFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func text(_ provider: SimulatedCloudProvider, _ id: String) async throws -> String {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = try await provider.download(id: id, to: out)
        return try String(contentsOf: out, encoding: .utf8)
    }

    @Test func copyNames() {
        let utc = TimeZone(identifier: "UTC")!
        #expect(ConflictNaming.copyName(for: "Report.docx", at: when, timeZone: utc)
            == "Report (conflicted copy 2026-06-14 15.30).docx")
        #expect(ConflictNaming.copyName(for: "Makefile", at: when, timeZone: utc)
            == "Makefile (conflicted copy 2026-06-14 15.30)")
        #expect(ConflictNaming.copyName(for: ".env", at: when, timeZone: utc)
            == ".env (conflicted copy 2026-06-14 15.30)")
    }

    @Test func savesWhenCloudUnchanged() async throws {
        let provider = try makeProvider()
        let item = try await provider.upload(name: "a.txt", parentID: CloudItem.rootID, from: try tempFile("v1"))
        let outcome = try await provider.saveContents(
            id: item.id, name: "a.txt", parentID: CloudItem.rootID,
            from: try tempFile("mine"), baseContentVersion: item.contentVersion)
        guard case .saved = outcome else { Issue.record("expected saved, got \(outcome)"); return }
        #expect(try await text(provider, item.id) == "mine")
        #expect(try await provider.children(of: CloudItem.rootID).count == 1)
    }

    @Test func keepsBothWhenCloudChangedToo() async throws {
        let provider = try makeProvider()
        let item = try await provider.upload(name: "a.txt", parentID: CloudItem.rootID, from: try tempFile("v1"))
        // Another device edits the file.
        _ = try await provider.update(id: item.id, contentsFrom: try tempFile("theirs"))

        let outcome = try await provider.saveContents(
            id: item.id, name: "a.txt", parentID: CloudItem.rootID,
            from: try tempFile("mine"), baseContentVersion: item.contentVersion, now: when)
        guard case .conflict(let current, let copy) = outcome else { Issue.record("expected conflict, got \(outcome)"); return }
        #expect(current.id == item.id)
        #expect(try await text(provider, item.id) == "theirs")
        #expect(try await text(provider, copy.id) == "mine")
        #expect(copy.name == ConflictNaming.copyName(for: "a.txt", at: when))
        #expect(copy.parentID == CloudItem.rootID)
    }

    @Test func keepsEditsWhenDeletedInCloud() async throws {
        let provider = try makeProvider()
        let folder = try await provider.createFolder(name: "Docs", parentID: CloudItem.rootID)
        let item = try await provider.upload(name: "a.txt", parentID: folder.id, from: try tempFile("v1"))
        try await provider.delete(id: folder.id)

        let outcome = try await provider.saveContents(
            id: item.id, name: "a.txt", parentID: folder.id,
            from: try tempFile("mine"), baseContentVersion: item.contentVersion)
        guard case .deletedInCloud(let copy) = outcome else { Issue.record("expected deletedInCloud, got \(outcome)"); return }
        // The folder is gone too, so the copy lands at the top of the drive.
        #expect(copy.parentID == CloudItem.rootID)
        #expect(try await text(provider, copy.id) == "mine")
    }
}
