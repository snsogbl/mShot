//
//  SelectionSession.swift
//  职责：区域 / 窗口 / 元素 / 滚动画布选区交互的单一状态源。
//  管理：鼠标拖拽创建、移动、手柄缩放、窗口/元素吸附、比例锁定、
//        方向键单像素微调、宽高/坐标数值输入（像素）、回车确认 / Esc 取消。
//  坐标约定：除特别说明外，几何数据使用 AppKit 全局坐标（左下原点，单位 pt）。
//

import AppKit
import Combine
import CoreGraphics
import Foundation
import QuartzCore

enum CaptureMode {
    case region
    case window
    case element
    case scroll
    case record
    case liveWindow

    var hintText: String {
        switch self {
        case .region: return "拖拽框选，松手即可标注；悬浮高亮窗口/元素可点击直接选中 · C 复制颜色 · ↑ 切换格式 · P 切换坐标 · Esc 取消"
        case .scroll: return "拖拽框选滚动视口，松手即可开始；或点击高亮窗口/元素 · Esc 取消"
        case .window: return "移动鼠标高亮窗口，点击即截 · Esc 取消"
        case .element: return "移动鼠标高亮界面元素，点击即截 · Esc 取消"
        case .record: return "拖拽框选录制区域，松手开始配置 · 按 F 全屏录制当前显示器（含菜单栏与 Dock）· Esc 取消"
        case .liveWindow: return "在目标窗口内拖拽框选要实时显示的区域 · 小窗将绑定该窗口 · Esc 取消"
        }
    }
}

struct SelectionResult {
    let mode: CaptureMode
    /// AppKit 全局坐标
    let rect: NSRect
    let pixelScale: CGFloat
    let windowID: CGWindowID?
    /// 截图选区冻结画面按所选区域裁切后的结果；录制/滚动长截图不使用
    let frozenFrame: CaptureEngine.CapturedFrame?

    init(mode: CaptureMode,
         rect: NSRect,
         pixelScale: CGFloat,
         windowID: CGWindowID?,
         frozenFrame: CaptureEngine.CapturedFrame? = nil) {
        self.mode = mode
        self.rect = rect
        self.pixelScale = pixelScale
        self.windowID = windowID
        self.frozenFrame = frozenFrame
    }
}

enum AspectPreset: String, CaseIterable, Identifiable {
    case free
    case square
    case fourThree
    case sixteenNine
    case fullScreen
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .free: return "自由"
        case .square: return "1:1"
        case .fourThree: return "4:3"
        case .sixteenNine: return "16:9"
        case .fullScreen: return "全屏"
        case .custom: return "自定义"
        }
    }

    var ratio: CGFloat? {
        switch self {
        case .free: return nil
        case .square: return 1
        case .fourThree: return 4.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        case .fullScreen: return nil
        case .custom: return nil
        }
    }
}

struct PixelSelection: Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
}

/// 选区阶段：选择中 → 准备捕获（框选后短暂等待）→ 在选区内直接标注
enum SelectionPhase {
    case selecting
    case preparingAnnotation
    case annotating
    case scrollCapturing
}

@MainActor
final class SelectionSession: ObservableObject {
    @Published var mode: CaptureMode
    weak var controller: SelectionOverlayController?

    // MARK: SwiftUI 观察状态（HUD）
    @Published var selectionRect: NSRect?
    @Published private(set) var aspectPreset: AspectPreset = .free
    @Published private(set) var customRatioText: String = "3:2"
    @Published private(set) var isAdjusting: Bool = false
    @Published private(set) var phase: SelectionPhase = .selecting

    // MARK: 选区内直接标注状态
    var annotationStore: AnnotationStore?
    var inlineDraft: Annotation?
    var inlineOnCopy: (() -> Void)?
    var inlineOnSave: (() -> Void)?
    var inlineOnPin: (() -> Void)?
    private enum InlineDragState {
        case none
        case drawing(draft: Annotation, start: CGPoint)
        case moving(id: UUID, initial: Annotation, startPoint: CGPoint)
        case resizing(id: UUID, initial: Annotation, handle: EditHandle, startPoint: CGPoint)
    }
    private var inlineDragState: InlineDragState = .none
    /// 记录序号工具刚通过单击创建的标记，用于双击确认截图时撤销这次临时创建
    private var lastInlineNumberCreation: (id: UUID, time: CFTimeInterval, point: CGPoint)?
    private enum InlineSelectionDrag {
        case none
        case moving(initialRect: NSRect, startMouse: CGPoint)
        case resizing(initialRect: NSRect, handle: ResizeHandle)
    }
    private var inlineSelectionDrag: InlineSelectionDrag = .none
    var isRecapturingInline: Bool = false
    /// 图上文字识别（Live Text 覆盖层）状态
    var isTextExtractionActive: Bool = false
    var textExtractionLoading: Bool = false
    /// 当前 annotationStore 中底图/标注坐标所对应的 AppKit 全局选区（拖拽调整选区期间保持为旧选区，用于屏幕锚定绘制标注）
    var annotationBaseRect: NSRect?
    // MARK: 区域截图时的实时取色放大镜
    var colorBuffers: [CGDirectDisplayID: ScreenPixelBuffer] = [:]
    /// 截图模式进入选区前冻结的整屏快照（按 displayID 索引）；录制选区保持空 = 实时画面
    var frozenScreenImages: [CGDirectDisplayID: CGImage] = [:]
    var colorFormat: ColorFormat = .hex
    var colorUseGlobalCoords: Bool = true

    /// 正在拖拽/捕获调整选区时，挖空区域只透出冻结遮罩底图，暂不绘制旧标注底图
    var isInlineSelectionAdjusting: Bool {
        if isRecapturingInline { return true }
        if case .none = inlineSelectionDrag { return false }
        return true
    }

    // MARK: 非观察状态（高频刷新，直接通知遮罩重绘）
    var hoverCandidate: HighlightCandidate?
    var accessibilityUnavailable: Bool = false
    var isDragging: Bool = false
    var pixelScale: CGFloat = 2
    var onChange: (() -> Void)?

    private enum DragOperation {
        case none
        case create
        case move
        case resize(ResizeHandle)
    }

    private var dragOperation: DragOperation = .none
    private var creationStart: CGPoint = .zero
    private var initialRect: NSRect = .zero
    private var initialMouse: CGPoint = .zero
    private var lastHoverTime: CFTimeInterval = 0
    private var pickingColor = false
    private var liveTargetWindow: HighlightCandidate?

    var pickingColorLocked: Bool { pickingColor }

    init(mode: CaptureMode) {
        self.mode = mode
        self.pixelScale = NSScreen.main?.backingScaleFactor ?? 2
        self.colorFormat = AppSettings.shared.colorCopyFormat
    }

    func notifyChange() {
        onChange?()
    }

    // MARK: - 比例

    var currentAspectRatio: CGFloat? {
        switch aspectPreset {
        case .custom:
            return parseRatio(customRatioText)
        default:
            return aspectPreset.ratio
        }
    }

    private func parseRatio(_ text: String) -> CGFloat? {
        let parts = text.split(whereSeparator: { $0 == ":" || $0 == "/" || $0 == "：" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 0, h > 0 else { return nil }
        return CGFloat(w / h)
    }

    func selectAspectPreset(_ preset: AspectPreset) {
        if preset == .fullScreen {
            guard let rect = selectionRect else { return }
            guard let screen = ScreenGeometry.dominantScreen(for: rect) ?? NSScreen.main ?? NSScreen.screens.first else { return }
            applyFullScreenSelection(screen)
            return
        }
        aspectPreset = preset
        applyAspectToSelection()
        notifyChange()
    }

    func updateCustomRatio(text: String) {
        customRatioText = text
        aspectPreset = .custom
        applyAspectToSelection()
        notifyChange()
    }

    /// 把当前选区调整为锁定比例（保持左上角与宽度，超出屏幕时回缩）
    private func applyAspectToSelection() {
        guard let ratio = currentAspectRatio, ratio > 0, var rect = selectionRect else { return }
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? NSScreen.main
        guard let screen else { return }
        let scale = screen.backingScaleFactor
        let frame = screen.frame
        var px = pixelValues(for: rect, on: screen)
        let maxW = max(1, Int(round(frame.width * scale)) - px.x)
        let maxH = max(1, Int(round(frame.height * scale)) - px.y)
        var h = max(1, Int((CGFloat(px.width) / ratio).rounded()))
        if h > maxH {
            h = maxH
            px.width = max(1, min(maxW, Int((CGFloat(h) * ratio).rounded())))
        }
        if px.width > maxW {
            px.width = maxW
            h = max(1, min(maxH, Int((CGFloat(px.width) / ratio).rounded())))
        }
        px.height = h
        rect = rectFromPixelValues(px, on: screen)
        selectionRect = rect
        pixelScale = scale
    }

    // MARK: - 像素换算

    private func pixelValues(for rect: NSRect, on screen: NSScreen) -> PixelSelection {
        let scale = screen.backingScaleFactor
        let frame = screen.frame
        return PixelSelection(
            x: Int(((rect.minX - frame.minX) * scale).rounded()),
            y: Int(((frame.maxY - rect.maxY) * scale).rounded()),
            width: Int((rect.width * scale).rounded()),
            height: Int((rect.height * scale).rounded())
        )
    }

    private func rectFromPixelValues(_ px: PixelSelection, on screen: NSScreen) -> NSRect {
        let scale = screen.backingScaleFactor
        let frame = screen.frame
        return NSRect(x: frame.minX + CGFloat(px.x) / scale,
                      y: frame.maxY - CGFloat(px.y + px.height) / scale,
                      width: CGFloat(px.width) / scale,
                      height: CGFloat(px.height) / scale)
    }

    /// HUD 实时显示的像素坐标/尺寸（相对于选区所在主屏幕左上角）
    func pixelSelection() -> PixelSelection? {
        guard let rect = selectionRect else { return nil }
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? ScreenGeometry.primaryScreen
        guard let screen else { return nil }
        var px = pixelValues(for: rect, on: screen)
        px.width = max(1, px.width)
        px.height = max(1, px.height)
        return px
    }

    /// 把选区对齐到主屏幕像素网格（保证截图尺寸精确、无半像素偏移）
    /// 注意：不把选区限制在单一屏幕内，跨屏选区按主导屏幕的像素网格对齐。
    private func alignToPixels() {
        guard let rect = selectionRect else { return }
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? ScreenGeometry.primaryScreen
        guard let screen else { return }
        let scale = screen.backingScaleFactor
        let frame = screen.frame
        let xPx = ((rect.minX - frame.minX) * scale).rounded()
        let topPx = ((frame.maxY - rect.maxY) * scale).rounded()
        let wPx = max(1, (rect.width * scale).rounded())
        let hPx = max(1, (rect.height * scale).rounded())
        let aligned = NSRect(x: frame.minX + xPx / scale,
                             y: frame.maxY - (topPx + hPx) / scale,
                             width: wPx / scale,
                             height: hPx / scale)
        selectionRect = aligned
        pixelScale = scale
    }

    // MARK: - HUD 数值输入

    private func mutatePixels(_ body: (inout PixelSelection, NSScreen) -> Void) {
        guard let rect = selectionRect else { return }
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? ScreenGeometry.primaryScreen
        guard let screen else { return }
        let scale = screen.backingScaleFactor
        var px = pixelValues(for: rect, on: screen)
        let maxW = max(1, Int(round(screen.frame.width * scale)))
        let maxH = max(1, Int(round(screen.frame.height * scale)))
        body(&px, screen)
        px.width = max(1, min(px.width, maxW))
        px.height = max(1, min(px.height, maxH))
        px.x = max(0, min(px.x, maxW - 1))
        px.y = max(0, min(px.y, maxH - 1))
        px.width = min(px.width, maxW - px.x)
        px.height = min(px.height, maxH - px.y)
        selectionRect = rectFromPixelValues(px, on: screen)
        pixelScale = scale
        notifyChange()
    }

    func setPixelX(_ value: Int) {
        mutatePixels { px, _ in px.x = value }
    }

    func setPixelY(_ value: Int) {
        mutatePixels { px, _ in px.y = value }
    }

    func setPixelWidth(_ value: Int) {
        mutatePixels { px, screen in
            let ratio = currentAspectRatio
            px.width = max(1, value)
            if let ratio, ratio > 0 {
                px.height = max(1, Int((CGFloat(px.width) / ratio).rounded()))
            } else {
                let maxW = Int(round(screen.frame.width * screen.backingScaleFactor))
                px.width = min(px.width, max(1, maxW - px.x))
            }
        }
    }

    func setPixelHeight(_ value: Int) {
        mutatePixels { px, screen in
            let ratio = currentAspectRatio
            px.height = max(1, value)
            if let ratio, ratio > 0 {
                px.width = max(1, Int((CGFloat(px.height) * ratio).rounded()))
            } else {
                let maxH = Int(round(screen.frame.height * screen.backingScaleFactor))
                px.height = min(px.height, max(1, maxH - px.y))
            }
        }
    }

    // MARK: - 鼠标事件

    func mouseDown(at p: CGPoint, clickCount: Int) {
        guard !pickingColor, phase == .selecting else { return }

        if mode == .liveWindow {
            guard let target = WindowDetector.shared.windowUnder(appKitPoint: p),
                  target.rect.width >= 8, target.rect.height >= 8 else { return }
            liveTargetWindow = target
            hoverCandidate = target
            isAdjusting = false
            dragOperation = .create
            let start = clampLivePoint(p, to: target.rect)
            creationStart = start
            initialMouse = p
            isDragging = true
            selectionRect = NSRect(origin: start, size: .zero)
            notifyChange()
            return
        }

        if mode == .window || mode == .element {
            updateHover(at: p, force: true)
            if let cand = hoverCandidate, cand.rect.width >= 4, cand.rect.height >= 4 {
                let screen = ScreenGeometry.dominantScreen(for: cand.rect) ?? ScreenGeometry.primaryScreen
                let scale = screen?.backingScaleFactor ?? pixelScale
                let result = SelectionResult(mode: mode,
                                             rect: cand.rect,
                                             pixelScale: scale,
                                             windowID: mode == .window ? cand.windowID : nil,
                                             frozenFrame: frozenFrame(for: cand.rect))
                if controller?.inlineAnnotationEnabled == true {
                    selectionRect = cand.rect
                    isAdjusting = false
                    phase = .preparingAnnotation
                    notifyChange()
                    controller?.beginInlineAnnotation(result)
                } else {
                    controller?.finish(result)
                }
            }
            return
        }

        if isAdjusting, let rect = selectionRect {
            if clickCount >= 2, rect.contains(p) {
                confirm()
                return
            }
            if aspectPreset == .fullScreen {
                aspectPreset = .free
            }
            if let handle = hitHandle(at: p, rect: rect) {
                dragOperation = .resize(handle)
                initialRect = rect
                initialMouse = p
                isDragging = true
                notifyChange()
                return
            }
            if rect.contains(p) {
                dragOperation = .move
                initialRect = rect
                initialMouse = p
                isDragging = true
                notifyChange()
                return
            }
        }

        // 开始新的选区
        isAdjusting = false
        dragOperation = .create
        creationStart = p
        initialMouse = p
        isDragging = true
        selectionRect = NSRect(origin: p, size: .zero)
        notifyChange()
    }

    func mouseDragged(to p: CGPoint) {
        guard !pickingColor, phase == .selecting else { return }
        if mode == .liveWindow {
            guard case .create = dragOperation, let target = liveTargetWindow else { return }
            let current = clampLivePoint(p, to: target.rect)
            selectionRect = rectFromCreation(start: creationStart, current: current)
            notifyChange()
            return
        }
        if mode == .window || mode == .element {
            updateHover(at: p, force: false)
            return
        }
        switch dragOperation {
        case .none:
            break

        case .create:
            // 拖拽过程中持续刷新吸附候选（节流）
            updateHover(at: p, force: false)
            var corner = p
            if AppSettings.shared.enableWindowSnap, let cand = hoverCandidate {
                corner = snappedPoint(p, to: cand.rect)
            }
            selectionRect = rectFromCreation(start: creationStart, current: corner)
            notifyChange()

        case .move:
            let dx = p.x - initialMouse.x
            let dy = p.y - initialMouse.y
            var r = initialRect.offsetBy(dx: dx, dy: dy)
            let union = ScreenGeometry.screensUnion
            if r.minX < union.minX { r.origin.x = union.minX }
            if r.maxX > union.maxX { r.origin.x = union.maxX - r.width }
            if r.minY < union.minY { r.origin.y = union.minY }
            if r.maxY > union.maxY { r.origin.y = union.maxY - r.height }
            selectionRect = r
            notifyChange()

        case .resize(let handle):
            selectionRect = resizedRect(initialRect, handle: handle, to: p)
            notifyChange()
        }
    }

    func mouseUp(at p: CGPoint) {
        guard !pickingColor, phase == .selecting else { return }
        if mode == .liveWindow {
            guard case .create = dragOperation, let target = liveTargetWindow, let rect = selectionRect,
                  rect.width >= 4, rect.height >= 4,
                  target.windowID != nil else {
                dragOperation = .none
                isDragging = false
                selectionRect = nil
                notifyChange()
                return
            }
            dragOperation = .none
            isDragging = false
            alignToPixels()
            var finalRect = selectionRect ?? rect
            finalRect = finalRect.intersection(target.rect)
            guard finalRect.width >= 4, finalRect.height >= 4 else {
                selectionRect = nil
                notifyChange()
                return
            }
            selectionRect = finalRect
            let screen = ScreenGeometry.dominantScreen(for: finalRect) ?? ScreenGeometry.primaryScreen
            let result = SelectionResult(mode: .liveWindow,
                                         rect: finalRect,
                                         pixelScale: screen?.backingScaleFactor ?? pixelScale,
                                         windowID: target.windowID,
                                         frozenFrame: nil)
            controller?.finish(result)
            return
        }
        if mode == .window || mode == .element { return }

        let wasAdjusting = isAdjusting
        switch dragOperation {
        case .create:
            let rect = selectionRect ?? .zero
            if rect.width < 4 || rect.height < 4 {
                // 视为单击：命中高亮的窗口/元素则直接选中其矩形
                if let cand = hoverCandidate, cand.rect.width >= 8, cand.rect.height >= 8 {
                    selectionRect = cand.rect
                    alignToPixels()
                } else {
                    selectionRect = nil
                    isAdjusting = false
                    dragOperation = .none
                    isDragging = false
                    notifyChange()
                    return
                }
            } else {
                alignToPixels()
            }
        case .move, .resize:
            alignToPixels()
        case .none:
            dragOperation = .none
            isDragging = false
            notifyChange()
            return
        }
        dragOperation = .none
        isDragging = false

        // 录制选区：复用截图选区逻辑，松手后停留在可调整状态（拖边缘/手柄缩放、拖内部移动、
        // 方向键微调），点 HUD「开始录制」或按 Enter 才确认进入录制准备
        if mode == .record {
            isAdjusting = true
            notifyChange()
            return
        }

        if wasAdjusting {
            // 可选「调整选区」模式下：保持 HUD，用户继续微调后按 Enter 确认
            isAdjusting = true
            notifyChange()
            return
        }
        // 默认流程：框选松手即直接进入选区内标注（或滚动长截图面板），无需再按锁定
        commitSelectionImmediately()
    }

    private func commitSelectionImmediately() {
        guard let rect = selectionRect, rect.width >= 2, rect.height >= 2 else {
            notifyChange()
            return
        }
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? ScreenGeometry.primaryScreen
        let result = SelectionResult(mode: mode,
                                     rect: rect,
                                     pixelScale: screen?.backingScaleFactor ?? pixelScale,
                                     windowID: nil,
                                     frozenFrame: (mode == .record || mode == .scroll) ? nil : frozenFrame(for: rect))
        if mode != .scroll, mode != .record, controller?.inlineAnnotationEnabled == true {
            phase = .preparingAnnotation
            isAdjusting = false
            notifyChange()
            controller?.beginInlineAnnotation(result)
        } else {
            controller?.finish(result)
        }
    }

    private func rectFromCreation(start: CGPoint, current: CGPoint) -> NSRect {
        if let ratio = currentAspectRatio, ratio > 0 {
            let dx = current.x - start.x
            let dy = current.y - start.y
            let w = max(abs(dx), abs(dy) * ratio)
            let h = w / ratio
            let x = dx >= 0 ? start.x : start.x - w
            let y = dy >= 0 ? start.y : start.y - h
            return NSRect(x: x, y: y, width: w, height: h)
        }
        return NSRect(x: min(start.x, current.x),
                      y: min(start.y, current.y),
                      width: abs(current.x - start.x),
                      height: abs(current.y - start.y))
    }

    private func clampLivePoint(_ p: CGPoint, to rect: NSRect) -> CGPoint {
        CGPoint(x: min(max(p.x, rect.minX), rect.maxX),
                y: min(max(p.y, rect.minY), rect.maxY))
    }

    private func snappedPoint(_ p: CGPoint, to rect: NSRect) -> CGPoint {
        let threshold: CGFloat = 8
        var x = p.x
        var y = p.y
        if abs(p.x - rect.minX) < threshold { x = rect.minX }
        else if abs(p.x - rect.maxX) < threshold { x = rect.maxX }
        if abs(p.y - rect.minY) < threshold { y = rect.minY }
        else if abs(p.y - rect.maxY) < threshold { y = rect.maxY }
        return CGPoint(x: x, y: y)
    }

    // MARK: - 手柄与缩放

    func handlePoints(for rect: NSRect) -> [(ResizeHandle, CGPoint)] {
        let midX = rect.midX
        let midY = rect.midY
        return [
            (.topLeft, CGPoint(x: rect.minX, y: rect.maxY)),
            (.top, CGPoint(x: midX, y: rect.maxY)),
            (.topRight, CGPoint(x: rect.maxX, y: rect.maxY)),
            (.right, CGPoint(x: rect.maxX, y: midY)),
            (.bottomRight, CGPoint(x: rect.maxX, y: rect.minY)),
            (.bottom, CGPoint(x: midX, y: rect.minY)),
            (.bottomLeft, CGPoint(x: rect.minX, y: rect.minY)),
            (.left, CGPoint(x: rect.minX, y: midY))
        ]
    }

    private func hitHandle(at p: CGPoint, rect: NSRect) -> ResizeHandle? {
        let tolerance: CGFloat = 7
        var best: (ResizeHandle, CGFloat)?
        for (handle, pt) in handlePoints(for: rect) {
            let d = hypot(p.x - pt.x, p.y - pt.y)
            if d <= tolerance, d < (best?.1 ?? .greatestFiniteMagnitude) {
                best = (handle, d)
            }
        }
        return best?.0
    }

    private func resizedRect(_ initial: NSRect, handle: ResizeHandle, to p: CGPoint) -> NSRect {
        let minSize: CGFloat = 4
        let ratio = currentAspectRatio

        if let ratio, ratio > 0 {
            switch handle {
            case .topLeft, .topRight, .bottomRight, .bottomLeft:
                // 对角锚点
                let anchor: CGPoint
                let goesLeft: Bool
                let goesDown: Bool // AppKit y 向上：handle 在下侧则向下扩展
                switch handle {
                case .topLeft:
                    anchor = CGPoint(x: initial.maxX, y: initial.minY)
                    goesLeft = true; goesDown = false
                case .topRight:
                    anchor = CGPoint(x: initial.minX, y: initial.minY)
                    goesLeft = false; goesDown = false
                case .bottomRight:
                    anchor = CGPoint(x: initial.minX, y: initial.maxY)
                    goesLeft = false; goesDown = true
                case .bottomLeft:
                    anchor = CGPoint(x: initial.maxX, y: initial.maxY)
                    goesLeft = true; goesDown = true
                default:
                    anchor = .zero; goesLeft = false; goesDown = false
                }
                let rawW = abs(p.x - anchor.x)
                let rawH = abs(p.y - anchor.y)
                let w = max(minSize, max(rawW, rawH * ratio))
                let h = w / ratio
                let x = goesLeft ? anchor.x - w : anchor.x
                let y = goesDown ? anchor.y - h : anchor.y
                return NSRect(x: x, y: y, width: w, height: h)

            case .left:
                let maxX = initial.maxX
                let w = max(minSize, maxX - p.x)
                let h = w / ratio
                return NSRect(x: maxX - w, y: initial.midY - h / 2, width: w, height: h)
            case .right:
                let minX = initial.minX
                let w = max(minSize, p.x - minX)
                let h = w / ratio
                return NSRect(x: minX, y: initial.midY - h / 2, width: w, height: h)
            case .top:
                let minY = initial.minY
                let h = max(minSize, p.y - minY)
                let w = h * ratio
                return NSRect(x: initial.midX - w / 2, y: minY, width: w, height: h)
            case .bottom:
                let maxY = initial.maxY
                let h = max(minSize, maxY - p.y)
                let w = h * ratio
                return NSRect(x: initial.midX - w / 2, y: maxY - h, width: w, height: h)
            }
        }

        // 自由缩放
        var minX = initial.minX
        var maxX = initial.maxX
        var minY = initial.minY
        var maxY = initial.maxY
        switch handle {
        case .topLeft:
            minX = p.x; maxY = p.y
        case .top:
            maxY = p.y
        case .topRight:
            maxX = p.x; maxY = p.y
        case .right:
            maxX = p.x
        case .bottomRight:
            maxX = p.x; minY = p.y
        case .bottom:
            minY = p.y
        case .bottomLeft:
            minX = p.x; minY = p.y
        case .left:
            minX = p.x
        }
        let x = min(minX, maxX)
        let y = min(minY, maxY)
        let w = max(abs(maxX - minX), minSize)
        let h = max(abs(maxY - minY), minSize)
        return NSRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - 悬浮识别

    func mouseMoved(at p: CGPoint) {
        guard !pickingColor, phase == .selecting else { return }
        if isAdjusting { return }
        updateHover(at: p, force: false)
        // 刷新取色放大镜（跟随鼠标）
        notifyChange()
    }

    private func updateHover(at p: CGPoint, force: Bool) {
        let now = CACurrentMediaTime()
        if !force, now - lastHoverTime < 0.045 { return }
        lastHoverTime = now
        let settings = AppSettings.shared
        let axTrusted = PermissionManager.shared.accessibilityGrantedNow
        let win = WindowDetector.shared.windowUnder(appKitPoint: p)
        let elementOn = settings.enableElementRecognition
        let snapOn = settings.enableWindowSnap

        var candidate: HighlightCandidate?
        var axUnavailable = false

        switch mode {
        case .window, .liveWindow:
            candidate = win
        case .element:
            if elementOn && axTrusted {
                candidate = WindowDetector.shared.elementUnder(appKitPoint: p, window: win) ?? win
            } else {
                candidate = win
                if elementOn && !axTrusted { axUnavailable = true }
            }
        case .region, .scroll, .record:
            if elementOn && !axTrusted { axUnavailable = true }
            if elementOn && axTrusted {
                candidate = WindowDetector.shared.elementUnder(appKitPoint: p, window: win)
            }
            if candidate == nil && snapOn {
                candidate = win
            }
        }

        if candidate != hoverCandidate || axUnavailable != accessibilityUnavailable {
            hoverCandidate = candidate
            accessibilityUnavailable = axUnavailable
            notifyChange()
        }
    }

    // MARK: - 键盘

    /// 录制选区模式下按 F：直接把鼠标所在显示器整屏设为录制区域
    func selectFullScreenUnderMouse() {
        guard mode == .record, phase == .selecting, !isAdjusting else { return }
        let mouse = NSEvent.mouseLocation
        let screen = ScreenGeometry.screen(containing: mouse) ?? NSScreen.main ?? NSScreen.screens.first
        applyFullScreenSelection(screen)
    }

    /// 录制选区 HUD 中点击「全屏」：把当前选区扩展到所在显示器的整屏
    func expandSelectionToFullScreen() {
        guard phase == .selecting, isAdjusting, selectionRect != nil else { return }
        let screen: NSScreen?
        if let rect = selectionRect {
            screen = ScreenGeometry.dominantScreen(for: rect)
        } else {
            screen = ScreenGeometry.screen(containing: NSEvent.mouseLocation)
        }
        applyFullScreenSelection(screen ?? NSScreen.main ?? NSScreen.screens.first)
    }

    private func applyFullScreenSelection(_ screen: NSScreen?) {
        guard let screen else { return }
        selectionRect = screen.frame
        pixelScale = screen.backingScaleFactor
        aspectPreset = .fullScreen
        hoverCandidate = nil
        dragOperation = .none
        isDragging = false
        isAdjusting = true
        notifyChange()
    }

    /// 当前选区是否已铺满所在显示器整屏
    var isFullScreenSelection: Bool {
        guard let rect = selectionRect,
              let screen = ScreenGeometry.dominantScreen(for: rect) else { return false }
        return abs(rect.width - screen.frame.width) < 1.2 && abs(rect.height - screen.frame.height) < 1.2
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let keyCode = event.keyCode
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if phase == .annotating || phase == .preparingAnnotation {
            if phase == .annotating, handleInlineKeyDown(event) { return true }
            if keyCode == 53, phase == .annotating {
                cancel()
                return true
            }
            return false
        }

        // Esc：取消
        if keyCode == 53 {
            cancel()
            return true
        }

        // F：录制模式下全屏录制鼠标所在显示器
        if keyCode == 3, mode == .record, phase == .selecting, !isAdjusting, selectionRect == nil,
           !flags.contains(.command), !flags.contains(.option), !flags.contains(.control) {
            selectFullScreenUnderMouse()
            return true
        }

        // C：复制鼠标处颜色值（不退出选区）
        if keyCode == 8, !flags.contains(.command), !flags.contains(.option), !flags.contains(.control) {
            copyColorAtCursor()
            return true
        }

        // ↑：切换颜色格式 HEX / RGB / RGBA
        if keyCode == 126, !isAdjusting, !flags.contains(.command), !flags.contains(.option), !flags.contains(.control) {
            cycleColorFormat()
            return true
        }

        // P：切换全局 / 相对坐标
        if keyCode == 35, !flags.contains(.command), !flags.contains(.option), !flags.contains(.control) {
            colorUseGlobalCoords.toggle()
            notifyChange()
            return true
        }

        // Enter / 回车：锁定选区
        if keyCode == 36 || keyCode == 76 {
            if isAdjusting, selectionRect != nil {
                confirm()
                return true
            }
            return false
        }

        guard mode == .region || mode == .scroll || mode == .record else { return false }
        guard isAdjusting, selectionRect != nil else { return false }

        var dx = 0
        var dy = 0
        switch keyCode {
        case 123: dx = -1 // ←
        case 124: dx = 1  // →
        case 125: dy = -1 // ↓ (AppKit y 向上，向下为负)
        case 126: dy = 1  // ↑
        default: return false
        }

        nudge(dx: dx, dy: dy, resize: flags.contains(.shift))
        return true
    }

    private func nudge(dx: Int, dy: Int, resize: Bool) {
        guard let rect = selectionRect else { return }
        if aspectPreset == .fullScreen { aspectPreset = .free }
        let screen = ScreenGeometry.dominantScreen(for: rect) ?? ScreenGeometry.primaryScreen
        guard let screen else { return }
        let scale = screen.backingScaleFactor
        let step = 1.0 / scale
        var r = rect
        if resize {
            let ratio = currentAspectRatio
            if dx != 0 {
                var w = r.width + CGFloat(dx) * step
                w = max(step, w)
                if let ratio, ratio > 0 {
                    let h = w / ratio
                    r = NSRect(x: r.minX, y: r.maxY - h, width: w, height: h)
                } else {
                    r.size.width = w
                }
            } else if dy != 0 {
                // ↓ 增大高度，↑ 减小高度（保持左上角不动）
                var h = r.height - CGFloat(dy) * step
                h = max(step, h)
                if let ratio, ratio > 0 {
                    let w = h * ratio
                    r = NSRect(x: r.minX, y: r.maxY - h, width: w, height: h)
                } else {
                    r = NSRect(x: r.minX, y: r.maxY - h, width: r.width, height: h)
                }
            }
        } else {
            r.origin.x += CGFloat(dx) * step
            r.origin.y += CGFloat(dy) * step
        }
        let union = ScreenGeometry.screensUnion
        if r.minX < union.minX { r.origin.x = max(union.minX, r.origin.x) }
        if r.minY < union.minY { r.origin.y = max(union.minY, r.origin.y) }
        selectionRect = r
        alignToPixels()
        notifyChange()
    }

    // MARK: - 冻结屏幕画面（截图选区）

    var shouldShowFrozenBackground: Bool {
        !frozenScreenImages.isEmpty && mode != .record && phase != .scrollCapturing
    }

    func frozenImage(for screen: NSScreen) -> CGImage? {
        frozenScreenImages[ScreenGeometry.displayID(of: screen)]
    }

    /// 按冻结画面裁出指定全局区域（用于最终截图 / 标注底图 / 内联重新捕获）
    func frozenFrame(for appKitRect: NSRect) -> CaptureEngine.CapturedFrame? {
        guard !frozenScreenImages.isEmpty else { return nil }
        return CaptureEngine.shared.cropFrozenRegion(appKitRect, from: frozenScreenImages)
    }

    // MARK: - 取色（区域截图时跟随鼠标的放大镜）

    func colorBuffer(for screen: NSScreen) -> ScreenPixelBuffer? {
        colorBuffers[ScreenGeometry.displayID(of: screen)]
    }

    func colorSample(at appKitPoint: CGPoint) -> (color: RGBAColor, pixel: (x: Int, y: Int), screen: NSScreen, buffer: ScreenPixelBuffer)? {
        guard let screen = ScreenGeometry.screen(containing: appKitPoint),
              let buffer = colorBuffer(for: screen),
              let pixel = buffer.pixelCoordinate(forAppKit: appKitPoint),
              let color = buffer.color(atPixelX: pixel.x, pixelY: pixel.y) else { return nil }
        return (color, pixel, screen, buffer)
    }

    func colorDisplayCoordinate(at appKitPoint: CGPoint, screen: NSScreen, pixel: (x: Int, y: Int)) -> (x: Int, y: Int) {
        if colorUseGlobalCoords {
            let cg = ScreenGeometry.cgPoint(fromAppKit: appKitPoint)
            let scale = screen.backingScaleFactor
            return (Int((cg.x * scale).rounded()), Int((cg.y * scale).rounded()))
        }
        return (pixel.x, pixel.y)
    }

    private func copyColorAtCursor() {
        let point = NSEvent.mouseLocation
        guard let sample = colorSample(at: point) else {
            NSSound.beep()
            return
        }
        let value = colorFormat.value(for: sample.color)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        AppSettings.shared.addRecentColor(sample.color.hexString)
        ToastPresenter.shared.show("已复制 \(colorFormat.shortTitle)  \(value)")
    }

    private func cycleColorFormat() {
        let all = ColorFormat.allCases
        if let idx = all.firstIndex(of: colorFormat) {
            colorFormat = all[(idx + 1) % all.count]
        } else {
            colorFormat = .hex
        }
        AppSettings.shared.colorCopyFormat = colorFormat
        notifyChange()
    }

    // MARK: - 选区内直接标注（Inline Annotation）

    /// 开始捕获前把选区固定下来（由 Controller 在捕获成功后调用 enterAnnotationMode）
    func prepareForInlineCapture(rect: NSRect) {
        selectionRect = rect
        alignToPixels()
        isAdjusting = false
        isDragging = false
        dragOperation = .none
        phase = .preparingAnnotation
        notifyChange()
    }

    func enterAnnotationMode(store: AnnotationStore) {
        annotationStore = store
        annotationBaseRect = selectionRect
        inlineDragState = .none
        inlineDraft = nil
        phase = .annotating
        notifyChange()
    }

    private func inlinePointsPerPixel() -> CGFloat {
        guard let store = annotationStore, let rect = selectionRect, store.pixelWidth > 0 else { return 0.5 }
        return rect.width / CGFloat(store.pixelWidth) // 视图点 / 图像像素
    }

    /// 视图点容差 → 图像像素容差
    func inlineTolerance(viewPoints: CGFloat = 8) -> CGFloat {
        let ppp = max(inlinePointsPerPixel(), 0.001)
        return viewPoints / ppp
    }

    /// AppKit 全局点 → 标注模型坐标（图像像素，左上原点）
    func inlineImagePoint(fromAppKit p: CGPoint) -> CGPoint? {
        guard let store = annotationStore, let rect = selectionRect, rect.width > 0.5, rect.height > 0.5 else { return nil }
        let sx = CGFloat(store.pixelWidth) / rect.width
        let sy = CGFloat(store.pixelHeight) / rect.height
        return CGPoint(x: (p.x - rect.minX) * sx, y: (rect.maxY - p.y) * sy)
    }

    func inlineClampToImage(_ p: CGPoint) -> CGPoint {
        guard let store = annotationStore else { return p }
        return CGPoint(x: min(max(p.x, 0), CGFloat(store.pixelWidth)),
                       y: min(max(p.y, 0), CGFloat(store.pixelHeight)))
    }

    private func inlineClampRect(_ rect: CGRect) -> CGRect {
        guard let store = annotationStore else { return rect }
        let maxW = CGFloat(store.pixelWidth)
        let maxH = CGFloat(store.pixelHeight)
        let std = rect.standardized
        let minX = max(0, std.minX)
        let minY = max(0, std.minY)
        var maxX = min(maxW, std.maxX)
        var maxY = min(maxH, std.maxY)
        if maxX - minX < 1 { maxX = min(maxW, minX + 1) }
        if maxY - minY < 1 { maxY = min(maxH, minY + 1) }
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// 命中选区 8 个手柄或四条边（用于在内联标注状态直接拖拽调整选区）
    func selectionHandleHit(at globalPoint: CGPoint, rect: NSRect) -> ResizeHandle? {
        let tolerance: CGFloat = 9
        var best: (ResizeHandle, CGFloat)?
        for (handle, pt) in handlePoints(for: rect) {
            let d = hypot(globalPoint.x - pt.x, globalPoint.y - pt.y)
            if d <= tolerance, d < (best?.1 ?? .greatestFiniteMagnitude) {
                best = (handle, d)
            }
        }
        if let best { return best.0 }
        let edgeTolerance: CGFloat = 5
        let insideY = globalPoint.y >= rect.minY - edgeTolerance && globalPoint.y <= rect.maxY + edgeTolerance
        let insideX = globalPoint.x >= rect.minX - edgeTolerance && globalPoint.x <= rect.maxX + edgeTolerance
        if insideY {
            if abs(globalPoint.x - rect.minX) <= edgeTolerance { return .left }
            if abs(globalPoint.x - rect.maxX) <= edgeTolerance { return .right }
        }
        if insideX {
            if abs(globalPoint.y - rect.maxY) <= edgeTolerance { return .top }
            if abs(globalPoint.y - rect.minY) <= edgeTolerance { return .bottom }
        }
        return nil
    }

    private func selRectContains(_ p: CGPoint) -> Bool {
        guard let rect = selectionRect else { return false }
        switch inlineSelectionDrag { case .none: break; default: break }
        return rect.contains(p)
    }

    func inlineMouseDown(at globalPoint: CGPoint, clickCount: Int) {
        guard phase == .annotating, let store = annotationStore, let rect = selectionRect else { return }
        // 选区边缘 / 手柄可以略微超出选区边界命中（优先于画布内容）
        if store.activeTool == .pointer, let selHandle = selectionHandleHit(at: globalPoint, rect: rect) {
            if store.selectedID != nil { store.select(nil) }
            if aspectPreset == .fullScreen { aspectPreset = .free }
            inlineSelectionDrag = .resizing(initialRect: rect, handle: selHandle)
            notifyChange()
            return
        }
        guard rect.insetBy(dx: -2, dy: -2).contains(globalPoint), var imagePoint = inlineImagePoint(fromAppKit: globalPoint) else {
            if store.activeTool == .pointer { store.select(nil) }
            notifyChange()
            return
        }
        imagePoint = inlineClampToImage(imagePoint)

        // 双击文字进入文字编辑；其余情况（包括当前仍激活标注工具、已有标注被选中）双击均确认并复制截图
        if clickCount >= 2 {
            // 序号工具下双击确认截图：第一下单击会先创建一个序号，这里把它撤销掉，避免截图里多出一个序号
            if let creation = lastInlineNumberCreation,
               CACurrentMediaTime() - creation.time < 0.5,
               hypot(globalPoint.x - creation.point.x, globalPoint.y - creation.point.y) <= 10,
               store.discardLastCreatedAnnotation(id: creation.id) {
                lastInlineNumberCreation = nil
                notifyChange()
            }
            let textHit = store.hitTestForToolSelection(at: imagePoint, tolerance: inlineTolerance(viewPoints: 9))
                ?? store.hitTest(at: imagePoint, tolerance: inlineTolerance(viewPoints: 6))
            if let hit = textHit, let ann = store.annotation(with: hit), ann.kind == .text {
                store.select(hit)
                store.beginTextEditing(hit)
                notifyChange()
                return
            }
            inlineOnCopy?()
            return
        }

        switch store.activeTool {
        case .pointer:
            // 2) 选中标注的手柄 / 标注本体
            if let (id, handle) = store.hitHandle(at: imagePoint, tolerance: inlineTolerance(viewPoints: 9)),
               let initial = store.annotation(with: id) {
                store.select(id)
                store.beginMutation()
                inlineDragState = .resizing(id: id, initial: initial, handle: handle, startPoint: imagePoint)
                notifyChange()
                return
            }
            if let hit = store.hitTest(at: imagePoint, tolerance: inlineTolerance(viewPoints: 6)),
               let initial = store.annotation(with: hit) {
                store.select(hit)
                if initial.kind == .textWatermark || initial.kind == .imageWatermark {
                    // 水印只支持平铺、不可拖动位置
                    notifyChange()
                    return
                }
                store.beginMutation()
                inlineDragState = .moving(id: hit, initial: initial, startPoint: imagePoint)
                notifyChange()
                return
            }
            // 4) 空白处拖动：移动整个选区（单击不拖动则只是取消选中）
            store.select(nil)
            if selRectContains(globalPoint) {
                if aspectPreset == .fullScreen { aspectPreset = .free }
                inlineSelectionDrag = .moving(initialRect: rect, startMouse: globalPoint)
            }
            notifyChange()

        case .annotation(let kind):
            let hitTolerance = inlineTolerance(viewPoints: 9)

            // 1) 已选中标注的手柄：绘制工具保持激活时也能直接缩放
            if let (id, handle) = store.hitHandle(at: imagePoint, tolerance: hitTolerance),
               let initial = store.annotation(with: id) {
                store.select(id)
                store.beginMutation()
                inlineDragState = .resizing(id: id, initial: initial, handle: handle, startPoint: imagePoint)
                notifyChange()
                return
            }

            // 2) 点中已有标注：保持当前工具不变，直接选中/拖动/删除
            if let hit = store.hitTestForToolSelection(at: imagePoint, tolerance: hitTolerance),
               let initial = store.annotation(with: hit) {
                store.select(hit)
                if initial.kind == .textWatermark || initial.kind == .imageWatermark {
                    notifyChange()
                    return
                }
                store.beginMutation()
                inlineDragState = .moving(id: hit, initial: initial, startPoint: imagePoint)
                notifyChange()
                return
            }

            // 3) 空白处：按当前激活工具创建新标注
            switch kind {
            case .text, .number, .textWatermark:
                let createdID = store.createClickAnnotation(kind: kind, at: imagePoint)
                if kind == .number, let createdID {
                    lastInlineNumberCreation = (createdID, CACurrentMediaTime(), globalPoint)
                }
                notifyChange()
            case .imageWatermark:
                break
            default:
                let draft = store.makeDraft(kind: kind, at: imagePoint)
                inlineDraft = draft
                inlineDragState = .drawing(draft: draft, start: imagePoint)
                notifyChange()
            }
        }
    }

    func inlineMouseDragged(to globalPoint: CGPoint) {
        guard phase == .annotating, let store = annotationStore,
              let raw = inlineImagePoint(fromAppKit: globalPoint) else { return }
        let p = inlineClampToImage(raw)
        let shift = NSEvent.modifierFlags.contains(.shift)
        let imagePerPoint = 1.0 / max(inlinePointsPerPixel(), 0.0001)

        // 拖拽调整选区（移动 / 边缘手柄缩放）
        switch inlineSelectionDrag {
        case .none:
            break
        case .moving(let initialRect, let startMouse):
            let dx = globalPoint.x - startMouse.x
            let dy = globalPoint.y - startMouse.y
            var r = initialRect.offsetBy(dx: dx, dy: dy)
            let union = ScreenGeometry.screensUnion
            if r.minX < union.minX { r.origin.x = union.minX }
            if r.maxX > union.maxX { r.origin.x = union.maxX - r.width }
            if r.minY < union.minY { r.origin.y = union.minY }
            if r.maxY > union.maxY { r.origin.y = union.maxY - r.height }
            selectionRect = r
            notifyChange()
            return
        case .resizing(let initialRect, let handle):
            selectionRect = resizedRect(initialRect, handle: handle, to: globalPoint)
            notifyChange()
            return
        }

        switch inlineDragState {
        case .none:
            return

        case .drawing(var draft, let start):
            switch draft.kind {
            case .line, .arrow:
                var end = p
                if shift {
                    let dx = end.x - start.x
                    let dy = end.y - start.y
                    let angle = atan2(dy, dx)
                    let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
                    let length = hypot(dx, dy)
                    end = inlineClampToImage(CGPoint(x: start.x + cos(snapped) * length, y: start.y + sin(snapped) * length))
                }
                draft.end = end
            case .pen:
                if let last = draft.points.last {
                    if hypot(p.x - last.x, p.y - last.y) >= max(1, 1.5 * imagePerPoint) {
                        draft.points.append(p)
                    }
                } else {
                    draft.points.append(p)
                }
            case .mosaic:
                if let last = draft.points.last {
                    if hypot(p.x - last.x, p.y - last.y) >= max(1, 2 * imagePerPoint) {
                        draft.points.append(p)
                    }
                } else {
                    draft.points.append(p)
                }
                store.updateMosaicRect(&draft)
            default:
                var w = abs(p.x - start.x)
                var h = abs(p.y - start.y)
                if shift {
                    let side = max(w, h)
                    w = side; h = side
                }
                let x = p.x >= start.x ? start.x : start.x - w
                let y = p.y >= start.y ? start.y : start.y - h
                draft.rect = CGRect(x: x, y: y, width: w, height: h)
            }
            inlineDraft = draft
            inlineDragState = .drawing(draft: draft, start: start)
            notifyChange()

        case .moving(let id, let initial, let startPoint):
            var delta = CGPoint(x: p.x - startPoint.x, y: p.y - startPoint.y)
            if shift {
                if abs(delta.x) > abs(delta.y) { delta.y = 0 } else { delta.x = 0 }
            }
            let updated = store.translated(initial, delta: delta)
            store.liveUpdate { arr in
                if let idx = arr.firstIndex(where: { $0.id == id }) { arr[idx] = updated }
            }
            notifyChange()

        case .resizing(let id, let initial, let handle, _):
            let updated: Annotation
            switch handle {
            case .lineStart:
                var ann = initial
                ann.start = p
                updated = ann
            case .lineEnd:
                var ann = initial
                ann.end = p
                updated = ann
            case .box(let boxHandle):
                let old = initial.bounds
                let minSize = max(2, 4 * imagePerPoint)
                var minX = old.minX, maxX = old.maxX, minY = old.minY, maxY = old.maxY
                switch boxHandle {
                case .topLeft: minX = p.x; minY = p.y
                case .top: minY = p.y
                case .topRight: maxX = p.x; minY = p.y
                case .right: maxX = p.x
                case .bottomRight: maxX = p.x; maxY = p.y
                case .bottom: maxY = p.y
                case .bottomLeft: minX = p.x; maxY = p.y
                case .left: minX = p.x
                }
                let rect = CGRect(x: min(minX, maxX), y: min(minY, maxY),
                                  width: max(abs(maxX - minX), minSize),
                                  height: max(abs(maxY - minY), minSize))
                updated = store.resized(initial, handle: handle, newBounds: inlineClampRect(rect))
            }
            store.liveUpdate { arr in
                if let idx = arr.firstIndex(where: { $0.id == id }) { arr[idx] = updated }
            }
            notifyChange()
        }
    }

    func inlineMouseUp(at globalPoint: CGPoint) {
        guard phase == .annotating, let store = annotationStore else { return }

        // 选区拖拽结束：若选区发生变化，重新捕获底图并按比例映射已有标注
        if case .none = inlineSelectionDrag {
            // 继续处理标注拖拽
        } else {
            let oldRect: NSRect
            switch inlineSelectionDrag {
            case .moving(let initialRect, _), .resizing(let initialRect, _):
                oldRect = initialRect
            case .none:
                oldRect = selectionRect ?? .zero
            }
            inlineSelectionDrag = .none
            // 对齐像素网格，避免重新捕获后缩放比例不整导致画面发虚
            alignToPixels()
            if let aligned = selectionRect, aligned != oldRect {
                let oldSize = CGSize(width: CGFloat(store.pixelWidth), height: CGFloat(store.pixelHeight))
                controller?.recaptureInlineSelection(oldRect: oldRect, newRect: aligned, oldPixelSize: oldSize)
            } else {
                notifyChange()
            }
            return
        }

        switch inlineDragState {
        case .drawing(let draft, _):
            finalizeInlineDraft(draft, store: store)
        case .moving, .resizing:
            store.endMutation()
            store.syncStyleFromSelection()
        case .none:
            break
        }
        inlineDragState = .none
        inlineDraft = nil
        notifyChange()
    }

    private func finalizeInlineDraft(_ draft: Annotation, store: AnnotationStore) {
        let imagePerPoint = 1.0 / max(inlinePointsPerPixel(), 0.0001)
        var ann = draft
        switch ann.kind {
        case .line, .arrow:
            let len = hypot(ann.end.x - ann.start.x, ann.end.y - ann.start.y)
            guard len >= 5 * imagePerPoint else { return }
            ann.start = inlineClampToImage(ann.start)
            ann.end = inlineClampToImage(ann.end)
        case .pen:
            guard ann.points.count >= 2 else { return }
        case .mosaic:
            guard !ann.points.isEmpty else { return }
        default:
            let imageRect = CGRect(x: 0, y: 0, width: CGFloat(store.pixelWidth), height: CGFloat(store.pixelHeight))
            let clipped = ann.rect.intersection(imageRect)
            let minSide = max(2, 4 * imagePerPoint)
            guard !clipped.isNull, clipped.width >= minSide, clipped.height >= minSide else { return }
            ann.rect = clipped
        }
        store.addAnnotation(ann)
    }

    func finishInlineRecapture(newRect: NSRect) {
        annotationBaseRect = newRect
        isRecapturingInline = false
        notifyChange()
    }

    func failInlineRecapture(revertTo rect: NSRect) {
        selectionRect = rect
        isRecapturingInline = false
        notifyChange()
    }

    func handleInlineKeyDown(_ event: NSEvent) -> Bool {
        guard phase == .annotating, let store = annotationStore else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = event.keyCode

        if flags.contains(.command), keyCode == 6 { // Z
            if flags.contains(.shift) { store.redo() } else { store.undo() }
            notifyChange()
            return true
        }
        if flags.contains(.command), keyCode == 8 { // C
            inlineOnCopy?()
            return true
        }
        if flags.contains(.command), keyCode == 1 { // S
            inlineOnSave?()
            return true
        }

        switch keyCode {
        case 36, 76: // Enter：复制并完成
            inlineOnCopy?()
            return true
        case 51, 117: // Delete
            if store.selectedID != nil {
                store.deleteSelected()
                notifyChange()
                return true
            }
        case 53: // Esc：正在编辑文字时先结束文字编辑，其余情况直接放弃本次截图并退出
            if store.editingTextID != nil {
                store.finishTextEditing()
                notifyChange()
                return true
            }
            cancel()
            return true
        case 123, 124, 125, 126: // 方向键微移选中标注
            if let selected = store.selectedAnnotation {
                let step: CGFloat = flags.contains(.shift) ? 10 : 1
                var dx: CGFloat = 0, dy: CGFloat = 0
                switch keyCode {
                case 123: dx = -step
                case 124: dx = step
                case 125: dy = step // 图像坐标 y 向下
                case 126: dy = -step
                default: break
                }
                store.beginMutation()
                let updated = store.translated(selected, delta: CGPoint(x: dx, y: dy))
                store.liveUpdate { arr in
                    if let idx = arr.firstIndex(where: { $0.id == selected.id }) { arr[idx] = updated }
                }
                store.endMutation()
                store.syncStyleFromSelection()
                notifyChange()
                return true
            }
        default:
            break
        }
        return false
    }

    /// 进入滚动长截图模式：保留选区遮罩与选区框，移除标注相关内容
    func enterScrollMode() {
        guard phase == .annotating else { return }
        annotationStore = nil
        annotationBaseRect = nil
        inlineDraft = nil
        inlineDragState = .none
        inlineSelectionDrag = .none
        isRecapturingInline = false
        isTextExtractionActive = false
        textExtractionLoading = false
        inlineOnCopy = nil
        inlineOnSave = nil
        inlineOnPin = nil
        phase = .scrollCapturing
        notifyChange()
    }

    /// 从选区内标注返回"调整选区"模式（HUD 像素微调 / 比例 / 数值输入），确认后重新捕获并回到标注
    func returnToAdjustment() {
        guard phase == .annotating else { return }
        annotationStore = nil
        annotationBaseRect = nil
        inlineDraft = nil
        inlineDragState = .none
        inlineSelectionDrag = .none
        isRecapturingInline = false
        isTextExtractionActive = false
        textExtractionLoading = false
        inlineOnCopy = nil
        inlineOnSave = nil
        inlineOnPin = nil
        phase = .selecting
        isAdjusting = true
        notifyChange()
    }

    // MARK: - 完成 / 取消

    func confirm() {
        guard phase == .selecting else { return }
        guard mode == .region || mode == .scroll || mode == .record else { return }
        guard let rect = selectionRect, rect.width >= 2, rect.height >= 2 else {
            NSSound.beep()
            return
        }
        alignToPixels()
        guard let finalRect = selectionRect else { return }
        let screen = ScreenGeometry.dominantScreen(for: finalRect) ?? ScreenGeometry.primaryScreen
        let result = SelectionResult(mode: mode,
                                     rect: finalRect,
                                     pixelScale: screen?.backingScaleFactor ?? pixelScale,
                                     windowID: nil,
                                     frozenFrame: (mode == .record || mode == .scroll) ? nil : frozenFrame(for: finalRect))
        if mode != .scroll, mode != .record, controller?.inlineAnnotationEnabled == true {
            phase = .preparingAnnotation
            isAdjusting = false
            isDragging = false
            dragOperation = .none
            notifyChange()
            controller?.beginInlineAnnotation(result)
        } else {
            controller?.finish(result)
        }
    }

    /// 在选区调整 HUD 中点击「录屏」：切换为录制选区模式（显示录制选项与「开始录制」按钮），保留当前选区
    func confirmAsRecord() {
        guard phase == .selecting, isAdjusting, let rect = selectionRect, rect.width >= 3, rect.height >= 3 else { return }
        alignToPixels()
        mode = .record
        isAdjusting = true
        notifyChange()
    }

    /// 从选区内标注模式切换到录制选区调整模式：保留当前选区，关闭标注状态，
    /// 由遮罩继续提供拖边缘/手柄/内部移动与录制选项 HUD
    func enterRecordAdjustMode() {
        guard phase == .annotating else { return }
        annotationStore = nil
        annotationBaseRect = nil
        inlineDraft = nil
        inlineDragState = .none
        inlineSelectionDrag = .none
        isRecapturingInline = false
        isTextExtractionActive = false
        textExtractionLoading = false
        inlineOnCopy = nil
        inlineOnSave = nil
        inlineOnPin = nil
        mode = .record
        phase = .selecting
        isAdjusting = true
        notifyChange()
    }

    func cancel() {
        controller?.cancel()
    }
}
