//
//  ScreenshotApp.swift
//  职责：SwiftUI App 入口 —— MenuBarExtra 状态栏相机图标，点击打开设置面板。
//  默认无主窗口；标注编辑器 / 滚动控制面板等由 AppKit 控制器按需创建。
//

import SwiftUI

@main
struct ScreenshotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            SettingsPanelView()
        } label: {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .frame(width: 18, height: 18)
                .accessibilityLabel("墨截")
        }
        .menuBarExtraStyle(.window)
    }
}
