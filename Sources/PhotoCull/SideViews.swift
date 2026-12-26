import SwiftUI
import AppKit
import PhotoCullCore

// MARK: - 侧栏

struct SidebarView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var confirmDeleteRejects = false

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $store.selectedFolder) {
                Text("全部文件夹（\(store.photos.count)）")
                    .tag(String?.none)
                    .contextMenu {
                        Button("重新扫描") { Task { await store.rescan() } }
                    }
                ForEach(store.folders, id: \.self) { folder in
                    HStack(spacing: 6) {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text((folder as NSString).lastPathComponent)
                            .lineLimit(1)
                        Spacer()
                        Text("\(count(of: folder))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .tag(Optional(folder))
                    .help(folder)
                    .contextMenu {
                        Button("从列表移除") { store.removeFolder(folder) }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("筛选").font(.headline)
                        Spacer()
                        Button {
                            store.statusFilter = .all
                            store.dateFilter = .all
                        } label: {
                            Text("重置").font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                    }

                    Picker("状态", selection: $store.statusFilter) {
                        ForEach(StatusFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()

                    Picker("日期", selection: $store.dateFilter) {
                        ForEach(DateFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()

                    if store.dateFilter == .custom {
                        HStack(spacing: 6) {
                            DatePicker("从", selection: $store.customFrom, displayedComponents: .date)
                                .labelsHidden()
                            Text("–")
                            DatePicker("至", selection: $store.customTo, displayedComponents: .date)
                                .labelsHidden()
                        }
                        .controlSize(.small)
                    }

                    Toggle("包含子文件夹", isOn: $store.includeSubfolders)
                        .font(.callout)

                    Divider()

                    let c = store.counts
                    VStack(alignment: .leading, spacing: 3) {
                        Text("共 \(c.total) 张").font(.callout)
                        Text("已选 \(c.picks) · 拒绝 \(c.rejects) · 已评分 \(c.rated)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if c.rejects > 0 {
                        Button(role: .destructive) {
                            confirmDeleteRejects = true
                        } label: {
                            Label("删除全部拒绝项（\(c.rejects)）", systemImage: "trash")
                        }
                        .font(.callout)
                        .buttonStyle(.bordered)
                    }
                }
                .padding(10)
            }
        }
        .confirmationDialog(
            "删除全部拒绝项",
            isPresented: $confirmDeleteRejects,
            titleVisibility: .visible
        ) {
            Button("移入废纸篓（可撤销）", role: .destructive) { store.deleteAllRejected() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将把 \(store.counts.rejects) 张标记为「拒绝」的照片移入废纸篓。")
        }
    }

    private func count(of folder: String) -> Int {
        store.photos.filter { $0.folder == folder }.count
    }
}

// MARK: - 顶栏

struct ToolbarView: View {
    @EnvironmentObject var store: LibraryStore

    var body: some View {
        HStack(spacing: 10) {
            Button {
                openFolderPanel { urls in
                    store.addFolders(urls: urls)
                }
            } label: {
                Label("添加文件夹", systemImage: "folder.badge.plus")
            }
            .help("添加一个或多个照片文件夹（⌘O）")

            Button {
                Task { await store.rescan() }
            } label: {
                Label("重新扫描", systemImage: "arrow.clockwise")
            }
            .help("重新扫描已添加的文件夹")

            Button {
                store.promptExportFolder()
            } label: {
                Label("导出筛选", systemImage: "square.and.arrow.down")
            }
            .help("把当前筛选出的照片复制到指定文件夹（⌘E）")
            .disabled(store.filteredPhotos.isEmpty || store.isExporting)

            if store.isExporting, let p = store.exportProgress {
                ProgressView(value: p)
                    .progressViewStyle(.linear)
                    .frame(width: 110)
                Text("\(Int((p * 100).rounded()))%")
                    .font(.caption)
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
                    .foregroundStyle(.secondary)
            }

            Divider().frame(height: 18)

            Picker("", selection: $store.viewMode) {
                Image(systemName: "square.grid.2x2").tag(ViewMode.grid)
                Image(systemName: "rectangle.fill").tag(ViewMode.single)
            }
            .pickerStyle(.segmented)
            .frame(width: 100)
            .labelsHidden()
            .help("切换网格 / 单张视图（G 或 空格）")

            Picker("排序", selection: $store.sort) {
                ForEach(SortOrder.allCases) { s in
                    Text(s.rawValue).tag(s)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 120)

            Spacer()

            Button {
                store.showHelp = true
            } label: {
                Image(systemName: "keyboard")
            }
            .help("快捷键与使用说明（⌘/）")

            Button {
                store.showSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .help("设置（⌘,）")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func openFolderPanel(onPick: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择一个或多个照片文件夹（支持 RAW 与 JPEG 等）"
        panel.prompt = "添加"
        if panel.runModal() == .OK {
            onPick(panel.urls)
        }
    }
}

// MARK: - 状态栏

struct StatusBarView: View {
    @EnvironmentObject var store: LibraryStore

    var body: some View {
        HStack(spacing: 10) {
            if store.multiSelection.count > 1 {
                Text("选中 \(store.multiSelection.count) 张")
                    .font(.caption).fontWeight(.semibold)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.22), in: Capsule())
                Text("P/U/X · 1-5 · 6-9 · Delete 作用于全部选中")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let item = store.currentItem {
                Text(item.fileName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                if item.flag != .none {
                    Text(item.flag.symbol)
                        .fontWeight(.bold)
                        .foregroundStyle(item.flag.tint)
                }
                if item.stars > 0 {
                    Text(String(repeating: "★", count: item.stars))
                        .foregroundStyle(.yellow)
                }
                if item.label != .none {
                    Circle().fill(item.label.color).frame(width: 8, height: 8)
                    Text(item.label.displayName).font(.caption)
                }
                Text(item.date.formatted(date: .numeric, time: .omitted))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(item.path)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.path)
            } else {
                Text("← / → 或 J / K 切换 · P 已选 · U 取消 · X 拒绝 · 1-5 星级 · 6-9 色标 · Delete 废纸篓 · ⌘Z 撤销")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(minHeight: 28)
    }
}

// MARK: - 设置

struct SettingsView: View {
    @EnvironmentObject var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置").font(.title2).bold()
            Form {
                Toggle("JPEG 将评分/色标内嵌写入文件（Lightroom 同款）", isOn: $store.embedJpegXmp)
                    .help("关闭后，JPEG 与 RAW 一样改为生成同名 .xmp 旁挂文件")
                Toggle("导出时附带 .xmp 评分元数据", isOn: $store.exportIncludeXMP)
                    .help("关闭后导出只复制照片文件本身；开启时 RAW 等照片会带一份同名 .xmp（Lightroom 星级/色标）")
                Toggle("打标（P/X）后自动前进到下一张", isOn: $store.autoAdvance)
                    .help("关闭后打标停留在当前照片；多选批量打标时不前进")
                Toggle("评分 ≥3 星自动标记已选（P）", isOn: $store.autoPickOnStars)
                    .help("打 3-5 星时自动置已选旗标（覆盖拒绝）；降星/清星不会自动取消已选")
            }
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 4) {
                Text("Lightroom 兼容说明").font(.headline)
                Text("• 星级写入 xmp:Rating（1-5 星；拒绝为 -1）\n• 色标写入 xmp:Label（Red/Yellow/Green/Blue/Purple）\n• RAW/HEIC 等生成同名 .xmp 旁挂文件，JPEG 内嵌 XMP\n• 「已选」旗标与 Lightroom 一样保存在应用目录中，不写入 XMP")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                Text("应用数据位置：~/Library/Application Support/PhotoCull")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

// MARK: - 快捷键与使用说明

struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("快捷键与使用说明").font(.title2).bold()
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    section("导航与视图", [
                        ("← / → 或 J / K", "上一张 / 下一张"),
                        ("↑ / ↓", "网格内按整行移动选择"),
                        ("空格 或 G", "网格 ↔ 单张切换"),
                        ("双击缩略图", "进入该照片的单张视图"),
                        ("L", "沉浸选片：隐藏侧栏 / 工具栏 / 状态栏"),
                        ("Esc", "层级返回：退沉浸 → 清多选 → 放大回整图 → 回网格"),
                    ])
                    section("打标（单选或多选批量）", [
                        ("P / U / X", "标记已选 / 取消标记 / 标记拒绝"),
                        ("1 – 5 / 0", "设置星级 / 清除星级（≥3 星默认自动已选）"),
                        ("6 / 7 / 8 / 9", "色标 红 / 黄 / 绿 / 蓝（再按取消）"),
                        ("自动前进", "P/X 后自动跳下一张，设置中可关"),
                    ])
                    section("多选", [
                        ("点选 / ⌘点选 / Shift点选", "单选 / 加选减选 / 连选一段"),
                        ("⌘A / Esc", "全选当前筛选 / 清除多选"),
                        ("批量操作", "P/U/X、星级、色标、Delete 作用于全部选中"),
                        ("⌘Z", "撤销上一步：整批打标 / 整批删除一步恢复"),
                    ])
                    section("单张缩放", [
                        ("⌘+ / -", "放大 / 缩小，焦点跟随鼠标位置"),
                        ("⌘0 / ⌘1", "适应窗口 / 100% 像素"),
                        ("双击 / 捏合", "适应 ↔ 100% / 触控板捏合缩放"),
                        ("拖拽 / ⌘拖拽", "放大后平移 / 选框放大到框内区域（LR 同款）"),
                    ])
                    section("删除与文件", [
                        ("Delete / Shift+Delete", "移入废纸篓（可撤销）/ 永久删除（弹窗确认）"),
                        ("⌘O / 拖文件夹入窗口", "添加文件夹（拖入文件则添加其所在目录）"),
                        ("⌘R / ⌘E", "重新扫描 / 导出当前筛选（自动附带 .xmp）"),
                        ("⌘C", "复制当前照片预览图到剪贴板（TIFF + PNG）"),
                        ("⌘, / ⌘/", "设置 / 本说明"),
                    ])
                    VStack(alignment: .leading, spacing: 6) {
                        Text("说明").font(.headline)
                        Text("• 已选旗标只存本应用数据库；星级 / 色标 / 拒绝写入 XMP：JPEG 内嵌、RAW 旁挂 filename.xmp（基础标准），Lightroom 导入即读取。\n• 已在 Lightroom 目录中的照片：选中后「元数据 → 从文件读取元数据」同步评分。\n• 单张画质两段式：内嵌预览秒开，后台完整解码约 1.3s 换入清晰版；放大按需重解码并缓存。\n• 侧栏可按状态 / 日期 / 文件夹筛选，「删除全部拒绝项」一键清理废片。\n• 删除照片会连同旁挂 .xmp 一起处理，撤销时一起恢复。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineSpacing(3)
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 660, height: 640)
    }

    private func section(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(rows, id: \.0) { row in
                HStack(alignment: .top, spacing: 10) {
                    Text(row.0)
                        .font(.system(.callout, design: .monospaced))
                        .fontWeight(.medium)
                        .frame(width: 190, alignment: .leading)
                        .padding(.vertical, 2)
                        .padding(.horizontal, 6)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    Text(row.1)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

// MARK: - 提示

struct ToastView: View {
    @EnvironmentObject var store: LibraryStore

    var body: some View {
        Group {
            if let t = store.toast {
                Text(t)
                    .font(.callout)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 16)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 3)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: store.toast) { _, newValue in
            if newValue != nil {
                Task {
                    try? await Task.sleep(for: .seconds(2.6))
                    store.toast = nil
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: store.toast)
    }
}
