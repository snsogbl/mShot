//
//  HotkeyManager.swift
//  职责：使用 Carbon RegisterEventHotKey 注册系统全局热键，回调动作，并检测注册冲突。
//  选中 Carbon 而非 CGEventTap 的原因：无需辅助功能权限，系统级可靠，且能返回冲突错误。
//

import AppKit
import Carbon.HIToolbox
import Combine
import Foundation

@MainActor
final class HotkeyManager: ObservableObject {
    static let shared = HotkeyManager()

    /// 最近一次出错信息（设置面板弹窗提示用）
    @Published var lastErrorMessage: String?

    /// 热键触发回调（由 AppCoordinator 注入）
    var onHotkey: ((HotkeyAction) -> Void)?

    private var handlerRef: EventHandlerRef?
    private var registrations: [HotkeyAction: EventHotKeyRef] = [:]
    private var actionByID: [UInt32: HotkeyAction] = [:]

    private init() {
        installHandlerIfNeeded()
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(event,
                                           EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID),
                                           nil,
                                           MemoryLayout<EventHotKeyID>.size,
                                           nil,
                                           &hkID)
            guard status == noErr else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            let id = hkID.id
            DispatchQueue.main.async {
                Task { @MainActor in
                    manager.handleHotkey(id: id)
                }
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(),
                            callback,
                            1,
                            &eventType,
                            Unmanaged.passUnretained(self).toOpaque(),
                            &handlerRef)
    }

    private func handleHotkey(id: UInt32) {
        guard let action = actionByID[id] else { return }
        onHotkey?(action)
    }

    /// 注册单个动作的热键。失败（被系统或其他 App 占用 / 参数错误）时返回错误描述。
    @discardableResult
    func register(action: HotkeyAction, hotkey: Hotkey) -> String? {
        installHandlerIfNeeded()
        if let existing = registrations[action] {
            UnregisterEventHotKey(existing)
            registrations[action] = nil
            actionByID[action.carbonID] = nil
        }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x53484F54) /* 'SHOT' */, id: action.carbonID)
        let status = RegisterEventHotKey(hotkey.keyCode,
                                         hotkey.modifiers,
                                         hotKeyID,
                                         GetApplicationEventTarget(),
                                         0,
                                         &ref)
        guard status == noErr, let ref else {
            let message: String
            if status == OSStatus(eventHotKeyExistsErr) {
                message = "快捷键 \(hotkey.display) 已被其他应用或系统占用，请换一个组合。"
            } else {
                message = "无法注册快捷键 \(hotkey.display)（错误码 \(status)），请换一个组合。"
            }
            lastErrorMessage = message
            return message
        }
        registrations[action] = ref
        actionByID[action.carbonID] = action
        return nil
    }

    /// 按设置注册全部热键；某个冲突不影响其它热键
    func registerAll(hotkeys: [HotkeyAction: Hotkey]) {
        var firstError: String?
        for action in HotkeyAction.allCases {
            if let hotkey = hotkeys[action] {
                if let err = register(action: action, hotkey: hotkey) {
                    if firstError == nil { firstError = err }
                }
            }
        }
        if firstError == nil { lastErrorMessage = nil }
    }

    /// 修改某个动作的快捷键：先校验与应用内其它动作冲突，再尝试系统注册；失败则恢复旧值。
    @discardableResult
    func updateHotkey(for action: HotkeyAction, to newHotkey: Hotkey, in settings: AppSettings) -> String? {
        let old = settings.hotkey(for: action)
        // 1. 应用内重复检测
        for other in HotkeyAction.allCases where other != action {
            let hk = settings.hotkey(for: other)
            if hk.keyCode == newHotkey.keyCode && hk.modifiers == newHotkey.modifiers {
                let message = "快捷键 \(newHotkey.display) 已被「\(other.title)」使用，请换一个组合。"
                lastErrorMessage = message
                return message
            }
        }
        // 2. 尝试系统注册
        var updated = settings.hotkeys
        updated[action] = newHotkey
        if let err = register(action: action, hotkey: newHotkey) {
            // 注册失败，回滚旧热键
            _ = register(action: action, hotkey: old)
            return err
        }
        settings.hotkeys = updated
        lastErrorMessage = nil
        return nil
    }

    /// 恢复全部默认快捷键，返回第一个冲突错误（如果有）
    @discardableResult
    func resetToDefaults(in settings: AppSettings) -> String? {
        settings.resetHotkeysToDefaults()
        var firstError: String?
        for action in HotkeyAction.allCases {
            let hk = action.defaultHotkey
            if let err = register(action: action, hotkey: hk) {
                if firstError == nil { firstError = err }
            }
        }
        lastErrorMessage = firstError
        return firstError
    }
}
