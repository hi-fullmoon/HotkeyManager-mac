import AppKit
import QuartzCore
import UniformTypeIdentifiers

/// 设置快捷键窗口：纯 AppKit 实现的现代 macOS 毛玻璃分组卡片风格
/// 不引入 SwiftUI / Combine，确保常驻与开窗关闭后的极低内存占用
@MainActor
final class HotkeyListWindowController: NSWindowController {
    private struct Row {
        let bundleId: String
        let name: String
        let keyDisplay: String
        let keyTokens: [String]
        let icon: NSImage?
        let isRunning: Bool
        let isMissing: Bool
    }

    /// 窗口关闭回调：AppDelegate 借此释放窗口控制器，关闭后不常驻内存
    var onWindowClose: (() -> Void)?

    private let configStore: ConfigStore
    private let recorder = HotkeyRecorder()
    private var config = AppConfig()
    private var rows: [Row] = []

    /// 正在录制的应用标识，nil 表示未在录制
    private var recordingBundleId: String?

    /// 行内拖拽排序用的私有粘贴板类型
    private static let rowDragType = NSPasteboard.PasteboardType("dev.hotkeymanager.row")
    private static let rowCellIdentifier = NSUserInterfaceItemIdentifier("HotkeyRowCell")

    /// 正在拖拽的应用标识（validateDrop 过滤原地放置用）
    private var dragSourceBundleId: String?

    private var toolbarDelegate: HotkeyListToolbarDelegate?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var toastDismissWorkItem: DispatchWorkItem?
    private var undoAction: (() -> Void)?

    private let countLabel = NSTextField(labelWithString: "")
    private let cardContainer = CardContainerView()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyStateView = EmptyHotkeysView()
    private let toastView = ToastBannerView()
    private let footerView = FooterBarView()

    init(configStore: ConfigStore) {
        self.configStore = configStore

        let window = HotkeyListWindow(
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
        window.onCommandN = { [weak self] in
            self?.presentAddAppPanel()
        }

        let toolbarDelegate = HotkeyListToolbarDelegate { [weak self] in
            self?.presentAddAppPanel()
        }
        self.toolbarDelegate = toolbarDelegate
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("HotkeyManager.SettingsToolbar"))
        toolbar.delegate = toolbarDelegate
        toolbar.displayMode = .iconOnly
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar

        buildUI(in: window)
        startObservingWorkspace()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    override func showWindow(_ sender: Any?) {
        reload()
        refreshStatusFooter()
        super.showWindow(sender)
        fitTableColumnToVisibleWidth()
        // LSUIElement 应用需显式激活，窗口才能置前并接收键盘输入
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(sender)
    }

    /// 配置文件被外部编辑或本窗口保存后，同步刷新当前窗口。
    func reloadFromDisk() {
        guard let loaded = configStore.load(), loaded != config else { return }
        cancelRecordingIfNeeded()
        apply(loaded)
    }

    // MARK: - 界面搭建

    private func buildUI(in window: NSWindow) {
        let visualEffectView = NSVisualEffectView()
        visualEffectView.material = .underWindowBackground
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .followsWindowActiveState

        // 顶部说明与数量摘要
        let subtitleLabel = NSTextField(labelWithString: "点击右侧键帽录制，拖拽调整顺序")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        visualEffectView.addSubview(subtitleLabel)
        visualEffectView.addSubview(countLabel)

        // 圆角分组卡片
        cardContainer.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(cardContainer)

        let column = NSTableColumn(identifier: Self.rowCellIdentifier)
        column.width = 368
        column.minWidth = 200
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.style = .plain
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.autoresizingMask = [.width]
        tableView.dataSource = self
        tableView.delegate = self
        tableView.registerForDraggedTypes([Self.rowDragType])
        tableView.draggingDestinationFeedbackStyle = .gap

        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.contentClipView.addSubview(scrollView)

        emptyStateView.onAddApp = { [weak self] in
            self?.presentAddAppPanel()
        }
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.contentClipView.addSubview(emptyStateView)

        // 内联提示条（支持一键撤销）
        toastView.onUndo = { [weak self] in
            self?.performUndo()
        }
        toastView.isHidden = true
        toastView.alphaValue = 0
        toastView.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(toastView)

        // 底部极简状态栏
        footerView.onOpenConfig = { [weak self] in
            self?.configStore.openInEditor()
        }
        footerView.translatesAutoresizingMaskIntoConstraints = false
        visualEffectView.addSubview(footerView)

        NSLayoutConstraint.activate([
            subtitleLabel.topAnchor.constraint(equalTo: visualEffectView.safeAreaLayoutGuide.topAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor, constant: 18),

            countLabel.centerYAnchor.constraint(equalTo: subtitleLabel.centerYAnchor),
            countLabel.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor, constant: -18),
            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: subtitleLabel.trailingAnchor, constant: 8),

            cardContainer.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 10),
            cardContainer.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor, constant: 16),
            cardContainer.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor, constant: -16),
            cardContainer.bottomAnchor.constraint(equalTo: footerView.topAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: cardContainer.contentClipView.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: cardContainer.contentClipView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: cardContainer.contentClipView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: cardContainer.contentClipView.bottomAnchor),

            emptyStateView.centerXAnchor.constraint(equalTo: cardContainer.contentClipView.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: cardContainer.contentClipView.centerYAnchor),
            emptyStateView.leadingAnchor.constraint(greaterThanOrEqualTo: cardContainer.contentClipView.leadingAnchor, constant: 20),
            emptyStateView.trailingAnchor.constraint(lessThanOrEqualTo: cardContainer.contentClipView.trailingAnchor, constant: -20),

            toastView.centerXAnchor.constraint(equalTo: cardContainer.centerXAnchor),
            toastView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor, constant: -10),
            toastView.leadingAnchor.constraint(greaterThanOrEqualTo: cardContainer.leadingAnchor, constant: 12),
            toastView.trailingAnchor.constraint(lessThanOrEqualTo: cardContainer.trailingAnchor, constant: -12),

            footerView.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
            footerView.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
            footerView.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor),
            footerView.heightAnchor.constraint(equalToConstant: 33),
        ])

        window.contentView = visualEffectView
        DispatchQueue.main.async { [weak self] in
            self?.fitTableColumnToVisibleWidth()
        }
    }

    private func fitTableColumnToVisibleWidth() {
        let visibleWidth = scrollView.contentView.bounds.width
        guard visibleWidth > 0 else { return }
        var frame = tableView.frame
        frame.size.width = visibleWidth
        tableView.frame = frame
        tableView.tableColumns.first?.width = visibleWidth
    }

    // MARK: - 生命周期与系统应用监听

    private func startObservingWorkspace() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceEvent(notification, isRunning: true)
            }
        }
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceEvent(notification, isRunning: false)
            }
        }
        workspaceObservers = [launchObserver, terminateObserver]
    }

    /// 增量处理单个应用的启动/退出事件，避免全量拉取 NSWorkspace.runningApplications
    private func handleWorkspaceEvent(_ notification: Notification, isRunning: Bool) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleId = app.bundleIdentifier,
              let rowIndex = rows.firstIndex(where: { $0.bundleId == bundleId }) else { return }

        let oldRow = rows[rowIndex]
        if isRunning && oldRow.isMissing {
            let resolved = autoreleasepool {
                Self.resolve(bundleId: bundleId, runningApp: app)
            }
            rows[rowIndex] = Row(
                bundleId: oldRow.bundleId,
                name: resolved.name,
                keyDisplay: oldRow.keyDisplay,
                keyTokens: oldRow.keyTokens,
                icon: resolved.icon,
                isRunning: true,
                isMissing: resolved.isMissing
            )
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: rowIndex))
            tableView.reloadData(forRowIndexes: IndexSet(integer: rowIndex), columnIndexes: IndexSet(integer: 0))
            return
        }

        guard oldRow.isRunning != isRunning else { return }
        rows[rowIndex] = Row(
            bundleId: oldRow.bundleId,
            name: oldRow.name,
            keyDisplay: oldRow.keyDisplay,
            keyTokens: oldRow.keyTokens,
            icon: oldRow.icon,
            isRunning: isRunning,
            isMissing: oldRow.isMissing
        )
        tableView.reloadData(forRowIndexes: IndexSet(integer: rowIndex), columnIndexes: IndexSet(integer: 0))
    }

    // MARK: - 数据加载与图标降采样缓存

    private func reload() {
        // 临时的无效 JSON 不应把窗口清空；保持最后一次有效配置，等待下一次文件事件。
        guard let loaded = configStore.load() else { return }
        apply(loaded)
    }

    private func apply(_ loaded: AppConfig) {
        // 配置热重载通常只改变快捷键或顺序；复用现有名称和已缩放图标，
        // 避免每次保存都重新解码应用的大尺寸图标。
        var cachedRows: [String: Row] = [:]
        cachedRows.reserveCapacity(rows.count)
        for row in rows {
            cachedRows[row.bundleId] = row
        }

        config = loaded
        rows = config.hotkeys.map { entry in
            autoreleasepool {
                let runningApp = NSRunningApplication.runningApplications(
                    withBundleIdentifier: entry.bundleId
                ).first
                let isRunning = runningApp != nil
                let resolved: (name: String, icon: NSImage?, isMissing: Bool)
                if let cached = cachedRows[entry.bundleId], !cached.isMissing || !isRunning {
                    resolved = (cached.name, cached.icon, cached.isMissing)
                } else {
                    resolved = Self.resolve(bundleId: entry.bundleId, runningApp: runningApp)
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
        }

        tableView.reloadData()
        updateUIState()
    }

    private func updateUIState() {
        let count = rows.count
        emptyStateView.isHidden = count != 0
        scrollView.isHidden = count == 0
        countLabel.stringValue = count == 0 ? "尚未添加" : "\(count) 个应用"
        refreshStatusFooter()
    }

    private func refreshStatusFooter() {
        if recordingBundleId != nil {
            footerView.updateStatus(.recording)
        } else if HotKeyManager.shared.isSuspended {
            footerView.updateStatus(.paused)
        } else {
            footerView.updateStatus(.active)
        }
    }

    /// 应用名与图标由 bundleId 推导：运行中取实时信息，未运行从 .app 包推导
    private static func resolve(
        bundleId: String,
        runningApp: NSRunningApplication? = nil
    ) -> (name: String, icon: NSImage?, isMissing: Bool) {
        let app = runningApp
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first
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

    /// 直接通过 CGContext 渲染为 56×56 px（28pt @2x）紧凑位图（约 12 KB/张），
    /// 配合调用侧 autoreleasepool 立即释放 1024×1024 原图，削平瞬时内存峰值。
    private static func downscaledIcon(_ icon: NSImage?) -> NSImage? {
        guard let icon else { return nil }
        let pointSide: CGFloat = 28
        let pixelSide = 56
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelSide,
            height: pixelSide,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return icon }

        ctx.interpolationQuality = .high
        var proposedRect = NSRect(x: 0, y: 0, width: pixelSide, height: pixelSide)
        if let cgImage = icon.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) {
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelSide, height: pixelSide))
        } else {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            icon.draw(
                in: NSRect(x: 0, y: 0, width: pixelSide, height: pixelSide),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
            NSGraphicsContext.restoreGraphicsState()
        }

        guard let scaledCG = ctx.makeImage() else { return icon }
        return NSImage(cgImage: scaledCG, size: NSSize(width: pointSide, height: pointSide))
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

    private func selectAndScroll(bundleId: String) {
        guard let rowIndex = rows.firstIndex(where: { $0.bundleId == bundleId }) else { return }
        tableView.selectRowIndexes(IndexSet(integer: rowIndex), byExtendingSelection: false)
        tableView.scrollRowToVisible(rowIndex)
        syncVisibleRowSelectionStates()
    }

    private func reloadRow(bundleId: String) {
        guard let rowIndex = rows.firstIndex(where: { $0.bundleId == bundleId }) else { return }
        tableView.reloadData(forRowIndexes: IndexSet(integer: rowIndex), columnIndexes: IndexSet(integer: 0))
    }

    private func syncVisibleRowSelectionStates() {
        let selected = tableView.selectedRow
        let visibleRange = tableView.rows(in: tableView.visibleRect)
        for rowIndex in visibleRange.location..<(visibleRange.location + visibleRange.length) {
            if let cell = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? HotkeyRowCellView {
                cell.setRowSelected(rowIndex == selected)
            }
        }
    }

    // MARK: - 快捷键录制

    private func cancelRecordingIfNeeded() {
        let previous = recordingBundleId
        if recorder.isRecording {
            recorder.cancel()
        }
        recordingBundleId = nil
        if let previous {
            reloadRow(bundleId: previous)
        }
        refreshStatusFooter()
    }

    private func toggleRecording(bundleId: String) {
        let wasRecordingThis = recorder.isRecording && recordingBundleId == bundleId
        cancelRecordingIfNeeded()
        if wasRecordingThis { return }

        selectAndScroll(bundleId: bundleId)
        recordingBundleId = bundleId
        reloadRow(bundleId: bundleId)
        refreshStatusFooter()

        recorder.onUnrecognized = { [weak self] in
            NSSound.beep()
            self?.showToast("需配合 ⌘/⌥/⌃/⇧ 修饰键（功能键除外）")
        }
        recorder.onFinish = { [weak self] combo in
            guard let self else { return }
            self.recordingBundleId = nil
            self.reloadRow(bundleId: bundleId)
            self.refreshStatusFooter()
            guard let combo else { return }
            self.applyRecorded(combo, to: bundleId)
        }
        recorder.start()
        refreshStatusFooter()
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
                ?? autoreleasepool { Self.resolve(bundleId: conflictingEntry.bundleId).name }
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
            ?? autoreleasepool { Self.resolve(bundleId: targetBundleId).name }
        reload()
        selectAndScroll(bundleId: targetBundleId)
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
        guard let rowIndex = rows.firstIndex(where: { $0.bundleId == bundleId }),
              let cell = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? HotkeyRowCellView else {
            return
        }
        cell.playConflictShake()
    }

    // MARK: - 添加与移除（含撤销）

    private func presentAddAppPanel() {
        guard let window else { return }
        cancelRecordingIfNeeded()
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
            self.addApp(url: url)
        }
    }

    private func addApp(url: URL) {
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
            selectAndScroll(bundleId: bundleId)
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
        selectAndScroll(bundleId: bundleId)
        let addedName = rows.first(where: { $0.bundleId == bundleId })?.name ?? bundleId
        showToast("已添加「\(addedName)」，点击右侧录制")
    }

    private func removeRow(bundleId: String) {
        cancelRecordingIfNeeded()
        let displayName = rows.first(where: { $0.bundleId == bundleId })?.name ?? bundleId

        guard var updated = configStore.load(),
              let latestIndex = updated.hotkeys.firstIndex(where: { $0.bundleId == bundleId }) else {
            reload()
            return
        }

        let removedEntry = updated.hotkeys.remove(at: latestIndex)
        guard configStore.save(updated) else {
            Notify.send(title: "HotkeyManager", body: "保存配置失败，详见日志")
            return
        }

        tableView.deselectAll(nil)
        reload()

        showToast("已移除「\(displayName)」", undo: { [weak self] in
            self?.restoreRemovedEntry(removedEntry, preferredIndex: latestIndex, displayName: displayName)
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
        selectAndScroll(bundleId: restored.bundleId)
        showToast("已恢复「\(displayName)」")
    }

    // MARK: - 内联 Toast

    private func showToast(_ message: String, undo: (() -> Void)? = nil) {
        toastDismissWorkItem?.cancel()
        undoAction = undo
        toastView.configure(message: message, canUndo: undo != nil)
        toastView.isHidden = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            toastView.animator().alphaValue = 1
        }
        let item = DispatchWorkItem { [weak self] in
            self?.dismissToast()
        }
        toastDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.6, execute: item)
    }

    private func performUndo() {
        let action = undoAction
        dismissToast()
        action?()
    }

    private func dismissToast() {
        toastDismissWorkItem?.cancel()
        toastDismissWorkItem = nil
        undoAction = nil
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            toastView.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.toastDismissWorkItem == nil else { return }
                self.toastView.isHidden = true
            }
        })
    }
}

// MARK: - NSTableViewDataSource / NSTableViewDelegate

extension HotkeyListWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return 46 }
        let item = rows[row]
        return (item.isMissing && item.bundleId != item.name) ? 54 : 46
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = HotkeyTableRowView()
        rowView.showsSeparator = row < rows.count - 1
        rowView.onHoverChange = { [weak tableView, weak rowView] hovering in
            guard let tableView, let rowView else { return }
            let currentRow = tableView.row(for: rowView)
            guard currentRow >= 0,
                  let cell = tableView.view(atColumn: 0, row: currentRow, makeIfNecessary: false) as? HotkeyRowCellView else {
                return
            }
            cell.setRowHovered(hovering)
        }
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let item = rows[row]
        let cell = (tableView.makeView(withIdentifier: Self.rowCellIdentifier, owner: self) as? HotkeyRowCellView)
            ?? HotkeyRowCellView(identifier: Self.rowCellIdentifier)

        let isSelected = tableView.selectedRow == row
        let isHovered = (tableView.rowView(atRow: row, makeIfNecessary: false) as? HotkeyTableRowView)?.isHovered ?? false

        cell.configure(
            name: item.name,
            bundleId: item.bundleId,
            icon: item.icon,
            isRunning: item.isRunning,
            isMissing: item.isMissing,
            keyTokens: item.keyTokens,
            isRecording: recordingBundleId == item.bundleId,
            isSelected: isSelected,
            isHovered: isHovered,
            onToggleRecord: { [weak self] in
                self?.toggleRecording(bundleId: item.bundleId)
            },
            onRemove: { [weak self] in
                self?.removeRow(bundleId: item.bundleId)
            }
        )
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        syncVisibleRowSelectionStates()
    }

    // MARK: - 拖拽排序

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard row < rows.count else { return nil }
        dragSourceBundleId = rows[row].bundleId
        let item = NSPasteboardItem()
        item.setString(rows[row].bundleId, forType: Self.rowDragType)
        return item
    }

    func tableView(
        _ tableView: NSTableView,
        draggingImageForRowsAt rowIndexes: IndexSet,
        with event: NSEvent,
        offset dragImageOffset: NSPointPointer
    ) -> NSImage {
        guard let row = rowIndexes.first,
              let rowView = tableView.rowView(atRow: row, makeIfNecessary: false) else { return NSImage() }
        let rowFrame = tableView.rect(ofRow: row)
        let image = NSImage(data: rowView.dataWithPDF(inside: rowView.bounds)) ?? NSImage(size: rowFrame.size)
        let mouseInTable = tableView.convert(event.locationInWindow, from: nil)
        let grabX = mouseInTable.x - rowFrame.minX
        let grabY = mouseInTable.y - rowFrame.minY
        dragImageOffset.pointee = NSPoint(x: -grabX, y: grabY - rowFrame.height)
        return image
    }

    /// 只允许来自本表格的拖拽，且只插入到行间隙；落回原地返回 []，避免列表抖动
    func tableView(
        _ tableView: NSTableView,
        validateDrop info: NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard info.draggingSource as? NSTableView === tableView else { return [] }
        if dropOperation == .on {
            tableView.setDropRow(row, dropOperation: .above)
        }
        if let sourceBundleId = dragSourceBundleId,
           let from = rows.firstIndex(where: { $0.bundleId == sourceBundleId }) {
            if row == from || row == from + 1 { return [] }
        }
        return .move
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        defer { dragSourceBundleId = nil }
        guard info.draggingSource as? NSTableView === tableView,
              let pasteboardItem = info.draggingPasteboard.pasteboardItems?.first,
              let sourceBundleId = pasteboardItem.string(forType: Self.rowDragType),
              let from = rows.firstIndex(where: { $0.bundleId == sourceBundleId }) else { return false }

        guard row != from, row != from + 1 else { return false }

        let targetBundleId: String? = row < rows.count ? rows[row].bundleId : nil
        cancelRecordingIfNeeded()

        guard var updated = configStore.load(),
              let latestFrom = updated.hotkeys.firstIndex(where: { $0.bundleId == sourceBundleId }) else {
            reload()
            return false
        }
        let entry = updated.hotkeys.remove(at: latestFrom)
        let to: Int
        if let targetBundleId,
           let latestTarget = updated.hotkeys.firstIndex(where: { $0.bundleId == targetBundleId }) {
            to = latestTarget
        } else {
            to = updated.hotkeys.endIndex
        }
        updated.hotkeys.insert(entry, at: to)

        guard configStore.save(updated) else {
            Notify.send(title: "HotkeyManager", body: "保存配置失败，详见日志")
            reload()
            return false
        }

        reload()
        selectAndScroll(bundleId: sourceBundleId)
        return true
    }

    func tableView(
        _ tableView: NSTableView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        dragSourceBundleId = nil
    }
}

// MARK: - NSWindowDelegate

extension HotkeyListWindowController: NSWindowDelegate {
    func windowDidBecomeKey(_ notification: Notification) {
        refreshStatusFooter()
    }

    /// 关闭窗口时彻底释放录制器、通知监听、图标缓存、工具栏与视图树，确保后台零残留
    func windowWillClose(_ notification: Notification) {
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
        config = AppConfig()

        if let hotkeyWindow = window as? HotkeyListWindow {
            hotkeyWindow.onCommandN = nil
        }
        window?.delegate = nil
        window?.toolbar = nil
        toolbarDelegate = nil
        window?.contentView = nil

        let callback = onWindowClose
        onWindowClose = nil
        callback?()
    }
}

// MARK: - 自定义 Window（支持 ⌘N 添加应用）

private final class HotkeyListWindow: NSWindow {
    var onCommandN: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "n" {
            onCommandN?()
            return true
        }
        return super.performKeyEquivalent(with: event)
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
            let titleView = ToolbarTitleView()
            titleView.layoutSubtreeIfNeeded()
            titleView.setFrameSize(titleView.fittingSize)
            item.view = titleView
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

private final class ToolbarTitleView: NSView {
    private let badgeContainer = NSView()
    private let gradientLayer = CAGradientLayer()
    private let symbolView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "快捷键")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    private func setup() {
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.cornerRadius = 6
        badgeContainer.layer?.masksToBounds = false
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false

        gradientLayer.cornerRadius = 6
        gradientLayer.startPoint = CGPoint(x: 0, y: 1)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0)
        badgeContainer.layer?.addSublayer(gradientLayer)

        symbolView.image = NSImage(systemSymbolName: "command", accessibilityDescription: nil)
        symbolView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        symbolView.contentTintColor = .white
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.addSubview(symbolView)

        titleLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(badgeContainer)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            badgeContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            badgeContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            badgeContainer.widthAnchor.constraint(equalToConstant: 22),
            badgeContainer.heightAnchor.constraint(equalToConstant: 22),
            badgeContainer.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 3),
            badgeContainer.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -3),

            symbolView.centerXAnchor.constraint(equalTo: badgeContainer.centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateColors()
    }

    override func layout() {
        super.layout()
        gradientLayer.frame = badgeContainer.bounds
        badgeContainer.layer?.shadowPath = CGPath(
            roundedRect: badgeContainer.bounds,
            cornerWidth: 6,
            cornerHeight: 6,
            transform: nil
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor
            gradientLayer.colors = [
                accent.cgColor,
                accent.withAlphaComponent(0.78).cgColor,
            ]
            badgeContainer.layer?.shadowColor = accent.withAlphaComponent(0.32).cgColor
            badgeContainer.layer?.shadowOpacity = 1
            badgeContainer.layer?.shadowRadius = 3
            badgeContainer.layer?.shadowOffset = CGSize(width: 0, height: -1)
        }
    }
}

// MARK: - 圆角分组卡片容器

private final class CardContainerView: NSView {
    let contentClipView = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        contentClipView.wantsLayer = true
        contentClipView.layer?.cornerRadius = 14
        contentClipView.layer?.cornerCurve = .continuous
        contentClipView.layer?.masksToBounds = true
        contentClipView.layer?.borderWidth = 1
        contentClipView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentClipView)

        NSLayoutConstraint.activate([
            contentClipView.topAnchor.constraint(equalTo: topAnchor),
            contentClipView.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentClipView.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentClipView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: 14,
            cornerHeight: 14,
            transform: nil
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.isDarkAppearance
        effectiveAppearance.performAsCurrentDrawingAppearance {
            contentClipView.layer?.backgroundColor = (
                isDark ? NSColor.white.withAlphaComponent(0.065) : NSColor.white.withAlphaComponent(0.78)
            ).cgColor
            contentClipView.layer?.borderColor = (
                isDark ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.075)
            ).cgColor
            layer?.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.24 : 0.06).cgColor
            layer?.shadowOpacity = 1
            layer?.shadowRadius = 8
            layer?.shadowOffset = CGSize(width: 0, height: -2)
        }
    }
}

// MARK: - 自定义表格行（悬停高亮、选中高亮与缩进分隔线）

private final class HotkeyTableRowView: NSTableRowView {
    var showsSeparator = true {
        didSet { needsDisplay = true }
    }
    var onHoverChange: ((Bool) -> Void)?
    private(set) var isHovered = false

    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        syncHoverWithCurrentPointer()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHovered(false)
    }

    override var isSelected: Bool {
        didSet { needsDisplay = true }
    }

    private func syncHoverWithCurrentPointer() {
        guard let window else {
            setHovered(false)
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHovered(bounds.contains(point))
    }

    private func setHovered(_ hovering: Bool) {
        guard isHovered != hovering else { return }
        isHovered = hovering
        needsDisplay = true
        onHoverChange?(hovering)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        let isDark = effectiveAppearance.isDarkAppearance
        if isSelected {
            NSColor.controlAccentColor.withAlphaComponent(isDark ? 0.18 : 0.10).setFill()
            bounds.fill()
        } else if isHovered {
            (isDark ? NSColor.white.withAlphaComponent(0.055) : NSColor.black.withAlphaComponent(0.032)).setFill()
            bounds.fill()
        }

        if showsSeparator {
            let lineColor = isDark
                ? NSColor.white.withAlphaComponent(0.08)
                : NSColor.black.withAlphaComponent(0.065)
            lineColor.setFill()
            let separatorRect = NSRect(x: 56, y: bounds.height - 0.5, width: max(0, bounds.width - 56), height: 0.5)
            separatorRect.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        // 选中底色已在 drawBackground 中统一绘制
    }
}

// MARK: - 单行单元格

private final class HotkeyRowCellView: NSTableCellView {
    private let dragGrip = DragGripView()
    private let iconBadge = AppIconBadgeView()
    private let nameLabel = DragSnapshotTextField(labelWithString: "")
    private let missingBadge = MissingBadgeView()
    private let bundleSubtitleLabel = DragSnapshotTextField(labelWithString: "")
    private let removeButton = RemoveRowButton()
    private let keycapControl = KeycapControl()

    private var isRowHovered = false
    private var isRowSelected = false
    private var onRemoveAction: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    private func setup() {
        dragGrip.translatesAutoresizingMaskIntoConstraints = false
        dragGrip.alphaValue = 0

        iconBadge.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        missingBadge.translatesAutoresizingMaskIntoConstraints = false
        missingBadge.isHidden = true

        let titleLine = NSStackView(views: [nameLabel, missingBadge])
        titleLine.orientation = .horizontal
        titleLine.alignment = .centerY
        titleLine.spacing = 6
        titleLine.translatesAutoresizingMaskIntoConstraints = false

        bundleSubtitleLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        bundleSubtitleLabel.textColor = .tertiaryLabelColor
        bundleSubtitleLabel.lineBreakMode = .byTruncatingMiddle
        bundleSubtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bundleSubtitleLabel.isHidden = true
        bundleSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLine, bundleSubtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.alphaValue = 0
        removeButton.isHidden = true
        removeButton.onClick = { [weak self] in
            self?.onRemoveAction?()
        }

        keycapControl.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dragGrip)
        addSubview(iconBadge)
        addSubview(textStack)
        addSubview(removeButton)
        addSubview(keycapControl)

        NSLayoutConstraint.activate([
            dragGrip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dragGrip.centerYAnchor.constraint(equalTo: centerYAnchor),
            dragGrip.widthAnchor.constraint(equalToConstant: 10),
            dragGrip.heightAnchor.constraint(equalToConstant: 14),

            iconBadge.leadingAnchor.constraint(equalTo: dragGrip.trailingAnchor, constant: 10),
            iconBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 28),
            iconBadge.heightAnchor.constraint(equalToConstant: 28),

            textStack.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 10),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: removeButton.leadingAnchor, constant: -8),

            removeButton.trailingAnchor.constraint(equalTo: keycapControl.leadingAnchor, constant: -8),
            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.widthAnchor.constraint(equalToConstant: 26),
            removeButton.heightAnchor.constraint(equalToConstant: 26),

            keycapControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            keycapControl.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(
        name: String,
        bundleId: String,
        icon: NSImage?,
        isRunning: Bool,
        isMissing: Bool,
        keyTokens: [String],
        isRecording: Bool,
        isSelected: Bool,
        isHovered: Bool,
        onToggleRecord: @escaping () -> Void,
        onRemove: @escaping () -> Void
    ) {
        nameLabel.stringValue = name
        nameLabel.textColor = isMissing ? .secondaryLabelColor : .labelColor

        missingBadge.isHidden = !isMissing
        let showSubtitle = isMissing && bundleId != name
        bundleSubtitleLabel.stringValue = showSubtitle ? bundleId : ""
        bundleSubtitleLabel.isHidden = !showSubtitle

        iconBadge.configure(icon: icon, isRunning: isRunning, isMissing: isMissing)
        removeButton.toolTip = "移除「\(name)」"
        onRemoveAction = onRemove

        keycapControl.configure(tokens: keyTokens, isRecording: isRecording, onClick: onToggleRecord)

        isRowSelected = isSelected
        isRowHovered = isHovered
        updateActionVisibility(animated: false)
    }

    func setRowHovered(_ hovering: Bool) {
        guard isRowHovered != hovering else { return }
        isRowHovered = hovering
        updateActionVisibility(animated: true)
    }

    func setRowSelected(_ selected: Bool) {
        guard isRowSelected != selected else { return }
        isRowSelected = selected
        updateActionVisibility(animated: false)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        removeButton.resetHoverState()
        keycapControl.resetHoverState()
    }

    func playConflictShake() {
        keycapControl.playConflictShake()
    }

    private func updateActionVisibility(animated: Bool) {
        let showGrip = isRowHovered
        let showRemove = isRowHovered || isRowSelected
        if showRemove {
            removeButton.isHidden = false
        }
        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.14
                self.dragGrip.animator().alphaValue = showGrip ? 0.5 : 0
                self.removeButton.animator().alphaValue = showRemove ? 1 : 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if !(self.isRowHovered || self.isRowSelected) {
                        self.removeButton.isHidden = true
                    }
                }
            })
        } else {
            dragGrip.alphaValue = showGrip ? 0.5 : 0
            removeButton.alphaValue = showRemove ? 1 : 0
            removeButton.isHidden = !showRemove
        }
    }
}

// MARK: - 应用图标与运行态绿点

private final class AppIconBadgeView: NSView {
    private let imageView = NSImageView()
    private let missingBackground = NSView()
    private let missingBorderLayer = CAShapeLayer()
    private let missingSymbol = NSImageView()
    private let runningDot = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        missingBackground.wantsLayer = true
        missingBackground.layer?.cornerRadius = 7
        missingBackground.layer?.cornerCurve = .continuous
        missingBackground.translatesAutoresizingMaskIntoConstraints = false
        addSubview(missingBackground)

        missingBorderLayer.fillColor = nil
        missingBorderLayer.lineWidth = 1.2
        missingBorderLayer.lineDashPattern = [3.5, 2.5]
        missingBackground.layer?.addSublayer(missingBorderLayer)

        missingSymbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        missingSymbol.contentTintColor = .secondaryLabelColor
        missingSymbol.translatesAutoresizingMaskIntoConstraints = false
        missingBackground.addSubview(missingSymbol)

        runningDot.wantsLayer = true
        runningDot.layer?.cornerRadius = 4.75
        runningDot.layer?.borderWidth = 1.5
        runningDot.toolTip = "正在运行"
        runningDot.isHidden = true
        runningDot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(runningDot)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),

            missingBackground.topAnchor.constraint(equalTo: topAnchor),
            missingBackground.leadingAnchor.constraint(equalTo: leadingAnchor),
            missingBackground.trailingAnchor.constraint(equalTo: trailingAnchor),
            missingBackground.bottomAnchor.constraint(equalTo: bottomAnchor),

            missingSymbol.centerXAnchor.constraint(equalTo: missingBackground.centerXAnchor),
            missingSymbol.centerYAnchor.constraint(equalTo: missingBackground.centerYAnchor),

            runningDot.widthAnchor.constraint(equalToConstant: 9.5),
            runningDot.heightAnchor.constraint(equalToConstant: 9.5),
            runningDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 1.5),
            runningDot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 1.5),
        ])
        updateColors()
    }

    func configure(icon: NSImage?, isRunning: Bool, isMissing: Bool) {
        if let icon {
            imageView.image = icon
            imageView.isHidden = false
            missingBackground.isHidden = true
        } else {
            imageView.image = nil
            imageView.isHidden = true
            missingBackground.isHidden = false
            missingSymbol.image = NSImage(
                systemSymbolName: isMissing ? "exclamationmark" : "app",
                accessibilityDescription: nil
            )
        }
        runningDot.isHidden = !isRunning
    }

    override func layout() {
        super.layout()
        let insetBounds = missingBackground.bounds.insetBy(dx: 0.6, dy: 0.6)
        missingBorderLayer.path = CGPath(
            roundedRect: insetBounds,
            cornerWidth: 7,
            cornerHeight: 7,
            transform: nil
        )
        missingBorderLayer.frame = missingBackground.bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.isDarkAppearance
        effectiveAppearance.performAsCurrentDrawingAppearance {
            missingBackground.layer?.backgroundColor = (
                isDark ? NSColor.white.withAlphaComponent(0.04) : NSColor.black.withAlphaComponent(0.025)
            ).cgColor
            missingBorderLayer.strokeColor = NSColor.secondaryLabelColor.withAlphaComponent(0.4).cgColor
            runningDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            runningDot.layer?.borderColor = (isDark ? NSColor(white: 0.18, alpha: 1) : NSColor.white).cgColor
        }
    }
}

// MARK: - 实体质感键帽控件

private final class KeycapControl: NSView {
    private enum Mode: Equatable {
        case tokens([String])
        case unset
        case recording
    }

    private var mode: Mode = .unset
    private var onClick: (() -> Void)?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private let chipsStack = NSStackView()
    private var chipViews: [KeycapChipView] = []
    private var chipsEdgeConstraints: [NSLayoutConstraint] = []
    private var unsetEdgeConstraints: [NSLayoutConstraint] = []
    private var recordingEdgeConstraints: [NSLayoutConstraint] = []

    // 未设置引导胶囊
    private let unsetContainer = NSView()
    private let unsetBorderLayer = CAShapeLayer()
    private let unsetLabel = NSTextField(labelWithString: "录制快捷键")

    // 录制态橙色呼吸胶囊
    private let recordingContainer = NSView()
    private let recordingPulseRing = CAShapeLayer()
    private let recordingDot = NSView()
    private let recordingLabel = NSTextField(labelWithString: "按下快捷键…")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    private func setup() {
        wantsLayer = true
        layer?.masksToBounds = false

        // 1. 常规键帽组
        chipsStack.orientation = .horizontal
        chipsStack.alignment = .centerY
        chipsStack.spacing = 4
        chipsStack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        chipsStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chipsStack)

        // 2. 未设置态
        unsetContainer.wantsLayer = true
        unsetContainer.layer?.cornerRadius = 7
        unsetContainer.layer?.cornerCurve = .continuous
        unsetContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(unsetContainer)

        unsetBorderLayer.fillColor = nil
        unsetBorderLayer.lineWidth = 1
        unsetBorderLayer.lineDashPattern = [3.5, 2.5]
        unsetContainer.layer?.addSublayer(unsetBorderLayer)

        unsetLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        unsetLabel.textColor = .controlAccentColor
        unsetLabel.alignment = .center
        unsetLabel.translatesAutoresizingMaskIntoConstraints = false
        unsetContainer.addSubview(unsetLabel)

        // 3. 录制态
        recordingContainer.wantsLayer = true
        recordingContainer.layer?.cornerRadius = 7
        recordingContainer.layer?.cornerCurve = .continuous
        recordingContainer.layer?.masksToBounds = false
        recordingContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(recordingContainer)

        recordingPulseRing.fillColor = nil
        recordingPulseRing.lineWidth = 2.5
        recordingContainer.layer?.addSublayer(recordingPulseRing)

        recordingDot.wantsLayer = true
        recordingDot.layer?.cornerRadius = 3
        recordingDot.layer?.backgroundColor = NSColor.white.cgColor
        recordingDot.translatesAutoresizingMaskIntoConstraints = false

        recordingLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        recordingLabel.textColor = .white
        recordingLabel.translatesAutoresizingMaskIntoConstraints = false

        let recordingRow = NSStackView(views: [recordingDot, recordingLabel])
        recordingRow.orientation = .horizontal
        recordingRow.alignment = .centerY
        recordingRow.spacing = 5
        recordingRow.translatesAutoresizingMaskIntoConstraints = false
        recordingContainer.addSubview(recordingRow)

        setContentHuggingPriority(.required, for: .horizontal)
        chipsStack.setHuggingPriority(.required, for: .horizontal)

        chipsEdgeConstraints = [
            chipsStack.topAnchor.constraint(equalTo: topAnchor),
            chipsStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            chipsStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            chipsStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        unsetEdgeConstraints = [
            unsetContainer.topAnchor.constraint(equalTo: topAnchor),
            unsetContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            unsetContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            unsetContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        recordingEdgeConstraints = [
            recordingContainer.topAnchor.constraint(equalTo: topAnchor),
            recordingContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            recordingContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            recordingContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]

        NSLayoutConstraint.activate([
            unsetContainer.heightAnchor.constraint(equalToConstant: 26),
            unsetContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 82),

            unsetLabel.leadingAnchor.constraint(equalTo: unsetContainer.leadingAnchor, constant: 10),
            unsetLabel.trailingAnchor.constraint(equalTo: unsetContainer.trailingAnchor, constant: -10),
            unsetLabel.centerYAnchor.constraint(equalTo: unsetContainer.centerYAnchor),

            recordingContainer.heightAnchor.constraint(equalToConstant: 26),
            recordingContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 98),

            recordingDot.widthAnchor.constraint(equalToConstant: 6),
            recordingDot.heightAnchor.constraint(equalToConstant: 6),
            recordingRow.leadingAnchor.constraint(equalTo: recordingContainer.leadingAnchor, constant: 10),
            recordingRow.trailingAnchor.constraint(equalTo: recordingContainer.trailingAnchor, constant: -10),
            recordingRow.centerYAnchor.constraint(equalTo: recordingContainer.centerYAnchor),
        ])
        NSLayoutConstraint.activate(unsetEdgeConstraints)

        updateColors()
    }

    func configure(tokens: [String], isRecording: Bool, onClick: @escaping () -> Void) {
        self.onClick = onClick
        let newMode: Mode = isRecording ? .recording : (tokens.isEmpty ? .unset : .tokens(tokens))
        toolTip = isRecording ? "按下新快捷键，或按 Esc 取消" : "点击录制快捷键"

        let modeChanged = newMode != mode
        mode = newMode

        NSLayoutConstraint.deactivate(chipsEdgeConstraints)
        NSLayoutConstraint.deactivate(unsetEdgeConstraints)
        NSLayoutConstraint.deactivate(recordingEdgeConstraints)

        switch newMode {
        case .recording:
            chipsStack.isHidden = true
            unsetContainer.isHidden = true
            recordingContainer.isHidden = false
            NSLayoutConstraint.activate(recordingEdgeConstraints)
            startRecordingPulse()

        case .unset:
            stopRecordingPulse()
            chipsStack.isHidden = true
            recordingContainer.isHidden = true
            unsetContainer.isHidden = false
            NSLayoutConstraint.activate(unsetEdgeConstraints)

        case .tokens(let list):
            stopRecordingPulse()
            unsetContainer.isHidden = true
            recordingContainer.isHidden = true
            chipsStack.isHidden = false
            if modeChanged || chipViews.count != list.count {
                rebuildChips(list)
            }
            NSLayoutConstraint.activate(chipsEdgeConstraints)
        }

        updateColors()
        invalidateIntrinsicContentSize()
    }

    private func rebuildChips(_ tokens: [String]) {
        for view in chipViews {
            chipsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        chipViews.removeAll()
        for token in tokens {
            let chip = KeycapChipView(token: token)
            chip.setHovered(isHovered)
            chipViews.append(chip)
            chipsStack.addArrangedSubview(chip)
        }
    }

    func resetHoverState() {
        guard isHovered else { return }
        isHovered = false
        for chip in chipViews { chip.setHovered(false) }
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopRecordingPulse()
        }
    }

    func playConflictShake() {
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [0, -5, 5, -4, 4, -2, 2, 0]
        animation.duration = 0.34
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(animation, forKey: "conflictShake")
    }

    private func startRecordingPulse() {
        guard recordingDot.layer?.animation(forKey: "dotPulse") == nil else { return }
        let dotAnim = CABasicAnimation(keyPath: "opacity")
        dotAnim.fromValue = 1.0
        dotAnim.toValue = 0.35
        dotAnim.duration = 0.85
        dotAnim.autoreverses = true
        dotAnim.repeatCount = .infinity
        recordingDot.layer?.add(dotAnim, forKey: "dotPulse")

        let ringOpacity = CABasicAnimation(keyPath: "opacity")
        ringOpacity.fromValue = 0.65
        ringOpacity.toValue = 0.12
        ringOpacity.duration = 0.85
        ringOpacity.autoreverses = true
        ringOpacity.repeatCount = .infinity
        recordingPulseRing.add(ringOpacity, forKey: "ringOpacity")

        let ringWidth = CABasicAnimation(keyPath: "lineWidth")
        ringWidth.fromValue = 2.0
        ringWidth.toValue = 4.5
        ringWidth.duration = 0.85
        ringWidth.autoreverses = true
        ringWidth.repeatCount = .infinity
        recordingPulseRing.add(ringWidth, forKey: "ringWidth")
    }

    private func stopRecordingPulse() {
        recordingDot.layer?.removeAnimation(forKey: "dotPulse")
        recordingPulseRing.removeAnimation(forKey: "ringOpacity")
        recordingPulseRing.removeAnimation(forKey: "ringWidth")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        for chip in chipViews { chip.setHovered(true) }
        updateColors()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        for chip in chipViews { chip.setHovered(false) }
        updateColors()
    }

    override func mouseDown(with event: NSEvent) {
        // 消费点击事件，防止触发行拖拽
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick?()
        }
    }

    override func layout() {
        super.layout()
        let unsetInset = unsetContainer.bounds.insetBy(dx: 0.5, dy: 0.5)
        unsetBorderLayer.path = CGPath(roundedRect: unsetInset, cornerWidth: 7, cornerHeight: 7, transform: nil)
        unsetBorderLayer.frame = unsetContainer.bounds

        let ringRect = recordingContainer.bounds.insetBy(dx: -1.5, dy: -1.5)
        recordingPulseRing.path = CGPath(roundedRect: ringRect, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
        recordingPulseRing.frame = recordingContainer.bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            unsetContainer.layer?.backgroundColor = NSColor.controlAccentColor
                .withAlphaComponent(isHovered ? 0.16 : 0.08).cgColor
            unsetBorderLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.45).cgColor
            recordingContainer.layer?.backgroundColor = NSColor.systemOrange.cgColor
            recordingPulseRing.strokeColor = NSColor.systemOrange.cgColor
        }
    }
}

/// 单个实体键帽：外层圆角阴影 + 内层连续圆角裁剪渐变，杜绝直角白底外露
private final class KeycapChipView: NSView {
    private let clipView = NSView()
    private let gradientLayer = CAGradientLayer()
    private let label = DragSnapshotTextField(labelWithString: "")
    private var isHovered = false

    init(token: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        clipView.wantsLayer = true
        clipView.layer?.cornerRadius = 6
        clipView.layer?.cornerCurve = .continuous
        clipView.layer?.masksToBounds = true
        clipView.layer?.borderWidth = 0.75
        clipView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(clipView)

        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
        clipView.layer?.addSublayer(gradientLayer)

        label.stringValue = token
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(label)

        let hPad: CGFloat = token.count > 1 ? 7 : 6
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 24),

            clipView.topAnchor.constraint(equalTo: topAnchor),
            clipView.leadingAnchor.constraint(equalTo: leadingAnchor),
            clipView.trailingAnchor.constraint(equalTo: trailingAnchor),
            clipView.bottomAnchor.constraint(equalTo: bottomAnchor),

            label.leadingAnchor.constraint(equalTo: clipView.leadingAnchor, constant: hPad),
            label.trailingAnchor.constraint(equalTo: clipView.trailingAnchor, constant: -hPad),
            label.centerYAnchor.constraint(equalTo: clipView.centerYAnchor),
        ])

        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateColors()
    }

    override func layout() {
        super.layout()
        gradientLayer.frame = clipView.bounds
        layer?.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: 6,
            cornerHeight: 6,
            transform: nil
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.isDarkAppearance
        effectiveAppearance.performAsCurrentDrawingAppearance {
            label.textColor = isDark ? NSColor.white.withAlphaComponent(0.92) : .labelColor
            if isDark {
                gradientLayer.colors = [
                    NSColor.white.withAlphaComponent(isHovered ? 0.20 : 0.14).cgColor,
                    NSColor.white.withAlphaComponent(isHovered ? 0.12 : 0.08).cgColor,
                ]
            } else {
                gradientLayer.colors = [
                    NSColor.white.cgColor,
                    NSColor(white: isHovered ? 0.92 : 0.955, alpha: 1).cgColor,
                ]
            }
            let borderColor: NSColor = isHovered
                ? NSColor.controlAccentColor.withAlphaComponent(0.55)
                : (isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.14))
            clipView.layer?.borderColor = borderColor.cgColor

            layer?.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.35 : 0.09).cgColor
            layer?.shadowOpacity = 1
            layer?.shadowRadius = 1
            layer?.shadowOffset = CGSize(width: 0, height: -1)
        }
    }
}

// MARK: - 悬停移除按钮、未安装徽章、拖拽手柄

private final class RemoveRowButton: NSView {
    var onClick: (() -> Void)?

    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous

        iconView.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "移除")
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    func resetHoverState() {
        guard isHovered else { return }
        isHovered = false
        updateColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateColors()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateColors()
    }

    override func mouseDown(with event: NSEvent) {
        // 消费点击事件，防止触发行拖拽
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.isDarkAppearance
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconView.contentTintColor = isHovered ? .systemRed : .secondaryLabelColor
            layer?.backgroundColor = isHovered
                ? NSColor.systemRed.withAlphaComponent(isDark ? 0.20 : 0.12).cgColor
                : NSColor.clear.cgColor
        }
    }
}

private final class MissingBadgeView: NSView {
    private let label = DragSnapshotTextField(labelWithString: "未安装")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous

        label.font = .systemFont(ofSize: 10.5, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5.5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5.5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.isDarkAppearance
        effectiveAppearance.performAsCurrentDrawingAppearance {
            label.textColor = isDark ? NSColor.systemOrange.withAlphaComponent(0.95) : .systemOrange
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isDark ? 0.18 : 0.13).cgColor
        }
    }
}

private final class DragGripView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setFill()
        let dotSize: CGFloat = 2.4
        let hSpacing: CGFloat = 2.5
        let vSpacing: CGFloat = 2.5
        let totalW = dotSize * 2 + hSpacing
        let totalH = dotSize * 3 + vSpacing * 2
        let startX = (bounds.width - totalW) / 2
        let startY = (bounds.height - totalH) / 2

        for row in 0..<3 {
            for col in 0..<2 {
                let rect = NSRect(
                    x: startX + CGFloat(col) * (dotSize + hSpacing),
                    y: startY + CGFloat(row) * (dotSize + vSpacing),
                    width: dotSize,
                    height: dotSize
                )
                NSBezierPath(ovalIn: rect).fill()
            }
        }
    }
}

// MARK: - 空状态、内联 Toast 与底部状态栏

private final class EmptyHotkeysView: NSView {
    var onAddApp: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "keyboard.badge.ellipsis", accessibilityDescription: nil)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 32, weight: .regular)
        icon.contentTintColor = .tertiaryLabelColor

        let title = NSTextField(labelWithString: "还没有应用快捷键")
        title.font = .systemFont(ofSize: 14, weight: .medium)
        title.textColor = .labelColor

        let subtitle = NSTextField(labelWithString: "点击右上角「+」开始设置")
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor

        let addButton = NSButton(title: "添加第一个应用…", target: self, action: #selector(addClicked))
        addButton.bezelStyle = .rounded
        addButton.controlSize = .small
        addButton.bezelColor = .controlAccentColor

        let stack = NSStackView(views: [icon, title, subtitle, addButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(12, after: subtitle)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    @objc private func addClicked() {
        onAddApp?()
    }
}

private final class ToastBannerView: NSView {
    var onUndo: (() -> Void)?

    private let messageLabel = NSTextField(labelWithString: "")
    private let undoButton = NSButton(title: "撤销", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.92).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        layer?.borderWidth = 0.8
        layer?.shadowColor = NSColor.black.withAlphaComponent(0.24).cgColor
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        messageLabel.font = .systemFont(ofSize: 12, weight: .medium)
        messageLabel.textColor = .white
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        undoButton.isBordered = false
        undoButton.font = .systemFont(ofSize: 12, weight: .semibold)
        undoButton.contentTintColor = NSColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 1.0)
        undoButton.attributedTitle = NSAttributedString(
            string: "撤销",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 1.0),
            ]
        )
        undoButton.target = self
        undoButton.action = #selector(undoClicked)
        undoButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        undoButton.isHidden = true

        let stack = NSStackView(views: [messageLabel, undoButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    func configure(message: String, canUndo: Bool) {
        messageLabel.stringValue = message
        undoButton.isHidden = !canUndo
    }

    override func layout() {
        super.layout()
        let radius = bounds.height / 2
        layer?.cornerRadius = radius
        layer?.shadowPath = CGPath(
            roundedRect: bounds,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
    }

    @objc private func undoClicked() {
        onUndo?()
    }
}

private final class FooterBarView: NSView {
    enum Status {
        case active
        case paused
        case recording
    }

    var onOpenConfig: (() -> Void)?

    private let topDivider = NSView()
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let configButton = ConfigLinkButton()
    private var currentStatus: Status = .active

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        topDivider.wantsLayer = true
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topDivider)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        configButton.onClick = { [weak self] in
            self?.onOpenConfig?()
        }
        configButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(statusDot)
        addSubview(statusLabel)
        addSubview(configButton)

        NSLayoutConstraint.activate([
            topDivider.topAnchor.constraint(equalTo: topAnchor),
            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 0.5),

            statusDot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            statusDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusDot.widthAnchor.constraint(equalToConstant: 7),
            statusDot.heightAnchor.constraint(equalToConstant: 7),

            statusLabel.leadingAnchor.constraint(equalTo: statusDot.trailingAnchor, constant: 6),
            statusLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            configButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            configButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateStatus(.active)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    func updateStatus(_ status: Status) {
        currentStatus = status
        switch status {
        case .active:
            statusLabel.stringValue = "全局热键运行中"
        case .paused:
            statusLabel.stringValue = "全局热键已暂停"
        case .recording:
            statusLabel.stringValue = "录制中（按 Esc 取消）"
        }
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.isDarkAppearance
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (
                isDark ? NSColor.white.withAlphaComponent(0.025) : NSColor.black.withAlphaComponent(0.02)
            ).cgColor
            topDivider.layer?.backgroundColor = (
                isDark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.07)
            ).cgColor

            let dotColor: NSColor
            switch currentStatus {
            case .active:
                dotColor = .systemGreen
            case .paused:
                dotColor = NSColor.secondaryLabelColor.withAlphaComponent(0.6)
            case .recording:
                dotColor = .systemOrange
            }
            statusDot.layer?.backgroundColor = dotColor.cgColor
        }
    }
}

private final class ConfigLinkButton: NSView {
    var onClick: (() -> Void)?

    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "config.json")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = "用默认编辑器打开配置文件"

        iconView.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        iconView.contentTintColor = .secondaryLabelColor

        label.font = .systemFont(ofSize: 11.5)
        label.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [iconView, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) 不可用")
    }

    /// 使用 AppKit 原生 cursorRect 管理手型光标，窗口关闭时自动释放无栈泄漏风险
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick?()
        }
    }
}

// MARK: - DragSnapshotTextField & 外观辅助

/// 使用普通 backing layer 的文本框：避免表格拖拽快照时 NSTextLayer 文本空白
private final class DragSnapshotTextField: NSTextField {
    override func makeBackingLayer() -> CALayer {
        CALayer()
    }
}

private extension NSAppearance {
    var isDarkAppearance: Bool {
        bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}
