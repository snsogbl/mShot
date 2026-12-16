//
//  AppActivation.swift
//  职责：统一把状态栏 Agent 应用带到前台（用于编辑器窗口、选区遮罩、取色器、提示弹窗）。
//  兼容 macOS 14+ 的协作式激活：优先 NSApp.activate()，并配合 NSRunningApplication 激活全部窗口。
//

import AppKit

enum AppActivation {
    @MainActor
    static func bringToFront() {
        NSApp.unhide(nil)
        if #available(macOS 14.0, *) {
            NSApp.activate()
        }
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }
}
