//
//  ColorPickerController.swift
//  职责：独立取色器（全屏悬浮放大镜 + 三格式色值 + 点击复制 + 历史记录）。
//  交互：
//  - 热键进入后先抓取每块屏幕快照（排除本 App 窗口），再显示透明遮罩；
//  - 鼠标移动实时从快照采样像素并绘制放大镜与色值面板（不改动真实屏幕，颜色准确）；
//  - 点击复制默认格式；按 1 / 2 / 3 分别复制 HEX / RGB / RGBA；Esc 取消；
//  - 选区模式内按 C 调用 pickInPlace(at:) 直接采样并复制，不退出选区。
//

import AppKit
import CoreGraphics
import Foundation

final class ColorPickerOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

}

@MainActor
final class ColorPickerController {
    static let shared = ColorPickerController()

    private(set) var buffers: [CGDirectDisplayID: ScreenPixelBuffer] = [:]
    private(set) var currentPoint: CGPoint = .zero
    private var windows: [ColorPickerOverlayWindow] = []
    private var isActive = false

    private init() {}

    private var overlayLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
    }

    // MARK: - 启动独立取色器

    func start() async {
        guard !isActive else { return }
        ToastPresenter.shared.dismiss()
        guard let snapshots = await captureSnapshots() else { return }
        let built = buildBuffers(from: snapshots)
        guard !built.isEmpty else {
            showError(CaptureEngine.CaptureError.permissionDenied)
            return
        }
        buffers = built
        currentPoint = NSEvent.mouseLocation
        presentOverlays()
        refresh()
    }

    private func captureSnapshots() async -> [CGDirectDisplayID: CGImage]? {
        do {
            let snapshots = try await CaptureEngine.shared.captureDisplaySnapshots()
            guard !snapshots.isEmpty else {
                showError(CaptureEngine.CaptureError.permissionDenied)
                return nil
            }
            return snapshots
        } catch {
            showError(error)
            return nil
        }
    }

    private func buildBuffers(from snapshots: [CGDirectDisplayID: CGImage]) -> [CGDirectDisplayID: ScreenPixelBuffer] {
        var result: [CGDirectDisplayID: ScreenPixelBuffer] = [:]
        for screen in NSScreen.screens {
            let id = ScreenGeometry.displayID(of: screen)
            if let image = snapshots[id], let buffer = ScreenPixelBuffer(image: image, screenFrame: screen.frame) {
                result[id] = buffer
            }
        }
        return result
    }

    private func presentOverlays() {
        isActive = true
        AppActivation.bringToFront()
        for screen in NSScreen.screens {
            let window = ColorPickerOverlayWindow(contentRect: screen.frame,
                                                  styleMask: [.borderless],
                                                  backing: .buffered,
                                                  defer: false)
            window.setFrame(screen.frame, display: false)
            window.level = overlayLevel
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.isMovable = false
            window.isReleasedWhenClosed = false
            window.acceptsMouseMovedEvents = true
            window.ignoresMouseEvents = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.hidesOnDeactivate = false
            let view = ColorPickerOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size),
                                              screen: screen,
                                              controller: self)
            window.contentView = view
            windows.append(window)
            window.orderFrontRegardless()
        }
        let keyScreen = ScreenGeometry.screen(containing: currentPoint) ?? NSScreen.screens.first
        if let keyWindow = windows.first(where: { $0.frame == keyScreen?.frame }) ?? windows.first {
            keyWindow.makeKeyAndOrderFront(nil)
            if let view = keyWindow.contentView {
                keyWindow.makeFirstResponder(view)
            }
        }
    }

    // MARK: - 采样 / 复制

    func buffer(for point: CGPoint) -> ScreenPixelBuffer? {
        guard let screen = ScreenGeometry.screen(containing: point) else { return nil }
        return buffers[ScreenGeometry.displayID(of: screen)]
    }

    func color(at point: CGPoint) -> RGBAColor? {
        buffer(for: point)?.color(atAppKit: point)
    }

    func mouseMoved(to point: CGPoint) {
        guard isActive else { return }
        currentPoint = point
        refresh()
    }

    func refresh() {
        for window in windows {
            window.contentView?.needsDisplay = true
        }
    }

    /// 点击或按键拾取颜色并退出取色器
    func pick(format: ColorFormat?, at point: CGPoint) {
        guard let color = color(at: point) else {
            NSSound.beep()
            return
        }
        let fmt = format ?? AppSettings.shared.colorCopyFormat
        let value = copyColor(color, format: fmt)
        teardown()
        ToastPresenter.shared.show("已复制 \(fmt.shortTitle)  \(value)")
    }

    /// 选区模式内按 C 使用：采样并复制，不打开取色器遮罩、不影响当前选区
    func pickInPlace(at point: CGPoint) async {
        guard let snapshots = await captureSnapshots() else { return }
        let temp = buildBuffers(from: snapshots)
        guard let screen = ScreenGeometry.screen(containing: point),
              let buffer = temp[ScreenGeometry.displayID(of: screen)],
              let color = buffer.color(atAppKit: point) else {
            NSSound.beep()
            return
        }
        let fmt = AppSettings.shared.colorCopyFormat
        let value = copyColor(color, format: fmt)
        ToastPresenter.shared.show("已复制 \(fmt.shortTitle)  \(value)")
    }

    @discardableResult
    private func copyColor(_ color: RGBAColor, format: ColorFormat) -> String {
        let value = format.value(for: color)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        AppSettings.shared.addRecentColor(color.hexString)
        return value
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: // Esc
            cancel()
            return true
        case 18, 83: // 1
            pick(format: .hex, at: NSEvent.mouseLocation)
            return true
        case 19, 84: // 2
            pick(format: .rgb, at: NSEvent.mouseLocation)
            return true
        case 20, 85: // 3
            pick(format: .rgba, at: NSEvent.mouseLocation)
            return true
        default:
            return false
        }
    }

    func cancel() {
        guard isActive else { return }
        teardown()
    }

    private func teardown() {
        isActive = false
        for window in windows {
            window.orderOut(nil)
            window.contentView = nil
        }
        windows.removeAll()
        buffers = [:]
    }

    private func showError(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        ToastPresenter.shared.show(message, duration: 3.2)
    }
}

// MARK: - 单屏遮罩视图（绘制放大镜 + 色值面板）

final class ColorPickerOverlayView: NSView {
    private let screen: NSScreen
    private let controller: ColorPickerController
    private var trackingArea: NSTrackingArea?

    init(frame frameRect: NSRect, screen: NSScreen, controller: ColorPickerController) {
        self.screen = screen
        self.controller = controller
        super.init(frame: frameRect)
        wantsLayer = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    /// 应用非激活状态下的第一次点击也直接触发取色，不需要先点一次激活应用
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseEntered(with event: NSEvent) {
        controller.mouseMoved(to: NSEvent.mouseLocation)
    }

    override func mouseMoved(with event: NSEvent) {
        controller.mouseMoved(to: NSEvent.mouseLocation)
        NSCursor.crosshair.set()
    }

    override func mouseDown(with event: NSEvent) {
        AppActivation.bringToFront()
        controller.pick(format: nil, at: NSEvent.mouseLocation)
    }

    override func keyDown(with event: NSEvent) {
        if controller.handleKeyDown(event) { return }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let point = controller.currentPoint
        let frame = screen.frame
        guard frame.contains(point) else { return }
        guard let buffer = controller.buffer(for: point),
              let center = buffer.pixelCoordinate(forAppKit: point),
              let color = buffer.color(atPixelX: center.x, pixelY: center.y) else { return }

        let boundsRect = bounds
        let cursorLocal = CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y)

        // MARK: 放大镜
        let gridRadius = 7
        let cellCount = gridRadius * 2 + 1
        let cellSize: CGFloat = 10
        let lensSide = CGFloat(cellCount) * cellSize
        var lensX = cursorLocal.x + 28
        var lensY = cursorLocal.y + 28
        if lensX + lensSide > boundsRect.maxX - 12 { lensX = cursorLocal.x - 28 - lensSide }
        if lensY + lensSide > boundsRect.maxY - 12 { lensY = cursorLocal.y - 28 - lensSide }
        lensX = max(12, min(lensX, boundsRect.maxX - lensSide - 12))
        lensY = max(12, min(lensY, boundsRect.maxY - lensSide - 12))
        let lensRect = CGRect(x: lensX, y: lensY, width: lensSide, height: lensSide)
        let lensPath = CGPath(roundedRect: lensRect, cornerWidth: 18, cornerHeight: 18, transform: nil)

        // 阴影
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 14, color: NSColor.black.withAlphaComponent(0.4).cgColor)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.addPath(lensPath)
        ctx.fillPath()
        ctx.restoreGState()

        // 像素网格
        ctx.saveGState()
        ctx.addPath(lensPath)
        ctx.clip()
        ctx.interpolationQuality = .none
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(lensRect)
        for gy in -gridRadius...gridRadius {
            for gx in -gridRadius...gridRadius {
                let px = center.x + gx
                let py = center.y + gy
                let c = (buffer.color(atPixelX: px, pixelY: py) ?? RGBAColor(r: 0, g: 0, b: 0)).nsColor
                let rect = CGRect(x: lensRect.minX + CGFloat(gx + gridRadius) * cellSize,
                                  y: lensRect.minY + CGFloat(gy + gridRadius) * cellSize,
                                  width: cellSize + 0.5,
                                  height: cellSize + 0.5)
                ctx.setFillColor(c.cgColor)
                ctx.fill(rect)
            }
        }
        // 中心像素高亮框
        let centerRect = CGRect(x: lensRect.minX + CGFloat(gridRadius) * cellSize,
                                y: lensRect.minY + CGFloat(gridRadius) * cellSize,
                                width: cellSize,
                                height: cellSize)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(3)
        ctx.stroke(centerRect.insetBy(dx: 1.5, dy: 1.5))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(centerRect.insetBy(dx: 1.5, dy: 1.5))
        ctx.restoreGState()

        // 镜框
        ctx.saveGState()
        ctx.addPath(lensPath)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(2.5)
        ctx.strokePath()
        ctx.restoreGState()

        // MARK: 色值面板
        let fmt = AppSettings.shared.colorCopyFormat
        let panelW: CGFloat = 360
        let panelH: CGFloat = 122
        var panelX = lensRect.minX
        if panelX + panelW > boundsRect.maxX - 12 { panelX = boundsRect.maxX - 12 - panelW }
        panelX = max(12, panelX)
        var panelY = lensRect.maxY + 8
        if panelY + panelH > boundsRect.maxY - 12 { panelY = lensRect.minY - 8 - panelH }
        panelY = max(12, min(panelY, boundsRect.maxY - panelH - 12))
        let panelRect = CGRect(x: panelX, y: panelY, width: panelW, height: panelH)
        ctx.saveGState()
        let panelPath = CGPath(roundedRect: panelRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.addPath(panelPath)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.84).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        // 色块
        let swatchRect = CGRect(x: panelRect.minX + 12, y: panelRect.minY + 12, width: 38, height: 38)
        let swatchPath = CGPath(roundedRect: swatchRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.saveGState()
        ctx.addPath(swatchPath)
        ctx.setFillColor(color.nsColor.cgColor)
        ctx.fillPath()
        ctx.addPath(swatchPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.75).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        ctx.restoreGState()

        let textX = swatchRect.maxX + 10
        let white = NSColor.white
        let boldFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .bold)
        let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let hintFont = NSFont.systemFont(ofSize: 11, weight: .regular)

        let topLine = "\(fmt.shortTitle)  \(fmt.value(for: color))"
        (topLine as NSString).draw(at: CGPoint(x: textX, y: panelRect.minY + 10),
                                   withAttributes: [.font: boldFont, .foregroundColor: white])

        let secondary = white.withAlphaComponent(0.82)
        let lines: [(String, CGFloat)] = [
            ("HEX   \(color.hexString)", 32),
            ("RGB   \(color.rgbString)", 48),
            ("RGBA  \(color.rgbaString)", 64)
        ]
        for (text, dy) in lines {
            (text as NSString).draw(at: CGPoint(x: textX, y: panelRect.minY + dy),
                                    withAttributes: [.font: monoFont, .foregroundColor: secondary])
        }

        let hint = "点击复制 \(fmt.shortTitle) · 按 1 / 2 / 3 复制 HEX / RGB / RGBA · Esc 取消"
        (hint as NSString).draw(at: CGPoint(x: panelRect.minX + 12, y: panelRect.minY + 94),
                                withAttributes: [.font: hintFont, .foregroundColor: white.withAlphaComponent(0.68)])
    }
}
