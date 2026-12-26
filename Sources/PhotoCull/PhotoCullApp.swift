import SwiftUI
import AppKit
import PhotoCullCore

@main
struct PhotoCullApp: App {
    @StateObject private var store = LibraryStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 980, minHeight: 620)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}

            // 替换系统自带的空撤销命令（否则系统 ⌘Z 会抢占自定义撤销栈）
            CommandGroup(replacing: .undoRedo) {
                Button("撤销") { store.undo() }
                    .keyboardShortcut("z", modifiers: .command)
            }

            CommandMenu("选片") {
                Button("添加文件夹…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = true
                    panel.message = "选择一个或多个照片文件夹"
                    if panel.runModal() == .OK {
                        store.addFolders(urls: panel.urls)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)

                Divider()

                Button("标记为已选") { store.applyFlagToTargets(.pick) }
                Button("取消标记") { store.applyFlagToTargets(.none) }
                Button("标记为拒绝") { store.applyFlagToTargets(.reject) }
                Button("清除星级") { store.applyStarsToTargets(0) }
                Button("全选当前筛选") { store.selectAllFiltered() }
                    .keyboardShortcut("a", modifiers: .command)

                Divider()

                Button("移到废纸篓") { store.trashSelection() }
                    .keyboardShortcut(.delete, modifiers: .command)
                Button("永久删除当前照片…") { store.requestHardDeleteSelection() }
                    .keyboardShortcut(.delete, modifiers: [.command, .shift])

                Divider()

                Button("复制预览图到剪贴板") { store.copyPreviewToClipboard() }
                    .keyboardShortcut("c", modifiers: .command)
                    .disabled(store.currentItem == nil)

                Divider()

                Button("导出筛选照片…") { store.promptExportFolder() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(store.filteredPhotos.isEmpty)

                Divider()

                Button("重新扫描") { Task { await store.rescan() } }
                    .keyboardShortcut("r", modifiers: .command)
            }

            CommandGroup(after: .appInfo) {
                Button("设置…") { store.showSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
                Button("快捷键与使用说明…") { store.showHelp = true }
                    .keyboardShortcut("/", modifiers: .command)
            }
        }
    }
}
