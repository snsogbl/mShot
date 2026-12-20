//
//  Hotkey.swift
//  职责：快捷键数据模型、按键显示名、NSEvent 修饰键与 Carbon 修饰键转换。
//  仅依赖系统 Carbon / AppKit，不引入任何第三方热键库。
//

import AppKit
import Carbon.HIToolbox

/// 全局快捷键动作
enum HotkeyAction: String, CaseIterable, Identifiable, Codable {
    case region
    case pin
    case record
    case liveWindow

    var id: String { rawValue }

    /// Carbon 全局热键 ID（1...5，避免 0）
    var carbonID: UInt32 {
        switch self {
        case .region: return 1
        case .pin: return 2
        case .record: return 3
        case .liveWindow: return 4
        }
    }

    var title: String {
        switch self {
        case .region: return "区域截图"
        case .pin: return "钉图"
        case .record: return "区域录制"
        case .liveWindow: return "窗口小窗"
        }
    }

    var subtitle: String {
        switch self {
        case .region:
            return "自由框选，自动识别窗口/元素并吸附；实时取色放大镜（按 C 复制颜色），松手直接标注"
        case .pin:
            return "把最近复制的截图或剪贴板图片钉在屏幕上；在标注/编辑/长截图中按下则钉住当前画面"
        case .record:
            return "框选区域开始录屏，支持 GIF / MP4 导出与键盘鼠标操作可视化；录制中再次按下停止录制"
        case .liveWindow:
            return "在目标窗口内框选一块区域，钉成实时更新的悬浮小窗；窗口移动或被遮挡时仍持续显示该区域"
        }
    }

    var symbolName: String {
        switch self {
        case .region: return "viewfinder"
        case .pin: return "pin"
        case .record: return "record.circle"
        case .liveWindow: return "pip"
        }
    }

    /// 默认快捷键：区域截图 ⌃1，钉图 ⌃2，区域录制 ⌃3，窗口小窗 ⌃4
    var defaultHotkey: Hotkey {
        let mods = UInt32(controlKey)
        let key: UInt32
        switch self {
        case .region: key = UInt32(kVK_ANSI_1)
        case .pin: key = UInt32(kVK_ANSI_2)
        case .record: key = UInt32(kVK_ANSI_3)
        case .liveWindow: key = UInt32(kVK_ANSI_4)
        }
        return Hotkey(keyCode: key, modifiers: mods,
                      display: Hotkey.displayString(keyCode: key, modifiers: mods))
    }
}

/// 一份快捷键定义（Carbon keyCode + Carbon modifier mask）
struct Hotkey: Codable, Equatable, Hashable {
    var keyCode: UInt32
    var modifiers: UInt32
    var display: String

    /// 把 AppKit 修饰键转换为 Carbon 修饰键
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        return m
    }

    /// 是否包含至少一个"主修饰键"（⌘ / ⌥ / ⌃），仅 Shift 不允许作为全局热键
    static func hasPrimaryModifier(_ carbonModifiers: UInt32) -> Bool {
        carbonModifiers & UInt32(cmdKey | optionKey | controlKey) != 0
    }

    static func displayString(keyCode: UInt32, modifiers: UInt32) -> String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        s += keyName(for: keyCode)
        return s
    }

    /// 通过当前键盘布局把 keyCode 转成可读名称；特殊键单独映射
    static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Space: return "Space"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_DownArrow: return "↓"
        case kVK_UpArrow: return "↑"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        default: break
        }
        if let ch = character(for: keyCode) {
            return ch.uppercased()
        }
        return "Key\(keyCode)"
    }

    /// 键盘布局缓存（TIS 输入源接口要求主线程调用，后台导出线程使用缓存或 ANSI 兜底，避免线程断言崩溃）
    private static let keyNameCacheLock = NSLock()
    private static var keyNameCache: [UInt32: String] = [:]

    /// 主线程预热按键显示名缓存（导出/渲染在后台线程时可直接命中）
    static func prewarmKeyNames(_ keyCodes: [UInt32]) {
        guard Thread.isMainThread else { return }
        for code in keyCodes {
            _ = keyName(for: code)
        }
    }

    /// 使用 UCKeyTranslate 读取当前键盘布局下的字符
    private static func character(for keyCode: UInt32) -> String? {
        if Thread.isMainThread {
            let value = layoutCharacter(for: keyCode)
            if let value {
                keyNameCacheLock.lock()
                keyNameCache[keyCode] = value
                keyNameCacheLock.unlock()
            }
            return value
        }
        // 后台线程禁止调用 TIS / HIToolbox（会触发 dispatch_assert_queue 崩溃）
        keyNameCacheLock.lock()
        let cached = keyNameCache[keyCode]
        keyNameCacheLock.unlock()
        if let cached { return cached }
        return ansiFallback(keyCode)
    }

    /// 主线程调用：基于当前键盘布局解析字符
    private static func layoutCharacter(for keyCode: UInt32) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return ansiFallback(keyCode)
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        return layoutData.withUnsafeBytes { raw -> String? in
            guard let base = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(base,
                                        UInt16(keyCode),
                                        UInt16(kUCKeyActionDisplay),
                                        0,
                                        UInt32(LMGetKbdType()),
                                        OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                        &deadKeyState,
                                        4,
                                        &length,
                                        &chars)
            guard status == noErr, length > 0 else { return ansiFallback(keyCode) }
            return String(utf16CodeUnits: chars, count: length)
        }
    }

    private static func ansiFallback(_ keyCode: UInt32) -> String? {
        let map: [Int: String] = [
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
            kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
            kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
            kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
            kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
            kVK_ANSI_Z: "Z",
            kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
            kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
            kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Comma: ",",
            kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ANSI_Grave: "`"
        ]
        return map[Int(keyCode)]
    }
}
