import Carbon

/// 基于 Carbon RegisterEventHotKey 的全局热键管理器
@MainActor
final class HotKeyManager {
    static let shared = HotKeyManager()

    enum SuspensionReason: Hashable {
        case user
        case recording
    }

    struct Registration {
        let keyCode: UInt32
        let modifiers: UInt32
        let id: UInt32
        let handler: () -> Void
    }

    struct ReplacementResult {
        let failedIDs: [UInt32]
        let rollbackFailedIDs: [UInt32]

        var succeeded: Bool { failedIDs.isEmpty }
    }

    private struct Entry {
        let keyCode: UInt32
        let modifiers: UInt32
        let handler: () -> Void
        var ref: EventHotKeyRef?
    }

    private var entries: [UInt32: Entry] = [:]
    /// 最近一次完整注册成功的配置，用于新配置注册失败时恢复。
    private var lastSuccessfulEntries: [UInt32: Entry] = [:]
    private var eventHandlerRef: EventHandlerRef?
    private var suspensionReasons: Set<SuspensionReason> = []

    private let registerImplementation: @MainActor (UInt32, UInt32, UInt32) -> (OSStatus, EventHotKeyRef?)
    private let unregisterImplementation: @MainActor (EventHotKeyRef) -> OSStatus

    /// 暂停状态：true 时所有热键已真正注销（UnregisterEventHotKey）
    var isSuspended: Bool { !suspensionReasons.isEmpty }

    init(
        registerImplementation: @escaping @MainActor (UInt32, UInt32, UInt32) -> (OSStatus, EventHotKeyRef?) = HotKeyManager.registerUsingCarbon,
        unregisterImplementation: @escaping @MainActor (EventHotKeyRef) -> OSStatus = { UnregisterEventHotKey($0) }
    ) {
        self.registerImplementation = registerImplementation
        self.unregisterImplementation = unregisterImplementation
    }

    /// 安装全局事件分发器（只需一次）
    @discardableResult
    func installGlobalHandler() -> Bool {
        guard eventHandlerRef == nil else { return true }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: OSType(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            if status == noErr, hotKeyID.signature == HotKeyManager.signature {
                DispatchQueue.main.async {
                    HotKeyManager.shared.entries[hotKeyID.id]?.handler()
                }
                return noErr
            }
            return OSStatus(eventNotHandledErr)
        }

        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        if status != noErr {
            eventHandlerRef = nil
            NSLog("[HotkeyManager] 全局事件处理器安装失败（status: \(status)）")
            return false
        }
        return true
    }

    /// 全量替换注册。激活状态下若任何新热键失败，会恢复最近一次完整成功的配置。
    func replaceAll(with registrations: [Registration]) -> ReplacementResult {
        var replacement: [UInt32: Entry] = [:]
        var duplicateIDs: [UInt32] = []
        for registration in registrations {
            if replacement[registration.id] != nil {
                duplicateIDs.append(registration.id)
                continue
            }
            replacement[registration.id] = Entry(
                keyCode: registration.keyCode,
                modifiers: registration.modifiers,
                handler: registration.handler,
                ref: nil
            )
        }
        guard duplicateIDs.isEmpty else {
            return ReplacementResult(failedIDs: duplicateIDs.sorted(), rollbackFailedIDs: [])
        }

        unregisterCarbonAll()
        entries = replacement

        // 暂停期间只替换待注册配置；最后一个暂停原因解除时再完成注册与回滚判断。
        guard !isSuspended else {
            return ReplacementResult(failedIDs: [], rollbackFailedIDs: [])
        }

        let failed = registerCarbonAll()
        guard failed.isEmpty else {
            unregisterCarbonAll()
            entries = definitionsOnly(lastSuccessfulEntries)
            let rollbackFailed = registerCarbonAll()
            return ReplacementResult(failedIDs: failed, rollbackFailedIDs: rollbackFailed)
        }

        lastSuccessfulEntries = definitionsOnly(entries)
        return ReplacementResult(failedIDs: [], rollbackFailedIDs: [])
    }

    /// 清空全部热键（配置重载前调用）
    func removeAll() {
        unregisterCarbonAll()
        entries.removeAll()
        lastSuccessfulEntries.removeAll()
    }

    /// 每个调用方独立持有暂停原因，避免录制结束错误覆盖用户主动暂停。
    func suspend(for reason: SuspensionReason) {
        let wasActive = suspensionReasons.isEmpty
        guard suspensionReasons.insert(reason).inserted else { return }
        if wasActive {
            unregisterCarbonAll()
        }
    }

    /// 仅解除指定原因；最后一个原因解除时才真正注册全部热键。
    /// 新配置注册失败时恢复最近一次完整成功的配置，并返回失败的新配置 id。
    @discardableResult
    func resume(for reason: SuspensionReason) -> [UInt32] {
        guard suspensionReasons.remove(reason) != nil, suspensionReasons.isEmpty else { return [] }

        let failed = registerCarbonAll()
        guard failed.isEmpty else {
            unregisterCarbonAll()
            entries = definitionsOnly(lastSuccessfulEntries)
            let rollbackFailed = registerCarbonAll()
            if !rollbackFailed.isEmpty {
                NSLog("[HotkeyManager] 恢复上一份快捷键配置时仍有失败：\(rollbackFailed)")
            }
            return failed
        }

        lastSuccessfulEntries = definitionsOnly(entries)
        return []
    }

    // MARK: - Carbon 注册/注销

    private func carbonRegister(id: UInt32) -> Bool {
        guard var entry = entries[id] else { return false }
        let (status, ref) = registerImplementation(entry.keyCode, entry.modifiers, id)
        if status == noErr, let ref {
            entry.ref = ref
            entries[id] = entry
            return true
        }
        NSLog("[HotkeyManager] 快捷键注册失败（id: \(id), status: \(status)），可能被系统保留或已被独占注册")
        return false
    }

    /// 注销全部 Carbon 热键（保留记录，供恢复时用）
    private func unregisterCarbonAll() {
        for id in entries.keys {
            if let ref = entries[id]?.ref {
                let status = unregisterImplementation(ref)
                if status != noErr {
                    NSLog("[HotkeyManager] 快捷键注销失败（id: \(id), status: \(status)）")
                }
            }
            entries[id]?.ref = nil
        }
    }

    private func registerCarbonAll() -> [UInt32] {
        entries.keys.sorted().filter { !carbonRegister(id: $0) }
    }

    private func definitionsOnly(_ source: [UInt32: Entry]) -> [UInt32: Entry] {
        source.mapValues {
            Entry(keyCode: $0.keyCode, modifiers: $0.modifiers, handler: $0.handler, ref: nil)
        }
    }

    private static let signature = OSType(0x484B_4D47) // 'HKMG'

    private static func registerUsingCarbon(
        keyCode: UInt32,
        modifiers: UInt32,
        id: UInt32
    ) -> (OSStatus, EventHotKeyRef?) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &ref
        )
        return (status, ref)
    }
}
