//
//  ScreenGeometry.swift
//  职责：多显示器坐标转换工具。
//  - AppKit 全局坐标：原点在主屏左下角，y 向上
//  - CoreGraphics 全局坐标：原点在主屏左上角，y 向下
//  - 每个屏幕有独立 backingScaleFactor，选区/取色/捕获都需按物理像素换算
//

import AppKit
import CoreGraphics

enum ScreenGeometry {
    /// 主屏（坐标原点 (0,0) 所在屏幕）
    static var primaryScreen: NSScreen? {
        NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
    }

    /// 主屏高度（AppKit 坐标），用于 y 轴翻转
    static var primaryHeight: CGFloat {
        primaryScreen?.frame.height ?? 0
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first(where: { self.displayID(of: $0) == displayID })
    }

    /// AppKit 点 → CG 全局点
    static func cgPoint(fromAppKit point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// CG 全局点 → AppKit 点
    static func appKitPoint(fromCG point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// CG 全局矩形（原点左上，y 向下）→ AppKit 全局矩形（原点左下，y 向上）
    static func appKitRect(fromCG rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// AppKit 全局矩形 → CG 全局矩形
    static func cgRect(fromAppKit rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// 所有屏幕并集（AppKit 全局坐标）
    static var screensUnion: CGRect {
        NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
    }

    /// 与指定矩形相交面积最大的屏幕（用于确定选区的主屏幕 / 像素比例尺）
    static func dominantScreen(for rect: CGRect) -> NSScreen? {
        var best: NSScreen?
        var bestArea: CGFloat = -1
        for screen in NSScreen.screens {
            let inter = screen.frame.intersection(rect)
            let area = inter.isNull ? 0 : inter.width * inter.height
            if area > bestArea {
                bestArea = area
                best = screen
            }
        }
        return best ?? primaryScreen
    }

    static func screen(containing appKitPoint: CGPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(appKitPoint) })
            ?? dominantScreen(for: CGRect(origin: appKitPoint, size: CGSize(width: 1, height: 1)))
    }

    /// 屏幕内可视区域（去掉菜单栏/Dock）对应的 CG 坐标
    static func cgVisibleFrame(of screen: NSScreen) -> CGRect {
        cgRect(fromAppKit: screen.visibleFrame)
    }
}
