import SwiftUI
import AppKit
import PhotoCullCore

// MARK: - 主界面

struct ContentView: View {
    @EnvironmentObject var store: LibraryStore
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HSplitView {
            if !store.chromeHidden {
                SidebarView()
                    .frame(minWidth: 220, idealWidth: 250, maxWidth: 340)
            }
            VStack(spacing: 0) {
                if !store.chromeHidden {
                    ToolbarView()
                    Divider()
                }
                // 两视图常驻（opacity 切换）：网格滚动位置/缩略图 cell 不销毁，回网格不跳位不重加载
                ZStack {
                    GridView()
                        .opacity(store.viewMode == .grid ? 1 : 0)
                        .allowsHitTesting(store.viewMode == .grid)
                    SingleView()
                        .opacity(store.viewMode == .single ? 1 : 0)
                        .allowsHitTesting(store.viewMode == .single)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !store.chromeHidden {
                    Divider()
                    StatusBarView()
                }
            }
            // 说明 sheet 挂在内层 VStack：与根视图的设置 sheet 不同视图，避免同视图多 sheet 冲突；
            // 沉浸模式下工具栏隐藏时 ⌘/ 依然可用
            .sheet(isPresented: $store.showHelp) { HelpView() }
        }
        .dropDestination(for: URL.self) { urls, _ in
            // 拖文件夹进窗口直接添加；拖文件则添加其所在目录
            let dirs = urls.filter { $0.hasDirectoryPath }
            let parents = urls.filter { !$0.hasDirectoryPath }.map { $0.deletingLastPathComponent() }
            store.addFolders(urls: dirs + parents)
            return true
        }
        .background(KeyCatcherView { event in
            KeyRouter.handle(event, store: store)
        })
        .onChange(of: scenePhase) { _, phase in
            // 离开前台时把防抖窗口内的改动立即落盘
            if phase != .active { Task { await store.flushDB() } }
        }
        .sheet(isPresented: $store.showSettings) { SettingsView() }
        .overlay(alignment: .bottom) { ToastView() }
        .alert("永久删除", isPresented: Binding(
            get: { !store.pendingHardDelete.isEmpty },
            set: { if !$0 { store.pendingHardDelete = [] } }
        )) {
            Button("永久删除", role: .destructive) { store.confirmHardDelete() }
            Button("取消", role: .cancel) { store.pendingHardDelete = [] }
        } message: {
            if store.pendingHardDelete.count == 1, let item = store.pendingHardDelete.first {
                Text("将永久删除「\(item.fileName)」，此操作不可撤销。\n建议使用 Delete 键移入废纸篓。")
            } else if !store.pendingHardDelete.isEmpty {
                Text("将永久删除选中的 \(store.pendingHardDelete.count) 张照片，此操作不可撤销。\n建议使用 Delete 键移入废纸篓。")
            }
        }
        .alert("错误", isPresented: Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) {
            Button("好") { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .autoDismiss($store.errorMessage, after: 6)
    }
}

/// 光标位置盒：引用类型，写入不产生 SwiftUI  invalidation
private final class MouseBox {
    var point: CGPoint?
}

/// transient 消息统一自动消失：可取消计时，新消息取消旧计时（不会误清新消息）
struct AutoDismiss: ViewModifier {
    @Binding var value: String?
    let seconds: Double
    @State private var task: Task<Void, Never>?

    func body(content: Content) -> some View {
        content.onChange(of: value) { _, new in
            task?.cancel()
            guard new != nil else { return }
            task = Task {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                value = nil
            }
        }
    }
}

extension View {
    func autoDismiss(_ value: Binding<String?>, after seconds: Double) -> some View {
        modifier(AutoDismiss(value: value, seconds: seconds))
    }
}

// MARK: - 全局按键捕获（不依赖焦点，Lightroom/Photo Mechanic 同款体验）

struct KeyCatcherView: NSViewRepresentable {
    let onKey: (NSEvent) -> Bool

    func makeNSView(context: Context) -> KeyCatcherNSView {
        let v = KeyCatcherNSView()
        v.onKey = onKey
        return v
    }

    func updateNSView(_ nsView: KeyCatcherNSView, context: Context) {
        nsView.onKey = onKey
    }
}

final class KeyCatcherNSView: NSView {
    var onKey: ((NSEvent) -> Bool)?
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard monitor == nil, let w = window else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let onKey = self.onKey, event.window === w else { return event }
            // keyDown 事件在主线程派发，这里安全地断言主线程
            return MainActor.assumeIsolated {
                onKey(event) ? nil : event
            }
        }
    }

    override var acceptsFirstResponder: Bool { false }

    deinit {
        if let m = monitor { NSEvent.removeMonitor(m) }
    }
}

enum KeyRouter {
    @MainActor
    static func handle(_ event: NSEvent, store: LibraryStore) -> Bool {
        // 弹窗/设置打开时不拦截按键
        if !store.pendingHardDelete.isEmpty || store.showSettings || store.showHelp || store.errorMessage != nil {
            return false
        }
        // 正在编辑文本（如日期输入框）时不拦截
        if let fr = event.window?.firstResponder, fr is NSTextView {
            return false
        }
        let mods = event.modifierFlags
        let plainCmd = mods.contains(.command) && !mods.contains(.shift) && !mods.contains(.option)
        if mods.contains(.command) {
            if plainCmd {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "z": store.undo(); return true // 确定性接管，避免与菜单/系统冲突
                case "a": store.selectAllFiltered(); return true
                case "c": store.copyPreviewToClipboard(); return true // 文本框编辑时前面已豁免
                default: break
                }
                // 单张视图缩放（PS 同款键位）
                if store.viewMode == .single {
                    switch event.charactersIgnoringModifiers?.lowercased() {
                    case "+", "=": store.zoomBy(1.25); return true
                    case "-", "_": store.zoomBy(1 / 1.25); return true
                    case "0": store.zoomFit(); return true
                    case "1": store.zoomActual(); return true
                    default: break
                    }
                }
            }
            return false
        }
        if mods.contains(.control) || mods.contains(.option) {
            return false
        }
        if let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "p": store.applyFlagToTargets(.pick); return true
            case "u": store.applyFlagToTargets(.none); return true
            case "x": store.applyFlagToTargets(.reject); return true
            case "0": store.applyStarsToTargets(0); return true
            case "1", "2", "3", "4", "5":
                store.applyStarsToTargets(Int(chars)!)
                return true
            case "6": store.toggleLabelOnTargets(.red); return true
            case "7": store.toggleLabelOnTargets(.yellow); return true
            case "8": store.toggleLabelOnTargets(.green); return true
            case "9": store.toggleLabelOnTargets(.blue); return true
            case "l": store.chromeHidden.toggle(); return true
            case "g":
                store.toggleViewModeForSelection()
                return true
            case "j": store.moveSelection(by: -1); return true
            case "k": store.moveSelection(by: 1); return true
            case " ": store.toggleViewModeForSelection(); return true
            default: break
            }
        }
        switch event.keyCode {
        case 123: store.moveSelection(by: -1); return true // ←
        case 124: store.moveSelection(by: 1); return true  // →
        case 125: // ↓ 网格内按整行移动（单张视图不拦截）
            if store.viewMode == .grid { store.moveSelection(by: store.gridColumns); return true }
            return false
        case 126: // ↑
            if store.viewMode == .grid { store.moveSelection(by: -store.gridColumns); return true }
            return false
        case 53: // Esc 层级返回：沉浸 → 多选 → 单张放大回 fit → 单张回网格
            if store.chromeHidden { store.chromeHidden = false; return true }
            if !store.multiSelection.isEmpty { store.collapseMultiSelection(); return true }
            if store.viewMode == .single {
                if store.singleZoom > 1.01 { store.zoomFit(); return true }
                store.viewMode = .grid
                return true
            }
            return false
        case 51, 117: // delete / forward delete
            if mods.contains(.shift) {
                store.requestHardDeleteSelection()
            } else {
                store.trashSelection()
            }
            return true
        default:
            return false
        }
    }
}

// MARK: - 网格视图

/// 网格布局常量单一归属：GridItem 与 ↑/↓ 列数估算共用，调单元格尺寸不会悄悄弄坏行跳
enum GridLayout {
    static let minCell: CGFloat = 132
    static let maxCell: CGFloat = 220
    static let spacing: CGFloat = 8
    static let padding: CGFloat = 10
}

struct GridView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var lastSelection: String?
    private let columns = [GridItem(.adaptive(minimum: GridLayout.minCell, maximum: GridLayout.maxCell), spacing: GridLayout.spacing)]

    var body: some View {
        GeometryReader { geo in
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: columns, spacing: GridLayout.spacing) {
                    ForEach(store.filteredPhotos) { item in
                        ThumbCell(
                            item: item,
                            isSelected: store.selection == item.path || store.multiSelection.contains(item.path)
                        )
                            // 只挂单击手势：双击进单张改由 clickSelect 按时间间隔判定，
                            // 避免双击手势让单击等待判定窗口（"点一下等一秒才选中"的根因）
                            .simultaneousGesture(TapGesture().onEnded { store.clickSelect(item.path) })
                    }
                }
                .padding(GridLayout.padding)
            }
            // 网格可见时选中项变化 → 最小滚动保持可见；隐藏时不滚（保留用户离开时的位置）
            .onChange(of: store.selection) { _, sel in
                guard store.viewMode == .grid else { return }
                lastSelection = sel
                if let sel { proxy.scrollTo(sel, anchor: nil) }
            }
            // 回网格：仅当单张里换过照片才居中定位一次，否则原滚动位置不动
            .onChange(of: store.viewMode) { _, mode in
                guard mode == .grid else { return }
                if let sel = store.selection, sel != lastSelection {
                    proxy.scrollTo(sel, anchor: .center)
                }
                lastSelection = store.selection
            }
            .overlay {
            if store.filteredPhotos.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text(store.photos.isEmpty ? "在左上角添加照片文件夹开始选片" : "当前筛选条件下没有照片")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .overlay(alignment: .top) {
            if store.isScanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在扫描照片…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 12)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 8)
            }
        }
        .frame(width: geo.size.width, height: geo.size.height)
        .onAppear { updateColumns(geo.size.width) }
        .onChange(of: geo.size) { _, s in updateColumns(s.width) }
        }
        }
    }

    /// 与 GridItem.adaptive 同规则估算列数（常量见 GridLayout）
    private func updateColumns(_ width: CGFloat) {
        let w = width - GridLayout.padding * 2
        guard w > 0 else { return }
        var count = max(1, Int((w + GridLayout.spacing) / (GridLayout.minCell + GridLayout.spacing)))
        if (w - GridLayout.spacing * CGFloat(count - 1)) / CGFloat(count) > GridLayout.maxCell {
            count = max(1, Int((w + GridLayout.spacing) / (GridLayout.maxCell + GridLayout.spacing)))
        }
        store.gridColumns = count
    }
}

struct ThumbCell: View {
    // 不订阅 store：否则任何按键都会触发全部 cell 重求值；选中态由父视图传参
    let item: PhotoItem
    let isSelected: Bool
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .bottomLeading) {
                    // 固定尺寸容器 + overlay 放图：.fill 的溢出只影响绘制不影响布局，
                    // 单元格宽度始终等于网格列宽（修复缩略图互相重叠）
                    Rectangle()
                        .fill(Color.black.opacity(0.04))
                        .overlay {
                            if let image {
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                    starsOverlay
                }
                .frame(height: 104)
                .frame(maxWidth: .infinity)
                .clipped()

                flagBadge
                labelBadge
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
            )
            Text(item.fileName)
                .font(.system(size: 10))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.secondary)
        }
        .task(id: item.path) {
            image = await ImageCache.shared.thumbnail(for: URL(fileURLWithPath: item.path), size: 240)
        }
        .contextMenu { CellMenu(item: item) }
    }

    private var flagBadge: some View {
        Group {
            if item.flag != .none {
                ZStack {
                    Circle().fill(Color.black.opacity(0.55))
                    Text(item.flag.symbol)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(item.flag.tint)
                }
                .frame(width: 22, height: 22)
                .padding(4)
            }
        }
    }

    private var labelBadge: some View {
        Group {
            if item.label != .none {
                Rectangle()
                    .fill(item.label.color)
                    .frame(width: 10, height: 10)
                    .clipShape(Circle())
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .topTrailing)
            }
        }
    }

    private var starsOverlay: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { n in
                Image(systemName: n <= item.stars ? "star.fill" : "star")
                    .font(.system(size: 9))
                    .foregroundStyle(n <= item.stars ? .yellow : .white.opacity(0.7))
            }
        }
        .padding(5)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
        .padding(4)
    }
}

struct CellMenu: View {
    @EnvironmentObject var store: LibraryStore
    let item: PhotoItem

    var body: some View {
        Button(item.flag == .pick ? "取消已选 (U)" : "标记为已选 (P)") {
            store.setFlag(item.flag == .pick ? .none : .pick, for: item)
        }
        Button(item.flag == .reject ? "取消拒绝 (U)" : "标记为拒绝 (X)") {
            store.setFlag(item.flag == .reject ? .none : .reject, for: item)
        }
        Divider()
        Menu("评分") {
            ForEach(0...5, id: \.self) { n in
                Button(n == 0 ? "清除星级 (0)" : "\(n) 星") {
                    store.setStars(n, for: item)
                }
            }
        }
        Menu("色标") {
            ForEach(LabelColor.allCases) { c in
                Button(c == .none ? "无色标" : "\(c.displayName)") {
                    store.toggleLabel(c, for: item)
                }
            }
        }
        Divider()
        Button("移到废纸篓", role: .destructive) { store.trash(store.targets(for: item)) }
        Button("永久删除…", role: .destructive) {
            store.pendingHardDelete = store.targets(for: item)
        }
    }
}

// MARK: - 单张视图

struct SingleView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var image: CGImage?
    @State private var hiRes: CGImage?
    @State private var pan: CGSize = .zero
    /// 光标位置放非观察盒：hover 高频写入不触发视图重求值（只在 zoom/手势时读取）
    @State private var mouseBox = MouseBox()
    @State private var geoSize: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag: CGSize = .zero
    @GestureState private var marquee: CGRect = .zero

    private var list: [PhotoItem] { store.filteredPhotos }

    var body: some View {
        let idx = list.firstIndex { $0.path == store.selection } ?? 0
        let item = idx < list.count ? list[idx] : nil
        GeometryReader { geo in
            let fit: CGSize = {
                if let item, let image { return fitSize(item: item, image: image, geo: geo.size) }
                return .zero
            }()
            // 清晰档所需像素 = 显示宽度(点)× zoom × 屏幕倍率，上限原生分辨率；按 512 取整缓存
            let needed: Int = {
                let native = item?.width ?? 0
                let displayed = fit.width * store.singleZoom * store.singleScreenScale
                return min(native > 0 ? native : 4000, max(2600, Int(displayed.rounded(.up))))
            }()
            let qualityID = "\(store.selection ?? "")|\(((needed + 511) / 512) * 512)|\(store.viewMode)"
            ZStack {
                Color.black.opacity(0.06)
                if let img = hiRes ?? image, item != nil {
                    // CGImage 直传：绕过 NSImage 在主线程的表示/色彩管理转换（大图换入卡顿根因）
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: fit.width, height: fit.height)
                        .scaleEffect(store.singleZoom * pinch, anchor: .center)
                        .offset(currentOffset(fit: fit, geo: geo.size))
                } else if item != nil {
                    ProgressView("正在加载…")
                } else {
                    Text("当前筛选条件下没有照片")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            // 手势挂在未缩放的容器上：坐标即视图坐标，选框/平移换算不被 scaleEffect 干扰
            .gesture(marqueeGesture(fit: fit, geo: geo.size).exclusively(before: panGesture(fit: fit, geo: geo.size)))
            .gesture(magnifyGesture)
            .onTapGesture(count: 2) {
                // 双击：适应窗口 ↔ 100%（焦点跟随鼠标）
                if store.singleZoom > 1.01 { store.zoomFit() } else { store.zoomActual() }
            }
            .overlay {
                if marquee.width > 1, marquee.height > 1 {
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .overlay(Rectangle().strokeBorder(Color.white, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .frame(width: marquee.width, height: marquee.height)
                        .position(x: marquee.midX, y: marquee.midY)
                        .allowsHitTesting(false)
                }
            }
            // 清晰档后台解码：zoom/选框/窗口尺寸变化 → qualityID 变化 → 自动重取（旧任务取消）
            .task(id: qualityID) {
                // 网格浏览时不做清晰档解码（避免与缩略图抢解码闸门）；进单张时 qualityID 含 viewMode 会重跑
                guard store.viewMode == .single, let sel = store.selection else { return }
                let px = ((needed + 511) / 512) * 512
                let img = await ImageCache.shared.preview(for: URL(fileURLWithPath: sel), maxPixel: px)
                if store.selection == sel { hiRes = img }
            }
            .overlay(alignment: .topTrailing) {
                if let item { RatingPanel(item: item) }
            }
            .overlay(alignment: .bottomLeading) {
                if let item { InfoPanel(item: item) }
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 10) {
                    Button {
                        store.moveSelection(by: -1)
                    } label: {
                        Label("上一张", systemImage: "chevron.left")
                    }
                    Button {
                        store.moveSelection(by: 1)
                    } label: {
                        Label("下一张", systemImage: "chevron.right")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(12)
            }
            .onAppear { publishFit(geo.size) }
            .onChange(of: geo.size) { _, s in publishFit(s) }
            .onContinuousHover { phase in
                if case .active(let p) = phase { mouseBox.point = p } else { mouseBox.point = nil }
            }
        }
        .task(id: store.selection) {
            pan = .zero
            hiRes = nil
            guard let sel = store.selection else { return }
            image = await ImageCache.shared.previewFast(for: URL(fileURLWithPath: sel))
        }
        // 倍率变化时补偿平移：鼠标下的图像点保持不动（缩放焦点 = 光标位置）
        .onChange(of: store.singleZoom) { old, new in
            guard old > 0, new != old else { return }
            if store.suppressZoomAnchor {
                store.suppressZoomAnchor = false
                return
            }
            if new <= 1.01 { pan = .zero; return }
            let c = anchorVector
            let f = new / old
            pan = CGSize(
                width: c.width - (c.width - pan.width) * f,
                height: c.height - (c.height - pan.height) * f
            )
        }
        .onChange(of: store.selection) { _, _ in
            pan = .zero
            store.singleZoom = 1
        }
        .onChange(of: store.viewMode) { _, mode in
            if mode == .single { pan = .zero }
        }
    }

    /// 光标相对视图中心的偏移；光标不在视图内时退回中心缩放
    private var anchorVector: CGSize {
        guard let mouse = mouseBox.point, geoSize.width > 0 else { return .zero }
        return CGSize(width: mouse.x - geoSize.width / 2, height: mouse.y - geoSize.height / 2)
    }

    /// 适应窗口时的显示尺寸（留 16pt 边距）
    private func fitSize(item: PhotoItem, image: CGImage, geo: CGSize) -> CGSize {
        let w = item.width > 0 ? CGFloat(item.width) : CGFloat(image.width)
        let h = item.height > 0 ? CGFloat(item.height) : CGFloat(image.height)
        return LibraryStore.aspectFit(
            CGSize(width: w, height: h),
            in: CGSize(width: geo.width - 32, height: geo.height - 32)
        )
    }

    private func publishFit(_ s: CGSize) {
        geoSize = s
        store.singleFitSize = s
        store.singleScreenScale = NSScreen.main?.backingScaleFactor ?? 2
    }

    /// 平移范围限制：放大后最多拖到图像边缘离窗口中心半个窗口，不会把图拖丢
    private func clamped(_ p: CGSize, fit: CGSize, geo: CGSize, zoom: CGFloat) -> CGSize {
        guard zoom > 1.01 else { return .zero }
        let maxX = max(0, (fit.width * zoom - geo.width) / 2 + 60)
        let maxY = max(0, (fit.height * zoom - geo.height) / 2 + 60)
        return CGSize(
            width: min(maxX, max(-maxX, p.width)),
            height: min(maxY, max(-maxY, p.height))
        )
    }

    private func currentOffset(fit: CGSize, geo: CGSize) -> CGSize {
        // 捏合过程中实时以光标为焦点补偿；结束后由 onChange(singleZoom) 提交到 pan
        let c = anchorVector
        let live = CGSize(
            width: pan.width + (c.width - pan.width) * (1 - pinch),
            height: pan.height + (c.height - pan.height) * (1 - pinch)
        )
        return clamped(
            CGSize(width: live.width + drag.width, height: live.height + drag.height),
            fit: fit, geo: geo, zoom: store.singleZoom * pinch
        )
    }

    private func panGesture(fit: CGSize, geo: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                pan = clamped(
                    CGSize(width: pan.width + value.translation.width, height: pan.height + value.translation.height),
                    fit: fit, geo: geo, zoom: store.singleZoom
                )
            }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .updating($pinch) { value, state, _ in state = value.magnification }
            .onEnded { value in
                store.zoomBy(value.magnification)
            }
    }

    /// ⌘+拖拽选框（Lightroom 同款）：松手后放大到选框区域
    private func marqueeGesture(fit: CGSize, geo: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .modifiers(.command)
            .updating($marquee) { v, s, _ in
                s = CGRect(x: v.startLocation.x, y: v.startLocation.y,
                           width: v.translation.width, height: v.translation.height).standardized
            }
            .onEnded { v in
                let r = CGRect(x: v.startLocation.x, y: v.startLocation.y,
                               width: v.translation.width, height: v.translation.height).standardized
                zoomToMarquee(r, fit: fit, geo: geo)
            }
    }

    private func zoomToMarquee(_ rect: CGRect, fit: CGSize, geo: CGSize) {
        let z = store.singleZoom
        guard rect.width > 8, rect.height > 8, z > 0, fit.width > 0 else { return }
        // 选框中心（视图中心原点）对应的图像点，放大后放到视图中心
        let c = CGSize(width: rect.midX - geo.width / 2, height: rect.midY - geo.height / 2)
        let m = CGSize(width: (c.width - pan.width) / z, height: (c.height - pan.height) / z)
        let factor = min(geo.width / rect.width, geo.height / rect.height)
        let newZ = LibraryStore.clampedZoom(z * factor)
        store.suppressZoomAnchor = true
        pan = clamped(CGSize(width: -m.width * newZ, height: -m.height * newZ), fit: fit, geo: geo, zoom: newZ)
        store.singleZoom = newZ
    }
}

struct RatingPanel: View {
    @EnvironmentObject var store: LibraryStore
    let item: PhotoItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                flagButton(.pick, title: "P")
                flagButton(.none, title: "U")
                flagButton(.reject, title: "X")
            }
            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { n in
                    Button {
                        store.setStars(n == item.stars ? 0 : n, for: item)
                    } label: {
                        Image(systemName: n <= item.stars ? "star.fill" : "star")
                            .foregroundStyle(n <= item.stars ? .yellow : .secondary)
                    }
                    .buttonStyle(.plain)
                }
                Button("0") { store.setStars(0, for: item) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                ForEach(LabelColor.allCases) { c in
                    if c != .none {
                        Button {
                            store.toggleLabel(c, for: item)
                        } label: {
                            Circle()
                                .fill(c.color)
                                .frame(width: 18, height: 18)
                                .overlay(
                                    Circle().stroke(item.label == c ? Color.primary : .clear, lineWidth: 2)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(c.displayName)
                    }
                }
                Button {
                    store.toggleLabel(.none, for: item)
                } label: {
                    Text("无")
                        .font(.caption)
                        .foregroundStyle(item.label == .none ? .primary : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(12)
    }

    private func flagButton(_ flag: Flag, title: String) -> some View {
        let active = item.flag == flag
        return Button {
            store.setFlag(flag, for: item)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .bold))
                .frame(width: 26, height: 22)
                .background(
                    active ? (flag == .reject ? Color.red.opacity(0.8) : Color.green.opacity(0.8))
                           : Color.gray.opacity(0.2),
                    in: RoundedRectangle(cornerRadius: 5)
                )
                .foregroundStyle(active ? .white : .primary)
        }
        .buttonStyle(.plain)
        .help(flag == .pick ? "标记为已选" : flag == .reject ? "标记为拒绝" : "取消标记")
    }
}

struct InfoPanel: View {
    @EnvironmentObject var store: LibraryStore
    let item: PhotoItem

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(item.fileName).font(.headline).lineLimit(1)
                if item.label != .none {
                    Circle().fill(item.label.color).frame(width: 10, height: 10)
                    Text(item.label.displayName).font(.caption)
                }
            }
            HStack(spacing: 8) {
                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                if item.width > 0 {
                    Text("\(item.width)×\(item.height)")
                }
                Text(formatBytes(item.fileSize))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(item.path)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(12)
    }

    private func formatBytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
}
