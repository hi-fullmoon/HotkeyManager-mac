import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 设置快捷键窗口：采用现代 macOS 原生毛玻璃分组卡片风格
/// 点击右侧实体键帽即可重新录制；悬停行内可快速移除（支持撤销）与拖拽排序；顶栏一体化放置添加应用按钮
@MainActor
final class HotkeyListWindowController: NSWindowController {
    /// 窗口关闭回调：AppDelegate 借此释放窗口控制器，关闭后不常驻内存
    var onWindowClose: (() -> Void)?

    private let viewModel: HotkeyListViewModel
    private var toolbarDelegate: HotkeyListToolbarDelegate?

    init(configStore: ConfigStore) {
        self.viewModel = HotkeyListViewModel(configStore: configStore)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "设置快捷键"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified
        window.isOpaque = false
        window.backgroundColor = .clear
        window.tabbingMode = .disallowed
        window.center()
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self

        let toolbarDelegate = HotkeyListToolbarDelegate { [weak self] in
            self?.presentAddAppPanel()
        }
        self.toolbarDelegate = toolbarDelegate
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("HotkeyManager.SettingsToolbar"))
        toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar

        viewModel.onRequestAddApp = { [weak self] in
            self?.presentAddAppPanel()
        }

        buildContentView(in: window)
        viewModel.startObservingWorkspace()
        viewModel.reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    override func showWindow(_ sender: Any?) {
        viewModel.reload()
        viewModel.refreshStatus()
        super.showWindow(sender)
        // LSUIElement 应用需显式激活，窗口才能置前并接收键盘输入
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(sender)
    }

    /// 配置文件被外部编辑或本窗口保存后，同步刷新当前窗口。
    func reloadFromDisk() {
        viewModel.reloadFromDisk()
    }

    // MARK: - 窗口内容组装

    private func buildContentView(in window: NSWindow) {
        let visualEffectView = NSVisualEffectView()
        visualEffectView.material = .underWindowBackground
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .followsWindowActiveState

        let hostingView = NSHostingView(rootView: HotkeyListRootView(viewModel: viewModel))
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(hostingView)

        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: visualEffectView.safeAreaLayoutGuide.topAnchor),
            hostingView.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            hostingView.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
        ])

        window.contentView = visualEffectView
    }

    // MARK: - 添加应用选择器

    private func presentAddAppPanel() {
        guard let window else { return }
        viewModel.cancelRecordingIfNeeded()
        let panel = NSOpenPanel()
        panel.title = "选择应用"
        panel.prompt = "选择"
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.viewModel.addApp(url: url)
        }
    }
}

// MARK: - NSWindowDelegate

extension HotkeyListWindowController: NSWindowDelegate {
    func windowDidBecomeKey(_ notification: Notification) {
        viewModel.refreshStatus()
    }

    /// 关闭窗口时若仍在录制，按取消处理（恢复热键，不保存）并释放视图与图标缓存
    func windowWillClose(_ notification: Notification) {
        viewModel.cleanupOnClose()
        window?.contentView = nil
        window?.toolbar = nil
        toolbarDelegate = nil
        onWindowClose?()
    }
}

// MARK: - 顶栏 Toolbar

@MainActor
private final class HotkeyListToolbarDelegate: NSObject, NSToolbarDelegate {
    private static let titleItemID = NSToolbarItem.Identifier("HotkeyManager.Title")
    private static let addItemID = NSToolbarItem.Identifier("HotkeyManager.AddApp")

    private let onAddApp: () -> Void

    init(onAddApp: @escaping () -> Void) {
        self.onAddApp = onAddApp
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.titleItemID, .flexibleSpace, Self.addItemID]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.titleItemID, .flexibleSpace, Self.addItemID]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.titleItemID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.isNavigational = true
            let hosting = NSHostingView(rootView: ToolbarTitleView())
            hosting.setFrameSize(hosting.fittingSize)
            item.view = hosting
            return item

        case Self.addItemID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "添加应用"
            item.toolTip = "添加应用 (⌘N)"
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "添加应用")
            item.isBordered = true
            item.target = self
            item.action = #selector(addAppAction)
            return item

        default:
            return nil
        }
    }

    @objc private func addAppAction() {
        onAddApp()
    }
}

private struct ToolbarTitleView: View {
    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.78)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 22, height: 22)
                    .shadow(color: Color.accentColor.opacity(0.28), radius: 3, y: 1)

                Image(systemName: "command")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
            }

            Text("快捷键")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 4)
        .fixedSize()
    }
}

// MARK: - ViewModel

@MainActor
private final class HotkeyListViewModel: ObservableObject {
    struct Row: Identifiable {
        let bundleId: String
        let name: String
        let keyDisplay: String
        let keyTokens: [String]
        let icon: NSImage?
        let isRunning: Bool
        let isMissing: Bool

        var id: String { bundleId }
    }

    enum DropPosition: Equatable {
        case before
        case after
    }

    struct ToastState: Equatable {
        let id = UUID()
        let message: String
        let canUndo: Bool
    }

    @Published private(set) var rows: [Row] = []
    @Published var selectedBundleId: String?
    @Published private(set) var recordingBundleId: String?
    @Published var conflictShakeBundleId: String?
    @Published var conflictShakeTrigger: CGFloat = 0
    @Published var scrollTargetBundleId: String?
    @Published var draggingBundleId: String?
    @Published var dropTargetBundleId: String?
    @Published var dropPosition: DropPosition?
    @Published private(set) var isHotkeysSuspended = false
    @Published private(set) var toast: ToastState?

    var onRequestAddApp: (() -> Void)?

    private let configStore: ConfigStore
    private let recorder = HotkeyRecorder()
    private var config = AppConfig()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var toastDismissWorkItem: DispatchWorkItem?
    private var undoAction: (() -> Void)?

    init(configStore: ConfigStore) {
        self.configStore = configStore
        self.isHotkeysSuspended = HotKeyManager.shared.isSuspended
    }

    // MARK: - 生命周期与系统监听

    func startObservingWorkspace() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshRunningStates()
            }
        }
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshRunningStates()
            }
        }
        workspaceObservers = [launchObserver, terminateObserver]
    }

    func cleanupOnClose() {
        if recorder.isRecording {
            recorder.cancel()
        }
        recordingBundleId = nil
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        undoAction = nil
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        rows.removeAll()
    }

    func refreshStatus() {
        isHotkeysSuspended = HotKeyManager.shared.isSuspended
    }

    // MARK: - 数据加载与图标缓存

    func reload() {
        // 临时的无效 JSON 不应把窗口清空；保持最后一次有效配置，等待下一次文件事件。
        guard let loaded = configStore.load() else { return }
        apply(loaded)
    }

    func reloadFromDisk() {
        guard let loaded = configStore.load(), loaded != config else { return }
        if recorder.isRecording { recorder.cancel() }
        apply(loaded)
    }

    private func apply(_ loaded: AppConfig) {
        // 配置热重载通常只改变快捷键或顺序；复用现有名称和已缩放图标，
        // 避免每次保存都重新解码应用的大尺寸图标。
        var cachedRows: [String: Row] = [:]
        for row in rows {
            cachedRows[row.bundleId] = row
        }
        var runningApps: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let bundleId = app.bundleIdentifier {
                runningApps[bundleId] = app
            }
        }

        config = loaded
        rows = config.hotkeys.map { entry in
            let isRunning = runningApps[entry.bundleId] != nil
            let resolved: (name: String, icon: NSImage?, isMissing: Bool)
            if let cached = cachedRows[entry.bundleId], !cached.isMissing || !isRunning {
                resolved = (cached.name, cached.icon, cached.isMissing)
            } else {
                resolved = Self.resolve(bundleId: entry.bundleId, runningApps: runningApps)
            }

            let parsedDisplay = KeyCodeMap.parse(entry.key)?.display
            let display = parsedDisplay ?? (entry.key.isEmpty ? "未设置" : entry.key)
            let tokens = entry.key.isEmpty ? [] : Self.keycapTokens(from: display)

            return Row(
                bundleId: entry.bundleId,
                name: resolved.name,
                keyDisplay: display,
                keyTokens: tokens,
                icon: resolved.icon,
                isRunning: isRunning,
                isMissing: resolved.isMissing
            )
        }
        refreshStatus()
    }

    private func refreshRunningStates() {
        var runningApps: [String: NSRunningApplication] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let bundleId = app.bundleIdentifier {
                runningApps[bundleId] = app
            }
        }

        rows = rows.map { row in
            let running = runningApps[row.bundleId] != nil
            // 若此前处于缺失态但应用刚启动，顺便重新解析名称与图标
            if running && row.isMissing {
                let resolved = Self.resolve(bundleId: row.bundleId, runningApps: runningApps)
                return Row(
                    bundleId: row.bundleId,
                    name: resolved.name,
                    keyDisplay: row.keyDisplay,
                    keyTokens: row.keyTokens,
                    icon: resolved.icon,
                    isRunning: true,
                    isMissing: resolved.isMissing
                )
            }
            guard row.isRunning != running else { return row }
            return Row(
                bundleId: row.bundleId,
                name: row.name,
                keyDisplay: row.keyDisplay,
                keyTokens: row.keyTokens,
                icon: row.icon,
                isRunning: running,
                isMissing: row.isMissing
            )
        }
    }

    /// 应用名与图标由 bundleId 推导：运行中取实时信息，未运行从 .app 包推导
    private static func resolve(
        bundleId: String,
        runningApps: [String: NSRunningApplication]? = nil
    ) -> (name: String, icon: NSImage?, isMissing: Bool) {
        let app: NSRunningApplication?
        if let runningApps {
            app = runningApps[bundleId]
        } else {
            app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleId })
        }
        if let app {
            return (app.localizedName ?? bundleId, downscaledIcon(app.icon), false)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            let name = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
            return (name.isEmpty ? bundleId : name, downscaledIcon(NSWorkspace.shared.icon(forFile: url.path)), false)
        }
        return (shortName(from: bundleId), nil, true)
    }

    /// 未安装应用从 bundleId 末段提取可读短名（如 com.vivo.pcsuite.vivoScreen → vivoScreen）
    private static func shortName(from bundleId: String) -> String {
        let parts = bundleId.split(separator: ".")
        if let last = parts.last, !last.isEmpty {
            return String(last)
        }
        return bundleId
    }

    /// app.icon / icon(forFile:) 返回的 NSImage 最大带 1024×1024 位图（单张数 MB），
    /// 行内图标为 28pt，统一重绘为 56×56 px（28pt @2x）再交给行缓存，避免高内存占用
    private static func downscaledIcon(_ icon: NSImage?) -> NSImage? {
        guard let icon else { return nil }
        let pointSide: CGFloat = 28
        let pixelSide = Int(pointSide * 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSide, pixelsHigh: pixelSide,
            bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return icon }
        rep.size = NSSize(width: pointSide, height: pointSide)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(
            in: NSRect(x: 0, y: 0, width: pointSide, height: pointSide),
            from: .zero,
            operation: .sourceOver,
            fraction: 1
        )
        NSGraphicsContext.restoreGraphicsState()
        let scaled = NSImage(size: NSSize(width: pointSide, height: pointSide))
        scaled.addRepresentation(rep)
        return scaled
    }

    /// 将展示字符串（如 "⌘1"、"⌃⌥SPACE"）拆分为独立实体键帽令牌
    private static func keycapTokens(from display: String) -> [String] {
        let modifierSymbols: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
        var tokens: [String] = []
        var remainder = ""
        for ch in display {
            if remainder.isEmpty && modifierSymbols.contains(ch) {
                tokens.append(String(ch))
            } else {
                remainder.append(ch)
            }
        }
        if !remainder.isEmpty {
            tokens.append(prettyKeyLabel(remainder))
        }
        return tokens
    }

    private static func prettyKeyLabel(_ raw: String) -> String {
        switch raw.uppercased() {
        case "SPACE": return "Space"
        case "RETURN", "ENTER": return "↵"
        case "TAB": return "⇥"
        case "DELETE", "BACKSPACE": return "⌫"
        case "ESCAPE", "ESC": return "Esc"
        case "UP": return "↑"
        case "DOWN": return "↓"
        case "LEFT": return "←"
        case "RIGHT": return "→"
        default: return raw
        }
    }

    // MARK: - 快捷键录制

    func cancelRecordingIfNeeded() {
        if recorder.isRecording {
            recorder.cancel()
        }
        recordingBundleId = nil
        refreshStatus()
    }

    func toggleRecording(for row: Row) {
        let wasRecordingThis = recorder.isRecording && recordingBundleId == row.bundleId
        if recorder.isRecording {
            recorder.cancel()
        }
        if wasRecordingThis {
            refreshStatus()
            return
        }

        selectedBundleId = row.bundleId
        recordingBundleId = row.bundleId
        refreshStatus()

        let targetBundleId = row.bundleId
        recorder.onUnrecognized = { [weak self] in
            NSSound.beep()
            self?.showToast("需配合 ⌘/⌥/⌃/⇧ 修饰键（功能键除外）")
        }
        recorder.onFinish = { [weak self] combo in
            guard let self else { return }
            self.recordingBundleId = nil
            self.refreshStatus()
            guard let combo else { return } // Esc / 再点按钮取消
            self.applyRecorded(combo, to: targetBundleId)
        }
        recorder.start()
        refreshStatus()
    }

    private func applyRecorded(_ combo: String, to targetBundleId: String) {
        guard var updated = configStore.load(),
              let latestIndex = updated.hotkeys.firstIndex(where: { $0.bundleId == targetBundleId }) else {
            showToast("目标应用已被外部移除，列表已刷新")
            reload()
            return
        }

        if let conflictingEntry = findKeyConflict(combo, in: updated, excluding: latestIndex) {
            let display = KeyCodeMap.parse(combo)?.display ?? combo
            let conflictName = rows.first(where: { $0.bundleId == conflictingEntry.bundleId })?.name
                ?? Self.resolve(bundleId: conflictingEntry.bundleId).name
            NSSound.beep()
            triggerConflictShake(for: targetBundleId)
            showToast("快捷键 \(display) 已被「\(conflictName)」占用")
            return
        }

        updated.hotkeys[latestIndex].key = combo
        let display = KeyCodeMap.parse(combo)?.display ?? combo
        guard configStore.save(updated) else {
            Notify.send(title: "HotkeyManager", body: "保存配置失败，详见日志")
            return
        }

        let appName = rows.first(where: { $0.bundleId == targetBundleId })?.name
            ?? Self.resolve(bundleId: targetBundleId).name
        reload()
        selectedBundleId = targetBundleId
        showToast("已将「\(appName)」快捷键更新为 \(display)")
    }

    private func findKeyConflict(
        _ combo: String,
        in candidate: AppConfig,
        excluding index: Int?
    ) -> HotkeyEntry? {
        guard let newCombo = KeyCodeMap.parse(combo) else { return nil }
        for (i, entry) in candidate.hotkeys.enumerated() {
            if let index, i == index { continue }
            guard let existing = KeyCodeMap.parse(entry.key) else { continue }
            if existing.keyCode == newCombo.keyCode && existing.modifiers == newCombo.modifiers {
                return entry
            }
        }
        return nil
    }

    private func triggerConflictShake(for bundleId: String) {
        conflictShakeBundleId = bundleId
        withAnimation(.default) {
            conflictShakeTrigger += 1
        }
    }

    // MARK: - 添加与移除（含撤销）

    func requestAddApp() {
        onRequestAddApp?()
    }

    func addApp(url: URL) {
        guard let bundle = Bundle(url: url), let bundleId = bundle.bundleIdentifier else {
            Notify.send(title: "HotkeyManager", body: "无法读取该应用的 Bundle ID")
            return
        }

        guard var updated = configStore.load() else {
            Notify.send(title: "HotkeyManager", body: "配置文件当前不可读，请修正后重试")
            return
        }

        if updated.hotkeys.contains(where: { $0.bundleId == bundleId }) {
            reload()
            selectedBundleId = bundleId
            scrollTargetBundleId = bundleId
            let existingName = rows.first(where: { $0.bundleId == bundleId })?.name ?? bundleId
            showToast("「\(existingName)」已在列表中")
            return
        }

        var entry = HotkeyEntry()
        entry.bundleId = bundleId
        updated.hotkeys.append(entry)
        guard configStore.save(updated) else {
            Notify.send(title: "HotkeyManager", body: "保存配置失败，详见日志")
            return
        }

        reload()
        selectedBundleId = bundleId
        scrollTargetBundleId = bundleId
        let addedName = rows.first(where: { $0.bundleId == bundleId })?.name ?? bundleId
        showToast("已添加「\(addedName)」，点击右侧录制")
    }

    func removeRow(_ row: Row) {
        if recorder.isRecording {
            recorder.cancel()
        }
        guard var updated = configStore.load(),
              let latestIndex = updated.hotkeys.firstIndex(where: { $0.bundleId == row.bundleId }) else {
            reload()
            return
        }

        let removedEntry = updated.hotkeys.remove(at: latestIndex)
        guard configStore.save(updated) else {
            Notify.send(title: "HotkeyManager", body: "保存配置失败，详见日志")
            return
        }

        if selectedBundleId == row.bundleId {
            selectedBundleId = nil
        }
        reload()

        showToast("已移除「\(row.name)」", undo: { [weak self] in
            self?.restoreRemovedEntry(removedEntry, preferredIndex: latestIndex, displayName: row.name)
        })
    }

    private func restoreRemovedEntry(_ entry: HotkeyEntry, preferredIndex: Int, displayName: String) {
        guard var updated = configStore.load() else { return }
        guard !updated.hotkeys.contains(where: { $0.bundleId == entry.bundleId }) else {
            reload()
            return
        }
        var restored = entry
        if !restored.key.isEmpty && findKeyConflict(restored.key, in: updated, excluding: nil) != nil {
            restored.key = ""
        }
        let insertIndex = min(preferredIndex, updated.hotkeys.count)
        updated.hotkeys.insert(restored, at: insertIndex)
        guard configStore.save(updated) else {
            Notify.send(title: "HotkeyManager", body: "恢复配置失败，详见日志")
            return
        }
        reload()
        selectedBundleId = restored.bundleId
        scrollTargetBundleId = restored.bundleId
        showToast("已恢复「\(displayName)」")
    }

    // MARK: - 拖拽排序

    func beginDrag(bundleId: String) {
        draggingBundleId = bundleId
        dropTargetBundleId = nil
        dropPosition = nil
    }

    func updateDrop(targetBundleId: String, position: DropPosition) {
        guard let sourceId = draggingBundleId,
              let fromIndex = rows.firstIndex(where: { $0.bundleId == sourceId }),
              let targetIndex = rows.firstIndex(where: { $0.bundleId == targetBundleId }) else {
            dropTargetBundleId = nil
            dropPosition = nil
            return
        }

        let destinationIndex = position == .before ? targetIndex : targetIndex + 1
        // 落回原地（源行自身或其紧邻位置）不显示插入指示线
        if destinationIndex == fromIndex || destinationIndex == fromIndex + 1 {
            dropTargetBundleId = nil
            dropPosition = nil
            return
        }

        if dropTargetBundleId != targetBundleId || dropPosition != position {
            dropTargetBundleId = targetBundleId
            dropPosition = position
        }
    }

    func clearDropHighlight(for bundleId: String) {
        if dropTargetBundleId == bundleId {
            dropTargetBundleId = nil
            dropPosition = nil
        }
    }

    func endDrag() {
        draggingBundleId = nil
        dropTargetBundleId = nil
        dropPosition = nil
    }

    func commitDrop(sourceBundleId: String, targetBundleId: String, position: DropPosition) -> Bool {
        defer { endDrag() }

        guard let fromInRows = rows.firstIndex(where: { $0.bundleId == sourceBundleId }),
              let targetInRows = rows.firstIndex(where: { $0.bundleId == targetBundleId }) else {
            return false
        }
        let destinationInRows = position == .before ? targetInRows : targetInRows + 1
        guard destinationInRows != fromInRows, destinationInRows != fromInRows + 1 else {
            return false
        }

        if recorder.isRecording { recorder.cancel() }

        guard var updated = configStore.load(),
              let latestFrom = updated.hotkeys.firstIndex(where: { $0.bundleId == sourceBundleId }) else {
            reload()
            return false
        }

        let movedEntry = updated.hotkeys.remove(at: latestFrom)
        let insertionIndex: Int
        if let latestTarget = updated.hotkeys.firstIndex(where: { $0.bundleId == targetBundleId }) {
            insertionIndex = position == .before ? latestTarget : latestTarget + 1
        } else {
            insertionIndex = updated.hotkeys.endIndex
        }
        updated.hotkeys.insert(movedEntry, at: insertionIndex)

        guard configStore.save(updated) else {
            Notify.send(title: "HotkeyManager", body: "保存配置失败，详见日志")
            reload()
            return false
        }

        withAnimation(.easeInOut(duration: 0.18)) {
            reload()
            selectedBundleId = sourceBundleId
        }
        return true
    }

    // MARK: - 配置文件与提示条

    func openConfigInEditor() {
        configStore.openInEditor()
    }

    func performUndo() {
        let action = undoAction
        dismissToast()
        action?()
    }

    private func showToast(_ message: String, undo: (() -> Void)? = nil) {
        toastDismissWorkItem?.cancel()
        undoAction = undo
        withAnimation(.easeOut(duration: 0.18)) {
            toast = ToastState(message: message, canUndo: undo != nil)
        }
        let item = DispatchWorkItem { [weak self] in
            self?.dismissToast()
        }
        toastDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.6, execute: item)
    }

    private func dismissToast() {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        undoAction = nil
        withAnimation(.easeIn(duration: 0.16)) {
            toast = nil
        }
    }
}

// MARK: - SwiftUI 视图

private struct HotkeyListRootView: View {
    @ObservedObject var viewModel: HotkeyListViewModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var isConfigLinkHovered = false

    var body: some View {
        VStack(spacing: 0) {
            // 顶部说明与数量摘要
            HStack(alignment: .firstTextBaseline) {
                Text("点击右侧键帽录制，拖拽调整顺序")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(viewModel.rows.isEmpty ? "尚未添加" : "\(viewModel.rows.count) 个应用")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 10)

            // 圆角分组卡片主体
            ZStack(alignment: .bottom) {
                groupedCard
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)

                if let toast = viewModel.toast {
                    ToastBannerView(
                        message: toast.message,
                        canUndo: toast.canUndo,
                        onUndo: { viewModel.performUndo() }
                    )
                    .padding(.horizontal, 20)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // 极简底部状态栏
            footerBar
        }
        .background(
            Button("") { viewModel.requestAddApp() }
                .keyboardShortcut("n", modifiers: .command)
                .hidden()
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var groupedCard: some View {
        let cardFill = colorScheme == .dark
            ? Color.white.opacity(0.065)
            : Color.white.opacity(0.78)
        let cardBorder = colorScheme == .dark
            ? Color.white.opacity(0.11)
            : Color.black.opacity(0.075)

        return Group {
            if viewModel.rows.isEmpty {
                EmptyHotkeysView(onAddApp: { viewModel.requestAddApp() })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            ForEach(Array(viewModel.rows.enumerated()), id: \.element.id) { index, row in
                                HotkeyRowView(
                                    row: row,
                                    isSelected: viewModel.selectedBundleId == row.bundleId,
                                    isRecording: viewModel.recordingBundleId == row.bundleId,
                                    isDragging: viewModel.draggingBundleId == row.bundleId,
                                    dropPosition: viewModel.dropTargetBundleId == row.bundleId ? viewModel.dropPosition : nil,
                                    shakeTrigger: viewModel.conflictShakeBundleId == row.bundleId ? viewModel.conflictShakeTrigger : 0,
                                    onSelect: { viewModel.selectedBundleId = row.bundleId },
                                    onToggleRecord: { viewModel.toggleRecording(for: row) },
                                    onRemove: { viewModel.removeRow(row) },
                                    onHoverChange: { hovering in
                                        if hovering, viewModel.draggingBundleId != nil {
                                            // 拖拽被系统取消后，重新悬停时兜底清理残留拖拽态
                                            viewModel.endDrag()
                                        }
                                    }
                                )
                                .id(row.id)
                                .onDrag {
                                    viewModel.beginDrag(bundleId: row.bundleId)
                                    return NSItemProvider(object: row.bundleId as NSString)
                                }
                                .onDrop(
                                    of: [.plainText],
                                    delegate: HotkeyRowDropDelegate(
                                        targetBundleId: row.bundleId,
                                        viewModel: viewModel
                                    )
                                )

                                if index < viewModel.rows.count - 1 {
                                    Divider()
                                        .opacity(colorScheme == .dark ? 0.38 : 0.6)
                                        .padding(.leading, 56)
                                }
                            }
                        }
                    }
                    .onChange(of: viewModel.scrollTargetBundleId) { targetId in
                        guard let targetId else { return }
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(targetId, anchor: .center)
                        }
                        viewModel.scrollTargetBundleId = nil
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(cardFill)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.05),
            radius: 8,
            y: 2
        )
    }

    private var footerBar: some View {
        let isRecording = viewModel.recordingBundleId != nil
        let dotColor: Color = isRecording
            ? .orange
            : (viewModel.isHotkeysSuspended ? Color.secondary.opacity(0.6) : .green)
        let statusText: String = isRecording
            ? "录制中（按 Esc 取消）"
            : (viewModel.isHotkeysSuspended ? "全局热键已暂停" : "全局热键运行中")

        return HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(action: { viewModel.openConfigInEditor() }) {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11))
                    Text("config.json")
                        .font(.system(size: 11.5))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .onHover { inside in
                guard inside != isConfigLinkHovered else { return }
                isConfigLinkHovered = inside
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
            .onDisappear {
                if isConfigLinkHovered {
                    isConfigLinkHovered = false
                    NSCursor.pop()
                }
            }
            .help("用默认编辑器打开配置文件")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(
            colorScheme == .dark
                ? Color.white.opacity(0.025)
                : Color.black.opacity(0.02)
        )
        .overlay(alignment: .top) {
            Divider().opacity(colorScheme == .dark ? 0.35 : 0.55)
        }
    }
}

// MARK: - 单行视图

private struct HotkeyRowView: View {
    let row: HotkeyListViewModel.Row
    let isSelected: Bool
    let isRecording: Bool
    let isDragging: Bool
    let dropPosition: HotkeyListViewModel.DropPosition?
    let shakeTrigger: CGFloat
    let onSelect: () -> Void
    let onToggleRecord: () -> Void
    let onRemove: () -> Void
    let onHoverChange: (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isRowHovered = false
    @State private var isRemoveHovered = false

    var body: some View {
        HStack(spacing: 10) {
            // 悬停渐显 6 点拖拽手柄
            DragGripIcon()
                .frame(width: 10, height: 14)
                .foregroundStyle(.secondary)
                .opacity(isRowHovered || isDragging ? 0.5 : 0)
                .animation(.easeInOut(duration: 0.14), value: isRowHovered)

            // 应用图标 + 运行中状态绿点 / 缺失虚线占位
            AppIconView(
                icon: row.icon,
                isRunning: row.isRunning,
                isMissing: row.isMissing
            )

            // 应用名称与未安装兜底信息
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(row.isMissing ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if row.isMissing {
                        Text("未安装")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(colorScheme == .dark ? Color.orange.opacity(0.95) : Color.orange)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.orange.opacity(colorScheme == .dark ? 0.18 : 0.13))
                            )
                    }
                }

                if row.isMissing && row.bundleId != row.name {
                    Text(row.bundleId)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 右侧：悬停渐显移除按钮 + 实体快捷键帽
            HStack(spacing: 8) {
                Button(action: onRemove) {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isRemoveHovered ? Color.red : Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isRemoveHovered ? Color.red.opacity(colorScheme == .dark ? 0.2 : 0.12) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .opacity(isRowHovered || isSelected ? 1 : 0)
                .allowsHitTesting(isRowHovered || isSelected)
                .onHover { isRemoveHovered = $0 }
                .help("移除「\(row.name)」")
                .animation(.easeInOut(duration: 0.14), value: isRowHovered)

                KeycapButtonView(
                    tokens: row.keyTokens,
                    isRecording: isRecording,
                    action: onToggleRecord
                )
                .modifier(HorizontalShakeEffect(animatableData: shakeTrigger))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .background(rowBackground)
        .opacity(isDragging ? 0.45 : 1)
        .overlay(alignment: .top) {
            if dropPosition == .before {
                DropInsertionLine()
            }
        }
        .overlay(alignment: .bottom) {
            if dropPosition == .after {
                DropInsertionLine()
            }
        }
        .onTapGesture {
            onSelect()
        }
        .onHover { hovering in
            isRowHovered = hovering
            onHoverChange(hovering)
        }
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10)
        }
        if isRowHovered {
            return colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.032)
        }
        return Color.clear
    }
}

// MARK: - 应用图标与占位图

private struct AppIconView: View {
    let icon: NSImage?
    let isRunning: Bool
    let isMissing: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colorScheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.025))
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            Color.secondary.opacity(0.4),
                            style: StrokeStyle(lineWidth: 1.2, dash: [3.5, 2.5])
                        )
                    Image(systemName: isMissing ? "exclamationmark" : "app")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 28, height: 28)
            }

            if isRunning {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6.5, height: 6.5)
                    .overlay(
                        Circle()
                            .stroke(
                                colorScheme == .dark ? Color(white: 0.18) : Color.white,
                                lineWidth: 1.5
                            )
                    )
                    .offset(x: 1, y: 1)
                    .help("正在运行")
            }
        }
        .frame(width: 28, height: 28)
    }
}

// MARK: - 实体质感键帽按钮

private struct KeycapButtonView: View {
    let tokens: [String]
    let isRecording: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var pulse = false

    var body: some View {
        Button(action: action) {
            content
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isRecording ? "按下新快捷键，或按 Esc 取消" : "点击录制快捷键")
    }

    @ViewBuilder
    private var content: some View {
        if isRecording {
            HStack(spacing: 5) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 6, height: 6)
                    .opacity(pulse ? 0.35 : 1)
                Text("按下快捷键…")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .frame(minWidth: 98, minHeight: 26, maxHeight: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.orange)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color.orange.opacity(pulse ? 0.15 : 0.55), lineWidth: pulse ? 5 : 2)
            )
            .onAppear {
                pulse = false
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .onDisappear {
                pulse = false
            }
        } else if tokens.isEmpty {
            Text("录制快捷键")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 10)
                .frame(minWidth: 82, minHeight: 26, maxHeight: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.accentColor.opacity(isHovered ? 0.16 : 0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            Color.accentColor.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1, dash: [3.5, 2.5])
                        )
                )
        } else {
            HStack(spacing: 4) {
                ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                    Text(token)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.92) : Color.primary)
                        .padding(.horizontal, token.count > 1 ? 7 : 6)
                        .frame(minWidth: 24, minHeight: 24, maxHeight: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(keycapBackground)
                                .shadow(
                                    color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.08),
                                    radius: 1,
                                    y: 1
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(keycapBorder, lineWidth: 0.75)
                        )
                }
            }
            .padding(2)
            .contentShape(Rectangle())
        }
    }

    private var keycapBackground: some ShapeStyle {
        if colorScheme == .dark {
            return LinearGradient(
                colors: [
                    Color.white.opacity(isHovered ? 0.20 : 0.14),
                    Color.white.opacity(isHovered ? 0.12 : 0.08),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [
                Color.white,
                Color(white: isHovered ? 0.92 : 0.955),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var keycapBorder: Color {
        if isHovered {
            return Color.accentColor.opacity(0.55)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.16)
            : Color.black.opacity(0.14)
    }
}

// MARK: - 辅助视觉组件

private struct DragGripIcon: View {
    var body: some View {
        VStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Circle().frame(width: 2.4, height: 2.4)
                    Circle().frame(width: 2.4, height: 2.4)
                }
            }
        }
    }
}

private struct DropInsertionLine: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
        }
        .padding(.horizontal, 10)
    }
}

private struct EmptyHotkeysView: View {
    let onAddApp: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "keyboard.badge.ellipsis")
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(.tertiary)
            Text("还没有应用快捷键")
                .font(.system(size: 14, weight: .medium))
            Text("点击右上角「+」开始设置")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Button("添加第一个应用…", action: onAddApp)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 4)
        }
        .padding(24)
    }
}

private struct ToastBannerView: View {
    let message: String
    let canUndo: Bool
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)

            if canUndo {
                Button("撤销", action: onUndo)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.45, green: 0.75, blue: 1.0))
                    .buttonStyle(.plain)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .background(
            Capsule(style: .continuous)
                .fill(Color(white: 0.12).opacity(0.92))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 10, y: 4)
    }
}

private struct HorizontalShakeEffect: GeometryEffect {
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = sin(animatableData * .pi * 6) * 5
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}

// MARK: - 拖拽排序 DropDelegate

@MainActor
private struct HotkeyRowDropDelegate: DropDelegate {
    let targetBundleId: String
    let viewModel: HotkeyListViewModel

    /// 只允许来自本列表的拖拽，拒绝外部文本拖入
    func validateDrop(info: DropInfo) -> Bool {
        viewModel.draggingBundleId != nil
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard viewModel.draggingBundleId != nil else {
            return DropProposal(operation: .forbidden)
        }
        let position: HotkeyListViewModel.DropPosition = info.location.y < 24 ? .before : .after
        viewModel.updateDrop(targetBundleId: targetBundleId, position: position)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        viewModel.clearDropHighlight(for: targetBundleId)
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let sourceId = viewModel.draggingBundleId else {
            viewModel.endDrag()
            return false
        }
        let position: HotkeyListViewModel.DropPosition = info.location.y < 24 ? .before : .after
        return viewModel.commitDrop(
            sourceBundleId: sourceId,
            targetBundleId: targetBundleId,
            position: position
        )
    }
}
