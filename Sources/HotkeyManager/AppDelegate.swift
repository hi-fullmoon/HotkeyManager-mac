import AppKit

/// 组装根：加载配置、注册热键、连接菜单与热重载
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let configStore = ConfigStore()
    private var watcher: ConfigWatcher?
    private var statusBar: StatusBarController?
    /// 设置窗口按需创建、关闭即释放（含行内缓存的应用图标），不常驻内存
    private var hotkeyListWindow: HotkeyListWindowController?
    private var isHotkeyHandlerReady = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let createdDefault = configStore.saveDefaultIfNeeded()
        isHotkeyHandlerReady = HotKeyManager.shared.installGlobalHandler()
        if !isHotkeyHandlerReady {
            Notify.send(title: "HotkeyManager", body: "全局快捷键监听初始化失败，请退出后重新启动。")
        }

        statusBar = StatusBarController(
            onOpenConfig: { [weak self] in
                self?.configStore.openInEditor()
            },
            onShowHotkeyList: { [weak self] in
                self?.showHotkeyList()
            },
            onTogglePause: { paused in
                if paused {
                    HotKeyManager.shared.suspend(for: .user)
                    Notify.send(title: "HotkeyManager", body: "快捷键已暂停")
                } else {
                    let failed = HotKeyManager.shared.resume(for: .user)
                    if !failed.isEmpty {
                        Notify.send(
                            title: "快捷键恢复失败",
                            body: "当前配置无法完整注册，已恢复上一份可用配置。"
                        )
                    } else {
                        Notify.send(title: "HotkeyManager", body: "快捷键已恢复")
                    }
                }
            }
        )

        reloadConfig()

        // 配置文件保存即热重载
        watcher = ConfigWatcher(fileURL: configStore.fileURL) { [weak self] in
            self?.configurationFileDidChange()
        }
        watcher?.start()

        if createdDefault {
            showHotkeyList()
        }
    }

    private func showHotkeyList() {
        if hotkeyListWindow == nil {
            let controller = HotkeyListWindowController(configStore: configStore)
            controller.onWindowClose = { [weak self] in
                self?.hotkeyListWindow = nil
            }
            hotkeyListWindow = controller
        }
        hotkeyListWindow?.showWindow(nil)
    }

    /// 同一份配置同时驱动全局快捷键和已打开的设置窗口，避免窗口保留旧副本后覆盖外部修改。
    private func configurationFileDidChange() {
        reloadConfig()
        hotkeyListWindow?.reloadFromDisk()
    }

    /// 重新解析配置并全量重注册热键；解析失败保留旧热键并提示
    private func reloadConfig() {
        let newConfig: AppConfig
        do {
            newConfig = try configStore.loadValidated()
        } catch {
            Notify.send(
                title: "配置无效",
                body: "\(error.localizedDescription)。已保留上一份可用快捷键。"
            )
            return
        }
        guard isHotkeyHandlerReady else { return }

        let manager = HotKeyManager.shared
        var registrations: [HotKeyManager.Registration] = []
        var displaysByID: [UInt32: String] = [:]
        for (index, entry) in newConfig.hotkeys.enumerated() {
            // 窗口里 + 添加但尚未录制的占位条目：跳过注册，不算失败
            guard !entry.key.isEmpty else { continue }
            // loadValidated 已完成同一规则的校验，这里的 guard 只防止未来规则发生偏差。
            guard let combo = KeyCodeMap.parse(entry.key) else { continue }
            let id = UInt32(index + 1)
            displaysByID[id] = combo.display
            registrations.append(HotKeyManager.Registration(
                keyCode: combo.keyCode,
                modifiers: combo.modifiers,
                id: id,
                handler: { AppSwitcher.toggle(entry) }
            ))
        }

        let result = manager.replaceAll(with: registrations)
        guard result.succeeded else {
            let failed = result.failedIDs.map { displaysByID[$0] ?? "#\($0)" }
            Notify.send(
                title: "快捷键配置未生效",
                body: "\(failed.joined(separator: "、")) 被系统保留或占用，已恢复上一份可用配置。"
            )
            if !result.rollbackFailedIDs.isEmpty {
                NSLog("[HotkeyManager] 配置回滚时注册失败：\(result.rollbackFailedIDs)")
            }
            return
        }
    }
}
