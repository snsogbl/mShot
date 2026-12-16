//
//  PermissionManager.swift
//  职责：屏幕录制 / 辅助功能权限检测、授权引导与状态刷新。
//
//  说明（与需求文档对齐的权限事实）：
//  - 屏幕录制：TCC 运行时授权（CGPreflightScreenCaptureAccess / CGRequestScreenCaptureAccess），
//    没有对应的 Info.plist 权限 key。首次捕获或主动请求会弹出系统授权弹窗；
//    用户授权后通常需要重启 App 才能让 ScreenCaptureKit 生效。
//  - 辅助功能：AXIsProcessTrustedWithOptions，同样没有 Info.plist key。
//    窗口/元素识别（AXUIElement）与自动滚动（CGEvent 发送滚轮）依赖此权限。
//  - DRM 受保护内容（如 Netflix/Apple TV 等）受系统保护，无法被捕获，属于系统限制。
//

import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation

@MainActor
final class PermissionManager: ObservableObject {
    static let shared = PermissionManager()

    @Published private(set) var screenRecordingGranted: Bool = CGPreflightScreenCaptureAccess()
    @Published private(set) var accessibilityGranted: Bool = AXIsProcessTrusted()

    private var timer: Timer?

    private init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        if let timer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    /// 重新读取系统权限状态（只在状态变化时发布，避免无谓刷新）
    func refresh() {
        let screen = CGPreflightScreenCaptureAccess()
        if screen != screenRecordingGranted { screenRecordingGranted = screen }
        let ax = AXIsProcessTrusted()
        if ax != accessibilityGranted { accessibilityGranted = ax }
    }

    var screenRecordingGrantedNow: Bool {
        let value = CGPreflightScreenCaptureAccess()
        if value != screenRecordingGranted { screenRecordingGranted = value }
        return value
    }

    var accessibilityGrantedNow: Bool {
        let value = AXIsProcessTrusted()
        if value != accessibilityGranted { accessibilityGranted = value }
        return value
    }

    /// 主动请求屏幕录制权限（首次会弹系统弹窗）
    func requestScreenRecording() {
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        refresh()
    }

    /// 请求辅助功能权限（prompt=true 时系统弹出引导）
    func requestAccessibility(prompt: Bool = true) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refresh()
    }

    /// 打开系统设置 → 隐私与安全性 → 屏幕录制
    func openScreenRecordingSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ]
        if let url = URL(string: urls[0]) {
            NSWorkspace.shared.open(url)
        }
    }

    /// 打开系统设置 → 隐私与安全性 → 辅助功能
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
