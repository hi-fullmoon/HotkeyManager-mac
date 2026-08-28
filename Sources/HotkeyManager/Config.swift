import AppKit

// MARK: - 配置模型（小驼峰 schema：组合键 + bundleId，其余信息运行时推导）

/// 单个热键配置
/// - key: 组合键字符串，如 "cmd+1"、"ctrl+alt+a"，最后一段为按键，其余为修饰键
/// - bundleId: 目标应用 Bundle Identifier（运行中查找、未运行启动、展示名称均由它推导）
struct HotkeyEntry: Codable, Equatable {
    var key: String = ""
    var bundleId: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        bundleId = try c.decode(String.self, forKey: .bundleId)
    }
}

struct AppConfig: Codable, Equatable {
    var hotkeys: [HotkeyEntry] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hotkeys = try c.decode([HotkeyEntry].self, forKey: .hotkeys)
    }
}

enum AppConfigValidationIssue: Equatable, CustomStringConvertible {
    case emptyBundleId(index: Int)
    case duplicateBundleId(index: Int, bundleId: String)
    case invalidHotkey(index: Int, key: String)
    case duplicateHotkey(index: Int, key: String)

    var description: String {
        switch self {
        case .emptyBundleId(let index):
            return "第 \(index + 1) 项的 bundleId 为空"
        case .duplicateBundleId(let index, let bundleId):
            return "第 \(index + 1) 项重复使用应用 \(bundleId)"
        case .invalidHotkey(let index, let key):
            return "第 \(index + 1) 项的快捷键无法识别：\(key)"
        case .duplicateHotkey(let index, let key):
            return "第 \(index + 1) 项的快捷键与其他条目冲突：\(key)"
        }
    }
}

extension AppConfig {
    /// 设置窗口限定一个应用对应一条记录；空快捷键仅作为“已添加、待录制”的合法占位。
    func validationIssues() -> [AppConfigValidationIssue] {
        var issues: [AppConfigValidationIssue] = []
        var bundleIds: Set<String> = []
        var combos: Set<HotkeyIdentity> = []

        for (index, entry) in hotkeys.enumerated() {
            let bundleId = entry.bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
            if bundleId.isEmpty {
                issues.append(.emptyBundleId(index: index))
            } else if !bundleIds.insert(bundleId).inserted {
                issues.append(.duplicateBundleId(index: index, bundleId: bundleId))
            }

            let key = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            guard let combo = KeyCodeMap.parse(key) else {
                issues.append(.invalidHotkey(index: index, key: entry.key))
                continue
            }
            let identity = HotkeyIdentity(keyCode: combo.keyCode, modifiers: combo.modifiers)
            if !combos.insert(identity).inserted {
                issues.append(.duplicateHotkey(index: index, key: combo.display))
            }
        }
        return issues
    }
}

private struct HotkeyIdentity: Hashable {
    let keyCode: UInt32
    let modifiers: UInt32
}

// MARK: - 配置文件存取

/// 配置文件存取：$XDG_CONFIG_HOME/hotkeymanager/config.json
/// 未设置 XDG_CONFIG_HOME 时回退到 ~/.config/hotkeymanager/config.json。
final class ConfigStore {
    enum LoadError: LocalizedError {
        case unreadable(URL, Error)
        case invalidJSON(Error)
        case invalidConfiguration([AppConfigValidationIssue])

        var errorDescription: String? {
            switch self {
            case .unreadable(let url, let error):
                return "无法读取 \(url.lastPathComponent)：\(error.localizedDescription)"
            case .invalidJSON(let error):
                return "JSON 格式错误：\(error.localizedDescription)"
            case .invalidConfiguration(let issues):
                return issues.prefix(3).map(\.description).joined(separator: "；")
            }
        }
    }

    let fileURL: URL
    private let legacyFileURL: URL?

    init(fileURL: URL? = nil, legacyFileURL: URL? = nil) {
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser
        if let fileURL {
            self.fileURL = fileURL
            self.legacyFileURL = legacyFileURL
        } else {
            self.fileURL = Self.defaultFileURL(
                environment: ProcessInfo.processInfo.environment,
                homeDirectory: homeDirectory
            )
            self.legacyFileURL = legacyFileURL
                ?? homeDirectory.appendingPathComponent(".hotkeymanager.json")
        }
    }

    /// XDG_CONFIG_HOME 只接受绝对路径；无效值按 XDG 约定回退到 ~/.config。
    static func defaultFileURL(environment: [String: String], homeDirectory: URL) -> URL {
        let configuredPath = environment["XDG_CONFIG_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let configDirectory: URL
        if let configuredPath, configuredPath.hasPrefix("/") {
            configDirectory = URL(fileURLWithPath: configuredPath, isDirectory: true)
        } else {
            configDirectory = homeDirectory.appendingPathComponent(".config", isDirectory: true)
        }
        return configDirectory
            .appendingPathComponent("hotkeymanager", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    /// 首次运行时优先复制迁移旧配置；没有可用旧配置才写入默认模板。
    /// 返回 true 表示创建了空配置，调用方可据此首次展示设置窗口。
    @discardableResult
    func saveDefaultIfNeeded() -> Bool {
        guard !FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        do {
            try createParentDirectoryIfNeeded()
            if migrateLegacyConfigurationIfPossible() {
                return false
            }
            try Self.defaultTemplate.write(to: fileURL, atomically: true, encoding: .utf8)
            NSLog("[HotkeyManager] 已创建默认配置：\(fileURL.path)")
            return true
        } catch {
            NSLog("[HotkeyManager] 写入默认配置失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 读取配置；文件缺失或格式错误返回 nil，由调用方决定保留旧配置
    func load() -> AppConfig? {
        do {
            return try loadValidated()
        } catch {
            NSLog("[HotkeyManager] 配置加载失败：\(error.localizedDescription)")
            return nil
        }
    }

    func loadValidated() throws -> AppConfig {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw LoadError.unreadable(fileURL, error)
        }

        let config: AppConfig
        do {
            config = try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            throw LoadError.invalidJSON(error)
        }

        let issues = config.validationIssues()
        guard issues.isEmpty else {
            throw LoadError.invalidConfiguration(issues)
        }
        return config
    }

    /// 保存配置（美化输出）；写入后由 ConfigWatcher 自动触发热重载
    func save(_ config: AppConfig) -> Bool {
        let issues = config.validationIssues()
        guard issues.isEmpty else {
            NSLog("[HotkeyManager] 拒绝保存无效配置：\(issues.map(\.description).joined(separator: "；"))")
            return false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try createParentDirectoryIfNeeded()
            let data = try encoder.encode(config)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            NSLog("[HotkeyManager] 保存配置失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 用默认编辑器打开配置文件
    func openInEditor() {
        NSWorkspace.shared.open(fileURL)
    }

    private func createParentDirectoryIfNeeded() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    /// 仅迁移能够解码并通过当前校验的旧配置；旧文件保留，方便降级或手工恢复。
    private func migrateLegacyConfigurationIfPossible() -> Bool {
        guard let legacyFileURL,
              FileManager.default.fileExists(atPath: legacyFileURL.path) else {
            return false
        }
        do {
            let data = try Data(contentsOf: legacyFileURL)
            let config = try JSONDecoder().decode(AppConfig.self, from: data)
            let issues = config.validationIssues()
            guard issues.isEmpty else {
                NSLog("[HotkeyManager] 旧配置未通过校验，不迁移：\(issues.map(\.description).joined(separator: "；"))")
                return false
            }
            try data.write(to: fileURL, options: .atomic)
            NSLog("[HotkeyManager] 已迁移配置：\(legacyFileURL.path) → \(fileURL.path)（旧文件已保留）")
            return true
        } catch {
            NSLog("[HotkeyManager] 旧配置迁移失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 首次启动保持为空，避免在用户确认前占用系统级快捷键。
    /// 模板与仓库根目录 config.json 保持一致。
    static let defaultTemplate = """
    {
      "hotkeys": []
    }
    """
}

// MARK: - 配置文件热重载监听

/// 监听 config.json 变化并防抖触发回调（编辑器保存 → 300ms 后重载）
final class ConfigWatcher {
    private let fileURL: URL
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var debounceItem: DispatchWorkItem?
    private var retryItem: DispatchWorkItem?
    private var isWaitingForFile = false

    init(fileURL: URL, onChange: @escaping () -> Void) {
        self.fileURL = fileURL
        self.onChange = onChange
    }

    func start() {
        guard source == nil, retryItem == nil else { return }
        openAndWatch()
    }

    func stop() {
        debounceItem?.cancel()
        debounceItem = nil
        retryItem?.cancel()
        retryItem = nil
        isWaitingForFile = false
        source?.cancel()
        source = nil
    }

    deinit {
        stop()
    }

    private func openAndWatch() {
        let fd = open(fileURL.path, O_EVTONLY)
        guard fd >= 0 else {
            // 文件暂时不存在（原子保存的间隙），稍后重试
            isWaitingForFile = true
            retryItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retryItem = nil
                self.openAndWatch()
            }
            retryItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
            return
        }
        retryItem?.cancel()
        retryItem = nil
        let recoveredMissingFile = isWaitingForFile
        isWaitingForFile = false
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .revoke],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            self?.handleEvent()
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        self.source = source
        if recoveredMissingFile {
            scheduleChange()
        }
    }

    private func handleEvent() {
        // 无论何种事件都重建监听：编辑器原子保存会替换文件，旧 fd 已失效
        source?.cancel()
        source = nil
        openAndWatch()

        scheduleChange()
    }

    /// 300ms 防抖：连续多次保存或文件恢复只触发一次重载。
    private func scheduleChange() {
        debounceItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.debounceItem = nil
            self.onChange()
        }
        debounceItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }
}
