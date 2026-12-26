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
        didSet {
            indexByPath = Dictionary(uniqueKeysWithValues: photos.enumerated().map { ($1.path, $0) })
            rebuildFiltered()
        }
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
    /// 选框缩放自行设置 pan 时，跳过光标锚点补偿
    var suppressZoomAnchor = false
    /// path → 下标索引：按键/选中查找 O(1)，photos 变化时重建一次
    private var indexByPath: [String: Int] = [:]
    private var filteredIndexByPath: [String: Int] = [:]
    /// 每文件夹计数：侧栏不再每次求值全量 filter
    @Published private(set) var folderCounts: [String: Int] = [:]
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
                Self.persist(self.photos, to: self.dbURL)
            }
        }
        if let fs = UserDefaults.standard.stringArray(forKey: Keys.folders) {
            folders = fs
        }
        // 库解码放后台，避免大 JSON 阻塞首帧；解码完再扫描（扫描依赖旧记录保旗标）
        Task { [weak self] in
            await self?.loadDB()
            guard let self, !self.folders.isEmpty else { return }
            await self.rescan()
        }
    }

    /// 序列化+原子写：退出同步路径与后台 flush 共用
    nonisolated private static func persist(_ items: [PhotoItem], to url: URL) {
        if let d = try? JSONEncoder().encode(items) {
            try? d.write(to: url, options: .atomic)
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
        filteredIndexByPath = Dictionary(uniqueKeysWithValues: arr.enumerated().map { ($1.path, $0) })
        var picks = 0, rejects = 0, rated = 0
        var fc: [String: Int] = [:]
        for p in photos {
            if p.flag == .pick { picks += 1 }
            if p.flag == .reject { rejects += 1 }
            if p.stars > 0 { rated += 1 }
            fc[p.folder, default: 0] += 1
        }
        counts = (photos.count, picks, rejects, rated)
        folderCounts = fc
        normalizeMultiSelection(visible: Set(arr.map { $0.path }))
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
            multiSelection = set
            selection = path
            selectionAnchor = selection
            normalizeMultiSelection(visible: Set(filteredPhotos.map { $0.path }))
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

    /// 多选不变量单一归属：只保留可见项；≤1 张收敛回单选
    private func normalizeMultiSelection(visible: Set<String>) {
        guard !multiSelection.isEmpty else { return }
        multiSelection.formIntersection(visible)
        if multiSelection.count <= 1 {
            if let one = multiSelection.first { selection = one }
            multiSelection = []
        }
    }

    func openSingle(_ path: String) {
        selection = path
        selectionAnchor = path
        multiSelection = []
        singleZoom = 1
        viewMode = .single
    }

    var currentItem: PhotoItem? {
        guard let sel = selection, let idx = filteredIndexByPath[sel] else { return nil }
        return filteredPhotos[idx]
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
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
            var urls: [(URL, String)] = []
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
                    urls.append((url, folder))
                }
            }
            // 元数据读取有界并行（6 worker）；顺序无关，排序统一在后
            return await withTaskGroup(of: [PhotoItem].self, returning: [PhotoItem].self) { group in
                let chunk = max(1, (urls.count + 5) / 6)
                for start in stride(from: 0, to: urls.count, by: chunk) {
                    let slice = Array(urls[start..<min(start + chunk, urls.count)])
                    group.addTask {
                        var local: [PhotoItem] = []
                        for (url, folder) in slice {
                            let rv = try? url.resourceValues(forKeys: Set(keys))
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
                            // 旧版扩展标准旁挂 → 基础标准（策略归 XMP 模块）
                            XMP.migrateLegacySidecar(for: url)
                            local.append(item)
                        }
                        return local
                    }
                }
                var out: [PhotoItem] = []
                for await part in group { out.append(contentsOf: part) }
                return out
            }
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

    /// 批量应用：一步撤销、一次落盘；XMP 只写 rating/色标真正变化的文件
    /// （旗标 P/U 不改变 XMP 内容 → 不碰照片文件、不改 mtime）
    private func applyBatch(to items: [PhotoItem], _ mutate: (inout PhotoItem) -> Void) {
        var copy = photos
        var changes: [(new: PhotoItem, old: PhotoItem)] = []
        for item in items {
            guard let idx = indexByPath[item.path] else { continue }
            let old = copy[idx]
            var new = old
            mutate(&new)
            guard new != old else { continue }
            copy[idx] = new
            changes.append((new, old))
        }
        guard !changes.isEmpty else { return }
        photos = copy // 单次赋值：一次 rebuild、一次 publish（批量不再逐元素触发）
        undoStack.append(.metadata(changes: changes))
        if undoStack.count > 500 { undoStack.removeFirst(undoStack.count - 500) }
        saveDB()
        for c in changes { writeXmpIfChanged(c.new, relativeTo: c.old, reportErrors: true) }
    }

    /// XMP 写入判断单一归属：rating/色标真正变化才入串行写队列
    private func writeXmpIfChanged(_ item: PhotoItem, relativeTo other: PhotoItem, reportErrors: Bool) {
        let rating = item.xmpRating
        let label = item.label.xmpValue
        guard rating != other.xmpRating || label != other.label.xmpValue else { return }
        let embed = embedJpegXmp
        let url = URL(fileURLWithPath: item.path)
        let name = item.fileName
        xmpQueue.async {
            if reportErrors {
                do {
                    try XMP.writeMetadata(to: url, rating: rating, label: label, embedJpeg: embed)
                } catch {
                    Task { @MainActor in
                        self.errorMessage = "写入 XMP 失败：\(name) — \(error.localizedDescription)"
                    }
                }
            } else {
                try? XMP.writeMetadata(to: url, rating: rating, label: label, embedJpeg: embed)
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
        // Finder IPC 可能很慢：文件操作放后台，完成后一次性更新模型
        Task { @MainActor in
            let trashed = await Task.detached(priority: .userInitiated) { () -> [(item: PhotoItem, trashURL: URL, sidecar: URL?)] in
                var out: [(item: PhotoItem, trashURL: URL, sidecar: URL?)] = []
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
                        out.append((item, t, sidecarTrash))
                    } catch { continue }
                }
                return out
            }.value
            if !trashed.isEmpty { undoStack.append(.trash(items: trashed)) }
            removeFromList(trashed.map { $0.item })
            if trashed.count < items.count {
                errorMessage = "有 \(items.count - trashed.count) 张照片无法移入废纸篓"
            }
            toast = "已移入废纸篓 \(trashed.count) 张（⌘Z 可撤销）"
        }
    }

    func hardDelete(_ items: [PhotoItem]) {
        guard !items.isEmpty else { return }
        Task { @MainActor in
            let deleted = await Task.detached(priority: .userInitiated) { () -> [PhotoItem] in
                var out: [PhotoItem] = []
                for item in items {
                    do {
                        try FileManager.default.removeItem(atPath: item.path)
                        if let sc = XMP.existingSidecarURL(for: URL(fileURLWithPath: item.path)) {
                            try? FileManager.default.removeItem(at: sc)
                        }
                        out.append(item)
                    } catch { continue }
                }
                return out
            }.value
            removeFromList(deleted)
            if deleted.count < items.count {
                errorMessage = "有 \(items.count - deleted.count) 张照片删除失败"
            }
            toast = "已永久删除 \(deleted.count) 张"
        }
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
    /// 命名/旁挂探测在后台一次算完；复制 4 并发，主线程只收进度
    func exportPicked(to destDir: URL) {
        let items = filteredPhotos
        guard !items.isEmpty else { return }
        let withXMP = exportIncludeXMP
        isExporting = true
        exportProgress = 0
        Task { @MainActor in
            let jobs = await Task.detached(priority: .userInitiated) { () -> (photos: [(URL, URL)], xmps: [(URL, URL)]) in
                var used = Set<String>()
                var photos: [(URL, URL)] = []
                var xmps: [(URL, URL)] = []
                for item in items {
                    let src = URL(fileURLWithPath: item.path)
                    let base = src.deletingPathExtension().lastPathComponent
                    let name = Self.availableName(base: base, ext: src.pathExtension, used: &used, destDir: destDir)
                    used.insert(name)
                    photos.append((src, destDir.appendingPathComponent(name)))
                    if withXMP, let srcXmp = XMP.existingSidecarURL(for: src) {
                        // 旁挂跟目标照片同名（基础标准 .xmp）；照片若加了 _1 后缀，旁挂同步加
                        let destBase = (name as NSString).deletingPathExtension
                        let xn = Self.availableName(base: destBase, ext: "xmp", used: &used, destDir: destDir)
                        used.insert(xn)
                        xmps.append((srcXmp, destDir.appendingPathComponent(xn)))
                    }
                }
                return (photos, xmps)
            }.value
            var copied = 0, failed = 0, xmpCopied = 0
            let total = jobs.photos.count
            await withTaskGroup(of: Bool.self) { group in
                var i = 0
                for _ in 0..<min(4, total) {
                    let (s, d) = jobs.photos[i]; i += 1
                    group.addTask { Self.copyFile(s, to: d) }
                }
                while let ok = await group.next() {
                    if ok { copied += 1 } else { failed += 1 }
                    exportProgress = Double(copied + failed) / Double(total)
                    if i < total {
                        let (s, d) = jobs.photos[i]; i += 1
                        group.addTask { Self.copyFile(s, to: d) }
                    }
                }
            }
            for (s, d) in jobs.xmps {
                if await Task.detached(priority: .userInitiated, operation: { Self.copyFile(s, to: d) }).value {
                    xmpCopied += 1
                }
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
            var copy = photos
            for c in changes {
                if let idx = indexByPath[c.new.path] {
                    copy[idx] = c.old
                }
            }
            photos = copy
            for c in changes { writeXmpIfChanged(c.old, relativeTo: c.new, reportErrors: false) }
            saveDB()
            toast = changes.count > 1 ? "已撤销 \(changes.count) 张的打标" : "已撤销打标"
        case .trash(let items):
            Task { @MainActor in
                let restored = await Task.detached(priority: .userInitiated) { () -> (ok: Int, failed: [String]) in
                    var ok = 0
                    var failed: [String] = []
                    for entry in items {
                        do {
                            try FileManager.default.moveItem(at: entry.trashURL, to: URL(fileURLWithPath: entry.item.path))
                            if let sc = entry.sidecar {
                                try? FileManager.default.moveItem(at: sc, to: XMP.sidecarURL(for: URL(fileURLWithPath: entry.item.path)))
                            }
                            ok += 1
                        } catch {
                            failed.append(entry.item.fileName)
                        }
                    }
                    return (ok, failed)
                }.value
                photos.append(contentsOf: items.map { $0.item })
                saveDB()
                if let first = restored.failed.first {
                    errorMessage = "恢复失败：\(first)"
                }
                toast = "已恢复 \(restored.ok) 张"
            }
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
            // PNG 编码放后台，避免多兆像素在主线程停顿
            let png = await Task.detached(priority: .userInitiated) {
                NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            }.value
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
        let idx = selection.flatMap { filteredIndexByPath[$0] } ?? (delta > 0 ? -1 : 0)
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

    /// zoom 取值范围单一归属
    static func clampedZoom(_ z: CGFloat) -> CGFloat {
        min(16, max(0.25, z))
    }

    func zoomBy(_ factor: CGFloat) {
        singleZoom = Self.clampedZoom(singleZoom * factor)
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
        singleZoom = Self.clampedZoom((CGFloat(item.width) / singleScreenScale) / fit.width)
    }

    static func aspectFit(_ img: CGSize, in box: CGSize) -> CGSize {
        guard img.width > 0, img.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let s = min(box.width / img.width, box.height / img.height)
        return CGSize(width: img.width * s, height: img.height * s)
    }

    // MARK: - 数据库

    private func index(of path: String) -> Int? {
        indexByPath[path]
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
            Self.persist(snapshot, to: url)
        }.value
    }

    /// 解码放后台：大 JSON 不阻塞首帧
    private func loadDB() async {
        let url = dbURL
        let arr = await Task.detached(priority: .userInitiated) { () -> [PhotoItem]? in
            guard let d = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode([PhotoItem].self, from: d)
        }.value
        if let arr { photos = arr }
    }

    // MARK: - 添加文件夹

    /// 目录选择面板单一归属：菜单 ⌘O 与工具栏按钮共用
    func promptAddFolders() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择一个或多个照片文件夹（支持 RAW 与 JPEG 等）"
        panel.prompt = "添加"
        if panel.runModal() == .OK {
            addFolders(urls: panel.urls)
        }
    }
}
