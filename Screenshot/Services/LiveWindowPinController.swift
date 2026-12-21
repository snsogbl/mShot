//
//  LiveWindowPinController.swift
//  职责：把某个应用窗口内的选区实时显示为置顶小窗。
//  - 通过 ScreenCaptureKit 窗口级采集（desktopIndependentWindow）持续获取目标窗口画面
//  - 只配置窗口内相对 sourceRect，仅输出选中的那块区域
//  - 小窗独立悬浮：可拖动、等比缩放、暂停/继续、关闭；不写入文件
//  - 窗口移动/被遮挡/最小化时采集仍然绑定该窗口ID，选区保持窗口内相对位置
//

import AppKit
import ApplicationServices
import CoreImage
import CoreMedia
import QuartzCore
import ScreenCaptureKit

fileprivate enum LivePinStatus: Equatable {
    case connecting
    case live
    case unavailable(String)
}

final class LiveWindowPinPanel: NSPanel {
    weak var controller: LiveWindowPinWindowController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if controller?.handleKeyDown(event) == true { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        controller?.closePin()
    }
}

final class LiveWindowPinContentView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    weak var owner: LiveWindowPinWindowController?
    private var isHovering = false
    private var isDraggingView = false
    private var hoverResizeHandle: ResizeHandle?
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
        let edge: CGFloat = 8
        addCursorRect(NSRect(x: bounds.minX, y: bounds.minY, width: edge, height: bounds.height), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: bounds.maxX - edge, y: bounds.minY, width: edge, height: bounds.height), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: edge), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: bounds.minX, y: bounds.maxY - edge, width: bounds.width, height: edge), cursor: .resizeUpDown)
        addCursorRect(resizeHandleRect, cursor: .crosshair)
        addCursorRect(closeButtonRect, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        hoverResizeHandle = nil
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        guard let owner else { return }
        let p = convert(event.locationInWindow, from: nil)
        let handle = PinResizeMath.handle(at: p, in: bounds)
        if hoverResizeHandle != handle {
            hoverResizeHandle = handle
            needsDisplay = true
        }
        if closeButtonRect.contains(p) {
            NSCursor.pointingHand.set()
        } else if let handle {
            PinResizeMath.cursor(for: handle).set()
        } else {
            owner.isPaused ? NSCursor.arrow.set() : NSCursor.openHand.set()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner else { return }
        let rect = bounds
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)

        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        if let image = owner.lastImage {
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
                let exact = abs(CGFloat(image.width) - rect.width * scale) < 0.01
                    && abs(CGFloat(image.height) - rect.height * scale) < 0.01
                ctx.interpolationQuality = exact ? .none : .high
                ctx.draw(image, in: rect)
                ctx.restoreGState()
            }
        } else {
            NSColor(calibratedWhite: 0.12, alpha: 1).setFill()
            rect.fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        // 状态/占位提示
        if owner.lastImage == nil {
            drawCenteredText(owner.placeholderText, in: rect.insetBy(dx: 10, dy: 10), color: NSColor.white.withAlphaComponent(0.72))
        } else if owner.isPaused {
            drawBadge(text: "已暂停", in: NSRect(x: 8, y: rect.maxY - 30, width: 64, height: 22), tint: .systemOrange)
        } else if owner.isMinimizedPaused {
            drawBadge(text: owner.minimizedPauseText,
                      in: NSRect(x: 8, y: rect.maxY - 30, width: max(100, rect.width - 16), height: 22),
                      tint: .systemYellow)
        } else if owner.isWindowClosedPaused {
            drawBadge(text: owner.windowClosedPauseText,
                      in: NSRect(x: 8, y: rect.maxY - 30, width: max(100, rect.width - 16), height: 22),
                      tint: .systemYellow)
        } else if case .unavailable(let message) = owner.status {
            drawBadge(text: message, in: NSRect(x: 8, y: rect.maxY - 30, width: 124, height: 22), tint: .systemOrange)
        }

        // 细边框
        NSColor.black.withAlphaComponent(0.25).setStroke()
        path.lineWidth = 1
        path.stroke()
        if owner.isPaused {
            let accent = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 5.5, yRadius: 5.5)
            NSColor.systemOrange.withAlphaComponent(0.8).setStroke()
            accent.lineWidth = 1.5
            accent.stroke()
        }

        if let hoverHandle = hoverResizeHandle, !isDraggingView {
            PinResizeMath.drawHoverIndicator(handle: hoverHandle, in: rect)
        }

        guard isHovering || isDraggingView else { return }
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

        // 右下角缩放手柄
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

    private func drawCenteredText(_ text: String, in rect: NSRect, color: NSColor) {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color,
            .paragraphStyle: para
        ]
        let ns = text as NSString
        let size = ns.size(withAttributes: attrs)
        let drawRect = NSRect(x: rect.minX, y: rect.midY - size.height / 2, width: rect.width, height: size.height)
        ns.draw(in: drawRect, withAttributes: attrs)
    }

    private func drawBadge(text: String, in rect: NSRect, tint: NSColor = .white) {
        let width = min(rect.width, max(64, text.size(withAttributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium)]).width + 20))
        let box = NSRect(x: rect.minX, y: rect.minY, width: width, height: rect.height)
        let bg = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        NSColor.black.withAlphaComponent(0.62).setFill()
        bg.fill()
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: tint
        ]
        let ns = text as NSString
        let size = ns.size(withAttributes: textAttrs)
        ns.draw(at: NSPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2),
                withAttributes: textAttrs)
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
            owner.focusSourceWindow()
            return
        }
        isDraggingView = true
        if let handle = PinResizeMath.handle(at: p, in: bounds) {
            owner.beginDragResize(handle)
        } else {
            owner.beginDragMove()
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        owner?.continueDrag()
    }

    override func mouseUp(with event: NSEvent) {
        isDraggingView = false
        owner?.endDrag()
        needsDisplay = true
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

final class LiveWindowPinWindowController: NSObject, SCStreamOutput, SCStreamDelegate {
    let windowID: CGWindowID
    let selectedRect: NSRect
    weak var manager: LiveWindowPinManager?
    var layoutEntry: PinLayoutEntry?

    let panel: LiveWindowPinPanel
    let canvasView: LiveWindowPinContentView
    let naturalSize: CGSize
    let aspect: CGFloat

    private(set) var lastImage: CGImage?
    fileprivate var status: LivePinStatus = .connecting
    fileprivate var isPaused = false
    fileprivate var placeholderText = "正在连接窗口…"
    fileprivate var isMinimizedPaused = false
    fileprivate var minimizedPauseText = "源窗口已最小化，暂停更新"
    fileprivate var isWindowClosedPaused = false
    fileprivate var windowClosedPauseText = "源窗口已关闭，暂停更新；双击可重新打开"

    private var stream: SCStream?
    private let captureQueue = DispatchQueue(label: "mShot.liveWindow.capture")
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let frameLock = NSLock()
    private var pendingImage: CGImage?
    private var frameUpdateScheduled = false
    private var lastFrameFingerprint: UInt64?
    private var lastContentChangeTime: Double = 0
    private var lastFrameCallbackTime: Double = 0
    private var sourceAppHidden = false
    private var sourceWindowOnOtherDesktop = false
    private var sourceMinimizedByAX = false
    private var isClosed = false
    private var targetFPS: Int = 15
    private var streamConfiguration: SCStreamConfiguration?
    private var sourcePID: pid_t?
    private var sourceTitle: String = ""
    private var sourceWindowTitle: String = ""
    private var sourceWindowFrame: CGRect?
    private var sourceBundleID: String?
    private var sourceBundleURL: URL?
    private var retryTask: Task<Void, Never>?
    private var sourceClosed = false

    private enum DragMode { case none, move, resize }
    private var dragMode: DragMode = .none
    private var dragHandle: ResizeHandle = .bottomRight
    private var dragStartMouse: NSPoint = .zero
    private var dragStartFrame: NSRect = .zero

    init(windowID: CGWindowID, selectedRect: NSRect, manager: LiveWindowPinManager) {
        self.windowID = windowID
        self.selectedRect = selectedRect.standardized
        self.manager = manager

        let rawW = max(self.selectedRect.width, 1)
        let rawH = max(self.selectedRect.height, 1)
        self.aspect = rawW / rawH
        var nw = max(rawW, 120)
        var nh = nw / aspect
        if nh < 60 {
            nh = 60
            nw = nh * aspect
        }
        self.naturalSize = CGSize(width: nw, height: nh)

        let rect = NSRect(origin: .zero, size: naturalSize)
        self.panel = LiveWindowPinPanel(contentRect: rect,
                                        styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered,
                                        defer: false)
        self.canvasView = LiveWindowPinContentView(frame: rect)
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

    @MainActor
    func applyLayoutFrame(_ frame: NSRect, animate: Bool) {
        dragMode = .none
        if animate && panel.frame != frame {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(frame, display: true)
            } completionHandler: { [weak self] in
                self?.panel.invalidateShadow()
                self?.canvasView.needsDisplay = true
            }
        } else {
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
            canvasView.needsDisplay = true
        }
    }

    @MainActor
    func show() {
        panel.orderFrontRegardless()
        panel.invalidateShadow()
        panel.makeFirstResponder(canvasView)
        canvasView.needsDisplay = true
    }

    @MainActor
    func closePin() {
        guard !isClosed else { return }
        isClosed = true
        retryTask?.cancel()
        retryTask = nil
        stopStream()
        panel.orderOut(nil)
        panel.contentView = nil
        manager?.remove(self)
    }

    private func stopStream() {
        streamConfiguration = nil
        guard let stream else { return }
        self.stream = nil
        Task {
            _ = try? await stream.stopCapture()
        }
    }

    // MARK: - 采集

    @MainActor
    func startCapture() {
        retryTask?.cancel()
        retryTask = nil
        sourceClosed = false
        isWindowClosedPaused = false
        Task { @MainActor [weak self] in
            await self?.connectStream()
        }
    }

    @MainActor
    private func connectStream() async {
        guard !isClosed else { return }
        status = .connecting
        if lastImage == nil { placeholderText = "正在连接窗口…" }
        canvasView.needsDisplay = true

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                markSourceWindowClosed()
                return
            }
            guard !isClosed else { return }
            guard scWindow.isOnScreen else {
                markUnavailable("源窗口已最小化")
                ensureReconnectWatcher()
                return
            }

            sourcePID = scWindow.owningApplication?.processID
            let appName = scWindow.owningApplication?.applicationName ?? ""
            let title = scWindow.title ?? ""
            sourceWindowTitle = title
            sourceTitle = [appName, title].filter { !$0.isEmpty }.joined(separator: " — ")
            panel.title = sourceTitle
            if let pid = sourcePID {
                let running = NSRunningApplication(processIdentifier: pid)
                sourceBundleID = running?.bundleIdentifier ?? scWindow.owningApplication?.bundleIdentifier
                sourceBundleURL = running?.bundleURL
            }
            if sourceBundleID == nil { sourceBundleID = scWindow.owningApplication?.bundleIdentifier }

            let frame = scWindow.frame
            sourceWindowFrame = frame
            let selCG = ScreenGeometry.cgRect(fromAppKit: selectedRect)
            let rawLocal = CGRect(x: selCG.minX - frame.minX,
                                  y: selCG.minY - frame.minY,
                                  width: selCG.width,
                                  height: selCG.height)
            let windowBounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
            let local = rawLocal.intersection(windowBounds)
            guard local.width >= 2, local.height >= 2 else {
                sourceClosed = true
                markUnavailable("选区已超出窗口范围")
                return
            }

            let centerCG = CGPoint(x: frame.midX, y: frame.midY)
            let centerAppKit = ScreenGeometry.appKitPoint(fromCG: centerCG)
            let scale = ScreenGeometry.screen(containing: centerAppKit)?.backingScaleFactor
                ?? panel.screen?.backingScaleFactor ?? 2
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            config.sourceRect = local
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.width = max(2, Int((local.width * scale).rounded()))
            config.height = max(2, Int((local.height * scale).rounded()))
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
            config.queueDepth = 2
            config.showsCursor = false
            config.captureResolution = .best
            config.backgroundColor = .clear

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            try await stream.startCapture()
            guard !isClosed else {
                _ = try? await stream.stopCapture()
                return
            }
            self.stream = stream
            self.streamConfiguration = config
            frameLock.lock()
            self.lastFrameFingerprint = nil
            let connectTime = CACurrentMediaTime()
            self.lastContentChangeTime = connectTime
            self.lastFrameCallbackTime = connectTime
            frameLock.unlock()
            self.sourceAppHidden = false
            self.sourceWindowOnOtherDesktop = false
            self.sourceMinimizedByAX = false
            self.isMinimizedPaused = false
            self.isWindowClosedPaused = false
            self.sourceClosed = false
            status = .live
            canvasView.needsDisplay = true
        } catch {
            if !isClosed {
                markUnavailable("无法采集该窗口")
                ensureReconnectWatcher()
            }
        }
    }

    @MainActor
    private func markUnavailable(_ message: String) {
        status = .unavailable(message)
        placeholderText = message
        isMinimizedPaused = false
        isWindowClosedPaused = false
        canvasView.needsDisplay = true
    }

    @MainActor
    fileprivate func markSourceWindowClosed() {
        guard !isClosed else { return }
        sourceClosed = true
        retryTask?.cancel()
        retryTask = nil
        stopStream()
        streamConfiguration = nil
        sourceMinimizedByAX = false
        sourceWindowOnOtherDesktop = false
        sourceAppHidden = false
        isMinimizedPaused = false
        isWindowClosedPaused = true
        status = .unavailable("源窗口已关闭")
        placeholderText = "源窗口已关闭"
        canvasView.needsDisplay = true
    }

    /// 源窗口最小化/连接中断后，定时检查窗口恢复并自动重连
    @MainActor
    private func ensureReconnectWatcher() {
        guard retryTask == nil, !isClosed, !sourceClosed else { return }
        retryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard let self, !self.isClosed else { return }
                if self.stream != nil {
                    self.retryTask = nil
                    return
                }
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    guard let window = content.windows.first(where: { $0.windowID == self.windowID }) else {
                        self.retryTask = nil
                        self.markSourceWindowClosed()
                        return
                    }
                    if window.isOnScreen {
                        self.retryTask = nil
                        await self.connectStream()
                        return
                    }
                } catch {
                    // 继续等待下一次
                }
            }
        }
    }

    @MainActor
    func reconnect() {
        retryTask?.cancel()
        retryTask = nil
        sourceClosed = false
        isWindowClosedPaused = false
        streamConfiguration = nil
        stopStream()
        Task { @MainActor [weak self] in
            await self?.connectStream()
        }
    }

    // MARK: - SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen else { return }
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              let frameStatus = SCFrameStatus(rawValue: statusRaw),
              frameStatus == .complete else { return }

        frameLock.lock()
        let stopping = isClosed || isPaused
        frameLock.unlock()
        guard !stopping else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let fingerprint = Self.frameFingerprint(of: pixelBuffer)
        let frameTime = CACurrentMediaTime()

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }

        frameLock.lock()
        lastFrameCallbackTime = frameTime
        if let fingerprint, fingerprint != lastFrameFingerprint {
            lastFrameFingerprint = fingerprint
            lastContentChangeTime = frameTime
        }
        let stillStopping = isClosed || isPaused
        if !stillStopping {
            pendingImage = cgImage
        }
        let shouldSchedule = !stillStopping && !frameUpdateScheduled
        if shouldSchedule { frameUpdateScheduled = true }
        frameLock.unlock()
        guard shouldSchedule else { return }
        Task { @MainActor [weak self] in
            self?.drainPendingFrame()
        }
    }

    @MainActor
    private func drainPendingFrame() {
        frameLock.lock()
        let image = pendingImage
        pendingImage = nil
        frameUpdateScheduled = false
        let closed = isClosed
        let paused = isPaused
        frameLock.unlock()
        guard !closed, !paused, !sourceClosed, !isWindowClosedPaused, let image else { return }
        lastImage = image
        status = .live
        if isMinimizedPaused { updateMinimizedPauseState() }
        canvasView.needsDisplay = true
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, !self.isClosed, self.stream === stream else { return }
            self.stream = nil
            self.markUnavailable("连接已中断")
            self.ensureReconnectWatcher()
        }
    }

    // MARK: - 最小化 / 画面停止更新检测

    private static func frameFingerprint(of pixelBuffer: CVPixelBuffer) -> UInt64? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return nil }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var hash: UInt64 = 1469598103934665603
        let cols = 48
        let rows = 48
        for gy in 0..<rows {
            let y = min(height - 1, max(0, (gy * 2 + 1) * height / (rows * 2)))
            let row = ptr.advanced(by: y * bytesPerRow)
            for gx in 0..<cols {
                let x = min(width - 1, max(0, (gx * 2 + 1) * width / (cols * 2)))
                let p = row.advanced(by: x * 4)
                hash ^= UInt64(p[0]); hash &*= 1099511628211
                hash ^= UInt64(p[1]); hash &*= 1099511628211
                hash ^= UInt64(p[2]); hash &*= 1099511628211
            }
        }
        return hash
    }

    private func activityTimestamp() -> Double {
        frameLock.lock()
        let t = max(lastContentChangeTime, lastFrameCallbackTime)
        frameLock.unlock()
        return t
    }

    private func callbackTimestamp() -> Double {
        frameLock.lock()
        let t = lastFrameCallbackTime
        frameLock.unlock()
        return t
    }

    /// 切换 Space 后由管理器标记：窗口位于其它桌面，不提示暂停
    @MainActor
    func markSourceWindowOnOtherDesktop(now: Double = CACurrentMediaTime()) {
        guard !isClosed else { return }
        sourceAppHidden = false
        sourceMinimizedByAX = false
        sourceWindowOnOtherDesktop = true
        updateMinimizedPauseState(now: now)
    }

    /// 由管理器定时轮询调用：识别最小化、应用隐藏、⌘W 关闭；其它桌面由管理器在切换 Space 时标记为不提示
    @MainActor
    func updateSourceWindowVisibility(onScreen: Bool, now: Double = CACurrentMediaTime()) {
        guard !isClosed else { return }
        if onScreen {
            sourceAppHidden = false
            sourceWindowOnOtherDesktop = false
            sourceMinimizedByAX = false
            updateMinimizedPauseState(now: now)
            return
        }
        let hidden = sourcePID.flatMap { NSRunningApplication(processIdentifier: $0)?.isHidden } ?? false
        if hidden {
            sourceAppHidden = true
            sourceMinimizedByAX = false
            updateMinimizedPauseState(now: now)
            return
        }
        sourceAppHidden = false
        if sourceWindowOnOtherDesktop {
            updateMinimizedPauseState(now: now)
            return
        }
        guard AXIsProcessTrusted(), let pid = sourcePID else {
            sourceMinimizedByAX = false
            updateMinimizedPauseState(now: now)
            return
        }
        let axApp = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let axWindows = windowsRef as? [AXUIElement] {
            if axWindows.isEmpty {
                sourceMinimizedByAX = false
                // 非其它桌面、未隐藏、AX 无窗口，且帧回调也停止超过 1.2s：源窗口被 Cmd+W 关闭/隐藏（orderOut，窗口ID仍可能保留）
                if now - callbackTimestamp() >= 1.2 {
                    markSourceWindowClosed()
                } else {
                    updateMinimizedPauseState(now: now)
                }
                return
            }
            var target: AXUIElement?
            for win in axWindows {
                var titleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef)
                let title = titleRef as? String ?? ""
                if (!sourceWindowTitle.isEmpty && title == sourceWindowTitle) ||
                    (sourceWindowTitle.isEmpty && target == nil) {
                    target = win
                    break
                }
            }
            if target == nil, axWindows.count == 1 { target = axWindows[0] }
            if let target {
                sourceMinimizedByAX = isAXWindowMinimized(target)
            } else {
                sourceMinimizedByAX = false
            }
        } else {
            sourceMinimizedByAX = false
        }
        updateMinimizedPauseState(now: now)
    }

    @MainActor
    private func updateMinimizedPauseState(now: Double = CACurrentMediaTime()) {
        guard !isClosed else { return }
        let stale = now - activityTimestamp() >= 1.2
        let shouldShow: Bool
        if sourceAppHidden {
            shouldShow = status == .live && stale && !isPaused
            minimizedPauseText = "源应用已隐藏，暂停更新"
        } else if sourceMinimizedByAX {
            shouldShow = status == .live && stale && !isPaused
            minimizedPauseText = "源窗口已最小化，暂停更新"
        } else {
            // 其它桌面 / 不可见 / 关闭等状态不显示暂停提示
            shouldShow = false
        }
        if shouldShow != isMinimizedPaused {
            isMinimizedPaused = shouldShow
            canvasView.needsDisplay = true
        }
    }

    // MARK: - 暂停 / 缩放 / 菜单

    @MainActor
    func togglePause() {
        frameLock.lock()
        isPaused.toggle()
        let paused = isPaused
        if paused {
            pendingImage = nil
        } else {
            lastContentChangeTime = CACurrentMediaTime()
        }
        frameLock.unlock()
        canvasView.needsDisplay = true
        updateMinimizedPauseState()
        ToastPresenter.shared.show(paused ? "实时小窗已暂停" : "实时小窗已继续", duration: 1.4)
    }

    @MainActor
    func resetToOriginalSize() {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        var size = naturalSize
        if let screen = panel.screen ?? NSScreen.main {
            let vis = screen.visibleFrame
            let maxW = min(vis.width * 0.8, 1600)
            let maxH = min(vis.height * 0.8, 1200)
            let scale = min(1, maxW / max(size.width, 1), maxH / max(size.height, 1))
            size = CGSize(width: max(60, size.width * scale), height: max(30, size.height * scale))
        }
        var frame = NSRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                           width: size.width, height: size.height)
        if let screen = panel.screen ?? NSScreen.main {
            let vis = screen.visibleFrame
            frame.origin.x = min(max(frame.origin.x, vis.minX + 8), max(vis.minX + 8, vis.maxX - frame.width - 8))
            frame.origin.y = min(max(frame.origin.y, vis.minY + 8), max(vis.minY + 8, vis.maxY - frame.height - 8))
        }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
        canvasView.needsDisplay = true
    }

    @MainActor
    func focusSourceWindow() {
        let bundleURL = sourceBundleURL
            ?? sourceBundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        var running: NSRunningApplication?
        if let pid = sourcePID {
            let app = NSRunningApplication(processIdentifier: pid)
            if let app, !app.isTerminated { running = app }
        }
        if running == nil, let bundleID = sourceBundleID {
            running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
        }

        // 源应用已退出：重新启动
        guard let app = running else {
            openSourceApplication(bundleURL: bundleURL)
            return
        }

        var needReopen = false
        var axTargetWindow: AXUIElement?

        if AXIsProcessTrusted(), let pid = app.processIdentifier as pid_t? {
            let axApp = AXUIElementCreateApplication(pid)
            var windowsRef: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
            if status == .success, let axWindows = windowsRef as? [AXUIElement] {
                if axWindows.isEmpty {
                    // 应用还在运行，但窗口被 Cmd+W 关掉了
                    needReopen = true
                } else {
                    var target: AXUIElement?
                    // 1) 优先按窗口当前屏幕坐标/尺寸精确匹配：多个窗口标题相同（如 iTerm2）时避免切错
                    let currentFrame = currentCGWindowFrame(for: windowID) ?? sourceWindowFrame
                    if let expected = currentFrame {
                        var best: (AXUIElement, CGFloat)?
                        for win in axWindows {
                            guard let f = axFrame(of: win) else { continue }
                            let distance = abs(f.minX - expected.minX) + abs(f.minY - expected.minY)
                                + abs(f.width - expected.width) + abs(f.height - expected.height)
                            if best == nil || distance < best!.1 {
                                best = (win, distance)
                            }
                        }
                        if let match = best, match.1 <= 28 {
                            target = match.0
                        }
                    }
                    // 2) 兜底：按标题匹配
                    if target == nil, !sourceWindowTitle.isEmpty {
                        for win in axWindows {
                            var titleRef: CFTypeRef?
                            AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef)
                            let title = titleRef as? String ?? ""
                            if title == sourceWindowTitle {
                                target = win
                                break
                            }
                        }
                    }
                    if target == nil, sourceWindowTitle.isEmpty {
                        target = axWindows.first
                    }
                    if target == nil {
                        target = axWindows.first(where: { !isAXWindowMinimized($0) }) ?? axWindows.first
                    }
                    axTargetWindow = target
                }
            } else {
                needReopen = sourceClosed || stream == nil
            }
        } else {
            needReopen = sourceClosed || stream == nil
        }

        app.unhide()
        app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])

        if let target = axTargetWindow {
            // 激活应用后再抬升目标窗口，避免多窗口应用（如 iTerm2）激活时把第一个窗口顶到前面
            unminimizeAndRaiseAXWindow(target)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, !self.isClosed else { return }
                self.unminimizeAndRaiseAXWindow(target)
            }
        }

        if needReopen {
            // 窗口已关闭、全部最小化或无窗口：通过 LaunchServices reopen 让应用重新打开/恢复窗口
            openSourceApplication(bundleURL: bundleURL)
        }
    }

    private func currentCGWindowFrame(for id: CGWindowID) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        for item in list {
            guard let num = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value, num == id,
                  let d = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: d as CFDictionary) else { continue }
            return rect
        }
        return nil
    }

    private func axFrame(of window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    @MainActor
    private func openSourceApplication(bundleURL: URL?) {
        guard let bundleURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { app, _ in
            DispatchQueue.main.async {
                app?.unhide()
                app?.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                // 部分应用在 reopen 回调后才创建窗口，稍后再激活一次确保新窗口来到前台
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    app?.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                }
            }
        }
    }

    private func isAXWindowMinimized(_ window: AXUIElement) -> Bool {
        var minimizedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedRef) == .success else {
            return false
        }
        return (minimizedRef as? Bool) ?? false
    }

    private func unminimizeAndRaiseAXWindow(_ window: AXUIElement) {
        if isAXWindowMinimized(window) {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    @MainActor
    func setFrameRate(_ fps: Int) {
        guard [5, 15, 30].contains(fps) else { return }
        targetFPS = fps
        if let stream, let config = streamConfiguration {
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            Task { @MainActor [weak self] in
                do {
                    try await stream.updateConfiguration(config)
                    ToastPresenter.shared.show("刷新率已切换为 \(fps) fps", duration: 1.4)
                } catch {
                    self?.canvasView.needsDisplay = true
                    ToastPresenter.shared.show("切换刷新率失败：\(error.localizedDescription)", duration: 2.2)
                }
            }
        } else {
            ToastPresenter.shared.show("刷新率已设为 \(fps) fps", duration: 1.4)
        }
        canvasView.needsDisplay = true
    }

    @MainActor
    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        func item(_ title: String, _ action: Selector, key: String = "", mods: NSEvent.ModifierFlags = []) -> NSMenuItem {
            let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
            it.target = self
            it.keyEquivalentModifierMask = mods
            return it
        }

        let pauseTitle = isPaused ? "继续画面" : "暂停画面"
        menu.addItem(item(pauseTitle, #selector(actionTogglePause(_:)), key: " ", mods: []))
        menu.addItem(item("恢复原始大小", #selector(actionResetSize(_:))))
        let fpsRoot = NSMenuItem(title: "刷新率", action: nil, keyEquivalent: "")
        let fpsMenu = NSMenu()
        fpsMenu.autoenablesItems = false
        for fps in [5, 15, 30] {
            let it = NSMenuItem(title: "\(fps) fps", action: #selector(actionSetFrameRate(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = fps
            it.state = targetFPS == fps ? .on : .off
            fpsMenu.addItem(it)
        }
        fpsRoot.submenu = fpsMenu
        menu.addItem(fpsRoot)
        if status != .live {
            menu.addItem(item("重新连接窗口", #selector(actionReconnect(_:))))
        }
        if sourcePID != nil || sourceBundleID != nil || sourceBundleURL != nil {
            menu.addItem(item("切到源应用", #selector(actionFocusSource(_:))))
        }
        menu.addItem(.separator())

        let arrangeRoot = NSMenuItem(title: "整理方式", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for mode in PinLayoutMode.allCases {
            let it = NSMenuItem(title: mode.title, action: #selector(actionSetLayoutMode(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = mode.rawValue
            it.state = PinLayoutCoordinator.shared.layoutMode == mode ? .on : .off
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
            it.state = PinLayoutCoordinator.shared.layoutAnchor == corner ? .on : .off
            anchorMenu.addItem(it)
        }
        anchorRoot.submenu = anchorMenu
        menu.addItem(anchorRoot)

        menu.addItem(.separator())
        menu.addItem(item("关闭小窗", #selector(actionClose(_:)), key: "w", mods: .command))
        return menu
    }

    @MainActor @objc private func actionTogglePause(_ sender: Any?) { togglePause() }
    @MainActor @objc private func actionResetSize(_ sender: Any?) { resetToOriginalSize() }
    @MainActor @objc private func actionSetFrameRate(_ sender: NSMenuItem) {
        guard let fps = sender.representedObject as? Int else { return }
        setFrameRate(fps)
    }
    @MainActor @objc private func actionReconnect(_ sender: Any?) { reconnect() }
    @MainActor @objc private func actionFocusSource(_ sender: Any?) { focusSourceWindow() }
    @MainActor @objc private func actionSetLayoutMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = PinLayoutMode(rawValue: raw) else { return }
        PinLayoutCoordinator.shared.setLayoutMode(mode, referenceScreen: panel.screen)
    }
    @MainActor @objc private func actionSetLayoutAnchor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let corner = PinCorner(rawValue: raw) else { return }
        PinLayoutCoordinator.shared.setLayoutAnchor(corner, referenceScreen: panel.screen)
    }
    @MainActor @objc private func actionClose(_ sender: Any?) { closePin() }

    // MARK: - 鼠标拖动 / 缩放

    @MainActor
    func beginDragMove() {
        guard PinLayoutCoordinator.shared.layoutMode == .free else {
            ToastPresenter.shared.show("当前为自动整理模式：位置自动排列，可拖四周调整大小")
            return
        }
        dragMode = .move
        dragStartMouse = NSEvent.mouseLocation
        dragStartFrame = panel.frame
    }

    @MainActor
    func beginDragResize(_ handle: ResizeHandle) {
        dragMode = .resize
        dragHandle = handle
        dragStartMouse = NSEvent.mouseLocation
        dragStartFrame = panel.frame
    }

    @MainActor
    func continueDrag() {
        guard dragMode != .none else { return }
        let mouse = NSEvent.mouseLocation
        let dx = mouse.x - dragStartMouse.x
        let dy = mouse.y - dragStartMouse.y
        switch dragMode {
        case .move:
            let proposed = NSPoint(x: dragStartFrame.origin.x + dx, y: dragStartFrame.origin.y + dy)
            let origin = PinLayoutCoordinator.shared.snappedOrigin(proposed: proposed,
                                                                   size: dragStartFrame.size,
                                                                   excluding: panel)
            panel.setFrameOrigin(origin)
        case .resize:
            let newRect = PinResizeMath.resizedFrame(startFrame: dragStartFrame,
                                                     startMouse: dragStartMouse,
                                                     currentMouse: mouse,
                                                     handle: dragHandle,
                                                     aspect: aspect,
                                                     minWidth: 72,
                                                     minHeight: 36)
            panel.setFrame(newRect, display: true)
            panel.invalidateShadow()
            canvasView.needsDisplay = true
        case .none:
            break
        }
    }

    @MainActor
    func endDrag() {
        let wasResize = dragMode == .resize
        dragMode = .none
        if wasResize && PinLayoutCoordinator.shared.layoutMode != .free {
            PinLayoutCoordinator.shared.applyLayout(animated: true)
        }
    }

    @MainActor
    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) {
            switch event.keyCode {
            case 13: // W
                closePin()
                return true
            default:
                break
            }
        }
        switch event.keyCode {
        case 49: // Space
            togglePause()
            return true
        case 53: // Esc
            closePin()
            return true
        case 123, 124, 125, 126:
            let step: CGFloat = mods.contains(.shift) ? 10 : 1
            var dx: CGFloat = 0, dy: CGFloat = 0
            switch event.keyCode {
            case 123: dx = -step
            case 124: dx = step
            case 125: dy = -step
            case 126: dy = step
            default: break
            }
            let f = panel.frame
            panel.setFrameOrigin(NSPoint(x: f.origin.x + dx, y: f.origin.y + dy))
            return true
        default:
            return false
        }
    }
}

@MainActor
final class LiveWindowPinManager {
    static let shared = LiveWindowPinManager()
    private var pins: [LiveWindowPinWindowController] = []
    private var visibilityTimer: Timer?
    private var lastActiveSpaceChangeTime: CFTimeInterval = 0
    private var spaceObserver: NSObjectProtocol?

    private init() {
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                                          object: nil,
                                                                          queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lastActiveSpaceChangeTime = CACurrentMediaTime()
            }
        }
    }

    func pin(windowID: CGWindowID, selectedRect: NSRect, screen: NSScreen?) {
        let targetScreen = screen ?? ScreenGeometry.dominantScreen(for: selectedRect) ?? NSScreen.main ?? NSScreen.screens.first
        let pin = LiveWindowPinWindowController(windowID: windowID, selectedRect: selectedRect, manager: self)
        let size = initialSize(for: pin, on: targetScreen)
        let entry = PinLayoutEntry(panel: pin.panel,
                                   aspect: pin.aspect,
                                   applyFrame: { [weak pin] frame, animate in
                                       pin?.applyLayoutFrame(frame, animate: animate)
                                   },
                                   refresh: { [weak pin] in
                                       pin?.canvasView.needsDisplay = true
                                   })
        pin.layoutEntry = entry
        pins.append(pin)
        PinLayoutCoordinator.shared.register(entry, initialSize: size, on: targetScreen)
        pin.show()
        pin.startCapture()
        startVisibilityTimerIfNeeded()
    }

    func remove(_ pin: LiveWindowPinWindowController) {
        pins.removeAll { $0 === pin }
        PinLayoutCoordinator.shared.unregister(pin.layoutEntry)
        pin.layoutEntry = nil
        if pins.isEmpty { stopVisibilityTimer() }
    }

    private func startVisibilityTimerIfNeeded() {
        guard visibilityTimer == nil else { return }
        let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollSourceWindowsOnScreen()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        visibilityTimer = timer
    }

    private func stopVisibilityTimer() {
        visibilityTimer?.invalidate()
        visibilityTimer = nil
    }

    private func pollSourceWindowsOnScreen() {
        guard !pins.isEmpty else {
            stopVisibilityTimer()
            return
        }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var onScreenIDs = Set<CGWindowID>()
        onScreenIDs.reserveCapacity(list.count)
        for item in list {
            if let num = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                onScreenIDs.insert(num)
            }
        }
        let allList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        var allIDs = Set<CGWindowID>()
        allIDs.reserveCapacity(allList.count)
        for item in allList {
            if let num = (item[kCGWindowNumber as String] as? NSNumber)?.uint32Value {
                allIDs.insert(num)
            }
        }
        let now = CACurrentMediaTime()
        let switchedSpaceRecently = lastActiveSpaceChangeTime > 0 && now - lastActiveSpaceChangeTime < 2.0
        for pin in pins {
            if !allIDs.contains(pin.windowID) {
                pin.markSourceWindowClosed()
            } else if !onScreenIDs.contains(pin.windowID), switchedSpaceRecently {
                pin.markSourceWindowOnOtherDesktop(now: now)
            } else {
                pin.updateSourceWindowVisibility(onScreen: onScreenIDs.contains(pin.windowID), now: now)
            }
        }
    }

    private func initialSize(for pin: LiveWindowPinWindowController, on screen: NSScreen?) -> CGSize {
        let natural = pin.naturalSize
        guard let screen else { return natural }
        let vis = screen.visibleFrame
        let scale = min(1,
                        max(80, vis.width * 0.72) / max(natural.width, 1),
                        max(60, vis.height * 0.72) / max(natural.height, 1))
        return CGSize(width: max(72, natural.width * scale), height: max(36, natural.height * scale))
    }


}
