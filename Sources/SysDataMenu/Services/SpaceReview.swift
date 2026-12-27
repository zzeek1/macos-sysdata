import Foundation
import SQLite3
import Darwin
import CryptoKit

/// An independent, on-demand view. Its totals are never added to the main inventory.
enum SpaceReview {
    enum Level: String, CaseIterable, Codable, Sendable {
        case cache = "可清缓存", check = "需确认", protect = "保护"
    }

    struct Row: Identifiable, Sendable, Codable {
        let path: String
        let group: String
        let project: String
        let bytes: Int64
        let level: Level
        var modified: Date?
        var copies: [String] = []
        var sourceID: String?
        var id: String { sourceID ?? group + "\n" + path }
        var url: URL { URL(fileURLWithPath: path) }
        func matches(search: String, age: Int, minimum: Int64, now: Date = Date()) -> Bool {
            guard bytes >= minimum else { return false }
            if age > 0, (modified?.timeIntervalSince(now) ?? 0) > -Double(age) * 86400 { return false }
            return search.isEmpty || [project, group, path].contains { $0.localizedCaseInsensitiveContains(search) }
                || copies.contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    struct Result: Sendable, Codable {
        var rows: [Row] = []
        var notes: [String] = []
        var scanned: Int = 0
        var total: Int64 { rows.reduce(0) { $0 + $1.bytes } }
        mutating func sort() {
            rows.sort { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
        }
    }

    static func level(_ item: StorageItem) -> Level {
        let id = item.id
        if item.action.isManual || item.safety == .manual || item.category == .other ||
            item.category == .backups || item.category == .vms || item.category == .trash || id == "sys-clt" || id.hasPrefix("docker-volumes") ||
            id.hasPrefix("docker-project-volumes") || id.hasPrefix("app-support-") ||
            id.hasPrefix("app-container-") || id.hasPrefix("app-group-") || id.contains("itfs") ||
            id.hasPrefix("tool-hidden-") || id.hasPrefix("pkg-homebrew-") { return .protect }
        let caches: Set<String> = ["pkg-brew","pkg-npm","pkg-pip","pkg-go","pkg-yarn","pkg-swiftpm","pkg-cargo"]
        if item.safety == .safe && caches.contains(id) { return .cache }
        return .check
    }

    /// Use the same decision for the visible inventory, shortcuts and CLI.
    /// The caller runs this off the main thread, before publishing any rows.
    static func enforce(_ item: StorageItem) -> StorageItem {
        let tier = level(item)
        if tier == .cache || item.action.isManual || (tier == .check && item.safety == .review) { return item }
        let locked = tier == .protect
        let reason = "此项可能包含个人数据、开发环境或备份，已禁止在此应用中清理。"
        return StorageItem(id: item.id, category: item.category, name: item.name,
            detail: locked ? reason : item.detail, sizeBytes: item.sizeBytes,
            safety: locked ? .manual : .review, action: locked ? .manual(reason) : item.action,
            revealURL: item.revealURL, lastModified: item.lastModified,
            alsoClaims: locked ? item.alsoClaims + item.action.paths : item.alsoClaims,
            project: item.project, builtAt: item.builtAt, hiddenWith: item.hiddenWith, aiParts: item.aiParts)
    }

    /// Directory totals are inclusive. Charge each byte to the nearest named
    /// ancestor, so a nested build doesn't count toward both its parent and itself.
    static func code(root: URL = .home("code")) async -> Result {
        guard root.isDirectory, DiskSize.isOnBootVolume(root),
              root.standardizedFileURL.path == root.resolvingSymlinksInPath().path,
              let sizes = await DiskSize.directorySizesWatched(under: root, maxDepth: 12) else {
            return Result(notes: ["代码目录不可用或扫描超时。"])
        }
        let base = DiskSize.realPath(root.path)
        let prefix = base + "/"
        let known: [String:String] = [
            "node_modules":"Node 依赖", "Pods":"Pods 依赖", ".pnpm-store":"pnpm 存储",
            ".git":"Git 历史", ".svn":"SVN 元数据", ".venv":"Python 环境", "venv":"Python 环境",
            ".build":"Swift 构建", ".build-cache":"构建缓存", ".next":"前端构建", ".nuxt":"前端构建",
            ".gradle":"Gradle 缓存", ".turbo":"构建缓存", ".cache":"项目缓存", "__pycache__":"Python 缓存",
            "DerivedData":"Xcode 构建", "build":"构建目录", "dist":"分发目录", "target":"编译目录",
            "out":"项目输出", ".worktrees":"工作树目录", "worktrees":"工作树目录", "wt":"工作树目录"
        ]
        var labels = [base: "根目录文件"]
        var protected = Set<String>()
        var trees = Set<String>()
        for path in sizes.keys where path.hasPrefix(prefix) {
            if Task.isCancelled { return Result(notes: ["已停止扫描"]) }
            let name = String(path[path.index(after: path.lastIndex(of: "/")!)...])
            let parent = String(path.dropLast(name.count + 1))
            let atRoot = parent == base
            let tree = parent.hasSuffix("/wt") || parent.hasSuffix("/.worktrees") || parent.hasSuffix("/worktrees")
            if name == ".git" || name == ".svn" {
                labels[path] = known[name]
                protected.insert(path)
            } else if (tree || atRoot || parent.hasSuffix("/out")) && isWorktree(path) {
                labels[path] = "Git 工作树"
                trees.insert(path)
            } else if tree {
                labels[path] = "工作树目录"
                protected.insert(path)
            } else if let title = known[name] {
                labels[path] = title
            } else if name == "cache" && (parent.hasSuffix("/go") || parent.hasSuffix("/go-shared")) {
                labels[path] = "Go 构建缓存"
            } else if name == "mod" && (parent.hasSuffix("/go") || parent.hasSuffix("/go-shared")) {
                labels[path] = "Go 依赖"
            } else if name == "legacy" || name == "archive" {
                labels[path] = "历史存档"
            } else if atRoot || parent.hasSuffix("/out") || parent.hasSuffix("/_dev") {
                labels[path] = atRoot ? "项目文件" : "项目资料"
            }
        }
        var amounts = labels.mapValues { _ in Int64(0) }
        var locked = Set<String>()
        let boundaries: Set<String> = [".git", ".svn", "node_modules", "Pods", ".pnpm-store", ".venv", "venv", ".build", ".cache", ".gradle", ".next", "DerivedData"]
        var stop: String?
        var parents = [String]()
        // A slash-terminated sort key keeps a/b and a/b/c ahead of a/b-x.
        for path in labels.keys.sorted(by: { $0 + "/" < $1 + "/" }) {
            if let stop, path.hasPrefix(stop) { continue }
            stop = nil
            let leaf = String(path[path.index(after: path.lastIndex(of: "/")!)...])
            if boundaries.contains(leaf) { stop = path + "/" }
            while let parent = parents.last, !path.hasPrefix(parent + "/") { parents.removeLast() }
            let bytes = sizes[path] ?? 0
            if let parent = parents.last {
                if locked.contains(parent) || protected.contains(parent) { locked.insert(path) }
                amounts[parent, default: 0] -= bytes
            }
            if trees.contains(path) || protected.contains(path) || labels[path] == "历史存档" || path.hasSuffix("/out") { locked.insert(path) }
            amounts[path, default: 0] += bytes
            parents.append(path)
        }
        var result = Result(scanned: sizes.count)
        let review: Set<String> = ["Node 依赖","Pods 依赖","Swift 构建","构建缓存","前端构建","Gradle 缓存","项目缓存","Python 缓存","Xcode 构建","Go 构建缓存"]
        for (path, bytes) in amounts where bytes > 0 {
            let title = labels[path]!
            let project = path == base ? "code" : String(path.dropFirst(prefix.count).prefix(while: { $0 != "/" }))
            let level: Level = !locked.contains(path) && review.contains(title) ? .check : .protect
            result.rows.append(Row(path: path, group: title, project: project, bytes: bytes, level: level))
        }
        if result.total != sizes[base, default: 0] { result.notes.append("目录正在变化，请重新扫描。") }
        result.sort()
        return result
    }

    private static func isWorktree(_ path: String) -> Bool {
        var st = stat()
        return lstat(path + "/.git", &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    // Read only project metadata. No messages, prompts or tool outputs are opened.
    private static func codexProjects(home: URL) -> [String:String] {
        let file = home.appending(path: ".codex/state_5.sqlite")
        guard file.exists, file.resolvingSymlinksInPath().path == file.standardizedFileURL.path else { return [:] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else { return [:] }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT id, cwd FROM threads", -1, &statement, nil) == SQLITE_OK else { return [:] }
        var names = [String:String]()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = sqlite3_column_text(statement, 0), let cwd = sqlite3_column_text(statement, 1) else { continue }
            names[String(cString: id)] = URL(fileURLWithPath: String(cString: cwd)).abbreviatedPath
        }
        return names
    }

    static func history(home: URL = .home) -> Result {
        let projects = codexProjects(home: home)
        let roots = [(".claude/projects","Claude"), (".codex/sessions","Codex"), (".codex/archived_sessions","Codex 归档"),
                     (".gemini/antigravity-cli/conversations","Antigravity CLI"),(".gemini/antigravity/conversations","Antigravity")]
        var result = Result()
        for (path, tool) in roots {
            let root = home.appending(path: path)
            guard root.exists, root.standardizedFileURL.path == root.resolvingSymlinksInPath().path else { continue }
            let base = DiskSize.realPath(root.path)
            var errors = 0
            guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                options: [.skipsPackageDescendants], errorHandler: { _, _ in errors += 1; return true }) else { continue }
            for case let u as URL in walk {
                if Task.isCancelled { return Result(notes: ["已停止扫描"]) }
                let name = u.lastPathComponent
                let relative = String(u.path.dropFirst(base.count + 1))
                var project = "未标注项目"
                var group = tool
                if tool == "Claude" {
                    guard name.hasSuffix(".jsonl"), !relative.contains("/tool-results/") else { continue }
                    project = String(relative.split(separator: "/").first ?? "")
                    if relative.contains("/subagents/") { group = "Claude 子 Agent" }
                } else if tool.hasPrefix("Codex") {
                    guard name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") else { continue }
                    let stem = name.split(separator: ".").first ?? ""
                    project = projects[String(stem.suffix(36))] ?? project
                } else if !name.hasSuffix(".db") && !name.hasSuffix(".pb") { continue }
                var st = stat()
                guard lstat(u.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_blocks > 0 else { continue }
                result.rows.append(Row(path: u.path, group: group, project: project,
                    bytes: st.st_blocks * 512, level: .protect,
                    modified: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))))
            }
            if errors > 0 { result.notes.append("\(tool) 有 \(errors) 个位置不可读。") }
        }
        result.scanned = result.rows.count
        result.sort()
        return result
    }
}

extension SpaceReview {
    struct Candidate: Sendable {
        let path: String
        let size: Int64
        let blocks: Int64
        let device: dev_t
        let inode: ino_t
        let time: timespec

        init?(_ path: String) {
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_nlink == 1, st.st_blocks > 0, st.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            self.path = path
            size = st.st_size
            blocks = st.st_blocks * 512
            device = st.st_dev
            inode = st.st_ino
            time = st.st_mtimespec
        }

        func unchanged(_ st: stat) -> Bool {
            st.st_dev == device && st.st_ino == inode && st.st_size == size && st.st_nlink == 1
                && st.st_mtimespec.tv_sec == time.tv_sec && st.st_mtimespec.tv_nsec == time.tv_nsec
        }

        func digest() -> SHA256.Digest? {
            let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, unchanged(st) else { return nil }
            var hash = SHA256()
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            var remaining = size
            while remaining > 0 {
                if Task.isCancelled { return nil }
                let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, min($0.count, Int(remaining))) }
                guard count > 0 else { return nil }
                buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
                remaining -= Int64(count)
            }
            guard fstat(fd, &st) == 0, unchanged(st) else { return nil }
            return hash.finalize()
        }
    }

    static var defaultRoots: [URL] {
        [URL.home("code"), URL.home("coding")].filter { $0.isDirectory } + URL.home.children().filter {
            $0.lastPathComponent.hasSuffix("同步") && $0.isDirectory
        }
    }

    static func duplicates(roots: [URL], minimum: Int64 = 1_000_000) async -> Result {
        let allowed: Set<String> = ["mp4","mov","mkv","avi","m4v","webm","png","jpeg","jpg","gif","webp",
            "tif","tiff","psd","heic","svg","pdf","mp3","wav","m4a","zip","dmg","pkg","tar","gz","7z","rar","apk","ipa"]
        var groups = [Int64:[Candidate]]()
        var seen = Set<String>()
        var result = Result()
        for root in roots {
            if Task.isCancelled { return Result(notes: ["已停止扫描"]) }
            guard root.isDirectory, root.resolvingSymlinksInPath().path == root.standardizedFileURL.path,
                  DiskSize.isOnBootVolume(root) else {
                if root.exists { result.notes.append("已跳过非本机卷或符号链接 \(root.lastPathComponent)。") }
                continue
            }
            // NUL-separated absolute paths. Never invoke a shell or follow links.
            let args = ["-x", DiskSize.realPath(root.path), "(", "-type", "d", "(",
                        "-name", ".*", "-o", "-name", "node_modules", "-o", "-name", "*.app",
                        "-o", "-name", "*.photoslibrary", "-o", "-name", "*.photolibrary",
                        "-o", "-name", "keys", "-o", "-name", "local-private", "-o", "-name", "investment-private",
                        ")", "-prune", ")", "-o", "-type", "f", "-size", "+\(minimum - 1)c", "-print0"]
            guard let list = try? await Shell.run("/usr/bin/find", args, mergeStderr: false, timeout: .seconds(240)) else {
                result.notes.append("\(root.lastPathComponent) 无法枚举。")
                continue
            }
            guard !Task.isCancelled else { return Result(notes: ["已停止扫描"]) }
            if !list.succeeded { result.notes.append("\(root.lastPathComponent) 有目录不可读、已变动或超时，结果不完整。") }
            for name in list.output.split(separator: "\0") {
                guard let suffix = name.split(separator: ".").last, allowed.contains(suffix.lowercased()) else { continue }
                let path = String(name)
                guard let file = Candidate(path), file.size >= minimum,
                      seen.insert("\(file.device)-\(file.inode)").inserted else { continue }
                result.scanned += 1
                groups[file.size, default: []].append(file)
            }
        }
        var skipped = 0
        for files in groups.values where files.count > 1 {
            var matches = [SHA256.Digest:[Candidate]]()
            for file in files {
                if Task.isCancelled { return Result(notes: ["已停止扫描"]) }
                if let key = file.digest() { matches[key, default: []].append(file) } else { skipped += 1 }
            }
            for match in matches.values where match.count > 1 {
                let sorted = match.sorted { $0.blocks == $1.blocks ? $0.path < $1.path : $0.blocks > $1.blocks }
                let first = sorted[0]
                let amount = sorted.dropFirst().reduce(Int64(0)) { $0 + $1.blocks }
                result.rows.append(Row(path: first.path, group: "\(sorted.count) 份",
                    project: URL(fileURLWithPath: first.path).lastPathComponent,
                    bytes: amount, level: .protect, copies: sorted.map(\.path)))
            }
        }
        if skipped > 0 { result.notes.append("跳过 \(skipped) 个变化中或不可读的文件。") }
        result.sort()
        return result
    }

    static func overview(_ items: [StorageItem]) -> Result {
        var result = Result()
        for item in items {
            guard let size = item.sizeBytes, size > 0 else { continue }
            result.rows.append(Row(path: item.revealURL?.path ?? "", group: item.category.title,
                project: item.name, bytes: size, level: level(item), modified: item.lastModified, sourceID: item.id))
        }
        result.sort()
        return result
    }

    static func diagnostic(_ section: String) async {
        let report: Result
        switch section {
        case "overview": report = overview(await ProbeRegistry.inventory())
        case "code": report = await code()
        case "history": report = history()
        case "duplicates": report = await duplicates(roots: defaultRoots)
        default: return
        }
        if let data = try? JSONEncoder().encode(report) { FileHandle.standardOutput.write(data) }
    }
}
