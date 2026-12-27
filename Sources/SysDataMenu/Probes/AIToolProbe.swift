import Foundation

/// Split the three tool roots at known boundaries only. An unknown child
/// always belongs to its read-only parent, never to a cleanup rule.
struct AIToolProbe: StorageProbe {
    var home: URL = .home

    enum Group: String, CaseIterable {
        case sessions, archived, agents, results, database, runtime, images
        case media, scratch, work, cache, trash, logs, other

        var title: String {
            switch self {
            case .sessions: L("Conversation history")
            case .archived: L("Archived conversations")
            case .agents: L("Subagent history")
            case .results: L("Tool results")
            case .database: L("History database")
            case .runtime: L("Runtime packages")
            case .images: L("Generated images")
            case .media: L("Temporary media")
            case .scratch: L("Working drafts")
            case .work: L("Task files")
            case .cache: L("Tool cache")
            case .trash: L("Internal trash")
            case .logs: L("Execution logs")
            case .other: L("Settings and other data")
            }
        }

        var review: Bool { self == .cache || self == .trash || self == .media }

        var detail: String {
            switch self {
            case .media: L("Check for attachments still in use. Move to Trash only.")
            case .trash: L("Check for files you still need. Move to macOS Trash only.")
            case .cache: L("Quit the tool first. Move to Trash only.")
            case .runtime: L("Required to run the tool. Manage in the original app.")
            case .work, .scratch, .images: L("May contain original files or drafts. View only.")
            case .other: L("May include settings, sign-in data and memory. View only.")
            default: L("May be needed to resume a task. View only.")
            }
        }
    }

    struct Part: Equatable, Sendable {
        let url: URL
        let bytes: Int64
    }

    private struct Bucket {
        var bytes: Int64 = 0
        var parts: [Part] = []
        mutating func add(_ url: URL, _ size: Int64) {
            guard size > 0 else { return }
            bytes += size
            parts.append(Part(url: url, bytes: size))
        }
    }

    private struct Tool {
        let path: String
        let name: String
        let rules: [String: Group]
        var root: String { String(path.split(separator: "/")[0]) }
    }

    private static let gravity: [String: Group] = [
        "conversations": .sessions, "brain": .work, "brain/*/scratch": .scratch,
        "brain/*/.tempmediaStorage": .media, "brain/*/.system_generated": .results,
        "log": .logs, "cache": .cache,
    ]
    private static let tools = [
        Tool(path: ".claude", name: "Claude", rules: [
            "projects/*/*.jsonl": .sessions, "projects/*/*/subagents": .agents,
            "projects/*/*/tool-results": .results, "trash": .trash, "cache": .cache, "debug": .logs,
        ]),
        Tool(path: ".codex", name: "Codex", rules: [
            "sessions": .sessions, "archived_sessions": .archived, "packages": .runtime,
            "generated_images": .images, "cache": .cache, "log": .logs,
        ]),
        Tool(path: ".gemini/antigravity-cli", name: "Antigravity CLI", rules: gravity),
        Tool(path: ".gemini/antigravity", name: "Antigravity", rules: gravity),
        Tool(path: ".gemini", name: "Gemini", rules: ["tmp": .work, "cache": .cache]),
    ]

    /// Match whole components. Only descend into paths that have deeper rules.
    private static func matches(_ pattern: String, _ path: [String], prefix: Bool = false) -> Bool {
        let parts = pattern.split(separator: "/")
        guard prefix ? parts.count > path.count : parts.count == path.count else { return false }
        return zip(parts, path).allSatisfy { key, value in
            key == "*" || key == value || (key == "*.jsonl" && value.hasSuffix(".jsonl"))
        }
    }

    static func allowsTrash(_ url: URL, home: URL = .home) -> Bool {
        let base = home.standardizedFileURL.path + "/"
        // Foundation returns /private/var for enumerated children of /var.
        // Normalize that alias, but never accept a symlink or traversal component.
        let canonical = url.standardizedFileURL.path
        guard !url.pathComponents.contains(".."), canonical.hasPrefix(base),
              url.resolvingSymlinksInPath().path == canonical, url.isDirectory else { return false }
        let path = canonical.dropFirst(base.count).split(separator: "/").map(String.init)
        return tools.contains { tool in
            tool.rules.contains { key, group in
                group.review && matches(tool.path + "/" + key, path)
            }
        }
    }

    func probe() async -> [StorageItem] {
        await DiskSize.watched { progress in
            Self.tools.flatMap { scan($0, progress: progress) }
        } ?? []
    }

    private func scan(_ tool: Tool, progress: DiskSize.WalkProgress) -> [StorageItem] {
        let root = home.appending(path: tool.path)
        guard root.isDirectory, root.resolvingSymlinksInPath().path == root.standardizedFileURL.path else { return [] }
        var buckets: [Group: Bucket] = [:]
        func visit(_ folder: URL, _ path: [String], _ fallback: Group) {
            for entry in folder.children(includeHidden: true) {
                guard !progress.isAbandoned else { return }
                progress.advance()
                let name = entry.lastPathComponent
                if tool.path == ".gemini", path.isEmpty, ["antigravity", "antigravity-cli"].contains(name) { continue }
                guard let info = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]),
                      info.isSymbolicLink == false, info.isDirectory == true || info.isRegularFile == true else { continue }
                let relative = path + [name]
                var group = tool.rules.first { Self.matches($0.key, relative) }?.value ?? fallback
                if tool.path == ".codex", path.isEmpty, name.contains(".sqlite") {
                    group = name.hasPrefix("logs_") ? .logs : .database
                }
                if info.isDirectory == true, tool.rules.keys.contains(where: { Self.matches($0, relative, prefix: true) }) {
                    visit(entry, relative, group)
                    continue
                }
                if group.review && !Self.allowsTrash(entry, home: home) { group = .other }
                let size = DiskSize.measureSync(at: entry, progress: progress).bytes
                buckets[group, default: Bucket()].add(entry, size)
            }
        }
        visit(root, [], .other)
        return Group.allCases.compactMap { group in
            guard let bucket = buckets[group], bucket.bytes > 0 else { return nil }
            let parts = bucket.parts.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.url.path < $1.url.path }
            let title = group == .results && tool.path.hasPrefix(".gemini/") ? L("System-generated files") : group.title
            let action: ReclaimAction = group.review ? .trashAI(parts.map(\.url)) : .manual(group.detail)
            return StorageItem(
                id: "ai-tool-\(tool.path)-\(group.rawValue)", category: .ai,
                name: "\(tool.name) · \(title)", detail: group.detail, sizeBytes: bucket.bytes,
                safety: group.review ? .review : .manual, action: action,
                revealURL: parts.count == 1 ? parts[0].url : root,
                alsoClaims: [home.appending(path: tool.root)], hiddenWith: "tool-\(tool.root)",
                aiParts: parts.count > 1 ? Array(parts.prefix(5)) : []
            )
        }
    }
}
