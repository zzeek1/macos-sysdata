import AppKit
import SwiftUI

@MainActor
final class ReviewWindow: NSObject, NSWindowDelegate {
    static let shared = ReviewWindow()
    private var window: NSWindow?

    func open(_ model: ScanModel) {
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 690),
                                 styleMask: [.titled,.closable,.resizable,.miniaturizable], backing: .buffered, defer: false)
            panel.title = "空间排查 · System Data Unpacked AI 2"
            panel.contentView = NSHostingView(rootView: SpaceReviewView(model: model))
            panel.minSize = NSSize(width: 820, height: 560)
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.center()
            window = panel
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { window = nil }
}

struct SpaceReviewView: View {
    enum Page: String, CaseIterable, Sendable {
        case disk = "全盘建议", code = "代码目录", ai = "AI 历史", duplicates = "重复文件"
        var hint: String {
            switch self {
            case .disk: "按主扫描中可见的项目汇总。点分类筛选，点右侧箭头回主窗口核对。各页占用有重叠，不能相加。"
            case .code: "扫描 ~/code，识别至第 12 层。各项已扣除单列的子目录。工作树、存档及 out 内文件仅供查看。"
            case .ai: "按文件修改时间和磁盘占用筛选。只读取文件属性和项目路径，历史记录请在原工具中管理。"
            case .duplicates: "按文件大小和完整 SHA-256 比对，排除硬链接。每组扣除一份，APFS 共享块可能使实际释放量更低。"
            }
        }
    }

    typealias Row = SpaceReview.Row
    typealias Level = SpaceReview.Level
    let model: ScanModel
    @State private var page = Page.disk
    @State private var reports = [Page:SpaceReview.Result]()
    @State private var tasks = [Page:Task<Void,Never>]()
    @State private var query = ""
    @State private var age = 0
    @State private var minimum: Int64 = 0
    @State private var group = ""
    @State private var level: Level?
    @State private var shown = 100
    @State private var extraRoots: [URL] = []
    @State private var expanded = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Picker("分类", selection: $page) {
                    ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 490)
                Spacer()
                Text("磁盘可用 \(model.freeBytes.byteString)").monospacedDigit().foregroundStyle(.secondary)
                if page != .disk || !model.isScanning {
                    Button {
                        start(page)
                    } label: {
                        Label(reports[page] == nil && page != .disk ? "开始扫描" : "重新扫描", systemImage: "arrow.clockwise")
                    }.disabled(tasks[page] != nil)
                }
            }
            Text(page.hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if page == .duplicates { rootsPicker }
            if page == .code {
                HStack {
                    Text("快捷筛选").foregroundStyle(.secondary)
                    ForEach(["/out/wt/", "node_modules", "/.git", "legacy", "go-shared/cache"], id: \.self) { key in
                        Button(key) { group = ""; level = nil; minimum = 0; query = key }
                    }
                }.controlSize(.small)
            }
            if tasks[page] != nil || (page == .disk && model.isScanning) {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(page == .duplicates ? "正在查找同大小文件并比对内容，可切换到其他页…" : "正在统计磁盘占用…")
                    if page != .disk { Button("停止") { tasks.removeValue(forKey: page)?.cancel() } }
                }
            }
            if page == .disk {
                results(SpaceReview.overview(model.visibleItems))
            } else if let report = reports[page] {
                results(report)
            } else {
                Spacer()
                if tasks[page] == nil {
                    ContentUnavailableView {
                        Label(page.rawValue, systemImage: "doc.on.doc")
                    } description: {
                        Text("扫描只在本机进行，未选择的外部目录不会加入比对。")
                    } actions: {
                        Button("开始扫描") { start(page) }.buttonStyle(.borderedProminent)
                    }
                }
                Spacer()
            }
        }
        .padding(20)
        .frame(minWidth: 790, minHeight: 510, alignment: .topLeading)
        .onDisappear { for task in tasks.values { task.cancel() } }
        .onChange(of: page) { _, next in
            query = ""
            age = 0
            minimum = 0
            level = nil
            group = ""
            shown = 100
            if next != .disk && next != .duplicates && reports[next] == nil && tasks[next] == nil { start(next) }
        }
    }

    private var rootsPicker: some View {
        HStack {
            let roots = SpaceReview.defaultRoots + extraRoots
            Text("≥ 1 MB · 视频、图片、音频、PDF、压缩包和安装包")
            Spacer()
            Menu("\(roots.count) 个目录") {
                ForEach(roots, id: \.path) { root in
                    Button(root.abbreviatedPath) { reveal(root) }
                }
                if !extraRoots.isEmpty {
                    Button("移除自选目录") { extraRoots = []; reports[.duplicates] = nil }
                }
            }.fixedSize()
            Button("添加目录…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = true
                if panel.runModal() == .OK {
                    for url in panel.urls where !roots.contains(where: { $0.path == url.path }) {
                        extraRoots.append(url)
                    }
                    reports[.duplicates] = nil
                }
            }
        }.font(.callout).disabled(tasks[.duplicates] != nil)
    }

    private func start(_ section: Page) {
        if section == .disk { Task { await model.scan() }; return }
        guard tasks[section] == nil else { return }
        let roots = section == .duplicates ? SpaceReview.defaultRoots + extraRoots : []
        reports[section] = nil
        tasks[section] = Task {
            let work = Task.detached(priority: .utility) {
                switch section {
                case .code: return await SpaceReview.code()
                case .ai: return SpaceReview.history()
                case .duplicates: return await SpaceReview.duplicates(roots: roots)
                default: return SpaceReview.Result()
                }
            }
            let report = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            reports[section] = report
            tasks[section] = nil
        }
    }

    @ViewBuilder private func results(_ report: SpaceReview.Result) -> some View {
        let all = report.rows
        let groups = Dictionary(grouping: all, by: \.group)
        let filtered = all.filter { row in
            (group.isEmpty || group == row.group) && (level == nil || row.level == level)
                && row.matches(search: query, age: age, minimum: minimum)
        }
        let sum = filtered.reduce(Int64(0)) { $0 + $1.bytes }
        if page == .disk || page == .code {
            HStack(spacing: 12) {
                ForEach(Level.allCases, id: \.self) { tier in
                    let bytes = all.filter { $0.level == tier }.reduce(Int64(0)) { $0 + $1.bytes }
                    Button { level = level == tier ? nil : tier } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(tier.rawValue, systemImage: icon(tier)).font(.callout.weight(.medium))
                                .foregroundStyle(tint(tier))
                            Text(bytes.byteString).font(.title2.weight(.semibold)).monospacedDigit()
                            ProgressView(value: Double(bytes), total: Double(max(1,report.total))).tint(tint(tier))
                        }
                        .padding(12)
                        .background(tint(tier).opacity(level == tier ? 0.17 : 0.06), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(tint(tier).opacity(level == tier ? 0.9 : 0.15)))
                    }.buttonStyle(.plain)
                }
            }
        }
        HStack {
            TextField("搜索项目、类型或路径", text: $query).textFieldStyle(.roundedBorder)
            Picker("类型", selection: $group) {
                Text("全部类型").tag("")
                ForEach(groups.keys.sorted(), id: \.self) { key in
                    let size = groups[key, default: []].reduce(Int64(0)) { $0 + $1.bytes }
                    Text("\(key) · \(size.byteString)").tag(key)
                }
            }.labelsHidden().frame(width: 196)
            if page == .ai {
                Picker("时间", selection: $age) {
                    Text("全部时间").tag(0)
                    ForEach([7, 30, 90, 180], id: \.self) { Text("\($0) 天前").tag($0) }
                }.labelsHidden().frame(width: 114)
            }
            Picker("占用", selection: $minimum) {
                Text("全部大小").tag(Int64(0))
                ForEach([1, 10, 100, 500, 1000], id: \.self) { n in
                    Text("≥ \(n) MB").tag(Int64(n) * 1_000_000)
                }
            }.labelsHidden().frame(width: 116)
            Button("重置") { group = ""; level = nil; minimum = 0; age = 0; query = ""; shown = 100 }
        }
        if !report.notes.isEmpty { Text(report.notes.joined(separator: " ")).font(.caption).foregroundStyle(.orange) }
        HStack {
            Text(page == .duplicates ? "已检查 \(report.scanned) 个文件 · 匹配 \(filtered.count) 组" : "已列出 \(filtered.count) / \(all.count) 项")
            Spacer()
            Text(page == .duplicates ? "多余副本占用上限 \(sum.byteString)" : "筛选占用 \(sum.byteString)")
                .monospacedDigit().fontWeight(.medium)
        }.font(.callout).foregroundStyle(.secondary)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(filtered.prefix(shown)) { item in
                    line(item)
                    Divider()
                }
                if filtered.isEmpty { Text("没有匹配的项目").foregroundStyle(.secondary).padding() }
                if filtered.count > shown {
                    Button("再显示 100 项") { shown += 100 }.padding()
                }
            }
        }.id("\(page.rawValue)-\(group)-\(minimum)-\(age)-\(level?.rawValue ?? "")-\(query)")
    }

    @ViewBuilder private func line(_ row: Row) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon(row.level)).foregroundStyle(tint(row.level)).frame(width: 20)
                .help(row.level.rawValue)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(row.group) · \(row.project)").fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if !row.path.isEmpty {
                    Text(row.url.abbreviatedPath).lineLimit(1).truncationMode(.middle)
                        .font(.caption).foregroundStyle(.secondary).help(row.path)
                }
            }
            Spacer()
            if page == .ai, let date = row.modified {
                Text(date, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary)
            }
            Text(row.bytes.byteString).monospacedDigit().frame(minWidth: 82, alignment: .trailing)
            if let id = row.sourceID {
                Button {
                    if let item = model.visibleItems.first(where: { $0.id == id }) {
                        model.filterText = item.name
                        model.showsOnlyShrinkable = false
                        model.collapsedCategories.remove(item.category)
                        MainWindow.shared.show()
                    }
                } label: { Image(systemName: "arrow.up.right.square") }
                    .help("在主窗口核对").buttonStyle(.borderless)
            }
            if !row.copies.isEmpty {
                Button(expanded.contains(row.id) ? "收起" : "查看副本") {
                    if expanded.contains(row.id) { expanded.remove(row.id) } else { expanded.insert(row.id) }
                }
            } else if !row.path.isEmpty {
                Button { reveal(row.url) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("在访达中显示")
            }
        }.padding(.vertical, 9).padding(.horizontal, 6)
        if expanded.contains(row.id) {
            ForEach(row.copies, id: \.self) { path in
                let url = URL(fileURLWithPath: path)
                Button { reveal(url) } label: {
                    Label(url.abbreviatedPath, systemImage: "folder").lineLimit(2).truncationMode(.middle)
                }.buttonStyle(.link).padding(.leading, 36).padding(.bottom, 6).help(path)
            }
        }
    }

    private func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    private func tint(_ tier: Level) -> Color {
        switch tier { case .cache: .green; case .check: .orange; case .protect: .blue }
    }
    private func icon(_ tier: Level) -> String {
        switch tier { case .cache: "arrow.triangle.2.circlepath"; case .check: "eye"; case .protect: "lock" }
    }
}
