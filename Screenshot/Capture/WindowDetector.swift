//
//  WindowDetector.swift
//  职责：鼠标位置下的窗口识别（CGWindowList，无需辅助功能权限）与界面元素识别
//        （Accessibility API：AXUIElementCopyElementAtPosition，需要辅助功能权限）。
//  设计：查询目标 App 的 AX 元素（AXUIElementCreateApplication(pid)）而不是 systemWide，
//        避免命中我们自己置顶的选区遮罩窗口。
//

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import QuartzCore

/// 悬浮高亮的候选矩形（窗口或界面元素）
struct HighlightCandidate: Equatable {
    enum Kind: Equatable { case window, element }

    /// AppKit 全局坐标（左下原点）
    var rect: CGRect
    var kind: Kind
    var label: String
    var windowID: CGWindowID?
    var pid: pid_t?
}

@MainActor
final class WindowDetector {
    static let shared = WindowDetector()

    private struct WindowInfo {
        let windowID: CGWindowID
        let pid: pid_t
        let ownerName: String
        let title: String
        let boundsCG: CGRect
        let layer: Int
        let alpha: Double
    }

    private var cache: [WindowInfo] = []
    private var cacheTime: CFTimeInterval = 0
    private let cacheLifetime: CFTimeInterval = 0.1

    private init() {}

    // MARK: - 窗口识别

    private func refreshCacheIfNeeded() {
        let now = CACurrentMediaTime()
        if now - cacheTime < cacheLifetime, !cache.isEmpty { return }
        cacheTime = now
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            cache = []
            return
        }
        var result: [WindowInfo] = []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.01, bounds.width >= 16, bounds.height >= 16 else { continue }
            let wid = info[kCGWindowNumber as String] as? CGWindowID ?? 0
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let title = info[kCGWindowName as String] as? String ?? ""
            result.append(WindowInfo(windowID: wid, pid: pid, ownerName: owner, title: title, boundsCG: bounds, layer: layer, alpha: alpha))
        }
        cache = result
    }

    /// 鼠标位置（AppKit 全局坐标）下最上层的普通窗口
    func windowUnder(appKitPoint: CGPoint) -> HighlightCandidate? {
        refreshCacheIfNeeded()
        let cgPoint = ScreenGeometry.cgPoint(fromAppKit: appKitPoint)
        for w in cache where w.boundsCG.contains(cgPoint) {
            let label: String
            if w.title.isEmpty {
                label = w.ownerName.isEmpty ? "窗口" : w.ownerName
            } else {
                let trimmed = w.title.count > 24 ? String(w.title.prefix(24)) + "…" : w.title
                label = w.ownerName.isEmpty ? trimmed : "\(w.ownerName) — \(trimmed)"
            }
            return HighlightCandidate(rect: ScreenGeometry.appKitRect(fromCG: w.boundsCG),
                                      kind: .window,
                                      label: label,
                                      windowID: w.windowID,
                                      pid: w.pid)
        }
        return nil
    }

    // MARK: - 元素识别（Accessibility）

    /// 鼠标位置下目标 App 的界面元素；无辅助功能权限或查询失败返回 nil
    func elementUnder(appKitPoint: CGPoint, window: HighlightCandidate?) -> HighlightCandidate? {
        guard AXIsProcessTrusted(), let pid = window?.pid else { return nil }
        let cgPoint = ScreenGeometry.cgPoint(fromAppKit: appKitPoint)
        let appElement = AXUIElementCreateApplication(pid)
        var elementRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(appElement, Float(cgPoint.x), Float(cgPoint.y), &elementRef)
        guard err == .success, let element = elementRef else { return nil }
        guard let frameCG = Self.axFrame(of: element) else { return nil }
        let rect = ScreenGeometry.appKitRect(fromCG: frameCG)
        guard rect.width >= 4, rect.height >= 4, rect.width < 8000, rect.height < 8000 else { return nil }
        // 元素矩形应包含鼠标位置（允许 2pt 容差）
        let tolerant = rect.insetBy(dx: -2, dy: -2)
        guard tolerant.contains(appKitPoint) else { return nil }

        let role = Self.axString(element, kAXRoleAttribute) ?? ""
        var title = Self.axString(element, kAXTitleAttribute) ?? ""
        if title.isEmpty { title = Self.axString(element, kAXDescriptionAttribute) ?? "" }
        if title.isEmpty { title = Self.axString(element, kAXValueAttribute) ?? "" }
        if title.isEmpty { title = Self.axString(element, kAXPlaceholderValueAttribute) ?? "" }
        let roleName = Self.roleTitle(role)
        let trimmedTitle = title.count > 18 ? String(title.prefix(18)) + "…" : title
        let label = trimmedTitle.isEmpty ? roleName : "\(roleName) 「\(trimmedTitle)」"
        return HighlightCandidate(rect: rect,
                                  kind: .element,
                                  label: label,
                                  windowID: window?.windowID,
                                  pid: pid)
    }

    // MARK: - AX 工具

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    private static func roleTitle(_ role: String) -> String {
        switch role {
        case "AXButton": return "按钮"
        case "AXTextField": return "输入框"
        case "AXTextArea": return "文本区域"
        case "AXStaticText": return "文本"
        case "AXImage": return "图像"
        case "AXLink": return "链接"
        case "AXCheckBox": return "复选框"
        case "AXRadioButton": return "单选框"
        case "AXPopUpButton": return "下拉菜单"
        case "AXMenuItem": return "菜单项"
        case "AXMenu": return "菜单"
        case "AXMenuBar": return "菜单栏"
        case "AXSlider": return "滑块"
        case "AXScrollArea": return "滚动区域"
        case "AXScrollBar": return "滚动条"
        case "AXGroup": return "分组"
        case "AXTabGroup": return "标签页"
        case "AXToolbar": return "工具栏"
        case "AXTable": return "表格"
        case "AXOutline": return "列表"
        case "AXRow": return "行"
        case "AXCell": return "单元格"
        case "AXWindow": return "窗口"
        case "AXSheet": return "面板"
        case "AXToolbarButton": return "工具栏按钮"
        case "AXDisclosureTriangle": return "展开按钮"
        case "AXComboBox": return "组合框"
        case "AXList": return "列表"
        default: return role.isEmpty ? "元素" : role.replacingOccurrences(of: "AX", with: "")
        }
    }
}
