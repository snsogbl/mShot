//
//  DockPresenceManager.swift
//  职责：编辑窗口（标注编辑 / 录屏编辑）存在期间按需显示 Dock 图标并支持从 Dock 唤回窗口。
//  - 平时保持菜单栏 Agent（无 Dock 图标）
//  - 任意编辑窗口打开 → 切换 .regular 激活策略
//  - 最后一个编辑窗口关闭 → 延迟切回 .accessory
//  - 支持 Dock 点击唤回/循环窗口，以及 Dock 右键菜单直接切换
//

import AppKit

@MainActor
final class DockPresenceManager: NSObject {
    static let shared = DockPresenceManager()

    /// 按最近使用顺序排列，末尾为最近使用/最晚打开
    private var windows: [NSWindow] = []
    private var pendingAccessoryReset = false

    private override init() {
        super.init()
    }

    var hasEditorWindows: Bool { !windows.isEmpty }

    // MARK: - 注册 / 注销

    func registerEditorWindow(_ window: NSWindow) {
        guard !windows.contains(where: { $0 === window }) else { return }
        windows.append(window)
        let center = NotificationCenter.default
        center.addObserver(self,
                           selector: #selector(windowWillClose(_:)),
                           name: NSWindow.willCloseNotification,
                           object: window)
        center.addObserver(self,
                           selector: #selector(windowDidBecomeKey(_:)),
                           name: NSWindow.didBecomeKeyNotification,
                           object: window)
        switchToRegularIfNeeded()
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        removeWindow(window)
        scheduleAccessoryIfEmpty()
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let idx = windows.firstIndex(where: { $0 === window }) else { return }
        if idx != windows.count - 1 {
            windows.remove(at: idx)
            windows.append(window)
        }
    }

    private func removeWindow(_ window: NSWindow) {
        windows.removeAll { $0 === window }
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
    }

    // MARK: - 激活策略

    private func switchToRegularIfNeeded() {
        pendingAccessoryReset = false
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    private func scheduleAccessoryIfEmpty() {
        guard windows.isEmpty else { return }
        pendingAccessoryReset = true
        // 等窗口真正关闭完成再切回菜单栏 Agent，避免打断关闭动画或恰好新开窗口
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingAccessoryReset, self.windows.isEmpty else { return }
            self.pendingAccessoryReset = false
            if NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    // MARK: - 从 Dock 唤回

    /// Dock 图标点击：应用不在前台时唤回最近编辑窗口；已在前台且有多个窗口时循环切换
    func handleDockReopen() {
        guard !windows.isEmpty else { return }
        if NSApp.isActive,
           let key = NSApp.keyWindow,
           windows.count > 1,
           let keyIndex = windows.firstIndex(where: { $0 === key }) {
            let next = windows[(keyIndex - 1 + windows.count) % windows.count]
            present(next)
        } else if let recent = windows.last {
            present(recent)
        }
    }

    private func present(_ window: NSWindow) {
        NSApp.unhide(nil)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        AppActivation.bringToFront()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if let idx = windows.firstIndex(where: { $0 === window }) {
            windows.remove(at: idx)
            windows.append(window)
        }
    }

    // MARK: - Dock 右键菜单

    func makeDockMenu() -> NSMenu? {
        guard !windows.isEmpty else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for window in windows.reversed() {
            let item = NSMenuItem(title: window.title,
                                  action: #selector(dockMenuItemSelected(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = window
            item.isEnabled = true
            menu.addItem(item)
        }
        return menu
    }

    @objc private func dockMenuItemSelected(_ sender: NSMenuItem) {
        guard let window = sender.representedObject as? NSWindow else { return }
        present(window)
    }
}
