//
//  CaptureEngine.swift
//  职责：屏幕捕获统一入口（ScreenCaptureKit）。
//  - 区域捕获：支持跨多屏（逐屏捕获后按主屏比例尺合成），可选排除本 App 窗口
//  - 窗口捕获：desktopIndependentWindow 过滤，整窗捕获（不含光标）
//  - 全屏快照：取色器放大镜与历史取色使用
//
//  已知限制（写在代码里方便维护者理解）：
//  - DRM 受保护内容（如流媒体画面）系统禁止捕获；
//  - 首次捕获需要屏幕录制权限，授权后通常需重启 App；
//  - 15/16 寸 Retina 默认缩放模式下物理像素可能为 2x；跨不同比例尺屏幕时统一按主屏比例尺合成。
//

import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

@MainActor
final class CaptureEngine {
    static let shared = CaptureEngine()

    struct CapturedFrame {
        let image: CGImage
        /// 图像像素 / 屏幕点 的比例（Retina 通常为 2）
        let scale: CGFloat
    }

    enum CaptureError: LocalizedError {
        case permissionDenied
        case emptySelection
        case noDisplay
        case windowNotFound
        case captureFailed(String)

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                return "未获得屏幕录制权限。请到 系统设置 → 隐私与安全性 → 屏幕录制 授权后重试（授权后可能需要重启本应用）。"
            case .emptySelection:
                return "选区为空或尺寸过小。"
            case .noDisplay:
                return "找不到对应的显示器，请检查多屏配置或重新连接显示器。"
            case .windowNotFound:
                return "目标窗口已关闭或无法捕获。"
            case .captureFailed(let message):
                return "屏幕捕获失败：\(message)"
            }
        }
    }

    private init() {}

    // MARK: - 权限与共享内容

    private func ensurePermission() throws {
        if CGPreflightScreenCaptureAccess() { return }
        // 兼容已授权但 CGPreflight 短暂返回 false 的情况：向系统请求确认，已授权时立即返回 true
        if CGRequestScreenCaptureAccess() { return }
        PermissionManager.shared.refresh()
        throw CaptureError.permissionDenied
    }

    private func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.captureFailed(error.localizedDescription)
        }
    }

    private func ownWindows(in content: SCShareableContent) -> [SCWindow] {
        let pid = ProcessInfo.processInfo.processIdentifier
        return content.windows.filter { $0.owningApplication?.processID == pid }
    }

    // MARK: - 区域捕获

    /// 捕获 AppKit 全局坐标下的矩形区域（左下原点）
    func captureRegion(_ appKitRect: NSRect, excludeOwnWindows: Bool = true) async throws -> CapturedFrame {
        try ensurePermission()
        let rect = appKitRect.standardized
        guard rect.width >= 1, rect.height >= 1 else { throw CaptureError.emptySelection }

        let screens = NSScreen.screens.filter { $0.frame.intersects(rect) }
        guard !screens.isEmpty else { throw CaptureError.noDisplay }

        let content = try await shareableContent()
        let own = excludeOwnWindows ? ownWindows(in: content) : []
        let targetScale = ScreenGeometry.dominantScreen(for: rect)?.backingScaleFactor ?? screens[0].backingScaleFactor

        struct Piece {
            let image: CGImage
            let intersection: NSRect
        }
        var pieces: [Piece] = []

        for screen in screens {
            let intersection = screen.frame.intersection(rect)
            guard !intersection.isNull, intersection.width >= 0.5, intersection.height >= 0.5 else { continue }
            let displayID = ScreenGeometry.displayID(of: screen)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureError.noDisplay
            }
            let scale = screen.backingScaleFactor
            // 转成该屏幕内部的"左上角原点、y 向下"点坐标（ScreenCaptureKit display sourceRect）
            let localRect = CGRect(x: intersection.minX - screen.frame.minX,
                                   y: screen.frame.maxY - intersection.maxY,
                                   width: intersection.width,
                                   height: intersection.height)
            let pixelWidth = max(1, Int((intersection.width * scale).rounded()))
            let pixelHeight = max(1, Int((intersection.height * scale).rounded()))
            let desiredLeftPx = Int(((intersection.minX - screen.frame.minX) * scale).rounded())
            let desiredTopPx = Int(((screen.frame.maxY - intersection.maxY) * scale).rounded())

            // macOS ScreenCaptureKit 在 display sourceRect 含非整数点坐标（Retina 上常见的
            // .5pt 对齐）时，输出画面右侧会出现透明/黑边并发生轻微重采样。
            // 将捕获范围向外扩到整数点，再按目标像素矩形裁回，既保持像素级选区精度也避免黑边和发虚。
            let expandedX = max(0, localRect.minX.rounded(.down))
            let expandedY = max(0, localRect.minY.rounded(.down))
            let expandedMaxX = min(screen.frame.width, localRect.maxX.rounded(.up))
            let expandedMaxY = min(screen.frame.height, localRect.maxY.rounded(.up))
            let expandedRect = CGRect(x: expandedX,
                                      y: expandedY,
                                      width: max(1, expandedMaxX - expandedX),
                                      height: max(1, expandedMaxY - expandedY))
            let captureWidth = max(1, Int((expandedRect.width * scale).rounded()))
            let captureHeight = max(1, Int((expandedRect.height * scale).rounded()))

            let filter = SCContentFilter(display: scDisplay, excludingWindows: own)
            let config = SCStreamConfiguration()
            config.sourceRect = expandedRect
            config.width = captureWidth
            config.height = captureHeight
            config.showsCursor = false
            config.captureResolution = .best
            config.backgroundColor = .clear

            do {
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let cropX = desiredLeftPx - Int((expandedRect.minX * scale).rounded())
                let cropY = desiredTopPx - Int((expandedRect.minY * scale).rounded())
                let cropRect = CGRect(x: cropX, y: cropY, width: pixelWidth, height: pixelHeight)
                    .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
                let finalImage: CGImage
                if cropRect.width == CGFloat(image.width), cropRect.height == CGFloat(image.height),
                   cropRect.minX == 0, cropRect.minY == 0 {
                    finalImage = image
                } else if let cropped = image.cropping(to: cropRect) {
                    finalImage = cropped
                } else {
                    finalImage = image
                }
                pieces.append(Piece(image: finalImage, intersection: intersection))
            } catch {
                throw CaptureError.captureFailed(error.localizedDescription)
            }
        }

        guard !pieces.isEmpty else { throw CaptureError.emptySelection }

        // 单屏：直接返回原始像素，避免任何重采样
        if pieces.count == 1, screens.count == 1 {
            return CapturedFrame(image: pieces[0].image, scale: targetScale)
        }

        // 多屏合成（统一到主屏比例尺，左上为原点）
        let outputW = max(1, Int((rect.width * targetScale).rounded()))
        let outputH = max(1, Int((rect.height * targetScale).rounded()))
        guard let ctx = CGContext(data: nil,
                                  width: outputW,
                                  height: outputH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CaptureError.captureFailed("无法创建合成画布")
        }
        ctx.interpolationQuality = .high
        for piece in pieces {
            let relX = piece.intersection.minX - rect.minX
            let relYBottom = piece.intersection.minY - rect.minY // AppKit 左下原点 → CGContext y 向上
            let dest = CGRect(x: (relX * targetScale).rounded(),
                              y: (relYBottom * targetScale).rounded(),
                              width: (piece.intersection.width * targetScale).rounded(),
                              height: (piece.intersection.height * targetScale).rounded())
            ctx.draw(piece.image, in: dest)
        }
        guard let composite = ctx.makeImage() else {
            throw CaptureError.captureFailed("多屏图像合成失败")
        }
        return CapturedFrame(image: composite, scale: targetScale)
    }

    // MARK: - 窗口捕获

    func captureWindow(windowID: CGWindowID) async throws -> CapturedFrame {
        try ensurePermission()
        let content = try await shareableContent()
        guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            throw CaptureError.windowNotFound
        }
        let frame = scWindow.frame
        let centerCG = CGPoint(x: frame.midX, y: frame.midY)
        let centerAppKit = ScreenGeometry.appKitPoint(fromCG: centerCG)
        let scale = ScreenGeometry.screen(containing: centerAppKit)?.backingScaleFactor ?? 2

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.width = max(1, Int((frame.width * scale).rounded()))
        config.height = max(1, Int((frame.height * scale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        config.backgroundColor = .clear
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return CapturedFrame(image: image, scale: scale)
        } catch {
            throw CaptureError.captureFailed(error.localizedDescription)
        }
    }

    // MARK: - 全屏快照（取色器 / 冻结选区）

    /// 从已冻结的整屏快照中裁出 AppKit 全局区域（坐标与 captureRegion 一致）。
    /// 任一相交屏幕缺少快照时返回 nil，由调用方回退到实时捕获，避免输出新旧混合画面。
    func cropFrozenRegion(_ appKitRect: NSRect,
                          from snapshots: [CGDirectDisplayID: CGImage]) -> CapturedFrame? {
        let rect = appKitRect.standardized
        guard rect.width >= 1, rect.height >= 1, !snapshots.isEmpty else { return nil }
        let screens = NSScreen.screens.filter { $0.frame.intersects(rect) }
        guard !screens.isEmpty else { return nil }
        let targetScale = ScreenGeometry.dominantScreen(for: rect)?.backingScaleFactor ?? screens[0].backingScaleFactor

        struct Piece {
            let image: CGImage
            let intersection: NSRect
        }
        var pieces: [Piece] = []
        for screen in screens {
            let intersection = screen.frame.intersection(rect)
            guard !intersection.isNull, intersection.width >= 0.5, intersection.height >= 0.5 else { continue }
            let displayID = ScreenGeometry.displayID(of: screen)
            guard let snapshot = snapshots[displayID] else { return nil }
            let scaleX = CGFloat(snapshot.width) / max(screen.frame.width, 0.001)
            let scaleY = CGFloat(snapshot.height) / max(screen.frame.height, 0.001)
            let cropX = Int(((intersection.minX - screen.frame.minX) * scaleX).rounded())
            let cropY = Int(((screen.frame.maxY - intersection.maxY) * scaleY).rounded())
            let cropW = max(1, Int((intersection.width * scaleX).rounded()))
            let cropH = max(1, Int((intersection.height * scaleY).rounded()))
            let imageBounds = CGRect(x: 0, y: 0, width: snapshot.width, height: snapshot.height)
            let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH).intersection(imageBounds)
            guard !cropRect.isNull, cropRect.width >= 1, cropRect.height >= 1,
                  let cropped = snapshot.cropping(to: cropRect) else { return nil }
            pieces.append(Piece(image: cropped, intersection: intersection))
        }
        guard !pieces.isEmpty else { return nil }
        if pieces.count == 1, screens.count == 1 {
            return CapturedFrame(image: pieces[0].image, scale: targetScale)
        }

        let outputW = max(1, Int((rect.width * targetScale).rounded()))
        let outputH = max(1, Int((rect.height * targetScale).rounded()))
        guard let ctx = CGContext(data: nil,
                                  width: outputW,
                                  height: outputH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .high
        for piece in pieces {
            let relX = piece.intersection.minX - rect.minX
            let relYBottom = piece.intersection.minY - rect.minY
            let dest = CGRect(x: (relX * targetScale).rounded(),
                              y: (relYBottom * targetScale).rounded(),
                              width: (piece.intersection.width * targetScale).rounded(),
                              height: (piece.intersection.height * targetScale).rounded())
            ctx.draw(piece.image, in: dest)
        }
        guard let composite = ctx.makeImage() else { return nil }
        return CapturedFrame(image: composite, scale: targetScale)
    }

    /// 捕获每块屏幕的完整画面（按 displayID 索引），始终排除本 App 的所有窗口
    func captureDisplaySnapshots() async throws -> [CGDirectDisplayID: CGImage] {
        try ensurePermission()
        let content = try await shareableContent()
        let own = ownWindows(in: content)
        var result: [CGDirectDisplayID: CGImage] = [:]
        for screen in NSScreen.screens {
            let displayID = ScreenGeometry.displayID(of: screen)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else { continue }
            let filter = SCContentFilter(display: scDisplay, excludingWindows: own)
            let config = SCStreamConfiguration()
            // SCDisplay.width/height 是点（如主屏 Retina 为 1512×982），这里必须按物理像素抓取，
            // 否则冻结底图和取色放大镜在 Retina 屏上会只有 1x 分辨率，最终截图明显发虚。
            let scale = screen.backingScaleFactor
            config.width = max(1, Int((CGFloat(scDisplay.width) * scale).rounded()))
            config.height = max(1, Int((CGFloat(scDisplay.height) * scale).rounded()))
            config.showsCursor = false
            config.captureResolution = .best
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
                result[displayID] = image
            }
        }
        return result
    }
}
