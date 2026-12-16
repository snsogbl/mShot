//
//  ScrollCaptureController.swift
//  职责：滚动长截图会话、单行工具栏与固定预览卡片的布局管理。
//
//  交互流程：
//  - 进入长截图后立即启动约 100ms 的连续抓帧循环，不等画面完全静止；
//    滚动过程中即可持续捕获并对齐，快速滚动时也能抓到中间帧。
//  - 手动滚动：用户在选区内正常滚动，后台连续抓帧；完全落在已拼接范围内的帧
//    只移动“当前视口”，不重复拼接；预览卡片中的绿色框表示当前视口位置。
//  - 自动滚动：把鼠标移到选区中心，每 100ms 模拟自适应步长的滚轮（按选区长度
//    25/35/45/55/65 pt），然后抓帧；鼠标移出选区自动暂停。
//  - 对齐失败不会破坏上一次成功结果；连续失败约 3 秒提示用户滚回上一次成功位置。
//  - 横向优先旋转 90° 后复用纵向拼接算法（见 LongImageStitcher）。
//  - 工具栏为贴近选区的单行紧凑工具条；预览卡片按方向和屏幕空间在进入时选一次位置，
//    之后位置和尺寸固定，只有预览切片内容随滚动更新。
//

import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import SwiftUI

enum ScrollDirection: String, CaseIterable, Identifiable {
    case vertical
    case horizontal

    var id: String { rawValue }
    var title: String { self == .vertical ? "上下" : "左右" }
}

@MainActor
final class ScrollCaptureSession: ObservableObject {
    let region: NSRect
    let scale: CGFloat
    let settings: AppSettings
    weak var controller: ScrollCaptureController?

    @Published var status: String = "在选区内滚动即可自动连续截取拼接；也可点击“自动滚动”。"
    /// 单行工具栏中短暂展示的提示（nil 时显示帧数与尺寸）
    @Published var notice: String? = nil
    @Published var frameCount: Int = 1
    @Published var isAutoRunning: Bool = false
    @Published var accessTrusted: Bool = AXIsProcessTrusted()
    @Published private(set) var direction: ScrollDirection = .vertical
    @Published var previewImage: NSImage?
    @Published var previewMeta: ScrollPreviewMeta?
    /// 当前视口在拼接长图滚动轴上的起点/长度（最终展示方向坐标）
    @Published private(set) var viewportStart: Int = 0
    @Published private(set) var viewportLength: Int = 0
    @Published var hasWarning: Bool = false

    private let firstFrameImage: CGImage
    private let minOverlapPx: Int
    private let maxTotalExtent = 30000
    private var engine: LongImageStitcher

    private var captureTask: Task<Void, Never>?
    private var isShuttingDown = false
    private var autoPoint: CGPoint?
    private var noMovementCount = 0
    private var autoFailureCount = 0
    private var failureStartedAt: Date?
    private var failureWarningShown = false
    private let autoPausedNotice = "鼠标移出选区，自动滚动已暂停"

    var canvasHeight: Int { engine.canvasHeight }
    var canvasWidth: Int { engine.canvasWidth }
    var canvasExtent: Int {
        direction == .vertical ? canvasHeight : canvasWidth
    }
    var viewportPixelWidth: Int { engine.viewportPixelSize.width }
    var viewportPixelHeight: Int { engine.viewportPixelSize.height }

    func currentImage() -> CGImage? {
        engine.currentImage()
    }

    init?(region: NSRect, scale: CGFloat, firstImage: CGImage, settings: AppSettings, minOverlapPx: Int) {
        guard let engine = LongImageStitcher(firstFrame: firstImage,
                                             direction: .vertical,
                                             minOverlapPx: minOverlapPx,
                                             maxTotalExtent: 30000) else { return nil }
        self.region = region
        self.scale = scale
        self.settings = settings
        self.firstFrameImage = firstImage
        self.minOverlapPx = minOverlapPx
        self.engine = engine
        self.viewportLength = engine.frameExtent
        self.viewportStart = engine.currentViewportStart
        self.previewImage = nil
        self.previewMeta = nil
        self.updatePreviewImage()
    }

    private static func makeNSImage(from cgImage: CGImage?) -> NSImage? {
        guard let cgImage else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private func updatePreviewImage() {
        let panelSize = scrollPreviewDisplaySize(selectionSize: region.size,
                                                 direction: direction)
        guard let slice = engine.makePreviewSlice(contextFactor: scrollPreviewContextFactor,
                                                  panelPointSize: panelSize) else {
            previewImage = nil
            previewMeta = nil
            return
        }
        previewImage = Self.makeNSImage(from: slice.image)
        previewMeta = ScrollPreviewMeta(sliceStart: slice.sliceStart,
                                        sliceLength: slice.sliceLength,
                                        totalExtent: slice.totalExtent,
                                        viewportStart: engine.currentViewportStart,
                                        viewportLength: engine.currentViewportLength,
                                        direction: direction)
    }

    private func syncViewport() {
        viewportStart = engine.currentViewportStart
        viewportLength = engine.currentViewportLength
    }

    private func setNotice(_ text: String?, warning: Bool = false) {
        notice = text
        hasWarning = warning && text != nil
    }

    /// 切换滚动方向（仅在第一帧尚未成功拼接时允许）
    func setDirection(_ newDirection: ScrollDirection) {
        guard newDirection != direction, frameCount == 1, !isAutoRunning else { return }
        guard let newEngine = LongImageStitcher(firstFrame: firstFrameImage,
                                                direction: newDirection,
                                                minOverlapPx: minOverlapPx,
                                                maxTotalExtent: maxTotalExtent) else { return }
        engine = newEngine
        direction = newDirection
        noMovementCount = 0
        autoFailureCount = 0
        resetFailureState()
        setNotice(nil)
        syncViewport()
        updatePreviewImage()
        status = newDirection == .vertical
            ? "在选区内上下滚动会自动连续截取拼接；反向滚动只移动视口，不会重复拼接。"
            : "在选区内左右滚动会自动连续截取拼接；反向滚动只移动视口，不会重复拼接。"
    }

    func refreshAccess() {
        let trusted = AXIsProcessTrusted()
        if accessTrusted != trusted { accessTrusted = trusted }
    }

    // MARK: - 生命周期

    func shutdown() {
        isShuttingDown = true
        captureTask?.cancel()
        captureTask = nil
    }

    func startMonitoring() {
        captureTask?.cancel()
        captureTask = Task { @MainActor [weak self] in
            await self?.captureLoop()
        }
    }

    // MARK: - 连续抓帧主循环（约 100ms 一帧）

    private func captureLoop() async {
        while !Task.isCancelled && !isShuttingDown && controller != nil {
            let tickStart = Date()
            var autoDidScroll = false
            if isAutoRunning {
                let inside = region.contains(NSEvent.mouseLocation)
                if inside {
                    if notice == autoPausedNotice { setNotice(nil) }
                    let step = adaptiveAutoStepPoints()
                    let point = autoPoint ?? chooseScrollPoint()
                    postScroll(deltaPoints: step, at: point)
                    autoDidScroll = true
                    // 给目标窗口一小段时间响应滚轮事件，再抓取新画面
                    try? await Task.sleep(nanoseconds: 28_000_000)
                } else if notice != autoPausedNotice {
                    status = "自动滚动已暂停：把鼠标移回选区内会继续自动滚动。"
                    setNotice(autoPausedNotice, warning: true)
                }
            }
            if Task.isCancelled || isShuttingDown || controller == nil { break }
            if let frame = try? await CaptureEngine.shared.captureRegion(region, excludeOwnWindows: true).image {
                processCapturedFrame(frame, autoScrolling: isAutoRunning && autoDidScroll)
            }
            let elapsed = Date().timeIntervalSince(tickStart)
            let delay = max(0.02, 0.10 - elapsed)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func processCapturedFrame(_ frame: CGImage, autoScrolling: Bool) {
        // 自动滚动时把本轮滚动步长换算成像素，作为重复排版时的幅度先验
        let expected: Int? = (isAutoRunning && autoScrolling)
            ? Int((adaptiveAutoStepPoints() * scale).rounded())
            : nil
        let outcome = engine.process(frame: frame, expectedShift: expected)
        switch outcome {
        case .extended(let shift, let overlap, let added, let prepended):
            frameCount += 1
            resetFailureState()
            setNotice(nil)
            noMovementCount = 0
            autoFailureCount = 0
            updatePreviewImage()
            syncViewport()
            let side = prepended ? "头部" : "尾部"
            status = "已捕获第 \(frameCount) 帧 · \(canvasWidth)×\(canvasHeight) px（\(side)新增 \(added) px，位移 \(abs(shift)) px，重叠 \(overlap) px）"
        case .moved(let shift, let overlap):
            frameCount += 1
            resetFailureState()
            setNotice(nil)
            noMovementCount = 0
            autoFailureCount = 0
            syncViewport()
            updatePreviewImage()
            let dirText = shift > 0 ? "正向" : "反向"
            status = "已在已拼接区域内\(dirText)移动 \(abs(shift)) px（重叠 \(overlap) px）· 当前视口 \(viewportStart)/\(canvasExtent) px，不会重复拼接"
        case .noMovement:
            if isAutoRunning && autoScrolling {
                noMovementCount += 1
                if noMovementCount >= 4 {
                    let endName = direction == .vertical ? "底部" : "尽头"
                    status = "已到达\(endName)（画面不再变化）。共 \(frameCount) 帧，\(canvasWidth)×\(canvasHeight) px，可点击“完成”。"
                    stopAuto()
                    setNotice("已到达\(endName)，可点击完成", warning: false)
                } else if noMovementCount >= 2 {
                    status = "正在确认是否已到尽头…"
                    setNotice("正在确认是否已到尽头…", warning: false)
                }
            }
        case .failed:
            if isAutoRunning && autoScrolling {
                autoFailureCount += 1
                if autoFailureCount >= 3 {
                    status = "连续对齐失败，已停止自动滚动。请往回滚到上一次成功位置后继续，或手动滚动。"
                    stopAuto()
                    failureStartedAt = Date()
                    setNotice("对齐失败，已停止自动滚动", warning: true)
                } else {
                    status = "对齐失败，已保持在上一次成功位置…"
                    setNotice("画面未对齐，保持上次成功位置", warning: true)
                }
            } else {
                handleManualFailure()
            }
        case .limitReached:
            if isAutoRunning { stopAuto() }
            status = "已达最大拼接范围 \(maxTotalExtent) px，无法继续拼接，请点击“完成”保存或往回滚动。"
            setNotice("已达最大拼接长度 \(maxTotalExtent) px", warning: true)
        }
    }

    private func handleManualFailure() {
        if failureStartedAt == nil {
            failureStartedAt = Date()
        }
        let elapsed = Date().timeIntervalSince(failureStartedAt ?? Date())
        if elapsed >= 3.0 {
            if !failureWarningShown {
                failureWarningShown = true
                setNotice("连续失败：请往回滚到上一次成功位置", warning: true)
                status = "连续匹配失败：可能是滚动过快、切换了窗口或背景在变化。请往回滚到上一次成功位置后继续。"
            }
        } else if !failureWarningShown {
            setNotice("画面未对齐，保持上次成功位置", warning: true)
            status = "本次画面未能对齐（可能滚动过快），已保持在上一次成功位置…"
        }
    }

    private func resetFailureState() {
        failureStartedAt = nil
        failureWarningShown = false
    }

    // MARK: - 自动滚动

    func toggleAuto() {
        if isAutoRunning {
            stopAuto()
            status = "已停止自动滚动，可继续在选区内手动滚动自动捕获，或点击“完成”。"
            setNotice(nil)
        } else {
            startAuto()
        }
    }

    private func startAuto() {
        refreshAccess()
        guard AXIsProcessTrusted() else {
            status = "自动滚动需要辅助功能权限：请在 系统设置 → 隐私与安全性 → 辅助功能 中勾选本应用。也可以直接在选区内手动滚动。"
            setNotice("自动滚动需要辅助功能权限", warning: true)
            PermissionManager.shared.requestAccessibility(prompt: true)
            return
        }
        guard !isAutoRunning else { return }
        let point = chooseScrollPoint()
        autoPoint = point
        noMovementCount = 0
        autoFailureCount = 0
        resetFailureState()
        setNotice(nil)
        activateTargetApp(at: point)
        warpMouse(to: point)
        isAutoRunning = true
        status = "自动滚动中…（每 0.1 秒抓取一帧，鼠标移出选区会暂停）"
    }

    private func stopAuto() {
        if isAutoRunning { isAutoRunning = false }
    }

    /// 自动滚动步长按选区沿滚动轴的长度自适应（25/35/45/55/65 pt）
    private func adaptiveAutoStepPoints() -> CGFloat {
        let axis = direction == .vertical ? region.height : region.width
        if axis < 300 { return 25 }
        if axis < 500 { return 35 }
        if axis < 700 { return 45 }
        if axis < 900 { return 55 }
        return 65
    }

    /// 选区中心（尽量避开工具栏覆盖区域），AppKit 全局坐标
    private func chooseScrollPoint() -> CGPoint {
        let panelFrame = controller?.panelFrame ?? .null
        let center = CGPoint(x: region.midX, y: region.midY)
        var candidates: [CGPoint] = [center]
        for fx in [0.25, 0.75] {
            for fy in [0.25, 0.75] {
                candidates.append(CGPoint(x: region.minX + region.width * fx, y: region.minY + region.height * fy))
            }
        }
        for p in candidates where !panelFrame.contains(p) {
            return p
        }
        return center
    }

    private func activateTargetApp(at appKitPoint: CGPoint) {
        guard let cand = WindowDetector.shared.windowUnder(appKitPoint: appKitPoint), let pid = cand.pid else { return }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows])
        }
    }

    private func warpMouse(to appKitPoint: CGPoint) {
        let cgPoint = ScreenGeometry.cgPoint(fromAppKit: appKitPoint)
        CGWarpMouseCursorPosition(cgPoint)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func postScroll(deltaPoints: CGFloat, at appKitPoint: CGPoint) {
        let value = Int32((-deltaPoints).rounded())
        guard value != 0 else { return }
        let event: CGEvent?
        if direction == .vertical {
            event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                            wheel1: value, wheel2: 0, wheel3: 0)
        } else {
            // 横向滚动：wheel2 负值向右滚动（内容向左移动）
            event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                            wheel1: 0, wheel2: value, wheel3: 0)
        }
        guard let event else { return }
        event.location = ScreenGeometry.cgPoint(fromAppKit: appKitPoint)
        event.post(tap: .cgSessionEventTap)
    }

    // MARK: - 完成 / 取消

    func finish() {
        shutdown()
        controller?.finish(session: self)
    }

    func pinToScreen() {
        shutdown()
        controller?.pin(session: self)
    }

    func cancel() {
        shutdown()
        controller?.dismiss(session: self)
    }
}

// MARK: - 窗口

final class ScrollControlPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

/// 独立悬浮预览窗（鼠标穿透）
final class ScrollPreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class ScrollCaptureController {
    private var session: ScrollCaptureSession?
    private var panel: ScrollControlPanel?
    private var previewPanel: ScrollPreviewPanel?
    private var previewFixedDirection: ScrollDirection?
    private var previewCancellable: AnyCancellable?
    private var localEscMonitor: Any?
    private var globalEscMonitor: Any?
    private var hoverEventTap: CFMachPort?
    private var hoverRunLoopSource: CFRunLoopSource?
    /// 滚动长截图结束/取消后回调（用于关闭选区遮罩）
    var onSessionEnded: (() -> Void)?

    var panelFrame: NSRect? { panel?.frame }

    func begin(region: NSRect, scale: CGFloat) {
        guard session == nil else { return }
        let settings = AppSettings.shared
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let frame = try await CaptureEngine.shared.captureRegion(region, excludeOwnWindows: true)
                guard let session = ScrollCaptureSession(region: region,
                                                         scale: frame.scale,
                                                         firstImage: frame.image,
                                                         settings: settings,
                                                         minOverlapPx: settings.scrollOverlap) else {
                    self.showError("无法创建长截图会话（初始画面异常）。")
                    return
                }
                self.session = session
                session.controller = self
                self.presentPanel(session: session)
                session.startMonitoring()
            } catch {
                let ended = self.onSessionEnded
                self.onSessionEnded = nil
                ended?()
                self.showError((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    func finish(session: ScrollCaptureSession) {
        teardown()
        let ended = onSessionEnded
        onSessionEnded = nil
        ended?()
        guard let image = session.currentImage() else {
            showError("拼接结果为空，无法预览。")
            return
        }
        AnnotationEditorWindowController.shared.open(image: image, imageScale: session.scale)
    }

    func pin(session: ScrollCaptureSession) {
        teardown()
        let ended = onSessionEnded
        onSessionEnded = nil
        ended?()
        guard let image = session.currentImage() else {
            showError("拼接结果为空，无法钉住。")
            return
        }
        let screen = ScreenGeometry.dominantScreen(for: session.region)
        PinController.shared.pin(image: image, imageScale: session.scale, screen: screen)
        ToastPresenter.shared.show("已钉在屏幕上")
    }

    func dismiss(session: ScrollCaptureSession) {
        teardown()
        let ended = onSessionEnded
        onSessionEnded = nil
        ended?()
    }

    /// 全局「钉图」快捷键在长截图过程中按下时调用
    @discardableResult
    func pinActiveIfPossible() -> Bool {
        guard let session else { return false }
        session.pinToScreen()
        return true
    }

    private func teardown() {
        removeEscMonitors()
        removeHoverSuppression()
        session?.shutdown()
        session?.controller = nil
        session = nil
        previewCancellable?.cancel()
        previewCancellable = nil
        previewPanel?.orderOut(nil)
        previewPanel?.contentView = nil
        previewPanel = nil
        previewFixedDirection = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }

    // MARK: - 单行紧凑工具栏

    private func presentPanel(session: ScrollCaptureSession) {
        let panel = ScrollControlPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 48),
                                       styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered,
                                       defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let hosting = NSHostingView(rootView: ScrollControlPanelView(session: session))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting
        panel.setContentSize(size)
        panel.setFrameOrigin(toolbarOrigin(for: size, session: session))
        panel.onEscape = { [weak self] in self?.cancelActiveSession() }
        panel.orderFrontRegardless()
        self.panel = panel
        presentPreviewPanel(session: session)
        installEscMonitors()
        installHoverSuppression()

        let center = CGPoint(x: session.region.midX, y: session.region.midY)
        if let target = WindowDetector.shared.windowUnder(appKitPoint: center),
           let pid = target.pid,
           let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateAllWindows])
        }
    }

    private func cancelActiveSession() {
        guard let session else { return }
        session.cancel()
    }

    private func installEscMonitors() {
        removeEscMonitors()
        // 本应用为活跃窗口时（工具栏/遮罩接收到键盘）直接拦截 Esc
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            self?.cancelActiveSession()
            return nil
        }
        // 目标应用为活跃窗口时，全局监听 Esc 退出长截图
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor [weak self] in
                self?.cancelActiveSession()
            }
        }
    }

    /// 长截图期间拦截鼠标移动事件，避免目标应用产生 hover 高亮/变色影响拼接；
    /// 滚轮、点击等事件原样放行，鼠标指针仍可正常移动以对准滚动区域。
    private func installHoverSuppression() {
        removeHoverSuppression()
        let mask = CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: { _, type, event, _ in
                                              if type == .mouseMoved {
                                                  return nil
                                              }
                                              return Unmanaged.passUnretained(event)
                                          },
                                          userInfo: nil) else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        hoverEventTap = tap
        hoverRunLoopSource = source
    }

    private func removeHoverSuppression() {
        if let tap = hoverEventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = hoverRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        hoverEventTap = nil
        hoverRunLoopSource = nil
    }

    private func removeEscMonitors() {
        if let m = localEscMonitor {
            NSEvent.removeMonitor(m)
            localEscMonitor = nil
        }
        if let m = globalEscMonitor {
            NSEvent.removeMonitor(m)
            globalEscMonitor = nil
        }
    }

    private func toolbarOrigin(for size: CGSize, session: ScrollCaptureSession) -> NSPoint {
        let screen = ScreenGeometry.dominantScreen(for: session.region) ?? ScreenGeometry.primaryScreen ?? NSScreen.screens.first
        guard let screen else { return .zero }
        let visible = screen.visibleFrame
        let margin: CGFloat = 12
        let gap: CGFloat = 10
        let region = session.region
        func clamp(_ p: NSPoint) -> NSPoint {
            NSPoint(x: min(max(p.x, visible.minX + margin), max(visible.minX + margin, visible.maxX - size.width - margin)),
                    y: min(max(p.y, visible.minY + margin), max(visible.minY + margin, visible.maxY - size.height - margin)))
        }
        let raw: [NSPoint] = [
            // 优先贴在选区下方正中（放不下会自动改用其他方向）
            NSPoint(x: region.midX - size.width / 2, y: region.minY - size.height - gap),
            NSPoint(x: region.maxX - size.width, y: region.minY - size.height - gap),
            NSPoint(x: region.minX, y: region.minY - size.height - gap),
            // 上方正中
            NSPoint(x: region.midX - size.width / 2, y: region.maxY + gap),
            NSPoint(x: region.maxX - size.width, y: region.maxY + gap),
            NSPoint(x: region.minX, y: region.maxY + gap),
            // 左右侧
            NSPoint(x: region.maxX + gap, y: region.minY),
            NSPoint(x: region.minX - size.width - gap, y: region.minY),
            // 屏幕角落兜底
            NSPoint(x: visible.maxX - size.width - margin, y: visible.maxY - size.height - margin),
            NSPoint(x: visible.minX + margin, y: visible.maxY - size.height - margin),
            NSPoint(x: visible.maxX - size.width - margin, y: visible.minY + margin),
            NSPoint(x: visible.minX + margin, y: visible.minY + margin)
        ]
        let candidates = raw.map(clamp)
        func overlapArea(_ origin: NSPoint) -> CGFloat {
            let frame = NSRect(origin: origin, size: size)
            let inter = frame.intersection(region)
            return inter.isNull ? 0 : inter.width * inter.height
        }
        return candidates.min(by: { overlapArea($0) < overlapArea($1) }) ?? candidates[0]
    }

    // MARK: - 固定位置的独立悬浮预览卡片

    private func presentPreviewPanel(session: ScrollCaptureSession) {
        let size = scrollPreviewDisplaySize(selectionSize: session.region.size,
                                            direction: session.direction)
        let p = ScrollPreviewPanel(contentRect: NSRect(origin: .zero, size: size),
                                   styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered,
                                   defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = false
        p.isMovableByWindowBackground = false
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isReleasedWhenClosed = false

        let hosting = NSHostingView(rootView: ScrollPreviewView(session: session))
        hosting.layoutSubtreeIfNeeded()
        hosting.frame = NSRect(origin: .zero, size: size)
        p.contentView = hosting
        p.setContentSize(size)
        p.setFrameOrigin(previewOrigin(for: size, session: session))
        p.orderFrontRegardless()
        self.previewPanel = p
        self.previewFixedDirection = session.direction

        previewCancellable = session.$previewImage
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak session] _ in
                guard let self, let session else { return }
                Task { @MainActor in
                    self.syncPreviewPanel(session: session)
                }
            }
    }

    private func syncPreviewPanel(session: ScrollCaptureSession) {
        guard let p = previewPanel else { return }
        // 进入长截图后预览卡片的位置、尺寸固定；只有尚未滚动时切换方向才重新计算一次。
        guard session.direction != previewFixedDirection else { return }
        let size = scrollPreviewDisplaySize(selectionSize: session.region.size,
                                            direction: session.direction)
        if let hosting = p.contentView {
            hosting.frame = NSRect(origin: .zero, size: size)
        }
        let origin = previewOrigin(for: size, session: session)
        p.setFrame(NSRect(origin: origin, size: size), display: true)
        previewFixedDirection = session.direction
    }

    private func previewOrigin(for size: CGSize, session: ScrollCaptureSession) -> NSPoint {
        let screen = ScreenGeometry.dominantScreen(for: session.region) ?? ScreenGeometry.primaryScreen ?? NSScreen.screens.first
        guard let screen else { return .zero }
        let visible = screen.visibleFrame
        let margin: CGFloat = 12
        let gap: CGFloat = 12
        let region = session.region
        let controlFrame = panel?.frame ?? .null
        let hasControl = !controlFrame.isNull

        func clamp(_ p: NSPoint) -> NSPoint {
            NSPoint(x: min(max(p.x, visible.minX + margin), max(visible.minX + margin, visible.maxX - size.width - margin)),
                    y: min(max(p.y, visible.minY + margin), max(visible.minY + margin, visible.maxY - size.height - margin)))
        }
        func overlapsX(_ x: CGFloat) -> Bool {
            guard hasControl else { return false }
            return controlFrame.maxX > x && controlFrame.minX < x + size.width
        }
        func overlapsY(_ y: CGFloat) -> Bool {
            guard hasControl else { return false }
            return controlFrame.maxY > y && controlFrame.minY < y + size.height
        }
        func belowCandidate(x: CGFloat) -> NSPoint {
            var bottom = region.minY
            if overlapsX(x) , controlFrame.minY < bottom {
                bottom = controlFrame.minY
            }
            return clamp(NSPoint(x: x, y: bottom - size.height - gap))
        }
        func aboveCandidate(x: CGFloat) -> NSPoint {
            var top = region.maxY
            if overlapsX(x), controlFrame.maxY > top {
                top = controlFrame.maxY
            }
            return clamp(NSPoint(x: x, y: top + gap))
        }
        func rightCandidate(y: CGFloat) -> NSPoint {
            var x = region.maxX + gap
            if overlapsY(y), controlFrame.maxX > region.maxX {
                x = max(x, controlFrame.maxX + gap)
            }
            return clamp(NSPoint(x: x, y: y))
        }
        func leftCandidate(y: CGFloat) -> NSPoint {
            var x = region.minX - size.width - gap
            if overlapsY(y), controlFrame.minX < region.minX {
                x = min(x, controlFrame.minX - size.width - gap)
            }
            return clamp(NSPoint(x: x, y: y))
        }

        let centeredX = region.midX - size.width / 2
        let rightAlignX = region.maxX - size.width
        let centerX = centeredX
        let topY = region.maxY - size.height
        var candidates: [NSPoint]
        if session.direction == .vertical {
            // 纵向：优先右侧 → 左侧 → 下方居中 → 上方居中
            candidates = [
                rightCandidate(y: topY),
                leftCandidate(y: topY),
                belowCandidate(x: centerX),
                belowCandidate(x: rightAlignX),
                aboveCandidate(x: centerX),
                aboveCandidate(x: rightAlignX)
            ]
        } else {
            // 横向：优先下方居中 → 上方居中 → 右侧 → 左侧
            candidates = [
                belowCandidate(x: centerX),
                belowCandidate(x: rightAlignX),
                aboveCandidate(x: centerX),
                aboveCandidate(x: rightAlignX),
                rightCandidate(y: topY),
                leftCandidate(y: topY)
            ]
        }
        // 屏幕四角兜底
        candidates += [
            NSPoint(x: visible.maxX - size.width - margin, y: visible.maxY - size.height - margin),
            NSPoint(x: visible.minX + margin, y: visible.maxY - size.height - margin),
            NSPoint(x: visible.maxX - size.width - margin, y: visible.minY + margin),
            NSPoint(x: visible.minX + margin, y: visible.minY + margin)
        ]

        func overlapArea(_ origin: NSPoint) -> CGFloat {
            let frame = NSRect(origin: origin, size: size)
            let a = frame.intersection(region)
            let b = hasControl ? frame.intersection(controlFrame) : .null
            return (a.isNull ? 0 : a.width * a.height) + (b.isNull ? 0 : b.width * b.height)
        }
        // 先保证不遮挡选区和工具栏；多个位置都不遮挡时保持优先级顺序
        var best = candidates[0]
        var bestScore = overlapArea(best)
        for candidate in candidates.dropFirst() {
            let score = overlapArea(candidate)
            if score < bestScore - 1 {
                best = candidate
                bestScore = score
            }
        }
        return best
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "滚动长截图"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
