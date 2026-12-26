import Foundation
import SwiftUI
import AppKit
import PhotoCullCore

enum StatusFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case picks = "已选"
    case rejects = "拒绝"
    case rated = "已评分"
    case unrated = "未评分"
    case labeled = "有色标"
    var id: String { rawValue }
}

enum DateFilter: String, CaseIterable, Identifiable {
    case all = "全部日期"
    case today = "今天"
    case yesterday = "昨天"
    case last7 = "近7天"
    case last30 = "近30天"
    case thisMonth = "本月"
    case custom = "自定义"
    var id: String { rawValue }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case dateDesc = "时间新→旧"
    case dateAsc = "时间旧→新"
    case nameAsc = "名称 A→Z"
    case nameDesc = "名称 Z→A"
    var id: String { rawValue }
}

enum ViewMode {
    case grid, single
}

enum UndoAction {
    case metadata(changes: [(new: PhotoItem, old: PhotoItem)])
    case trash(items: [(item: PhotoItem, trashURL: URL, sidecar: URL?)])
}

private enum Keys {
    static let folders = "folders"
    static let sub = "includeSubfolders"
    static let embed = "embedJpegXmp"
    static let exportXMP = "exportIncludeXMP"
    static let autoAdvance = "autoAdvance"
    static let autoPickOnStars = "autoPickOnStars"
}

@MainActor
final class LibraryStore: ObservableObject {
    @Published var folders: [String] = [] {
        didSet { UserDefaults.standard.set(folders, forKey: Keys.folders) }
    }
    @Published var photos: [PhotoItem] = [] {
        didSet { rebuildFiltered() }
    }
    @Published var selectedFolder: String? {
        didSet { rebuildFiltered() }
    }
    @Published var statusFilter: StatusFilter = .all {
        didSet { rebuildFiltered() }
    }
    @Published var dateFilter: DateFilter = .all {
        didSet { rebuildFiltered() }
    }
    @Published var customFrom: Date = Calendar.current.startOfDay(for: Date()) {
        didSet { rebuildFiltered() }
    }
    @Published var customTo: Date = Date() {
        didSet { rebuildFiltered() }
    }
    @Published var includeSubfolders: Bool = UserDefaults.standard.object(forKey: Keys.sub) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(includeSubfolders, forKey: Keys.sub)
            Task { await rescan() }
        }
    }
    @Published var embedJpegXmp: Bool = UserDefaults.standard.object(forKey: Keys.embed) as? Bool ?? true {
        didSet { UserDefaults.standard.set(embedJpegXmp, forKey: Keys.embed) }
    }
    /// 导出时是否附带 .xmp 评分元数据
    @Published var exportIncludeXMP: Bool = UserDefaults.standard.object(forKey: Keys.exportXMP) as? Bool ?? true {
        didSet { UserDefaults.standard.set(exportIncludeXMP, forKey: Keys.exportXMP) }
    }
    @Published var sort: SortOrder = .dateDesc {
        didSet { rebuildFiltered() }
    }
    /// 多选集合（>1 张时生效；单选中为空，用 selection 表示）
    @Published var multiSelection: Set<String> = []
    private var selectionAnchor: String?
    /// 打标（P/X）后自动前进到下一张
    @Published var autoAdvance: Bool = UserDefaults.standard.object(forKey: Keys.autoAdvance) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoAdvance, forKey: Keys.autoAdvance) }
    }
    /// 评分 ≥3 星自动标记已选（P）；降星/清星不自动取消
    @Published var autoPickOnStars: Bool = UserDefaults.standard.object(forKey: Keys.autoPickOnStars) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoPickOnStars, forKey: Keys.autoPickOnStars) }
    }
    /// 沉浸选片：隐藏侧栏/工具栏/状态栏（L 切换，Esc 退出）
    @Published var chromeHidden = false
    /// 网格当前列数（由 GridView 几何尺寸写入，供 ↑/↓ 整行移动）
    var gridColumns: Int = 8
    /// 网格可见时最后一次的选中项：回网格时若单张里换过照片才居中定位，否则保留原滚动位置
    var gridLastSelection: String?
    /// 选框缩放自行设置 pan 时，跳过光标锚点补偿
    var suppressZoomAnchor = false
    /// 缓存的筛选/排序结果：只在数据或筛选条件变化时重算一次，
    /// 而不是每次视图求值/每次按键都全量 filter+sort
    @Published private(set) var filteredPhotos: [PhotoItem] = []
    @Published private(set) var counts: (total: Int, picks: Int, rejects: Int, rated: Int) = (0, 0, 0, 0)
    @Published var viewMode: ViewMode = .grid
    @Published var selection: String?
    @Published var isScanning = false
    @Published var errorMessage: String?
    @Published var toast: String?
    @Published var showSettings = false
    @Published var showHelp = false
    @Published var pendingHardDelete: [PhotoItem] = []
    @Published var isExporting = false

    private let dbURL: URL
    private var undoStack: [UndoAction] = []
    private var saveTask: Task<Void, Never>?
    /// XMP 写盘串行队列：连按时保证同一文件的写入顺序，避免并发互相覆盖
    private let xmpQueue = DispatchQueue(label: "photocull.xmp.write")

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("PhotoCull", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dbURL = dir.appendingPathComponent("library.json")
        // 退出时把防抖窗口内未落盘的改动同步写掉
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveTask?.cancel()
                if let d = try? JSONEncoder().encode(self.photos) {
                    try? d.write(to: self.dbURL, options: .atomic)
                }
            }
        }
        loadDB()
        if let fs = UserDefaults.standard.stringArray(forKey: Keys.folders) {
            folders = fs
        }
        if !folders.isEmpty {
            Task { await rescan() }
        }
    }

    // MARK: - 过滤与排序

    /// 数据/筛选条件变化时重算一次缓存结果，并保证选中项仍在结果内
    private func rebuildFiltered() {
        var arr = photos
        if let f = selectedFolder {
            arr = arr.filter { $0.folder == f }
        }
        switch statusFilter {
        case .all: break
        case .picks: arr = arr.filter { $0.flag == .pick }
        case .rejects: arr = arr.filter { $0.flag == .reject }
        case .rated: arr = arr.filter { $0.stars > 0 }
        case .unrated: arr = arr.filter { $0.stars == 0 }
        case .labeled: arr = arr.filter { $0.label != .none }
        }
        let cal = Calendar.current
        switch dateFilter {
        case .all: break
        case .today: arr = arr.filter { cal.isDateInToday($0.date) }
        case .yesterday: arr = arr.filter { cal.isDateInYesterday($0.date) }
        case .last7:
            if let d = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: Date())) {
                arr = arr.filter { $0.date >= d }
            }
        case .last30:
            if let d = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: Date())) {
                arr = arr.filter { $0.date >= d }
            }
        case .thisMonth:
            arr = arr.filter { cal.isDate($0.date, equalTo: Date(), toGranularity: .month) }
        case .custom:
            let from = cal.startOfDay(for: customFrom)
            let to = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: customTo)) ?? .distantFuture
            arr = arr.filter { $0.date >= from && $0.date < to }
        }
        switch sort {
        case .dateDesc: arr.sort { $0.date > $1.date }
        case .dateAsc: arr.sort { $0.date < $1.date }
        case .nameAsc: arr.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
        case .nameDesc: arr.sort { $0.fileName.localizedStandardCompare($1.fileName) == .orderedDescending }
        }
        filteredPhotos = arr
        var picks = 0, rejects = 0, rated = 0
        for p in photos {
            if p.flag == .pick { picks += 1 }
            if p.flag == .reject { rejects += 1 }
            if p.stars > 0 { rated += 1 }
        }
        counts = (photos.count, picks, rejects, rated)
        // 多选只保留当前筛选内可见的；收敛到 ≤1 张时退回单选
        if !multiSelection.isEmpty {
            multiSelection.formIntersection(Set(arr.map { $0.path }))
            if multiSelection.count <= 1 {
                if let one = multiSelection.first { selection = one }
                multiSelection = []
            }
        }
        if let sel = selection, !arr.contains(where: { $0.path == sel }) {
            selection = arr.first?.path
        }
    }

    // MARK: - 选择（单选 / ⌘点选 / Shift 连选 / ⌘A 全选）

    /// 批量操作的目标：多选集合优先，否则当前张
    var effectiveTargets: [PhotoItem] {
        if !multiSelection.isEmpty {
            return filteredPhotos.filter { multiSelection.contains($0.path) }
        }
        return currentItem.map { [$0] } ?? []
    }

    /// 右键菜单目标：点在多选成员上 → 整组，否则单张
    func targets(for item: PhotoItem) -> [PhotoItem] {
        multiSelection.contains(item.path) ? effectiveTargets : [item]
    }

    private var lastClickPath: String?
    private var lastClickTime: Date = .distantPast

    func clickSelect(_ path: String) {
        // 双击（同一格、系统双击间隔内）→ 进单张；单击立即选中
        let now = Date()
        if lastClickPath == path, now.timeIntervalSince(lastClickTime) <= NSEvent.doubleClickInterval {
            lastClickPath = nil
            openSingle(path)
            return
        }
        lastClickPath = path
        lastClickTime = now
        let mods = NSEvent.modifierFlags
        if mods.contains(.shift) {
            let list = filteredPhotos.map { $0.path }
            let anchor = selectionAnchor ?? selection
            if let a = list.firstIndex(of: anchor ?? ""), let b = list.firstIndex(of: path) {
                let range = a < b ? a...b : b...a
                multiSelection = Set(range.map { list[$0] })
                selection = path
                return
            }
        }
        if mods.contains(.command) {
            var set = multiSelection
            if set.isEmpty, let s = selection { set = [s] }
            if set.contains(path) { set.remove(path) } else { set.insert(path) }
            if set.count <= 1 {
                multiSelection = []
                selection = set.first ?? path
            } else {
                multiSelection = set
                selection = path
            }
            selectionAnchor = selection
            return
        }
        multiSelection = []
        selection = path
        selectionAnchor = path
    }

    func selectAllFiltered() {
        let paths = filteredPhotos.map { $0.path }
        guard !paths.isEmpty else { return }
        multiSelection = Set(paths)
        if let sel = selection, !multiSelection.contains(sel) { selection = paths.first }
        if selection == nil { selection = paths.first }
    }

    func collapseMultiSelection() {
        multiSelection = []
    }

    func openSingle(_ path: String) {
        selection = path
        selectionAnchor = path
        multiSelection = []
        singleZoom = 1
        viewMode = .single
    }

    var currentItem: PhotoItem? {
        guard let sel = selection else { return nil }
        return filteredPhotos.first { $0.path == sel }
    }

    // MARK: - 文件夹

    func addFolders(urls: [URL]) {
        var changed = false
        for u in urls {
            let p = u.path
            if !folders.contains(p) {
                folders.append(p)
                changed = true
            }
        }
        if changed {
            Task { await rescan() }
        }
    }

    func removeFolder(_ path: String) {
        folders.removeAll { $0 == path }
        if selectedFolder == path { selectedFolder = nil }
        Task { await rescan() }
    }

    // MARK: - 扫描

    func rescan() async {
        let folderList = folders
        guard !folderList.isEmpty else {
            photos = []
            isScanning = false
            saveDB()
            return
        }
        isScanning = true
        let includeSub = includeSubfolders
        let oldByPath = Dictionary(uniqueKeysWithValues: photos.map { ($0.path, $0) })

        let work = Task.detached(priority: .userInitiated) { () -> [PhotoItem] in
            var out: [PhotoItem] = []
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
            for folder in folderList {
                let opts: FileManager.DirectoryEnumerationOptions =
                    includeSub ? [.skipsHiddenFiles] : [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
                guard let en = fm.enumerator(at: URL(fileURLWithPath: folder),
                                             includingPropertiesForKeys: keys, options: opts)
                else { continue }
                while let url = en.nextObject() as? URL {
                    guard PhotoMetadata.isSupported(url) else { continue }
                    let rv = try? url.resourceValues(forKeys: Set(keys))
                    guard rv?.isRegularFile == true else { continue }
                    let mtime = rv?.contentModificationDate ?? .distantPast
                    let size = Int64(rv?.fileSize ?? 0)
                    let path = url.path
                    var item: PhotoItem
                    if let old = oldByPath[path],
                       abs(old.mtime.timeIntervalSince(mtime)) < 0.5 && old.fileSize == size {
                        item = old
                    } else {
                        let info = PhotoMetadata.readInfo(for: url)
                        item = PhotoItem(
                            path: path,
                            fileName: url.lastPathComponent,
                            folder: folder,
                            date: info.date ?? mtime,
                            width: info.width,
                            height: info.height,
                            fileSize: size,
                            mtime: mtime
                        )
                        // 读入已有的 Lightroom 评分/色标
                        let x = XMP.readMetadata(from: url)
                        if let old = oldByPath[path] {
                            // 旗标是应用本地状态（XMP 不存 pick）：重扫保留旧旗标，
                            // 避免写 XMP 改动 mtime 后重扫把"已选"弄丢
                            item.flag = old.flag
                        } else if x.rating == -1 {
                            item.flag = .reject
                        }
                        if let r = x.rating, (1...5).contains(r) {
                            item.stars = r
                        }
                        item.label = LabelColor.fromXMP(x.label)
                    }
                    // 旧版写出的扩展标准旁挂 → 扫描时迁移为基础标准（LR 导入即读）
                    let legacy = XMP.legacySidecarURL(for: url)
                    if !fm.fileExists(atPath: XMP.sidecarURL(for: url).path),
                       fm.fileExists(atPath: legacy.path),
                       let ld = try? String(contentsOf: legacy, encoding: .utf8),
                       ld.contains("PhotoCull") {
                        try? XMP.writeSidecarXmp(
                            for: url,
                            rating: item.flag == .reject ? -1 : (item.stars > 0 ? item.stars : nil),
                            label: item.label.xmpValue
                        )
                    }
                    out.append(item)
                }
            }
            return out
        }
        let result = await work.value
        photos = result
        isScanning = false
        saveDB()
    }

    // MARK: - 打标 / 评分 / 色标

    func applyFlagToTargets(_ flag: Flag) {
        let items = effectiveTargets
        applyBatch(to: items) { $0.flag = flag }
        // 单张打标后自动前进（多选批量时不跳）
        if autoAdvance && items.count == 1 { moveSelection(by: 1) }
    }

    func applyStarsToTargets(_ stars: Int) {
        applyBatch(to: effectiveTargets) { self.mutateStars(&$0, stars) }
    }

    private func mutateStars(_ p: inout PhotoItem, _ stars: Int) {
        p.stars = stars
        if autoPickOnStars && stars >= 3 { p.flag = .pick }
    }

    func toggleLabelOnTargets(_ label: LabelColor) {
        applyBatch(to: effectiveTargets) { $0.label = ($0.label == label) ? .none : label }
    }

    func setFlag(_ flag: Flag, for item: PhotoItem) {
        applyBatch(to: targets(for: item)) { $0.flag = flag }
    }

    func setStars(_ stars: Int, for item: PhotoItem) {
        applyBatch(to: targets(for: item)) { self.mutateStars(&$0, stars) }
    }

    func toggleLabel(_ label: LabelColor, for item: PhotoItem) {
        applyBatch(to: targets(for: item)) { $0.label = ($0.label == label) ? .none : label }
    }

    /// 照片状态对应的 XMP rating（拒绝 = -1；无星 = 不写）
    private static func xmpRating(_ p: PhotoItem) -> Int? {
        p.flag == .reject ? -1 : (p.stars > 0 ? p.stars : nil)
    }

    /// 批量应用：一步撤销、一次落盘；XMP 只写 rating/色标真正变化的文件
    /// （旗标 P/U 不改变 XMP 内容 → 不碰照片文件、不改 mtime）
    private func applyBatch(to items: [PhotoItem], _ mutate: (inout PhotoItem) -> Void) {
        var changes: [(new: PhotoItem, old: PhotoItem)] = []
        for item in items {
            guard let idx = index(of: item.path) else { continue }
            let old = photos[idx]
            var new = old
            mutate(&new)
            guard new != old else { continue }
            photos[idx] = new
            changes.append((new, old))
        }
        guard !changes.isEmpty else { return }
        undoStack.append(.metadata(changes: changes))
        if undoStack.count > 500 { undoStack.removeFirst(undoStack.count - 500) }
        saveDB()

        let embed = embedJpegXmp
        for c in changes {
            let rating = Self.xmpRating(c.new)
            let label = c.new.label.xmpValue
            guard rating != Self.xmpRating(c.old) || label != c.old.label.xmpValue else { continue }
            let url = URL(fileURLWithPath: c.new.path)
            let name = c.new.fileName
            xmpQueue.async {
                do {
                    try XMP.writeMetadata(to: url, rating: rating, label: label, embedJpeg: embed)
                } catch {
                    Task { @MainActor in
                        self.errorMessage = "写入 XMP 失败：\(name) — \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    // MARK: - 删除

    func trashSelection() {
        trash(effectiveTargets)
    }

    func requestHardDeleteSelection() {
        pendingHardDelete = effectiveTargets
    }

    func confirmHardDelete() {
        let items = pendingHardDelete
        pendingHardDelete = []
        hardDelete(items)
    }

    func trash(_ items: [PhotoItem]) {
        guard !items.isEmpty else { return }
        var trashed: [(item: PhotoItem, trashURL: URL, sidecar: URL?)] = []
        for item in items {
            let url = URL(fileURLWithPath: item.path)
            var result: NSURL?
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: &result)
                guard let t = result as URL? else { continue }
                // 旁挂 .xmp 随照片一起进废纸篓，不留孤儿
                var sidecarTrash: URL?
                if let sc = XMP.existingSidecarURL(for: url) {
                    var sr: NSURL?
                    try? FileManager.default.trashItem(at: sc, resultingItemURL: &sr)
                    sidecarTrash = sr as URL?
                }
                trashed.append((item, t, sidecarTrash))
            } catch {
                errorMessage = "无法移入废纸篓：\(item.fileName) — \(error.localizedDescription)"
            }
        }
        if !trashed.isEmpty { undoStack.append(.trash(items: trashed)) }
        removeFromList(items)
        toast = "已移入废纸篓 \(trashed.count) 张（⌘Z 可撤销）"
    }

    func hardDelete(_ items: [PhotoItem]) {
        var deleted = 0
        for item in items {
            do {
                try FileManager.default.removeItem(atPath: item.path)
                if let sc = XMP.existingSidecarURL(for: URL(fileURLWithPath: item.path)) {
                    try? FileManager.default.removeItem(at: sc)
                }
                deleted += 1
            } catch {
                errorMessage = "删除失败：\(item.fileName) — \(error.localizedDescription)"
            }
        }
        removeFromList(items)
        toast = "已永久删除 \(deleted) 张"
    }

    func deleteAllRejected() {
        let rejects = photos.filter { $0.flag == .reject }
        trash(rejects)
    }

    private func removeFromList(_ items: [PhotoItem]) {
        let paths = Set(items.map { $0.path })
        photos.removeAll { paths.contains($0.path) }
        saveDB()
    }

    // MARK: - 导出

    @Published var exportProgress: Double?

    /// 弹出文件夹选择器并导出当前筛选结果
    func promptExportFolder() {
        guard !filteredPhotos.isEmpty else {
            toast = "当前筛选结果为空，没有可导出的照片"
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择导出目标文件夹（将复制当前筛选出的 \(filteredPhotos.count) 张照片）"
        panel.prompt = "导出"
        if panel.runModal() == .OK, let url = panel.urls.first {
            exportPicked(to: url)
        }
    }

    /// 把当前筛选/排序结果复制到目标目录，带进度；重名自动加 _1/_2…
    func exportPicked(to destDir: URL) {
        let items = filteredPhotos
        guard !items.isEmpty else {
            toast = "当前筛选结果为空，没有可导出的照片"
            return
        }
        let withXMP = exportIncludeXMP
        isExporting = true
        exportProgress = 0
        Task {
            let fm = FileManager.default
            var used = Set<String>()
            var copied = 0
            var xmpCopied = 0
            var failed = 0
            let total = items.count
            for (idx, item) in items.enumerated() {
                let src = URL(fileURLWithPath: item.path)
                let base = src.deletingPathExtension().lastPathComponent
                let name = Self.availableName(base: base, ext: src.pathExtension, used: &used, destDir: destDir)
                used.insert(name)
                let ok = await Task.detached(priority: .userInitiated) {
                    Self.copyFile(src, to: destDir.appendingPathComponent(name))
                }.value
                if ok {
                    copied += 1
                } else {
                    failed += 1
                }
                if withXMP, let srcXmp = XMP.existingSidecarURL(for: src) {
                    // 旁挂跟目标照片同名（基础标准 .xmp）；照片若加了 _1 后缀，旁挂同步加
                    let destBase = (name as NSString).deletingPathExtension
                    let xn = Self.availableName(base: destBase, ext: "xmp", used: &used, destDir: destDir)
                    used.insert(xn)
                    let ok2 = await Task.detached(priority: .userInitiated) {
                        Self.copyFile(srcXmp, to: destDir.appendingPathComponent(xn))
                    }.value
                    if ok2 { xmpCopied += 1 }
                }
                exportProgress = Double(idx + 1) / Double(total)
            }
            isExporting = false
            exportProgress = nil
            if copied == 0 {
                errorMessage = "导出失败：目标文件夹不可写或没有可复制的照片"
            } else {
                var msg = "已导出 \(copied) 张到 \(destDir.lastPathComponent)"
                if xmpCopied > 0 { msg += "（含 \(xmpCopied) 份评分元数据）" }
                if failed > 0 { msg += "，\(failed) 张失败" }
                toast = msg
            }
        }
    }

    /// 生成不重名的目标文件名（在目标目录与本次导出内都唯一）
    nonisolated private static func availableName(base: String, ext: String, used: inout Set<String>, destDir: URL) -> String {
        var name = "\(base).\(ext)"
        var n = 1
        while used.contains(name) || FileManager.default.fileExists(atPath: destDir.appendingPathComponent(name).path) {
            n += 1
            name = "\(base)_\(n).\(ext)"
        }
        return name
    }

    nonisolated private static func copyFile(_ src: URL, to dest: URL) -> Bool {
        (try? FileManager.default.copyItem(at: src, to: dest)) != nil
    }

    // MARK: - 撤销

    func undo() {
        guard let last = undoStack.popLast() else {
            toast = "没有可撤销的操作"
            return
        }
        switch last {
        case .metadata(let changes):
            let embed = embedJpegXmp
            for c in changes {
                if let idx = index(of: c.new.path) {
                    photos[idx] = c.old
                }
                let rating = Self.xmpRating(c.old)
                let label = c.old.label.xmpValue
                guard rating != Self.xmpRating(c.new) || label != c.new.label.xmpValue else { continue }
                let url = URL(fileURLWithPath: c.old.path)
                xmpQueue.async {
                    try? XMP.writeMetadata(to: url, rating: rating, label: label, embedJpeg: embed)
                }
            }
            saveDB()
            toast = changes.count > 1 ? "已撤销 \(changes.count) 张的打标" : "已撤销打标"
        case .trash(let items):
            var restored = 0
            for entry in items {
                do {
                    try FileManager.default.moveItem(at: entry.trashURL, to: URL(fileURLWithPath: entry.item.path))
                    if let sc = entry.sidecar {
                        try? FileManager.default.moveItem(at: sc, to: XMP.sidecarURL(for: URL(fileURLWithPath: entry.item.path)))
                    }
                    restored += 1
                } catch {
                    errorMessage = "恢复失败：\(entry.item.fileName) — \(error.localizedDescription)"
                }
            }
            photos.append(contentsOf: items.map { $0.item })
            saveDB()
            toast = "已恢复 \(restored) 张"
        }
    }

    // MARK: - 复制预览图

    /// ⌘C：当前照片预览图进剪贴板（TIFF + PNG），优先已缓存清晰档，否则秒开档
    func copyPreviewToClipboard() {
        guard let item = currentItem else {
            toast = "当前没有照片可复制"
            return
        }
        let url = URL(fileURLWithPath: item.path)
        let name = item.fileName
        Task { @MainActor in
            var cg = ImageCache.shared.cachedPreview(for: url)
            if cg == nil { cg = await ImageCache.shared.previewFast(for: url) }
            guard let cg else {
                errorMessage = "复制失败：无法读取预览图 \(name)"
                return
            }
            let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([img])
            if let png { pb.setData(png, forType: .png) }
            toast = "已复制预览图到剪贴板（\(name)）"
        }
    }

    // MARK: - 导航

    func moveSelection(by delta: Int) {
        let list = filteredPhotos
        guard !list.isEmpty else { return }
        let idx = list.firstIndex { $0.path == selection } ?? (delta > 0 ? -1 : 0)
        let newIdx = max(0, min(list.count - 1, idx + delta))
        selection = list[newIdx].path
        selectionAnchor = selection
        multiSelection = []
        singleZoom = 1
    }

    func toggleViewModeForSelection() {
        if viewMode == .grid {
            if selection == nil { selection = filteredPhotos.first?.path }
            if selection != nil {
                multiSelection = []
                singleZoom = 1
                viewMode = .single
            }
        } else {
            viewMode = .grid
        }
    }

    // MARK: - 单张缩放（PS 同款：⌘+ / - / ⌘0 适应 / ⌘1 100%）

    /// 相对"适应窗口"的倍率；1 = 适应窗口
    @Published var singleZoom: CGFloat = 1
    /// 单张视图容器尺寸与屏幕倍率（由 SingleView 写入，供 ⌘1 换算真实像素）
    var singleFitSize: CGSize = .zero
    var singleScreenScale: CGFloat = 2

    func zoomBy(_ factor: CGFloat) {
        singleZoom = min(16, max(0.25, singleZoom * factor))
    }

    func zoomFit() { singleZoom = 1 }

    /// 100%：1 个图像像素 = 1 个屏幕物理像素
    func zoomActual() {
        guard let item = currentItem, item.width > 0,
              singleFitSize.width > 32, singleFitSize.height > 32
        else { zoomBy(2); return }
        let box = CGSize(width: singleFitSize.width - 32, height: singleFitSize.height - 32)
        let fit = Self.aspectFit(CGSize(width: CGFloat(item.width), height: CGFloat(item.height)), in: box)
        guard fit.width > 1 else { return }
        singleZoom = min(16, max(0.25, (CGFloat(item.width) / singleScreenScale) / fit.width))
    }

    static func aspectFit(_ img: CGSize, in box: CGSize) -> CGSize {
        guard img.width > 0, img.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let s = min(box.width / img.width, box.height / img.height)
        return CGSize(width: img.width * s, height: img.height * s)
    }

    // MARK: - 数据库

    private func index(of path: String) -> Int? {
        photos.firstIndex { $0.path == path }
    }

    /// 防抖落盘：连按时只写最后一次；编码+写盘在后台线程，不阻塞按键
    private func saveDB() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await self?.flushDB()
        }
    }

    /// 立即落盘（切后台/退出前调用）
    func flushDB() async {
        saveTask?.cancel()
        let snapshot = photos
        let url = dbURL
        await Task.detached(priority: .utility) {
            if let d = try? JSONEncoder().encode(snapshot) {
                try? d.write(to: url, options: .atomic)
            }
        }.value
    }

    private func loadDB() {
        guard let d = try? Data(contentsOf: dbURL),
              let arr = try? JSONDecoder().decode([PhotoItem].self, from: d)
        else { return }
        photos = arr
    }
}
