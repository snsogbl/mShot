//
//  PinWindowController.swift
//  职责：把截图钉在屏幕上（悬浮贴图）与多张贴图横向/纵向自动整理。
//

import AppKit
import CoreGraphics
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

enum PinLayoutMode: String, CaseIterable {
    case free
    case horizontal
    case vertical

    var title: String {
        switch self {
        case .free: return "自由摆放"
        case .horizontal: return "横向自动整理"
        case .vertical: return "纵向自动整理"
        }
    }
}

enum PinCorner: String, CaseIterable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    var title: String {
        switch self {
        case .topLeft: return "左上角"
        case .topRight: return "右上角"
        case .bottomLeft: return "左下角"
        case .bottomRight: return "右下角"
        }
    }

    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    var isTop: Bool { self == .topLeft || self == .topRight }
}

// MARK: - 贴图窗口

final class PinPanel: NSPanel {
    weak var controller: PinWindowController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if controller?.handleKeyDown(event) == true { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        // Esc 仅关闭当前聚焦的贴图
        controller?.closePin()
    }
}

@MainActor
final class PinWindowController: NSObject {
    let image: CGImage
    let imageScale: CGFloat
    let naturalSize: CGSize
    weak var manager: PinController?

    let panel: PinPanel
    let canvasView: PinContentView

    private enum DragMode { case none, move, resize }
    private var dragMode: DragMode = .none
    private var dragStartMouse: NSPoint = .zero
    private var dragStartFrame: NSRect = .zero
    private var fullSizeBeforeThumbnail: CGSize?
    var isThumbnailMode: Bool { fullSizeBeforeThumbnail != nil }

    var layoutMode: PinLayoutMode { manager?.layoutMode ?? .free }
    var aspect: CGFloat {
        max(0.01, CGFloat(image.width) / CGFloat(max(image.height, 1)))
    }

    init(image: CGImage, imageScale: CGFloat, manager: PinController) {
        self.image = image
        let effectiveScale = max(1, imageScale)
        self.imageScale = effectiveScale
        self.naturalSize = CGSize(width: max(1, CGFloat(image.width) / effectiveScale),
                                  height: max(1, CGFloat(image.height) / effectiveScale))
        self.manager = manager

        let rect = NSRect(origin: .zero, size: naturalSize)
        self.panel = PinPanel(contentRect: rect,
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered,
                              defer: false)
        self.canvasView = PinContentView(frame: NSRect(origin: .zero, size: naturalSize))
        super.init()

        panel.controller = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        canvasView.owner = self
        canvasView.autoresizingMask = [.width, .height]
        panel.contentView = canvasView
        panel.setFrame(rect, display: false)
    }

    func show(orderFront: Bool = true) {
        if orderFront {
            panel.orderFrontRegardless()
        }
        panel.invalidateShadow()
        panel.makeFirstResponder(canvasView)
        canvasView.needsDisplay = true
    }

    func closePin() {
        manager?.remove(self)
    }

    func applyLayoutFrame(_ frame: NSRect, animate: Bool = false) {
        dragMode = .none
        if animate && panel.frame != frame {
            panel.animator().setFrame(frame, display: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self] in
                self?.panel.invalidateShadow()
                self?.canvasView.needsDisplay = true
            }
        } else {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
        canvasView.needsDisplay = true
    }

    // MARK: - 鼠标拖动 / 缩放

    func beginDragMove() {
        guard layoutMode == .free else {
            showAutoLayoutHint()
            return
        }
        dragMode = .move
        dragStartMouse = NSEvent.mouseLocation
        dragStartFrame = panel.frame
        canvasView.isDragging = true
        canvasView.needsDisplay = true
    }

    func beginDragResize() {
        guard !isThumbnailMode else { return }
        dragMode = .resize
        dragStartMouse = NSEvent.mouseLocation
        dragStartFrame = panel.frame
        canvasView.isDragging = true
        canvasView.needsDisplay = true
    }

    func continueDrag() {
        guard dragMode != .none else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - dragStartMouse.x
        let dy = mouse.y - dragStartMouse.y

        switch dragMode {
        case .move:
            var origin = NSPoint(x: dragStartFrame.origin.x + dx,
                                 y: dragStartFrame.origin.y + dy)
            origin = manager?.snappedOrigin(proposed: origin,
                                            size: dragStartFrame.size,
                                            excluding: self) ?? origin
            panel.setFrameOrigin(origin)

        case .resize:
            let startW = max(dragStartFrame.width, 1)
            let startH = max(dragStartFrame.height, 1)
            let scaleX = (startW + dx) / startW
            let scaleY = (startH - dy) / startH
            let scale = abs(dx) >= abs(dy) ? scaleX : scaleY
            var newW = max(60, startW * scale)
            var newH = newW / aspect
            if newH < 28 {
                newH = 28
                newW = newH * aspect
            }
            // 锚定左上角缩放
            let topY = dragStartFrame.maxY
            let leftX = dragStartFrame.minX
            let newRect = NSRect(x: leftX, y: topY - newH, width: newW, height: newH)
            panel.setFrame(newRect, display: true)
            panel.invalidateShadow()
            canvasView.needsDisplay = true

        case .none:
            break
        }
    }

    func endDrag() {
        let wasResize = dragMode == .resize
        dragMode = .none
        canvasView.isDragging = false
        canvasView.needsDisplay = true
        if wasResize && layoutMode != .free {
            manager?.applyLayout(animated: true)
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) {
            switch event.keyCode {
            case 8: // C
                copyImage()
                return true
            case 1: // S
                saveImagePanel()
                return true
            case 13: // W
                closePin()
                return true
            default:
                break
            }
        }
        if event.keyCode == 53 { // Esc
            closePin()
            return true
        }
        if [123, 124, 125, 126].contains(event.keyCode) {
            guard layoutMode == .free else {
                showAutoLayoutHint()
                return true
            }
            let step: CGFloat = mods.contains(.shift) ? 10 : 1
            var dx: CGFloat = 0
            var dy: CGFloat = 0
            switch event.keyCode {
            case 123: dx = -step
            case 124: dx = step
            case 125: dy = -step
            case 126: dy = step
            default: break
            }
            panel.setFrameOrigin(NSPoint(x: panel.frame.origin.x + dx, y: panel.frame.origin.y + dy))
            return true
        }
        return false
    }

    func showAutoLayoutHint() {
        ToastPresenter.shared.show("当前为自动整理模式：位置自动排列，可拖右下角调整大小")
    }

    // MARK: - 右键菜单动作

    func copyImage() {
        ImageExporter.copyToPasteboard(image, scale: imageScale)
        manager?.rememberCopiedImage(image, imageScale: imageScale)
        ToastPresenter.shared.show("已复制贴图到剪贴板")
    }

    func saveImagePanel() {
        let save = NSSavePanel()
        save.allowedContentTypes = [.png]
        save.canCreateDirectories = true
        save.nameFieldStringValue = defaultPinFileName()
        save.begin { [weak self] response in
            guard response == .OK, let url = save.url, let self else { return }
            guard let data = ImageExporter.imageData(from: self.image, format: .png, jpegQuality: 1.0) else {
                ToastPresenter.shared.show("图片编码失败", duration: 2.6)
                return
            }
            do {
                try data.write(to: url, options: .atomic)
                ToastPresenter.shared.show("已保存：\(url.lastPathComponent)")
            } catch {
                ToastPresenter.shared.show("保存失败：\(error.localizedDescription)", duration: 3.0)
            }
        }
    }

    private func defaultPinFileName() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return "Pin_\(f.string(from: Date())).png"
    }

    // MARK: - 缩略图模式

    func thumbnailSize() -> CGSize {
        let maxW: CGFloat = 160
        let maxH: CGFloat = 120
        let a = aspect
        if a >= maxW / maxH {
            let w = maxW
            return CGSize(width: w, height: max(28, w / a))
        } else {
            let h = maxH
            return CGSize(width: max(40, h * a), height: h)
        }
    }

    func toggleThumbnailMode() {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        if let saved = fullSizeBeforeThumbnail {
            fullSizeBeforeThumbnail = nil
            let rect = NSRect(x: center.x - saved.width / 2, y: center.y - saved.height / 2,
                              width: saved.width, height: saved.height)
            if layoutMode == .free {
                animateFrame(to: rect)
            } else {
                panel.setFrame(rect, display: true)
                manager?.applyLayout(animated: true)
            }
            ToastPresenter.shared.show("已恢复完整显示", duration: 1.5)
        } else {
            fullSizeBeforeThumbnail = panel.frame.size
            let thumb = thumbnailSize()
            let rect = NSRect(x: center.x - thumb.width / 2, y: center.y - thumb.height / 2,
                              width: thumb.width, height: thumb.height)
            if layoutMode == .free {
                animateFrame(to: rect)
            } else {
                panel.setFrame(rect, display: true)
                manager?.applyLayout(animated: true)
            }
            ToastPresenter.shared.show("已切换缩略图模式 · 双击或右键可恢复", duration: 1.8)
        }
        canvasView.needsDisplay = true
    }

    private func animateFrame(to rect: NSRect) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(rect, display: true)
        } completionHandler: { [weak self] in
            self?.panel.invalidateShadow()
            self?.canvasView.needsDisplay = true
        }
    }

    @objc func actionCopy(_ sender: Any?) { copyImage() }
    @objc func actionSave(_ sender: Any?) { saveImagePanel() }
    @objc func actionThumbnail(_ sender: Any?) { toggleThumbnailMode() }
    @objc func actionClose(_ sender: Any?) { closePin() }
    @objc func actionCloseOthers(_ sender: Any?) { manager?.closeOthers(keeping: self) }
    @objc func actionCloseAll(_ sender: Any?) { manager?.closeAll() }

    @objc func actionSetLayoutMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = PinLayoutMode(rawValue: raw) else { return }
        manager?.setLayoutMode(mode, referenceScreen: panel.screen)
    }

    @objc func actionSetLayoutAnchor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let corner = PinCorner(rawValue: raw) else { return }
        manager?.setLayoutAnchor(corner, referenceScreen: panel.screen)
    }

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        func item(_ title: String, _ action: Selector, key: String = "", mods: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
            it.target = self
            it.keyEquivalentModifierMask = mods
            return it
        }

        menu.addItem(item("复制图片", #selector(actionCopy(_:)), key: "c", mods: .command))
        menu.addItem(item("保存图片…", #selector(actionSave(_:)), key: "s", mods: .command))
        menu.addItem(.separator())
        let thumbItem = item("缩略图模式", #selector(actionThumbnail(_:)))
        thumbItem.state = isThumbnailMode ? .on : .off
        menu.addItem(thumbItem)
        menu.addItem(.separator())

        let arrangeRoot = NSMenuItem(title: "整理方式", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for mode in PinLayoutMode.allCases {
            let it = NSMenuItem(title: mode.title, action: #selector(actionSetLayoutMode(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = mode.rawValue
            it.state = (manager?.layoutMode ?? .free) == mode ? .on : .off
            submenu.addItem(it)
        }
        arrangeRoot.submenu = submenu
        menu.addItem(arrangeRoot)

        let anchorRoot = NSMenuItem(title: "整理锚点", action: nil, keyEquivalent: "")
        let anchorMenu = NSMenu()
        anchorMenu.autoenablesItems = false
        for corner in PinCorner.allCases {
            let it = NSMenuItem(title: corner.title, action: #selector(actionSetLayoutAnchor(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = corner.rawValue
            it.state = (manager?.layoutAnchor ?? .topRight) == corner ? .on : .off
            anchorMenu.addItem(it)
        }
        anchorRoot.submenu = anchorMenu
        menu.addItem(anchorRoot)
        menu.addItem(.separator())

        menu.addItem(item("关闭此贴图", #selector(actionClose(_:)), key: "w", mods: .command))
        menu.addItem(item("关闭其它贴图", #selector(actionCloseOthers(_:))))
        menu.addItem(item("关闭全部贴图", #selector(actionCloseAll(_:))))
        return menu
    }
}

// MARK: - 贴图绘制与鼠标事件

final class PinContentView: NSView {
    weak var owner: PinWindowController?
    var isDragging = false
    private var isHovering = false
    private var trackingArea: NSTrackingArea?

    var closeButtonRect: NSRect {
        NSRect(x: bounds.maxX - 28, y: bounds.maxY - 28, width: 22, height: 22)
    }

    var resizeHandleRect: NSRect {
        NSRect(x: bounds.maxX - 18, y: bounds.minY, width: 18, height: 18)
    }

    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
        if owner?.isThumbnailMode == false {
            addCursorRect(resizeHandleRect, cursor: .crosshair)
        }
        addCursorRect(closeButtonRect, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !owner.isThumbnailMode, resizeHandleRect.contains(p) {
            NSCursor.crosshair.set()
        } else if closeButtonRect.contains(p) {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        if let owner, let ctx = NSGraphicsContext.current?.cgContext {
            // 直接按底层像素绘制，避免 NSImage 逻辑尺寸与目标点尺寸不一致时被二次缩放。
            // 贴图处于原始大小时按设备像素 1:1 拷贝（禁用插值）；用户缩放后才使用高质量插值。
            let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            let deviceW = rect.width * backing
            let deviceH = rect.height * backing
            let isPixelExact = abs(CGFloat(owner.image.width) - deviceW) < 0.01
                && abs(CGFloat(owner.image.height) - deviceH) < 0.01
            ctx.saveGState()
            ctx.interpolationQuality = isPixelExact ? .none : .high
            ctx.draw(owner.image, in: rect)
            ctx.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()

        // 细边框
        NSColor.black.withAlphaComponent(0.22).setStroke()
        path.lineWidth = 1
        path.stroke()

        guard isHovering || isDragging, let owner else { return }
        // 关闭按钮
        let close = closeButtonRect
        let closePath = NSBezierPath(ovalIn: close.insetBy(dx: 2, dy: 2))
        NSColor.black.withAlphaComponent(0.58).setFill()
        closePath.fill()
        let cross = NSBezierPath()
        let inset: CGFloat = 7
        cross.move(to: NSPoint(x: close.minX + inset, y: close.minY + inset))
        cross.line(to: NSPoint(x: close.maxX - inset, y: close.maxY - inset))
        cross.move(to: NSPoint(x: close.maxX - inset, y: close.minY + inset))
        cross.line(to: NSPoint(x: close.minX + inset, y: close.maxY - inset))
        cross.lineWidth = 1.8
        cross.lineCapStyle = .round
        NSColor.white.withAlphaComponent(0.95).setStroke()
        cross.stroke()

        // 右下角缩放手柄（仅自由摆放模式）
        if !owner.isThumbnailMode {
            let handle = resizeHandleRect
            let hp = NSBezierPath()
            hp.move(to: NSPoint(x: handle.minX + 5, y: handle.minY + 4))
            hp.line(to: NSPoint(x: handle.maxX - 4, y: handle.maxY - 5))
            hp.move(to: NSPoint(x: handle.minX + 10, y: handle.minY + 4))
            hp.line(to: NSPoint(x: handle.maxX - 4, y: handle.maxY - 10))
            hp.lineWidth = 1.6
            hp.lineCapStyle = .round
            NSColor.black.withAlphaComponent(0.55).setStroke()
            hp.stroke()
            let hp2 = hp.copy() as! NSBezierPath
            hp2.lineWidth = 0.9
            NSColor.white.withAlphaComponent(0.95).setStroke()
            hp2.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let owner else { return }
        window?.makeKey()
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if closeButtonRect.insetBy(dx: -2, dy: -2).contains(p) {
            owner.closePin()
            return
        }
        if event.clickCount >= 2 {
            owner.toggleThumbnailMode()
            return
        }
        if !owner.isThumbnailMode, resizeHandleRect.insetBy(dx: -2, dy: -2).contains(p) {
            owner.beginDragResize()
        } else if owner.layoutMode == .free {
            owner.beginDragMove()
        } else {
            owner.beginDragMove() // 会弹出自动整理模式提示
        }
    }

    override func mouseDragged(with event: NSEvent) {
        owner?.continueDrag()
    }

    override func mouseUp(with event: NSEvent) {
        owner?.endDrag()
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = owner?.makeContextMenu() else { return }
        let p = convert(event.locationInWindow, from: nil)
        menu.popUp(positioning: nil, at: p, in: self)
    }

    override func keyDown(with event: NSEvent) {
        if owner?.handleKeyDown(event) == true { return }
        super.keyDown(with: event)
    }
}


// MARK: - 贴图管理器

@MainActor
final class PinController: NSObject {
    static let shared = PinController()

    private(set) var pins: [PinWindowController] = []
    private(set) var layoutMode: PinLayoutMode = .free
    private(set) var layoutAnchor: PinCorner = .topRight
    private var layoutScreen: NSScreen?
    private var screenObserver: NSObjectProtocol?

    private override init() {
        super.init()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                               object: nil,
                                                               queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.layoutMode != .free, !self.pins.isEmpty else { return }
                if let screen = self.layoutScreen, !NSScreen.screens.contains(where: { $0 == screen }) {
                    self.layoutScreen = NSScreen.main ?? NSScreen.screens.first
                }
                self.applyLayout(animated: true)
            }
        }
    }

    // MARK: 添加 / 关闭

    func pin(image: CGImage, imageScale: CGFloat, screen: NSScreen?) {
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let pin = PinWindowController(image: image, imageScale: imageScale, manager: self)
        let initialSize = defaultPinSize(for: pin, on: targetScreen)
        pins.append(pin)

        if layoutMode == .free {
            placeInitialFree(pin, on: targetScreen, size: initialSize)
            pin.show()
        } else {
            pin.applyLayoutFrame(NSRect(origin: .zero, size: initialSize))
            if layoutScreen == nil { layoutScreen = targetScreen }
            pin.show(orderFront: false)
            applyLayout(animated: true, newlyAdded: pin)
            pin.show()
        }
    }

    func remove(_ pin: PinWindowController) {
        guard let idx = pins.firstIndex(where: { $0 === pin }) else { return }
        pin.panel.orderOut(nil)
        pin.panel.contentView = nil
        pins.remove(at: idx)
        if pins.isEmpty {
            layoutScreen = nil
        } else if layoutMode != .free {
            applyLayout(animated: true)
        }
    }

    func closeOthers(keeping keep: PinWindowController) {
        let toClose = pins.filter { $0 !== keep }
        for pin in toClose {
            pin.panel.orderOut(nil)
            pin.panel.contentView = nil
        }
        pins.removeAll { $0 !== keep }
        if layoutMode != .free { applyLayout(animated: true) }
    }

    func closeAll() {
        for pin in pins {
            pin.panel.orderOut(nil)
            pin.panel.contentView = nil
        }
        pins.removeAll()
        layoutScreen = nil
    }

    func setLayoutMode(_ mode: PinLayoutMode, referenceScreen: NSScreen?) {
        let changed = layoutMode != mode
        layoutMode = mode
        if mode != .free {
            layoutScreen = referenceScreen ?? NSScreen.main ?? NSScreen.screens.first
            applyLayout(animated: true)
            if changed && !pins.isEmpty {
                let dir = mode == .horizontal ? "横向" : "纵向"
                ToastPresenter.shared.show("已按\(layoutAnchor.title)\(dir)整理 \(pins.count) 张贴图")
            }
        } else if changed && !pins.isEmpty {
            ToastPresenter.shared.show("已切换为自由摆放，可拖动/缩放贴图")
        }
        for pin in pins { pin.canvasView.needsDisplay = true }
    }

    func setLayoutAnchor(_ corner: PinCorner, referenceScreen: NSScreen?) {
        layoutAnchor = corner
        if layoutMode != .free {
            if let referenceScreen { layoutScreen = referenceScreen }
            applyLayout(animated: true)
            if !pins.isEmpty {
                let dir = layoutMode == .horizontal ? "横向" : "纵向"
                ToastPresenter.shared.show("已按\(corner.title)\(dir)整理 \(pins.count) 张贴图")
            }
        } else {
            ToastPresenter.shared.show("整理锚点：\(corner.title)")
        }
        for pin in pins { pin.canvasView.needsDisplay = true }
    }

    // MARK: 初始自由摆放

    private func defaultPinSize(for pin: PinWindowController, on screen: NSScreen?) -> CGSize {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else {
            return pin.naturalSize
        }
        let vis = screen.visibleFrame
        let scale = min(1, (vis.width * 0.8) / max(pin.naturalSize.width, 1),
                        (vis.height * 0.8) / max(pin.naturalSize.height, 1))
        return CGSize(width: max(60, pin.naturalSize.width * scale),
                      height: max(28, pin.naturalSize.height * scale))
    }

    private func placeInitialFree(_ pin: PinWindowController, on screen: NSScreen?, size: CGSize) {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else {
            pin.applyLayoutFrame(NSRect(origin: .zero, size: size))
            return
        }
        let vis = screen.visibleFrame
        let baseX = vis.midX - size.width / 2
        let baseY = vis.midY - size.height / 2
        let margin: CGFloat = 8
        func clampOrigin(_ p: NSPoint) -> NSPoint {
            NSPoint(x: min(max(p.x, vis.minX + margin), max(vis.minX + margin, vis.maxX - size.width - margin)),
                    y: min(max(p.y, vis.minY + margin), max(vis.minY + margin, vis.maxY - size.height - margin)))
        }
        var chosen = clampOrigin(NSPoint(x: baseX, y: baseY))
        for i in 0..<12 {
            let offset = CGFloat(i) * 24
            let p = clampOrigin(NSPoint(x: baseX + offset, y: baseY - offset))
            let candidate = NSRect(origin: p, size: size)
            let overlaps = pins.contains { other in
                other !== pin && other.panel.frame.insetBy(dx: -6, dy: -6).intersects(candidate)
            }
            chosen = p
            if !overlaps { break }
        }
        pin.applyLayoutFrame(NSRect(origin: chosen, size: size))
    }

    // MARK: 自动整理

    private enum FlowDirection {
        case horizontal
        case vertical
    }

    func applyLayout(animated: Bool = true, newlyAdded: PinWindowController? = nil) {
        guard layoutMode != .free, !pins.isEmpty else { return }
        guard let screen = layoutScreen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        layoutScreen = screen

        // 固定使用每张贴图当前大小，不缩放、不统一尺寸
        let sizes = pins.map { pin -> CGSize in
            let f = pin.panel.frame.size
            return CGSize(width: max(1, f.width), height: max(1, f.height))
        }

        let usable = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let gap: CGFloat = 12
        let anchor = layoutAnchor
        let frames: [NSRect]
        switch layoutMode {
        case .horizontal:
            frames = flowHorizontal(sizes: sizes, usable: usable, gap: gap, anchor: anchor)
        case .vertical:
            frames = flowVertical(sizes: sizes, usable: usable, gap: gap, anchor: anchor)
        case .free:
            return
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                for (pin, frame) in zip(pins, frames) {
                    pin.applyLayoutFrame(frame, animate: pin !== newlyAdded)
                }
            }
        } else {
            for (pin, frame) in zip(pins, frames) {
                pin.applyLayoutFrame(frame, animate: false)
            }
        }
    }

    /// 横向：从锚点角落开始向屏幕内侧排；保持每张当前尺寸；放不下时自动换行
    private func flowHorizontal(sizes: [CGSize], usable: NSRect, gap: CGFloat, anchor: PinCorner) -> [NSRect] {
        guard !sizes.isEmpty else { return [] }
        let maxWidth = max(1, usable.width)
        let leftAnchored = anchor.isLeft
        let topAnchored = anchor.isTop

        var result: [NSRect] = []
        result.reserveCapacity(sizes.count)

        var rowEdgeY: CGFloat = topAnchored ? usable.maxY : usable.minY
        var rowEdgeX: CGFloat = leftAnchored ? usable.minX : usable.maxX
        var rowUsedWidth: CGFloat = 0
        var rowMaxHeight: CGFloat = 0
        var rowHasItems = false

        func finishRow() {
            if !rowHasItems { return }
            if topAnchored {
                rowEdgeY -= rowMaxHeight + gap
            } else {
                rowEdgeY += rowMaxHeight + gap
            }
            rowEdgeX = leftAnchored ? usable.minX : usable.maxX
            rowUsedWidth = 0
            rowMaxHeight = 0
            rowHasItems = false
        }

        for size in sizes {
            let w = size.width
            let h = size.height
            let needed = (rowHasItems ? gap : 0) + w
            // 单个贴图比整行可用的宽度还大时也保持原尺寸，不缩放
            if rowHasItems && rowUsedWidth + needed > maxWidth + 0.5 {
                finishRow()
            }
            let x: CGFloat
            if leftAnchored {
                x = rowEdgeX + (rowHasItems ? gap : 0)
            } else {
                x = rowEdgeX - (rowHasItems ? gap : 0) - w
            }
            let y: CGFloat = topAnchored ? (rowEdgeY - h) : rowEdgeY
            result.append(NSRect(x: x, y: y, width: w, height: h))

            if leftAnchored {
                rowEdgeX = x + w
            } else {
                rowEdgeX = x
            }
            rowUsedWidth += needed
            rowMaxHeight = max(rowMaxHeight, h)
            rowHasItems = true
        }
        return result
    }

    /// 纵向：从锚点角落开始向屏幕内侧排；保持每张当前尺寸；放不下时自动换列
    private func flowVertical(sizes: [CGSize], usable: NSRect, gap: CGFloat, anchor: PinCorner) -> [NSRect] {
        guard !sizes.isEmpty else { return [] }
        let maxHeight = max(1, usable.height)
        let leftAnchored = anchor.isLeft
        let topAnchored = anchor.isTop

        var result: [NSRect] = []
        result.reserveCapacity(sizes.count)

        var colEdgeX: CGFloat = leftAnchored ? usable.minX : usable.maxX
        var colEdgeY: CGFloat = topAnchored ? usable.maxY : usable.minY
        var colUsedHeight: CGFloat = 0
        var colMaxWidth: CGFloat = 0
        var colHasItems = false

        func finishColumn() {
            if !colHasItems { return }
            if leftAnchored {
                colEdgeX += colMaxWidth + gap
            } else {
                colEdgeX -= colMaxWidth + gap
            }
            colEdgeY = topAnchored ? usable.maxY : usable.minY
            colUsedHeight = 0
            colMaxWidth = 0
            colHasItems = false
        }

        for size in sizes {
            let w = size.width
            let h = size.height
            let needed = (colHasItems ? gap : 0) + h
            if colHasItems && colUsedHeight + needed > maxHeight + 0.5 {
                finishColumn()
            }
            let y: CGFloat
            if topAnchored {
                y = colEdgeY - (colHasItems ? gap : 0) - h
            } else {
                y = colEdgeY + (colHasItems ? gap : 0)
            }
            let x: CGFloat = leftAnchored ? colEdgeX : (colEdgeX - w)
            result.append(NSRect(x: x, y: y, width: w, height: h))

            if topAnchored {
                colEdgeY = y
            } else {
                colEdgeY = y + h
            }
            colUsedHeight += needed
            colMaxWidth = max(colMaxWidth, w)
            colHasItems = true
        }
        return result
    }

    // MARK: 剪贴板 / 最近复制图片钉图

    private var lastCopiedImage: CGImage?
    private var lastCopiedScale: CGFloat = 1
    private var lastCopiedChangeCount: Int = -1

    func rememberCopiedImage(_ image: CGImage, imageScale: CGFloat) {
        lastCopiedImage = image
        lastCopiedScale = max(1, imageScale)
        lastCopiedChangeCount = NSPasteboard.general.changeCount
    }

    @discardableResult
    func pinFromClipboard(screen: NSScreen?) -> Bool {
        let pb = NSPasteboard.general
        if let img = lastCopiedImage, pb.changeCount == lastCopiedChangeCount {
            pin(image: img, imageScale: lastCopiedScale, screen: screen)
            return true
        }
        if let (img, scale) = Self.imageFromPasteboard(pb) {
            pin(image: img, imageScale: scale, screen: screen)
            return true
        }
        return false
    }

    private static func imageFromPasteboard(_ pb: NSPasteboard) -> (CGImage, CGFloat)? {
        if let data = pb.data(forType: .png),
           let src = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            var scale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2
            if let ns = NSImage(pasteboard: pb), ns.size.width > 0,
               abs(ns.size.width - CGFloat(cg.width)) > 1 {
                scale = CGFloat(cg.width) / ns.size.width
            }
            return (cg, max(1, scale))
        }
        if let ns = NSImage(pasteboard: pb),
           let cg = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let scale = ns.size.width > 0 ? CGFloat(cg.width) / ns.size.width : 1
            return (cg, max(1, scale))
        }
        return nil
    }

    // MARK: 拖动吸附

    func snappedOrigin(proposed: NSPoint, size: CGSize, excluding pin: PinWindowController) -> NSPoint {
        let threshold: CGFloat = 6
        var origin = proposed
        let frame = NSRect(origin: origin, size: size)
        let center = NSPoint(x: frame.midX, y: frame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
            let vis = screen.visibleFrame
            if abs(origin.x - vis.minX) < threshold { origin.x = vis.minX }
            if abs(origin.x + size.width - vis.maxX) < threshold { origin.x = vis.maxX - size.width }
            if abs(origin.y - vis.minY) < threshold { origin.y = vis.minY }
            if abs(origin.y + size.height - vis.maxY) < threshold { origin.y = vis.maxY - size.height }
        }
        for other in pins where other !== pin {
            let f = other.panel.frame
            if abs(origin.x - f.minX) < threshold { origin.x = f.minX }
            if abs(origin.x + size.width - f.maxX) < threshold { origin.x = f.maxX - size.width }
            if abs(origin.y - f.minY) < threshold { origin.y = f.minY }
            if abs(origin.y + size.height - f.maxY) < threshold { origin.y = f.maxY - size.height }
        }
        return origin
    }
}
