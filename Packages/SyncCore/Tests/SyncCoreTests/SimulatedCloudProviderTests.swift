import Foundation
import Testing
@testable import SyncCore

/// Each test gets its own throwaway store.
@Suite struct SimulatedCloudProviderTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SyncCoreTests-\(UUID().uuidString)")

    private func makeProvider(seed: Bool = false) throws -> SimulatedCloudProvider {
        try SimulatedCloudProvider(storageURL: dir, displayName: "Test", seedSampleFiles: seed)
    }

    private func tempFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: url)
        return url
    }

    @Test func seedCreatesSampleFiles() async throws {
        let provider = try makeProvider(seed: true)
        let names = try await provider.children(of: CloudItem.rootID).map(\.name)
        #expect(names == ["Documents", "Projects", "Welcome.txt"])
    }

    @Test func uploadDownloadRoundTrip() async throws {
        let provider = try makeProvider()
        let item = try await provider.upload(name: "a.txt", parentID: CloudItem.rootID, from: try tempFile("hello"))
        #expect(item.size == 5)

        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        _ = try await provider.download(id: item.id, to: out)
        #expect(try String(contentsOf: out, encoding: .utf8) == "hello")
    }

    @Test func updateBumpsContentVersion() async throws {
        let provider = try makeProvider()
        let item = try await provider.upload(name: "a.txt", parentID: CloudItem.rootID, from: try tempFile("v1"))
        let updated = try await provider.update(id: item.id, contentsFrom: try tempFile("version 2"))
        #expect(updated.contentVersion == "2" && item.contentVersion == "1")
        #expect(updated.size == 9)
    }

    @Test func nameCollisionIsCaseInsensitive() async throws {
        let provider = try makeProvider()
        _ = try await provider.createFolder(name: "Docs", parentID: CloudItem.rootID)
        await #expect(throws: CloudError.nameCollision(name: "docs")) {
            _ = try await provider.createFolder(name: "docs", parentID: CloudItem.rootID)
        }
    }

    @Test func renameKeepsID() async throws {
        let provider = try makeProvider()
        let item = try await provider.upload(name: "a.txt", parentID: CloudItem.rootID, from: try tempFile("x"))
        let renamed = try await provider.move(id: item.id, newName: "b.txt", newParentID: nil)
        #expect(renamed.id == item.id)
        #expect(renamed.name == "b.txt")
        #expect(renamed.metadataVersion == "2")
    }

    @Test func cannotMoveFolderIntoItself() async throws {
        let provider = try makeProvider()
        let outer = try await provider.createFolder(name: "Outer", parentID: CloudItem.rootID)
        let inner = try await provider.createFolder(name: "Inner", parentID: outer.id)
        await #expect(throws: CloudError.self) {
            _ = try await provider.move(id: outer.id, newName: nil, newParentID: inner.id)
        }
    }

    @Test func deleteIsRecursiveAndReported() async throws {
        let provider = try makeProvider()
        let folder = try await provider.createFolder(name: "F", parentID: CloudItem.rootID)
        let file = try await provider.upload(name: "f.txt", parentID: folder.id, from: try tempFile("x"))
        let cursor = try await provider.currentCursor()

        try await provider.delete(id: folder.id)

        let changes = try await provider.changes(since: cursor)
        #expect(Set(changes.deletedIDs) == [folder.id, file.id])
        #expect(changes.updated.isEmpty)
    }

    @Test func changesSinceCursor() async throws {
        let provider = try makeProvider()
        let cursor = try await provider.currentCursor()
        let folder = try await provider.createFolder(name: "New", parentID: CloudItem.rootID)
        let file = try await provider.upload(name: "n.txt", parentID: folder.id, from: try tempFile("x"))

        let changes = try await provider.changes(since: cursor)
        #expect(changes.updated.map(\.id) == [folder.id, file.id], "parents come before children")

        let none = try await provider.changes(since: changes.newCursor)
        #expect(none.updated.isEmpty && none.deletedIDs.isEmpty)
    }

    @Test func stateSurvivesReopen() async throws {
        let first = try makeProvider()
        let item = try await first.createFolder(name: "Persisted", parentID: CloudItem.rootID)
        let second = try makeProvider()
        let reloaded = try await second.item(id: item.id)
        #expect(reloaded.name == "Persisted")
    }

    @Test func readsMilestoneOneIntegerVersions() throws {
        let json = #"{"id":"a","parentID":"root","name":"a.txt","isFolder":false,"size":1,"created":0,"modified":0,"contentVersion":3,"metadataVersion":2}"#
        let item = try JSONDecoder().decode(CloudItem.self, from: Data(json.utf8))
        #expect(item.contentVersion == "3" && item.metadataVersion == "2" && !item.isReadOnly)
    }

    // MARK: - Re-import

    @Test func reimportReusesIdenticalFile() async throws {
        let provider = try makeProvider()
        let item = try await provider.upload(name: "a.txt", parentID: CloudItem.rootID, from: try tempFile("same"))
        let match = try await provider.existingCopy(
            named: "A.txt", in: CloudItem.rootID, isFolder: false, contents: try tempFile("same"), scratch: dir)
        #expect(match?.id == item.id)
    }

    @Test func reimportKeepsEditedFile() async throws {
        let provider = try makeProvider()
        _ = try await provider.upload(name: "a.txt", parentID: CloudItem.rootID, from: try tempFile("old"))
        let match = try await provider.existingCopy(
            named: "a.txt", in: CloudItem.rootID, isFolder: false, contents: try tempFile("new"), scratch: dir)
        #expect(match == nil)
    }

    @Test func reimportReusesFolderButNotFileOfSameName() async throws {
        let provider = try makeProvider()
        let folder = try await provider.createFolder(name: "Docs", parentID: CloudItem.rootID)
        #expect(try await provider.existingCopy(
            named: "Docs", in: CloudItem.rootID, isFolder: true, contents: nil, scratch: dir)?.id == folder.id)
        #expect(try await provider.existingCopy(
            named: "Docs", in: CloudItem.rootID, isFolder: false, contents: try tempFile(""), scratch: dir) == nil)
    }

    @Test func md5MatchesKnownValue() throws {
        #expect(try SimulatedCloudProvider.md5(of: try tempFile("hello")) == "5d41402abc4b2a76b9719d911017c592")
    }
}
