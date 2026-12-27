import Foundation
import Testing
@testable import SysDataMenu

@Suite struct AIToolProbeTests {
    @Test func partitionsAndProtectsHistory() async throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: UUID().uuidString)
        let files = [
            ".claude/projects/p/main.jsonl", ".claude/projects/p/s/subagents/a.jsonl",
            ".claude/projects/p/s/tool-results/t.txt", ".claude/projects/p/memory/note",
            ".codex/sessions/s", ".codex/archived_sessions/s", ".codex/packages/b",
            ".codex/thread_history_1.sqlite", ".codex/logs_2.sqlite-wal", ".codex/generated_images/i",
            ".gemini/antigravity-cli/conversations/c.db", ".gemini/antigravity/brain/task/scratch/a",
            ".gemini/antigravity-cli/brain/a/.system_generated/out", ".gemini/auth.json",
            ".claude/trash/old", ".codex/cache/a", ".gemini/antigravity-cli/brain/a/.tempmediaStorage/movie",
            ".gemini/antigravity-cli/brain/b/.tempmediaStorage/movie",
        ]
        defer { try? FileManager.default.removeItem(at: home) }
        for file in files {
            let url = home.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 8192).write(to: url)
        }
        try FileManager.default.createSymbolicLink(at: home.appending(path: ".claude/cache"),
                                                   withDestinationURL: home.appending(path: ".codex/sessions"))
        let items = await AIToolProbe(home: home).probe()
        #expect(items.count == files.count - 1)
        #expect(Set(items.map(\.id)).count == items.count)
        let total = items.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
        #expect(total == files.reduce(Int64(0)) { $0 + DiskSize.allocatedSync(at: home.appending(path: $1)) })
        let review = items.filter { !$0.action.isManual }
        #expect(review.count == 3)
        #expect(items.allSatisfy { $0.category == .ai && $0.safety != .safe && $0.hiddenWith != nil })
        #expect(items.first { $0.id.hasSuffix("-media") }?.aiParts.count == 2)
        for item in review {
            guard case .trashAI(let paths) = item.action else { Issue.record("Only Trash allowed"); continue }
            #expect(paths.allSatisfy { AIToolProbe.allowsTrash($0, home: home) })
            #expect(ScanModel.goesToTrash([item], deletesReviewItemsImmediately: true, movesSafeToTrash: false))
        }
        for key in ["agents", "sessions", "results", "scratch", "archived", "runtime", "database", "images", "other", "logs"] {
            #expect(items.contains { $0.id.hasSuffix("-" + key) && $0.action.isManual })
        }
        for path in [".claude/cache", ".claude", ".codex/sessions", ".gemini/antigravity/brain/task/scratch"] {
            #expect(!AIToolProbe.allowsTrash(home.appending(path: path), home: home))
        }
    }

    @Test func rejectsOutOfScopeTrash() async {
        await #expect(throws: CocoaError.self) {
            _ = try await Reclaimer.perform(.trashAI([URL(fileURLWithPath: "/nonexistent-ai-test")]))
        }
    }
}
