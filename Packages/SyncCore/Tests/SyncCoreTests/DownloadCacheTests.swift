import Foundation
import Testing
@testable import SyncCore

@Suite struct DownloadCacheTests {
    private func state(limit: Int64?, _ files: [(String, Int64, Double)]) -> CacheState {
        var state = CacheState(limitBytes: limit)
        for (id, size, used) in files {
            state.recordDownload(id: id, size: size, at: Date(timeIntervalSince1970: used))
        }
        return state
    }

    @Test func noLimitMeansNothingIsRemoved() {
        #expect(state(limit: nil, [("a", 100, 1)]).evictionPlan().isEmpty)
    }

    @Test func underLimitMeansNothingIsRemoved() {
        #expect(state(limit: 100, [("a", 60, 1), ("b", 40, 2)]).evictionPlan().isEmpty)
    }

    @Test func removesLeastRecentlyUsedUntilUnderLimit() {
        let s = state(limit: 100, [("new", 50, 30), ("old", 50, 10), ("mid", 50, 20)])
        #expect(s.evictionPlan() == ["old"])
        let tight = state(limit: 40, [("new", 50, 30), ("old", 50, 10), ("mid", 50, 20)])
        #expect(tight.evictionPlan() == ["old", "mid", "new"])
    }

    @Test func openingAFileMakesItRecent() {
        var s = state(limit: 50, [("a", 50, 1), ("b", 50, 2)])
        s.touch(id: "a", at: Date(timeIntervalSince1970: 3))
        #expect(s.evictionPlan() == ["b"])
    }

    @Test func keptFilesNeverRemovedAndDontCount() {
        var s = state(limit: 50, [("kept", 100, 1), ("a", 40, 2)])
        s.setPinned(["kept"], true)
        #expect(s.countedBytes == 40)
        #expect(s.evictionPlan().isEmpty)
        #expect(s.pendingRefresh == ["kept"])
    }

    @Test func removeDownloadsTakesEverythingNotKept() {
        // Works with no limit set and when under the limit.
        var s = state(limit: nil, [("kept", 10, 1), ("b", 10, 3), ("a", 10, 2)])
        s.setPinned(["kept"], true)
        #expect(s.removablePlan() == ["a", "b"])
        #expect(s.removablePlan(protecting: ["a"]) == ["b"])
    }

    @Test func fileBeingOpenedIsProtected() {
        let s = state(limit: 50, [("old", 50, 1), ("opening", 50, 2)])
        #expect(s.evictionPlan(protecting: ["old"]) == ["opening"])
    }

    @Test func stoppingKeepingLetsFolderFilesCountAgain() {
        var s = state(limit: 10, [("a", 50, 1)])
        s.entries["a"]?.keptByFolder = true
        #expect(s.evictionPlan().isEmpty)
        s.setPinned(["folder"], false)
        #expect(s.evictionPlan() == ["a"])
    }

    @Test func storeSurvivesReopenAndOldFormatIsTolerated() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try DownloadCache(url: url).update {
            $0.limitBytes = 5
            $0.recordDownload(id: "a", size: 3)
        }
        let reopened = DownloadCache(url: url).read()
        #expect(reopened.limitBytes == 5 && reopened.entries["a"]?.size == 3)

        try Data("not json".utf8).write(to: url)
        #expect(DownloadCache(url: url).read() == CacheState())
    }
}
