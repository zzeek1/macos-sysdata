import Foundation
import Testing
@testable import SysDataMenu

@Suite struct SpaceReviewTests {
    private func add(_ name: String, to root: URL, byte: UInt8 = 15) throws -> URL {
        let file = root.appending(path: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: byte, count: 64 * 1024).write(to: file)
        return file
    }

    @Test func codeNeverAddsAChildTwice() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["project/a", "project/node_modules/foo/dist/b", "project/.git/objects/c",
                     "project/out/wt/active/.git", "project/out/wt/active/node_modules/test",
                     "project/out/archive/record", "project/out/go-shared/cache/a", "project/legacy/extract/a"] {
            _ = try add(name, to: root)
        }
        let report = await SpaceReview.code(root: root)
        #expect(report.total > 0)
        #expect(report.total == DiskSize.allocatedSync(at: root))
        #expect(report.notes.isEmpty)
        #expect(report.rows.contains { $0.group == "Git 工作树" })
        #expect(report.rows.contains { $0.group == "Git 历史" })
        #expect(report.rows.contains { $0.group == "Go 构建缓存" })
        #expect(report.rows.filter { $0.level == .check }.count == 1)
        #expect(report.rows.allSatisfy { !$0.path.contains("/out/") || $0.level == .protect })
        #expect(!report.rows.contains { $0.path.hasSuffix("/dist") })
    }

    @Test func duplicatesRequireEqualContentsAndIndependentFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let one = try add("a b/movie.mp4", to: root)
        _ = try add("素材/b.mp4", to: root)
        _ = try add("same-size.mp4", to: root, byte: 13)
        let linked = try add("link.mp4", to: root)
        try FileManager.default.linkItem(at: linked, to: root.appending(path: "hard.mp4"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "soft.mp4"), withDestinationURL: one)
        _ = try add(".git/a.mp4", to: root)
        _ = try add("ignored.sqlite", to: root)
        _ = try add("local-private/a.mp4", to: root)
        let report = await SpaceReview.duplicates(roots: [root, root], minimum: 1024)
        #expect(report.rows.count == 1)
        let group = try #require(report.rows.first)
        #expect(group.copies.count == 2)
        #expect(group.level == .protect)
        #expect(group.bytes == DiskSize.allocatedSync(at: one))
        #expect(group.matches(search: "素材", age: 0, minimum: 1))
    }

    @Test func historyUsesMetadataAndFilters() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try add(".claude/projects/projectABC/key/subagents/a.jsonl", to: root)
        _ = try add(".codex/archived_sessions/old.jsonl.zst", to: root)
        _ = try add(".gemini/antigravity-cli/conversations/example.db", to: root)
        _ = try add(".claude/projects/projectABC/key/tool-results/result.jsonl", to: root)
        let report = SpaceReview.history(home: root)
        #expect(report.rows.count == 3)
        #expect(report.rows.allSatisfy { $0.level == .protect })
        let row = try #require(report.rows.first { $0.group == "Claude 子 Agent" })
        #expect(row.matches(search: "abc", age: 0, minimum: 1))
        #expect(!row.matches(search: "abc", age: 30, minimum: 1))
        #expect(row.matches(search: "abc", age: 30, minimum: 1, now: Date(timeIntervalSinceNow: 31 * 86400)))
        #expect(!row.matches(search: "", age: 0, minimum: row.bytes + 1))
    }

    @Test func overviewKeepsUnclassifiedCachesOutOfLowRisk() {
        let items = ["pkg-pip", "app-cache-itfs", "app-cache-unknown"].map {
            StorageItem(id: $0, category: .apps, name: $0, detail: "test", sizeBytes: 2048,
                        safety: .safe, action: .removePaths([]))
        }
        let reviewed = items.map(SpaceReview.enforce)
        #expect(reviewed[0].safety == .safe)
        #expect(reviewed[1].safety == .manual && reviewed[1].action.isManual)
        #expect(reviewed[2].safety == .review)
        #expect(reviewed.map(SpaceReview.enforce) == reviewed)
        let report = SpaceReview.overview(reviewed)
        #expect(report.total == 6144)
        #expect(Set(report.rows.map(\.level)) == [.cache,.check,.protect])
    }
}
