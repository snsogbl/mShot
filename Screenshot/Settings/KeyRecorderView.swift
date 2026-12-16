//
//  KeyRecorderView.swift
//  职责：快捷键录制控件（NSViewRepresentable 包装自定义 NSView）。
//  交互：点击进入录制 → 按下带 ⌘/⌥/⌃ 的组合键 → 生成 Hotkey 回调；
//        Esc 取消录制；只按修饰键或仅 Shift + 键会提示无效。
//

import AppKit
import SwiftUI

struct KeyRecorderView: NSViewRepresentable {
    let hotkey: Hotkey?
    let onRecord: (Hotkey) -> Void
    let onInvalid: (String) -> Void

    func makeNSView(context: Context) -> RecorderNSView {
        let view = RecorderNSView()
        view.hotkey = hotkey
        view.onRecord = onRecord
        view.onInvalid = onInvalid
        return view
    }

    func updateNSView(_ nsView: RecorderNSView, context: Context) {
        nsView.hotkey = hotkey
        nsView.onRecord = onRecord
        nsView.onInvalid = onInvalid
        nsView.needsDisplay = true
    }
}

final class RecorderNSView: NSView {
    var hotkey: Hotkey?
    var onRecord: ((Hotkey) -> Void)?
    var onInvalid: ((String) -> Void)?
    private var isRecording = false

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 156, height: 28) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        (isRecording ? NSColor.controlAccentColor.withAlphaComponent(0.14) : NSColor.controlBackgroundColor).setFill()
        path.fill()
        (isRecording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        path.lineWidth = isRecording ? 1.5 : 1
        path.stroke()

        let text: String
        if isRecording {
            text = "请按下新快捷键…"
        } else {
            text = hotkey?.display ?? "未设置"
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: isRecording ? NSColor.secondaryLabelColor : NSColor.labelColor
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let textRect = NSRect(x: (bounds.width - size.width) / 2,
                              y: (bounds.height - size.height) / 2,
                              width: size.width,
                              height: size.height)
        (text as NSString).draw(in: textRect, withAttributes: attrs)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        isRecording = true
        needsDisplay = true
    }

    override func resignFirstResponder() -> Bool {
        isRecording = false
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        // Esc 取消录制
        if event.keyCode == 53 {
            isRecording = false
            needsDisplay = true
            window?.makeFirstResponder(nil)
            return
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let carbon = Hotkey.carbonModifiers(from: flags)
        guard Hotkey.hasPrimaryModifier(carbon) else {
            NSSound.beep()
            onInvalid?("快捷键必须包含 ⌘、⌥ 或 ⌃ 中的至少一个修饰键（仅 Shift 或单键不允许）。")
            return
        }
        let keyCode = UInt32(event.keyCode)
        let newHotkey = Hotkey(keyCode: keyCode,
                               modifiers: carbon,
                               display: Hotkey.displayString(keyCode: keyCode, modifiers: carbon))
        isRecording = false
        needsDisplay = true
        window?.makeFirstResponder(nil)
        onRecord?(newHotkey)
    }
}
