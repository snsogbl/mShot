//
//  SelectionOverlayController.swift
//  职责：管理覆盖所有显示器的选区遮罩窗口与随选区移动的 HUD 面板。
//  多屏：每块屏幕创建一个无边框置顶窗口（同一 SelectionSession 驱动），
//        拖拽可跨越屏幕；HUD 始终定位在选区下方/上方并限制在屏幕可视范围内。
//

import AppKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

/// 无边框窗口默认不能成为 key window，这里放开以便接收键盘（方向键 / Enter / Esc / C）
final class SelectionOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 随选区浮动的 HUD 面板：允许成为 key window 以支持文本输入
final class SelectionHUDPanel: NSPanel {
    var onReturn: (() -> Void)?
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// HUD 成为 key window 时，回车 / Esc 仍然可以锁定 / 取消选区
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            onReturn?()
        case 53:
            onEscape?()
        default:
            super.keyDown(with: event)
        }
    }
}

@MainActor
final class SelectionOverlayController {
    private(set) var isActive = false
    private var session: SelectionSession?
    private var windows: [SelectionOverlayWindow] = []
    private var hudPanel: SelectionHUDPanel?
    private var completion: ((SelectionResult) -> Void)?
    private var cancelHandler: (() -> Void)?
    private var inlineErrorHandler: ((Error) -> Void)?
    private(set) var inlineAnnotationEnabled = false
    private var toolbarPanel: SelectionHUDPanel?
    private var controlPanel: SelectionHUDPanel?
    private var storeSubscription: AnyCancellable?
    private var scrollHandler: ((NSRect, CGFloat) -> Void)?
    // 图上文字识别（Live Text 覆盖层）
    private var ocrOverlay: ImageAnalysisOverlayView?
    private var ocrDelegate: ContentsRectOverlayDelegate?
    private var ocrAnalysis: ImageAnalysis?
    private var ocrTranscript: String = ""
    private var ocrPanel: SelectionHUDPanel?
    private var ocrKeyMonitor: Any?

    private var overlayLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
    }

    /// 启动选区的遮罩交互。
    /// - Parameters:
    ///   - mode: 区域 / 窗口 / 元素 / 滚动
    ///   - onComplete: 确认选区或点击选中窗口/元素后回调
    ///   - onCancel: Esc 或点击取消后回调
    func start(mode: CaptureMode,
               inlineAnnotation: Bool = false,
               onComplete: @escaping (SelectionResult) -> Void,
               onCancel: @escaping () -> Void,
               onError: @escaping (Error) -> Void = { _ in },
               onStartScroll: @escaping (NSRect, CGFloat) -> Void = { _, _ in }) {
        guard !isActive else { return }
        // 关闭可能仍打开的悬浮提示，避免遮挡
        ToastPresenter.shared.dismiss()
        isActive = true
        completion = onComplete
        cancelHandler = onCancel
        inlineErrorHandler = onError
        scrollHandler = onStartScroll
        inlineAnnotationEnabled = inlineAnnotation && mode != .scroll

        let session = SelectionSession(mode: mode)
        self.session = session
        session.controller = self
        session.onChange = { [weak self] in
            self?.refresh()
        }

        // 清理旧窗口
        destroyWindows()

        // 为每块屏幕创建遮罩窗口
        AppActivation.bringToFront()
        var keyWindow: SelectionOverlayWindow?
        let mouseScreen = ScreenGeometry.screen(containing: NSEvent.mouseLocation)

        for screen in NSScreen.screens {
            let window = SelectionOverlayWindow(contentRect: screen.frame,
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

            let view = SelectionOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size),
                                            session: session,
                                            screen: screen)
            window.contentView = view
            windows.append(window)
            if screen == mouseScreen || (mouseScreen == nil && keyWindow == nil) {
                keyWindow = window
            }
            window.orderFrontRegardless()
        }

        if let keyWindow {
            keyWindow.makeKeyAndOrderFront(nil)
            if let view = keyWindow.contentView {
                keyWindow.makeFirstResponder(view)
            }
        } else if let first = windows.first {
            first.makeKeyAndOrderFront(nil)
            if let view = first.contentView {
                first.makeFirstResponder(view)
            }
        }

        // 初始鼠标位置刷新一次（取色放大镜）
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            self.session?.mouseMoved(at: NSEvent.mouseLocation)
        }

        // 后台抓取各屏静态快照，供区域截图时的取色放大镜实时采样（排除本 App 遮罩窗口）
        Task { @MainActor [weak self, weak session] in
            guard let snapshots = try? await CaptureEngine.shared.captureDisplaySnapshots() else { return }
            var buffers: [CGDirectDisplayID: ScreenPixelBuffer] = [:]
            for screen in NSScreen.screens {
                let id = ScreenGeometry.displayID(of: screen)
                if let image = snapshots[id], let buffer = ScreenPixelBuffer(image: image, screenFrame: screen.frame) {
                    buffers[id] = buffer
                }
            }
            guard let self, self.isActive, let session, self.session === session else { return }
            session.colorBuffers = buffers
            self.refresh()
        }
    }

    // MARK: - 会话回调

    func finish(_ result: SelectionResult) {
        guard isActive else { return }
        let callback = completion
        cleanup()
        callback?(result)
    }

    func cancel() {
        guard isActive else { return }
        let callback = cancelHandler
        cleanup()
        callback?()
    }

    private func cleanup() {
        InlineTooltipPresenter.shared.hide()
        isActive = false
        completion = nil
        cancelHandler = nil
        cleanupOCRResources()
        inlineErrorHandler = nil
        scrollHandler = nil
        inlineAnnotationEnabled = false
        storeSubscription?.cancel()
        storeSubscription = nil
        session?.onChange = nil
        session = nil
        hudPanel?.orderOut(nil)
        hudPanel = nil
        toolbarPanel?.orderOut(nil)
        toolbarPanel = nil
        controlPanel?.orderOut(nil)
        controlPanel = nil
        destroyWindows()
    }

    private func destroyWindows() {
        for w in windows {
            w.orderOut(nil)
            w.contentView = nil
        }
        windows.removeAll()
    }

    // MARK: - 刷新

    private func refresh() {
        for w in windows {
            w.contentView?.needsDisplay = true
        }
        guard let session else { return }
        switch session.phase {
        case .selecting:
            hideInlinePanels()
            updateHUD()
        case .preparingAnnotation:
            hudPanel?.orderOut(nil)
            hideInlinePanels()
        case .annotating:
            hudPanel?.orderOut(nil)
            updateInlinePanels()
        case .scrollCapturing:
            hudPanel?.orderOut(nil)
            hideInlinePanels()
        }
        for w in windows {
            (w.contentView as? SelectionOverlayView)?.syncInlineTextEditor(session: session)
        }
    }

    private func updateHUD() {
        guard let session, session.isAdjusting, let rect = session.selectionRect else {
            hudPanel?.orderOut(nil)
            return
        }
        let panel = ensureHUDPanel(session: session)
        positionHUD(panel, relativeTo: rect)
        panel.orderFrontRegardless()
    }

    private func ensureHUDPanel(session: SelectionSession) -> SelectionHUDPanel {
        if let hudPanel { return hudPanel }
        let panel = SelectionHUDPanel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 100),
                                      styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered,
                                      defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = NSWindow.Level(rawValue: overlayLevel.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.onReturn = { [weak session] in session?.confirm() }
        panel.onEscape = { [weak session] in session?.cancel() }

        let hosting = NSHostingView(rootView: SelectionHUDView(session: session))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting
        panel.setContentSize(size)
        hudPanel = panel
        return panel
    }

    // MARK: - 选区内直接标注（Inline Annotation）

    /// 在保持选区遮罩不关闭的情况下捕获选区画面，随后在选区内直接进入标注模式
    func beginInlineAnnotation(_ result: SelectionResult) {
        guard let session else { return }
        session.prepareForInlineCapture(rect: result.rect)
        guard let rect = session.selectionRect else { return }
        let mode = result.mode
        let windowID = result.windowID
        Task { @MainActor [weak self] in
            do {
                let frame: CaptureEngine.CapturedFrame
                if mode == .window, let windowID {
                    do {
                        frame = try await CaptureEngine.shared.captureWindow(windowID: windowID)
                    } catch {
                        frame = try await CaptureEngine.shared.captureRegion(rect, excludeOwnWindows: true)
                    }
                } else {
                    frame = try await CaptureEngine.shared.captureRegion(rect, excludeOwnWindows: true)
                }
                guard let self, self.isActive, self.session === session else { return }
                let store = AnnotationStore(baseImage: frame.image, imageScale: frame.scale, settings: AppSettings.shared)
                self.setupInlineAnnotation(store: store, session: session)
            } catch {
                guard let self, self.isActive, self.session === session else { return }
                let handler = self.inlineErrorHandler
                self.cancelHandler = nil
                self.cleanup()
                handler?(error)
            }
        }
    }

    private func setupInlineAnnotation(store: AnnotationStore, session: SelectionSession) {
        session.inlineOnCopy = { [weak self] in self?.inlineCopy() }
        session.inlineOnSave = { [weak self] in self?.inlineSave() }
        session.inlineOnPin = { [weak self] in self?.inlinePin() }
        storeSubscription = store.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.refresh()
            }
        }
        session.enterAnnotationMode(store: store)
    }

    /// 内联标注状态下拖动调整了选区：重新捕获新区域，并把已有标注按屏幕坐标映射到新底图
    func recaptureInlineSelection(oldRect: NSRect, newRect: NSRect, oldPixelSize: CGSize) {
        guard let session, session.annotationStore != nil else { return }
        session.isRecapturingInline = true
        session.notifyChange()

        let old = oldRect.standardized
        let new = newRect.standardized
        let oldW = max(oldPixelSize.width, 1)
        let oldH = max(oldPixelSize.height, 1)
        let oldScaleX = oldW / max(old.width, 0.001)
        let oldScaleY = oldH / max(old.height, 0.001)

        Task { @MainActor [weak self] in
            do {
                let frame = try await CaptureEngine.shared.captureRegion(newRect, excludeOwnWindows: true)
                guard let self, self.isActive, let sess = self.session, let st = sess.annotationStore else { return }
                let newW = CGFloat(frame.image.width)
                let newH = CGFloat(frame.image.height)
                let newScaleX = newW / max(new.width, 0.001)
                let newScaleY = newH / max(new.height, 0.001)

                func mapPoint(_ p: CGPoint) -> CGPoint {
                    // 旧图像像素 → AppKit 全局点 → 新图像像素
                    let gx = old.minX + p.x / oldScaleX
                    let gy = old.maxY - p.y / oldScaleY
                    let nx = (gx - new.minX) * newScaleX
                    let ny = (new.maxY - gy) * newScaleY
                    return CGPoint(x: nx, y: ny)
                }

                st.replaceBaseImage(frame.image, imageScale: frame.scale) { ann in
                    switch ann.kind {
                    case .line, .arrow:
                        let a = mapPoint(ann.start)
                        let b = mapPoint(ann.end)
                        ann.start = a
                        ann.end = b
                    case .pen:
                        ann.points = ann.points.map(mapPoint)
                    case .mosaic:
                        if !ann.points.isEmpty {
                            ann.points = ann.points.map(mapPoint)
                        }
                        let a = mapPoint(ann.rect.origin)
                        let b = mapPoint(CGPoint(x: ann.rect.maxX, y: ann.rect.maxY))
                        ann.rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                          width: abs(b.x - a.x), height: abs(b.y - a.y))
                    default:
                        let a = mapPoint(ann.rect.origin)
                        let b = mapPoint(CGPoint(x: ann.rect.maxX, y: ann.rect.maxY))
                        ann.rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                          width: abs(b.x - a.x), height: abs(b.y - a.y))
                    }
                }
                sess.finishInlineRecapture(newRect: newRect)
            } catch {
                if let self, self.isActive, let sess = self.session {
                    sess.failInlineRecapture(revertTo: oldRect)
                }
                ToastPresenter.shared.show("重新捕获失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)", duration: 3.0)
            }
        }
    }

    private func inlineCopy() {
        InlineTooltipPresenter.shared.hide()
        guard let store = session?.annotationStore else { return }
        let image = store.renderAnnotatedImage()
        let hadAnnotations = !store.annotations.isEmpty
        ImageExporter.copyToPasteboard(image)
        PinController.shared.rememberCopiedImage(image, imageScale: store.imageScale)
        cleanup()
        let pinKey = AppSettings.shared.hotkey(for: .pin).display
        ToastPresenter.shared.show(hadAnnotations ? "已复制带标注图片到剪贴板，按 \(pinKey) 可钉上屏" : "已复制原图到剪贴板，按 \(pinKey) 可钉上屏")
    }

    /// 全局「钉图」快捷键在选区内标注状态下按下时调用
    @discardableResult
    func pinCurrentInlineImageIfPossible() -> Bool {
        guard isActive, let session, session.phase == .annotating, session.annotationStore != nil else { return false }
        inlinePin()
        return true
    }

    private func inlineSave() {
        InlineTooltipPresenter.shared.hide()
        guard let store = session?.annotationStore else { return }
        do {
            let url = try store.saveAnnotated()
            cleanup()
            ToastPresenter.shared.show("已保存：\(url.lastPathComponent)")
        } catch {
            ToastPresenter.shared.show("保存失败：\(error.localizedDescription)", duration: 3.0)
        }
    }

    private func inlinePin() {
        InlineTooltipPresenter.shared.hide()
        guard let session, let store = session.annotationStore else { return }
        let image = store.renderAnnotatedImage()
        let screen = session.selectionRect.flatMap { ScreenGeometry.dominantScreen(for: $0) }
        cleanup()
        PinController.shared.pin(image: image, imageScale: store.imageScale, screen: screen)
        ToastPresenter.shared.show("已钉在屏幕上")
    }

    private func configureInlinePanel(_ panel: SelectionHUDPanel) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = NSWindow.Level(rawValue: overlayLevel.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
    }

    private func updateInlinePanels() {
        guard let session, let store = session.annotationStore, !session.isTextExtractionActive else {
            hideInlinePanels()
            return
        }
        if toolbarPanel == nil || controlPanel == nil {
            createInlinePanels(session: session, store: store)
        }
        layoutInlinePanels(session: session)
        if let toolbarPanel, !toolbarPanel.isVisible { toolbarPanel.orderFrontRegardless() }
        if let controlPanel, !controlPanel.isVisible { controlPanel.orderFrontRegardless() }
    }

    private func layoutInlinePanels(session: SelectionSession) {
        guard let rect = session.selectionRect,
              let toolbar = toolbarPanel, let control = controlPanel else { return }
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? ScreenGeometry.primaryScreen ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? ScreenGeometry.screensUnion
        let margin: CGFloat = 10
        let tSize = toolbar.frame.size
        let cSize = control.frame.size
        let rectArea = max(rect.width * rect.height, 1)

        func overlapArea(_ a: NSRect, _ b: NSRect) -> CGFloat {
            let i = a.intersection(b)
            return i.isNull ? 0 : i.width * i.height
        }
        func clampX(_ originX: CGFloat, width: CGFloat) -> CGFloat {
            min(max(originX, visible.minX + 6), visible.maxX - width - 6)
        }
        func isValid(_ origin: NSPoint, size: CGSize) -> Bool {
            origin.x >= visible.minX + 4 && origin.y >= visible.minY + 4 &&
            origin.x + size.width <= visible.maxX - 4 && origin.y + size.height <= visible.maxY - 4
        }

        struct Candidate {
            let origin: NSPoint
            let penalty: CGFloat
        }

        var toolbarCandidates: [Candidate] = []
        // 工具栏：优先选区上方，其次下方，不够放时贴选区/屏幕内侧
        let aboveToolbar = NSPoint(x: clampX(rect.midX - tSize.width / 2, width: tSize.width), y: rect.maxY + margin)
        if isValid(aboveToolbar, size: tSize) { toolbarCandidates.append(Candidate(origin: aboveToolbar, penalty: 0)) }
        let belowToolbar = NSPoint(x: clampX(rect.midX - tSize.width / 2, width: tSize.width), y: rect.minY - margin - tSize.height)
        if isValid(belowToolbar, size: tSize) { toolbarCandidates.append(Candidate(origin: belowToolbar, penalty: 1)) }
        let insideTopToolbar = NSPoint(x: clampX(rect.midX - tSize.width / 2, width: tSize.width), y: min(rect.maxY - tSize.height - 8, visible.maxY - tSize.height - 6))
        if isValid(insideTopToolbar, size: tSize) { toolbarCandidates.append(Candidate(origin: insideTopToolbar, penalty: 8)) }
        let insideBottomToolbar = NSPoint(x: clampX(rect.midX - tSize.width / 2, width: tSize.width), y: max(rect.minY + 8, visible.minY + 6))
        if isValid(insideBottomToolbar, size: tSize) { toolbarCandidates.append(Candidate(origin: insideBottomToolbar, penalty: 9)) }

        var controlCandidates: [Candidate] = []
        // 控制条：优先选区下方，其次上方，不够放时贴选区/屏幕底部
        let belowControl = NSPoint(x: clampX(rect.midX - cSize.width / 2, width: cSize.width), y: rect.minY - margin - cSize.height)
        if isValid(belowControl, size: cSize) { controlCandidates.append(Candidate(origin: belowControl, penalty: 0)) }
        let aboveControl = NSPoint(x: clampX(rect.midX - cSize.width / 2, width: cSize.width), y: rect.maxY + margin)
        if isValid(aboveControl, size: cSize) { controlCandidates.append(Candidate(origin: aboveControl, penalty: 1)) }
        let screenBottom = NSPoint(x: clampX(rect.midX - cSize.width / 2, width: cSize.width), y: visible.minY + 12)
        if isValid(screenBottom, size: cSize) { controlCandidates.append(Candidate(origin: screenBottom, penalty: 4)) }
        let insideBottomControl = NSPoint(x: clampX(rect.midX - cSize.width / 2, width: cSize.width), y: max(rect.minY + 8, visible.minY + 8))
        if isValid(insideBottomControl, size: cSize) { controlCandidates.append(Candidate(origin: insideBottomControl, penalty: 6)) }
        let insideTopControl = NSPoint(x: clampX(rect.midX - cSize.width / 2, width: cSize.width), y: min(rect.maxY - cSize.height - 8, visible.maxY - cSize.height - 8))
        if isValid(insideTopControl, size: cSize) { controlCandidates.append(Candidate(origin: insideTopControl, penalty: 7)) }

        guard !toolbarCandidates.isEmpty, !controlCandidates.isEmpty else { return }

        var bestToolbar = toolbarCandidates[0]
        var bestControl = controlCandidates[0]
        var bestScore = CGFloat.greatestFiniteMagnitude
        for tc in toolbarCandidates {
            let tFrame = NSRect(origin: tc.origin, size: tSize)
            for cc in controlCandidates {
                let cFrame = NSRect(origin: cc.origin, size: cSize)
                let overlapPanels = overlapArea(tFrame, cFrame)
                let overlapSel = (overlapArea(tFrame, rect) + overlapArea(cFrame, rect)) / rectArea
                var score = tc.penalty + cc.penalty + overlapSel * 20
                if overlapPanels > 0.5 { score += 1000 + overlapPanels / 100 }
                if score < bestScore {
                    bestScore = score
                    bestToolbar = tc
                    bestControl = cc
                }
            }
        }
        if toolbar.frame.origin != bestToolbar.origin {
            toolbar.setFrameOrigin(bestToolbar.origin)
        }
        if control.frame.origin != bestControl.origin {
            control.setFrameOrigin(bestControl.origin)
        }
    }

    private func createInlinePanels(session: SelectionSession, store: AnnotationStore) {
        guard session.selectionRect != nil else { return }

        let toolbar = SelectionHUDPanel(contentRect: NSRect(x: 0, y: 0, width: 46, height: 520),
                                        styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        configureInlinePanel(toolbar)
        let toolbarHost = NSHostingView(rootView: InlineToolbarView(
            store: store,
            onOpenImageWatermark: { [weak self] in self?.chooseInlineImageWatermark() },
            onStartScroll: { [weak self] in self?.inlineStartScrollCapture() },
            onExtractText: { [weak self] in self?.inlineExtractText() }
        ))
        toolbarHost.layoutSubtreeIfNeeded()
        let tsize = toolbarHost.fittingSize
        toolbarHost.frame = NSRect(origin: .zero, size: tsize)
        toolbar.contentView = toolbarHost
        toolbar.setContentSize(tsize)

        let control = SelectionHUDPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 100),
                                        styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        configureInlinePanel(control)
        let controlHost = NSHostingView(rootView: InlineControlBarView(
            store: store,
            onPin: { [weak self] in self?.inlinePin() },
            onCopy: { [weak self] in self?.inlineCopy() },
            onSave: { [weak self] in self?.inlineSave() },
            onCancel: { [weak self] in self?.cancel() }
        ))
        controlHost.layoutSubtreeIfNeeded()
        let csize = controlHost.fittingSize
        controlHost.frame = NSRect(origin: .zero, size: csize)
        control.contentView = controlHost
        control.setContentSize(csize)

        self.toolbarPanel = toolbar
        self.controlPanel = control
    }

    private func inlineExtractText() {
        InlineTooltipPresenter.shared.hide()
        guard let session, let store = session.annotationStore, session.phase == .annotating else { return }
        guard !session.isTextExtractionActive, !session.textExtractionLoading else { return }
        guard ImageAnalyzer.isSupported else {
            OCRResultPanelController.shared.extractText(from: store.baseImage)
            return
        }
        guard let rect = session.selectionRect,
              let screen = ScreenGeometry.dominantScreen(for: rect),
              let hostWindow = windows.first(where: { $0.frame == screen.frame }),
              let hostView = hostWindow.contentView as? SelectionOverlayView else {
            OCRResultPanelController.shared.extractText(from: store.baseImage)
            return
        }
        // 跨屏选区或超出单屏时降级为文本结果面板（Live Text 覆盖层要求整张图落在单屏内）
        let inter = rect.intersection(screen.frame)
        let interArea = inter.isNull ? 0 : inter.width * inter.height
        let rectArea = max(rect.width * rect.height, 1)
        if interArea < rectArea * 0.995 {
            OCRResultPanelController.shared.extractText(from: store.baseImage)
            return
        }
        if store.editingTextID != nil { store.finishTextEditing() }
        session.textExtractionLoading = true
        session.notifyChange()
        let baseImage = store.baseImage
        Task { @MainActor [weak self, weak session, weak hostView] in
            guard let self else { return }
            do {
                let analyzer = ImageAnalyzer()
                var config = ImageAnalyzer.Configuration(.text)
                config.locales = ["zh-Hans", "zh-Hant", "en-US"]
                let analysis = try await analyzer.analyze(baseImage, orientation: .up, configuration: config)
                guard self.isActive, let session, self.session === session, let hostView else { return }
                session.textExtractionLoading = false
                self.presentInlineTextExtraction(analysis: analysis, hostView: hostView, session: session)
            } catch {
                if let session {
                    session.textExtractionLoading = false
                    session.notifyChange()
                }
                ToastPresenter.shared.show("文字识别失败：\(error.localizedDescription)", duration: 3.0)
            }
        }
    }

    private func presentInlineTextExtraction(analysis: ImageAnalysis,
                                             hostView: SelectionOverlayView,
                                             session: SelectionSession) {
        guard let rect = session.selectionRect,
              let store = session.annotationStore,
              let screen = ScreenGeometry.dominantScreen(for: rect) else { return }
        if store.selectedID != nil { store.select(nil) }
        session.isTextExtractionActive = true
        session.notifyChange()

        let local = CGRect(x: rect.minX - screen.frame.minX,
                           y: screen.frame.maxY - rect.maxY,
                           width: rect.width,
                           height: rect.height)
        let delegate = ContentsRectOverlayDelegate()
        let overlay = ImageAnalysisOverlayView(delegate)
        overlay.frame = local
        hostView.addSubview(overlay)
        overlay.analysis = analysis
        overlay.preferredInteractionTypes = [.textSelection]
        overlay.selectableItemsHighlighted = true
        overlay.setContentsRectNeedsUpdate()
        hostView.window?.makeFirstResponder(overlay)
        AppActivation.bringToFront()

        ocrOverlay = overlay
        ocrDelegate = delegate
        ocrAnalysis = analysis
        ocrTranscript = analysis.transcript
        hideInlinePanels()
        presentOCRBar(transcript: analysis.transcript, rect: rect, screen: screen)

        ocrKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let session = self.session, session.isTextExtractionActive else { return event }
            if event.keyCode == 53 {
                self.exitTextExtraction()
                return nil
            }
            if event.modifierFlags.contains(.command), event.keyCode == 8 {
                let selected = self.ocrOverlay?.selectedText ?? ""
                let text = selected.isEmpty ? self.ocrTranscript : selected
                if !text.isEmpty {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                    ToastPresenter.shared.show(selected.isEmpty ? "已复制全部文字（\(text.count) 字）" : "已复制选中文字（\(text.count) 字）")
                }
                return nil
            }
            return event
        }
    }

    private func presentOCRBar(transcript: String, rect: NSRect, screen: NSScreen) {
        let hosting = NSHostingView(rootView: InlineOCRBarView(
            charCount: transcript.count,
            onCopyAll: { [weak self] in self?.copyAllOCRText() },
            onExit: { [weak self] in self?.exitTextExtraction() }
        ))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        let panel = SelectionHUDPanel(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered,
                                      defer: false)
        configureInlinePanel(panel)
        panel.contentView = hosting
        panel.setContentSize(size)

        let visible = screen.visibleFrame
        let margin: CGFloat = 10
        let x = min(max(rect.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        let below = rect.minY - margin - size.height
        let above = rect.maxY + margin
        let y: CGFloat
        if below >= visible.minY + 4 {
            y = below
        } else if above + size.height <= visible.maxY - 4 {
            y = above
        } else {
            y = visible.minY + 12
        }
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.orderFrontRegardless()
        ocrPanel = panel
    }

    private func copyAllOCRText() {
        let text = ocrTranscript
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        ToastPresenter.shared.show("已复制全部文字（\(text.count) 字）")
    }

    private func exitTextExtraction() {
        guard let session, session.isTextExtractionActive || session.textExtractionLoading else { return }
        cleanupOCRResources()
        session.isTextExtractionActive = false
        session.textExtractionLoading = false
        session.notifyChange()
        focusOverlayHost(for: session)
    }

    private func cleanupOCRResources() {
        if let monitor = ocrKeyMonitor {
            NSEvent.removeMonitor(monitor)
            ocrKeyMonitor = nil
        }
        ocrOverlay?.removeFromSuperview()
        ocrOverlay = nil
        ocrDelegate = nil
        ocrAnalysis = nil
        ocrTranscript = ""
        ocrPanel?.orderOut(nil)
        ocrPanel?.contentView = nil
        ocrPanel = nil
    }

    private func inlineStartScrollCapture() {
        InlineTooltipPresenter.shared.hide()
        guard let session, session.phase == .annotating,
              let rect = session.selectionRect, session.annotationStore != nil else { return }
        let scale = ScreenGeometry.dominantScreen(for: rect)?.backingScaleFactor ?? session.pixelScale
        let handler = scrollHandler
        // 保留遮罩窗口与选区框（滚动期间作为视口指示），只移除标注面板与标注状态
        storeSubscription?.cancel()
        storeSubscription = nil
        toolbarPanel?.orderOut(nil)
        toolbarPanel?.contentView = nil
        toolbarPanel = nil
        controlPanel?.orderOut(nil)
        controlPanel?.contentView = nil
        controlPanel = nil
        session.enterScrollMode()
        // 滚动截图期间遮罩仅作视口框显示，必须忽略鼠标事件，否则滚轮/点击会被遮罩拦截、无法落到目标窗口
        for w in windows {
            w.ignoresMouseEvents = true
        }
        handler?(rect, scale)
    }

    /// 滚动长截图结束/取消后关闭选区遮罩
    func endScrollOverlay() {
        guard isActive else { return }
        cleanup()
    }

    private func returnToSelectionAdjustment() {
        guard let session, session.phase == .annotating else { return }
        storeSubscription?.cancel()
        storeSubscription = nil
        toolbarPanel?.orderOut(nil)
        toolbarPanel?.contentView = nil
        toolbarPanel = nil
        controlPanel?.orderOut(nil)
        controlPanel?.contentView = nil
        controlPanel = nil
        session.returnToAdjustment()
        focusOverlayHost(for: session)
    }

    private func hideInlinePanels() {
        InlineTooltipPresenter.shared.hide()
        if let toolbarPanel, toolbarPanel.isVisible { toolbarPanel.orderOut(nil) }
        if let controlPanel, controlPanel.isVisible { controlPanel.orderOut(nil) }
    }

    private func chooseInlineImageWatermark() {
        guard let session, let store = session.annotationStore else { return }
        // 临时收起遮罩/面板，避免高等级窗口盖住系统文件选择面板
        let allWindows = windows
        allWindows.forEach { $0.orderOut(nil) }
        hideInlinePanels()
        AppActivation.bringToFront()

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "选择一张图片作为图片水印"
        panel.prompt = "添加水印"
        let response = panel.runModal()

        // 恢复遮罩与面板
        allWindows.forEach { $0.orderFrontRegardless() }
        if let toolbarPanel { toolbarPanel.orderFrontRegardless() }
        if let controlPanel { controlPanel.orderFrontRegardless() }
        focusOverlayHost(for: session)

        if response == .OK, let url = panel.url {
            if let data = try? Data(contentsOf: url) {
                if !store.addImageWatermark(data: data) {
                    ToastPresenter.shared.show("无法读取所选图片", duration: 2.6)
                }
            } else {
                ToastPresenter.shared.show("读取图片失败", duration: 2.6)
            }
        }
    }

    private func focusOverlayHost(for session: SelectionSession) {
        guard let rect = session.selectionRect,
              let screen = ScreenGeometry.dominantScreen(for: rect) else { return }
        if let window = windows.first(where: { $0.frame == screen.frame }) {
            window.makeKeyAndOrderFront(nil)
            if let view = window.contentView {
                window.makeFirstResponder(view)
            }
        }
    }

    private func positionHUD(_ panel: NSPanel, relativeTo rect: NSRect) {
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? ScreenGeometry.primaryScreen ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let margin: CGFloat = 10
        let x = min(max(rect.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        let belowY = rect.minY - margin - size.height
        let aboveY = rect.maxY + margin
        let y: CGFloat
        if belowY >= visible.minY + 4 {
            y = belowY
        } else if aboveY + size.height <= visible.maxY - 4 {
            y = aboveY
        } else {
            y = max(visible.minY + 4, min(rect.minY + margin, visible.maxY - size.height - 4))
        }
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}


// MARK: - 图上文字识别控制条

private struct InlineOCRBarView: View {
    let charCount: Int
    let onCopyAll: () -> Void
    let onExit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.viewfinder")
                .foregroundStyle(Color.accentColor)
            Text("划选图上文字，右键或 ⌘C 复制 · Esc 退出识别")
                .font(.system(size: 12))
                .lineLimit(1)
            if charCount > 0 {
                Text("\(charCount) 字")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button {
                onCopyAll()
            } label: {
                Text("复制全部")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(charCount == 0)
            .help("复制全部识别文字")

            Button {
                onExit()
            } label: {
                Text("退出识别")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("退出文字识别（Esc）")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 500)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
    }
}
