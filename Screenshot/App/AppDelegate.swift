//
//  AppDelegate.swift
//  职责：NSApplicationDelegate — 应用启动时初始化协调器、设置状态栏 Agent 行为。
//

import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // 菜单栏 Agent 应用由 Info.plist 的 LSUIElement = true 声明；
        // 这里不再重复调用 setActivationPolicy，避免干扰 SwiftUI MenuBarExtra 创建状态栏项。
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        CrashLogger.install()
        AppCoordinator.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        DockPresenceManager.shared.handleDockReopen()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        DockPresenceManager.shared.makeDockMenu()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }
}
