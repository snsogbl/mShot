//
//  RecordingAnnotationSession.swift
//  职责：录制过程中「边录边标注」的状态与透明画布窗口。
//  - 支持的实时标注：箭头、直线、空心矩形、实心矩形、椭圆、画笔、序号、文字、聚光灯
//  - 指针（操作）模式会穿透鼠标点击，让用户照常操作被录制的应用
//  - 选中的标注工具在画完一笔后自动回到操作模式，避免遮挡后续点击
//  - 每个标注记录出现时间/消失时间，导出时按时间合成进视频；撤销/清空在视频里也真实生效
//

import AppKit
import Combine
import CoreGraphics
import Foundation

@MainActor
final class RecordingAnnotationSession: ObservableObject {
    /// 当前可用的实时标注工具（顺序即工具栏显示顺序）
    static let supportedKinds: [AnnotationKind] = [
        .arrow, .line, .pen, .rectangle, .filledRectangle, .ellipse, .number, .text, .spotlight
    ]

    /// 录制标注工具栏槽位（画笔/直线、空心矩形/实心矩形合并）
    static let toolbarItems: [AnnotationToolItem] = AnnotationKind.toolbarItems + [
        AnnotationToolItem(kinds: [.spotlight])
    ]

    @Published var activeTool: EditorTool = .pointer
    /// 合并工具组上次选择的形态，默认画笔 / 空心矩形；重置新录制时恢复默认
    @Published private var toolVariantSelections: [String: AnnotationKind] = [:]
    /// true = 操作（鼠标穿透）；false = 选择/绘制模式（拦截画布鼠标）
    @Published var isPassThroughMode: Bool = true
    @Published var selectedAnnotationID: UUID?
    @Published var currentColor: RGBAColor
    @Published var currentLineWidth: CGFloat
    @Published var currentFontSize: CGFloat
    @Published private(set) var events: [RecordingAnnotationEvent] = []

    /// 画布拖拽中的草稿（不发布，直接通知画布重绘）
    var draft: Annotation?
    private var draftStartTime: Double = 0
    private var draftStartPoint: CGPoint?
    private var nextNumberCounter = 1

    /// 当前录制媒体时间（暂停/非录制时返回 nil 或冻结时间，由控制器注入）
    var timeProvider: (() -> Double?)?
    /// 请求画布重绘
    var requestRedraw: (() -> Void)?
    /// 正在文字输入框内编辑
    var isEditingText: Bool = false

    init() {
        let settings = AppSettings.shared
        self.currentColor = settings.defaultAnnotationColor
        self.currentLineWidth = CGFloat(max(1, settings.arrowThickness))
        self.currentFontSize = 18
    }

    var styleContextKind: AnnotationKind? {
        if !isPassThroughMode, let selected = selectedAnnotation {
            return selected.kind
        }
        if case .annotation(let kind) = activeTool, Self.supportedKinds.contains(kind) {
            return kind
        }
        return nil
    }

    var selectedAnnotation: Annotation? {
        guard let id = selectedAnnotationID else { return nil }
        return activeEvents.first { $0.annotation.id == id }?.annotation
    }

    var activeEvents: [RecordingAnnotationEvent] {
        events.filter { $0.endTime == nil }
    }

    var activeAnnotations: [Annotation] {
        activeEvents.map { $0.annotation }
    }

    var canUndo: Bool { !activeEvents.isEmpty }
    var canClear: Bool { canUndo }

    func resetForNewRecording() {
        activeTool = .pointer
        isPassThroughMode = true
        selectedAnnotationID = nil
        draft = nil
        isEditingText = false
        events = []
        nextNumberCounter = 1
        toolVariantSelections = [:]
    }

    /// 操作模式：鼠标穿透，正常操作被录制的应用
    func enterPassThroughMode() {
        isPassThroughMode = true
        activeTool = .pointer
        selectedAnnotationID = nil
        draft = nil
        requestRedraw?()
    }

    /// 选择模式：可点选已有标注、拖动移动、删除
    func enterSelectionMode() {
        isPassThroughMode = false
        activeTool = .pointer
        draft = nil
        requestRedraw?()
    }

    func selectTool(_ kind: AnnotationKind?) {
        isPassThroughMode = false
        selectedAnnotationID = nil
        if let kind, Self.supportedKinds.contains(kind) {
            activeTool = .annotation(kind)
        } else {
            activeTool = .pointer
        }
        draft = nil
        requestRedraw?()
    }

    func preferredKind(for item: AnnotationToolItem) -> AnnotationKind {
        toolVariantSelections[item.defaultKind.rawValue] ?? item.defaultKind
    }

    func activeKind(in item: AnnotationToolItem) -> AnnotationKind? {
        if !isPassThroughMode, case .annotation(let kind) = activeTool, item.kinds.contains(kind) {
            return kind
        }
        return nil
    }

    func selectGroupedTool(_ item: AnnotationToolItem) {
        selectToolVariant(preferredKind(for: item))
    }

    func selectToolVariant(_ kind: AnnotationKind) {
        if let group = AnnotationKind.mergedGroup(containing: kind) {
            toolVariantSelections[group.defaultKind.rawValue] = kind
        }
        selectTool(kind)
    }

    func returnToPointerTool() {
        activeTool = .pointer
        draft = nil
        requestRedraw?()
    }

    func applyColor(_ color: RGBAColor) {
        currentColor = color
        updateSelectedAnnotation { $0.color = color }
    }

    func applyLineWidth(_ width: CGFloat) {
        let clamped = max(1, min(24, width))
        currentLineWidth = clamped
        updateSelectedAnnotation { $0.lineWidth = clamped }
    }

    func applyFontSize(_ size: CGFloat) {
        let clamped = max(10, min(120, size))
        currentFontSize = clamped
        updateSelectedAnnotation { $0.fontSize = clamped }
    }

    private func updateSelectedAnnotation(_ body: (inout Annotation) -> Void) {
        guard let id = selectedAnnotationID else { return }
        var copy = events
        guard let idx = copy.firstIndex(where: { $0.annotation.id == id && $0.endTime == nil }) else { return }
        body(&copy[idx].annotation)
        events = copy
        requestRedraw?()
    }

    func selectAnnotation(id: UUID?) {
        selectedAnnotationID = id
        if let id, let ann = activeEvents.first(where: { $0.annotation.id == id })?.annotation {
            currentColor = ann.color
            currentLineWidth = ann.lineWidth
            currentFontSize = ann.fontSize
        }
        requestRedraw?()
    }

    /// 选择模式下命中测试已有标注（capturePoint 为捕获像素坐标，tolerance 为捕获像素）
    func hitTestAnnotation(at point: CGPoint, tolerance: CGFloat) -> UUID? {
        for event in activeEvents.reversed() {
            let ann = event.annotation
            switch ann.kind {
            case .arrow, .line:
                let lw = ann.lineWidth * max(1, pointScaleHint)
                let limit = max(lw / 2 + tolerance * 0.5, tolerance)
                if distance(point, toSegment: ann.start, ann.end) <= limit {
                    return ann.id
                }
            case .pen:
                let lw = ann.lineWidth * max(1, pointScaleHint)
                let limit = max(lw / 2 + tolerance * 0.5, tolerance)
                if ann.points.count == 1 {
                    if hypot(point.x - ann.points[0].x, point.y - ann.points[0].y) <= limit { return ann.id }
                } else {
                    for i in 1..<ann.points.count {
                        if distance(point, toSegment: ann.points[i - 1], ann.points[i]) <= limit {
                            return ann.id
                        }
                    }
                }
            default:
                if ann.rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                    return ann.id
                }
            }
        }
        return nil
    }

    /// 工具激活时点击已有标注的命中测试：只认实际可见/可交互区域（空心形状只认描边）
    func hitTestForToolSelection(at point: CGPoint, tolerance: CGFloat) -> UUID? {
        let tol = max(1, tolerance)
        let lwScale = max(1, pointScaleHint)
        let skippingMosaic = activeTool == .annotation(.mosaic)
        for event in activeEvents.reversed() {
            let ann = event.annotation
            if skippingMosaic, ann.kind == .mosaic { continue }
            let lw = ann.lineWidth * lwScale
            switch ann.kind {
            case .arrow, .line:
                let limit = max(lw / 2 + tol * 0.5, tol)
                if distance(point, toSegment: ann.start, ann.end) <= limit { return ann.id }
            case .pen:
                let limit = max(lw / 2 + tol * 0.5, tol)
                if ann.points.count == 1 {
                    if hypot(point.x - ann.points[0].x, point.y - ann.points[0].y) <= limit { return ann.id }
                } else if ann.points.count > 1 {
                    for i in 1..<ann.points.count {
                        if distance(point, toSegment: ann.points[i - 1], ann.points[i]) <= limit { return ann.id }
                    }
                }
            case .rectangle:
                if hitsRectBorder(point, rect: ann.rect, slack: tol + lw / 2) { return ann.id }
            case .ellipse:
                if hitsEllipseBorder(point, rect: ann.rect, slack: tol + lw / 2) { return ann.id }
            case .spotlight:
                if hitsRectBorder(point, rect: ann.rect, slack: tol + 1) { return ann.id }
            case .magnifier:
                if hitsEllipseBorder(point, rect: ann.rect, slack: tol + lw / 2) { return ann.id }
            case .filledRectangle, .mosaic:
                if ann.rect.insetBy(dx: -tol, dy: -tol).contains(point) { return ann.id }
            case .textWatermark, .imageWatermark:
                break
            default:
                let pad = max(tol, 2) + (ann.kind == .number ? 0 : 2)
                if ann.rect.insetBy(dx: -pad, dy: -pad).contains(point) { return ann.id }
            }
        }
        return nil
    }

    private func hitsRectBorder(_ point: CGPoint, rect: CGRect, slack: CGFloat) -> Bool {
        guard rect.width > 0, rect.height > 0 else { return false }
        let outer = rect.insetBy(dx: -slack, dy: -slack)
        guard outer.contains(point) else { return false }
        let inner = rect.insetBy(dx: slack, dy: slack)
        if inner.width <= 0 || inner.height <= 0 { return true }
        return !inner.contains(point)
    }

    private func hitsEllipseBorder(_ point: CGPoint, rect: CGRect, slack: CGFloat) -> Bool {
        let rx = rect.width / 2, ry = rect.height / 2
        guard rx > 0, ry > 0 else { return false }
        let dx = point.x - rect.midX, dy = point.y - rect.midY
        let outerRX = rx + slack, outerRY = ry + slack
        let outer = (dx * dx) / (outerRX * outerRX) + (dy * dy) / (outerRY * outerRY) <= 1
        guard outer else { return false }
        let innerRX = rx - slack, innerRY = ry - slack
        if innerRX <= 0 || innerRY <= 0 { return true }
        let inner = (dx * dx) / (innerRX * innerRX) + (dy * dy) / (innerRY * innerRY) <= 1
        return !inner
    }

    /// 绘制工具激活时点中已有标注：保持当前工具不变，仅选中该标注
    func selectExistingKeepingTool(id: UUID) {
        isPassThroughMode = false
        draft = nil
        selectAnnotation(id: id)
    }

    /// 命中测试所需的点→捕获像素换算（由画布在每次交互前设置）
    var pointScaleHint: CGFloat = 2

    private func distance(_ p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        if len2 <= 0.0001 { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / len2, 0), 1)
        let proj = CGPoint(x: a.x + dx * t, y: a.y + dy * t)
        return hypot(p.x - proj.x, p.y - proj.y)
    }

    /// 开始移动选中标注：在拖动起点拆分历史事件并记录移动起点几何，
    /// 导出时按拖动持续时间做平移动画，不会整段瞬移
    func beginMovingSelectedAnnotation() -> Annotation? {
        guard let id = selectedAnnotationID,
              let idx = events.firstIndex(where: { $0.annotation.id == id && $0.endTime == nil }) else { return nil }
        let now = timeProvider?() ?? events[idx].startTime
        let event = events[idx]
        var copy = events
        if now > event.startTime + 0.005 {
            var ended = event
            ended.endTime = now
            copy[idx] = ended
            let moveStart = now
            let moveEvent = RecordingAnnotationEvent(annotation: event.annotation,
                                                     startTime: moveStart,
                                                     finishTime: moveStart,
                                                     endTime: nil,
                                                     drawStartPoint: nil,
                                                     moveFromAnnotation: event.annotation)
            copy.append(moveEvent)
        } else {
            var moveEvent = event
            moveEvent.startTime = now
            moveEvent.finishTime = now
            moveEvent.moveFromAnnotation = event.annotation
            copy[idx] = moveEvent
        }
        events = copy
        return selectedAnnotation
    }

    func finishMovingSelectedAnnotation() {
        guard let id = selectedAnnotationID,
              let idx = events.firstIndex(where: { $0.annotation.id == id && $0.endTime == nil }) else { return }
        let now = timeProvider?() ?? events[idx].finishTime
        var copy = events
        if now > copy[idx].startTime + 0.005 {
            copy[idx].finishTime = now
        } else {
            copy[idx].finishTime = copy[idx].startTime
        }
        events = copy
        requestRedraw?()
    }

    func updateSelectedAnnotationGeometry(_ annotation: Annotation) {
        guard let id = selectedAnnotationID else { return }
        var copy = events
        guard let idx = copy.firstIndex(where: { $0.annotation.id == id && $0.endTime == nil }) else { return }
        copy[idx].annotation = annotation
        events = copy
        requestRedraw?()
    }

    func translated(_ ann: Annotation, delta: CGPoint, captureSize: CGSize) -> Annotation {
        let b = ann.bounds
        var dx = delta.x
        var dy = delta.y
        if b.width <= captureSize.width {
            dx = min(max(dx, -b.minX), captureSize.width - b.maxX)
        }
        if b.height <= captureSize.height {
            dy = min(max(dy, -b.minY), captureSize.height - b.maxY)
        }
        var copy = ann
        switch copy.kind {
        case .arrow, .line:
            copy.start = CGPoint(x: ann.start.x + dx, y: ann.start.y + dy)
            copy.end = CGPoint(x: ann.end.x + dx, y: ann.end.y + dy)
        case .pen:
            copy.points = ann.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        default:
            copy.rect = ann.rect.offsetBy(dx: dx, dy: dy)
        }
        return copy
    }

    func deleteSelectedAnnotation() {
        guard let id = selectedAnnotationID else { return }
        let now = timeProvider?() ?? 0
        if let idx = events.firstIndex(where: { $0.annotation.id == id && $0.endTime == nil }) {
            if now > events[idx].startTime + 0.01 {
                events[idx].endTime = now
            } else {
                events.remove(at: idx)
            }
        }
        selectedAnnotationID = nil
        requestRedraw?()
    }

    func nextNumber() -> Int {
        defer { nextNumberCounter += 1 }
        return nextNumberCounter
    }

    // MARK: - 草稿绘制

    func startDraft(kind: AnnotationKind, at point: CGPoint) -> Bool {
        guard let now = timeProvider?() else { return false }
        var ann = Annotation(kind: kind)
        ann.color = currentColor
        ann.lineWidth = currentLineWidth
        ann.fontSize = currentFontSize
        switch kind {
        case .line, .arrow:
            ann.start = point
            ann.end = point
        case .pen:
            ann.points = [point]
        default:
            ann.rect = CGRect(origin: point, size: .zero)
        }
        draft = ann
        draftStartTime = now
        draftStartPoint = point
        requestRedraw?()
        return true
    }

    func updateDraftGeometry(kind: AnnotationKind, start: CGPoint, current: CGPoint, shift: Bool) {
        guard var d = draft else { return }
        switch kind {
        case .line, .arrow:
            var end = current
            if shift {
                let dx = end.x - start.x
                let dy = end.y - start.y
                let angle = atan2(dy, dx)
                let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
                let length = hypot(dx, dy)
                end = CGPoint(x: start.x + cos(snapped) * length, y: start.y + sin(snapped) * length)
            }
            d.end = end
        case .pen:
            if let last = d.points.last {
                if hypot(current.x - last.x, current.y - last.y) >= 1.5 {
                    d.points.append(current)
                }
            } else {
                d.points = [current]
            }
        case .rectangle, .filledRectangle, .ellipse, .spotlight:
            var w = abs(current.x - start.x)
            var h = abs(current.y - start.y)
            if shift {
                let side = max(w, h)
                w = side
                h = side
            }
            let x = current.x >= start.x ? start.x : start.x - w
            let y = current.y >= start.y ? start.y : start.y - h
            d.rect = CGRect(x: x, y: y, width: w, height: h)
        default:
            break
        }
        draft = d
        requestRedraw?()
    }

    @discardableResult
    func commitDraft(unit: CGFloat) -> Bool {
        guard let d = draft else { return false }
        draft = nil
        let valid: Bool
        switch d.kind {
        case .arrow, .line:
            valid = hypot(d.end.x - d.start.x, d.end.y - d.start.y) >= 4 * unit
        case .pen:
            valid = d.points.count >= 2
        case .rectangle, .filledRectangle, .ellipse, .spotlight:
            valid = d.rect.width >= 3 * unit && d.rect.height >= 3 * unit
        default:
            valid = true
        }
        guard valid else {
            requestRedraw?()
            return false
        }
        let finish = max(draftStartTime, timeProvider?() ?? draftStartTime)
        events.append(RecordingAnnotationEvent(annotation: d,
                                               startTime: max(0, draftStartTime),
                                               finishTime: max(0, finish),
                                               endTime: nil,
                                               drawStartPoint: draftStartPoint))
        draftStartPoint = nil
        // 保持当前工具选中，方便连续绘制同类标注；需要操作应用时点击「操作」
        requestRedraw?()
        return true
    }

    func cancelDraft() {
        draft = nil
        draftStartPoint = nil
        requestRedraw?()
    }

    func addAnnotation(_ annotation: Annotation, startTime: Double, finishTime: Double? = nil) {
        let finish = max(startTime, finishTime ?? startTime)
        events.append(RecordingAnnotationEvent(annotation: annotation,
                                               startTime: max(0, startTime),
                                               finishTime: max(0, finish),
                                               endTime: nil,
                                               drawStartPoint: nil))
        draft = nil
        draftStartPoint = nil
        // 保持当前工具选中，不自动跳回操作
        requestRedraw?()
    }

    // MARK: - 撤销 / 清空（在录制时间轴上真实记录消失时间）

    func undoLast() {
        guard let time = timeProvider?() else { return }
        guard let idx = events.lastIndex(where: { $0.endTime == nil }) else { return }
        if time > events[idx].startTime + 0.01 {
            events[idx].endTime = time
        } else {
            events.remove(at: idx)
        }
        if let sid = selectedAnnotationID, !activeEvents.contains(where: { $0.annotation.id == sid }) { selectedAnnotationID = nil }
        requestRedraw?()
    }

    func clearAll() {
        guard let time = timeProvider?() else { return }
        var kept: [RecordingAnnotationEvent] = []
        for var event in events {
            if event.endTime == nil {
                if time > event.startTime + 0.01 {
                    event.endTime = time
                    kept.append(event)
                }
            } else {
                kept.append(event)
            }
        }
        events = kept
        if let sid = selectedAnnotationID, !activeEvents.contains(where: { $0.annotation.id == sid }) { selectedAnnotationID = nil }
        requestRedraw?()
    }

    func snapshotEvents() -> [RecordingAnnotationEvent] {
        events
    }
}

// MARK: - 透明标注画布窗口

final class RecordingAnnotationOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class RecordingAnnotationCanvasView: NSView, NSTextFieldDelegate {
    weak var session: RecordingAnnotationSession?
    private var pointScale: CGFloat = 2
    private var captureSize: CGSize = .zero
    private var dragStartCapture: CGPoint?
    private var draftKind: AnnotationKind?
    private var editingField: NSTextField?
    private var textStartCapture: CGPoint?
    private var textStartTime: Double = 0
    private var movingAnnotationID: UUID?
    private var movingStartCapture: CGPoint?
    private var movingOriginalAnnotation: Annotation?
    private var previousApp: NSRunningApplication?
    private var isCommittingText = false
    private var blankBase: CGImage?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(regionSize: CGSize, pointScale: CGFloat, session: RecordingAnnotationSession) {
        self.pointScale = max(1, pointScale)
        self.captureSize = CGSize(width: regionSize.width * pointScale, height: regionSize.height * pointScale)
        self.session = session
        session.pointScaleHint = max(1, pointScale)
        session.requestRedraw = { [weak self] in self?.needsDisplay = true }
        if blankBase == nil {
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                blankBase = ctx.makeImage()
            }
        }
        resetCursorRects()
    }

    func tearDown() {
        discardTextEditor(restoreApp: false)
        session?.requestRedraw = nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func capturePoint(fromView point: CGPoint) -> CGPoint {
        let clamped = CGPoint(x: min(max(point.x, 0), bounds.width),
                              y: min(max(point.y, 0), bounds.height))
        return CGPoint(x: clamped.x * pointScale, y: clamped.y * pointScale)
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let session, let ctx = NSGraphicsContext.current?.cgContext, let base = blankBase else { return }
        ctx.saveGState()
        ctx.scaleBy(x: 1.0 / pointScale, y: 1.0 / pointScale)
        let active = session.activeAnnotations
        if !active.isEmpty {
            AnnotationRenderer.draw(annotations: active,
                                    editingTextID: nil,
                                    in: ctx,
                                    baseImage: base,
                                    imageWidth: captureSize.width,
                                    imageHeight: captureSize.height,
                                    imageScale: pointScale)
        }
        if let draft = session.draft {
            AnnotationRenderer.draw(annotation: draft,
                                    in: ctx,
                                    baseImage: base,
                                    imageWidth: captureSize.width,
                                    imageHeight: captureSize.height,
                                    imageScale: pointScale)
        }
        if !session.isPassThroughMode, let selected = session.selectedAnnotation {
            let pad = 4 * pointScale
            let b = selected.bounds.insetBy(dx: -pad, dy: -pad)
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.5).cgColor)
            ctx.setLineWidth(2.5 * pointScale)
            ctx.stroke(b)
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5 * pointScale)
            ctx.stroke(b)
            let hs = 7 * pointScale
            for corner in [CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.maxX, y: b.minY),
                           CGPoint(x: b.minX, y: b.maxY), CGPoint(x: b.maxX, y: b.maxY)] {
                let r = CGRect(x: corner.x - hs / 2, y: corner.y - hs / 2, width: hs, height: hs)
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fill(r)
                ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
                ctx.setLineWidth(1.5 * pointScale)
                ctx.stroke(r)
            }
        }
        ctx.restoreGState()
    }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        if editingField != nil {
            commitText(cancel: false)
            return
        }
        guard let session else { return }
        let viewPoint = convert(event.locationInWindow, from: nil)
        let capPoint = capturePoint(fromView: viewPoint)
        if session.isPassThroughMode { return }

        // 选择模式：点选 / 拖动已有标注
        if session.activeTool == .pointer {
            if let hit = session.hitTestAnnotation(at: capPoint, tolerance: 6 * pointScale) {
                session.selectAnnotation(id: hit)
                if let original = session.beginMovingSelectedAnnotation() {
                    movingAnnotationID = hit
                    movingStartCapture = capPoint
                    movingOriginalAnnotation = original
                }
            } else {
                session.selectAnnotation(id: nil)
            }
            return
        }

        guard case .annotation(let kind) = session.activeTool, session.timeProvider?() != nil else { return }
        let hitTolerance = 9 * pointScale

        // 点中已有标注：保持当前标注工具不变，直接选中并可拖动、删除
        if let hit = session.hitTestForToolSelection(at: capPoint, tolerance: hitTolerance) {
            session.selectExistingKeepingTool(id: hit)
            if let original = session.beginMovingSelectedAnnotation() {
                movingAnnotationID = hit
                movingStartCapture = capPoint
                movingOriginalAnnotation = original
            }
            needsDisplay = true
            return
        }
        session.selectAnnotation(id: nil)

        if kind == .text {
            beginTextEditing(atViewPoint: viewPoint, capturePoint: capPoint)
            return
        }
        if kind == .number {
            guard let now = session.timeProvider?() else { return }
            let fontPx = session.currentFontSize * pointScale
            let d = fontPx * 1.7
            var ann = Annotation(kind: .number)
            ann.color = session.currentColor
            ann.fontSize = session.currentFontSize
            ann.lineWidth = session.currentLineWidth
            ann.number = session.nextNumber()
            let cx = min(max(capPoint.x, d / 2), max(d / 2, captureSize.width - d / 2))
            let cy = min(max(capPoint.y, d / 2), max(d / 2, captureSize.height - d / 2))
            ann.rect = CGRect(x: cx - d / 2, y: cy - d / 2, width: d, height: d)
            session.addAnnotation(ann, startTime: now, finishTime: now)
            return
        }

        guard session.startDraft(kind: kind, at: capPoint) else { return }
        dragStartCapture = capPoint
        draftKind = kind
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let session else { return }
        let viewPoint = convert(event.locationInWindow, from: nil)
        let capPoint = capturePoint(fromView: viewPoint)
        if movingAnnotationID != nil, let original = movingOriginalAnnotation, let start = movingStartCapture {
            let delta = CGPoint(x: capPoint.x - start.x, y: capPoint.y - start.y)
            let moved = session.translated(original, delta: delta, captureSize: captureSize)
            session.updateSelectedAnnotationGeometry(moved)
            needsDisplay = true
            return
        }
        guard let kind = draftKind, let start = dragStartCapture else { return }
        session.updateDraftGeometry(kind: kind, start: start, current: capPoint,
                                    shift: event.modifierFlags.contains(.shift))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let session else { return }
        if movingAnnotationID != nil {
            session.finishMovingSelectedAnnotation()
            movingAnnotationID = nil
            movingStartCapture = nil
            movingOriginalAnnotation = nil
            return
        }
        guard draftKind != nil else { return }
        session.commitDraft(unit: pointScale)
        dragStartCapture = nil
        draftKind = nil
        needsDisplay = true
    }

    // MARK: - 文字标注输入

    private func beginTextEditing(atViewPoint viewPoint: CGPoint, capturePoint: CGPoint) {
        guard let session, let now = session.timeProvider?() else { return }
        textStartCapture = capturePoint
        textStartTime = now
        session.isEditingText = true
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        let fontSize = session.currentFontSize
        let fieldHeight = max(24, fontSize * 1.55)
        let field = NSTextField(frame: NSRect(x: viewPoint.x, y: viewPoint.y - 2,
                                              width: 240, height: fieldHeight))
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        field.textColor = session.currentColor.nsColor
        field.delegate = self
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.stringValue = ""
        addSubview(field)
        editingField = field

        AppActivation.bringToFront()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(field)
    }

    private func commitText(cancel: Bool) {
        guard !isCommittingText else { return }
        isCommittingText = true
        defer { isCommittingText = false }
        guard let field = editingField else {
            discardTextEditor(restoreApp: false)
            return
        }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let startCap = textStartCapture
        let startTime = textStartTime
        let activeSession = session
        let finishTime = max(startTime, activeSession?.timeProvider?() ?? startTime)
        discardTextEditor(restoreApp: true)
        if !cancel, !text.isEmpty, let origin = startCap, let activeSession {
            let fontPx = activeSession.currentFontSize * pointScale
            let measured = TextMetrics.measure(text, fontSizePx: fontPx, weight: .semibold).size
            var ann = Annotation(kind: .text)
            ann.text = text
            ann.color = activeSession.currentColor
            ann.fontSize = activeSession.currentFontSize
            ann.lineWidth = activeSession.currentLineWidth
            let w = max(measured.width, fontPx * 0.5)
            let h = max(measured.height, fontPx * 1.2)
            let x = min(max(origin.x, 0), max(0, captureSize.width - w))
            let y = min(max(origin.y, 0), max(0, captureSize.height - h))
            ann.rect = CGRect(x: x, y: y, width: w, height: h)
            activeSession.addAnnotation(ann, startTime: startTime, finishTime: finishTime)
        }
        needsDisplay = true
    }

    private func discardTextEditor(restoreApp: Bool) {
        if let field = editingField {
            field.delegate = nil
            field.removeFromSuperview()
            editingField = nil
        }
        textStartCapture = nil
        session?.isEditingText = false
        if restoreApp {
            window?.makeFirstResponder(nil)
            let target = previousApp
            previousApp = nil
            if let target, target.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                DispatchQueue.main.async {
                    target.activate(options: [])
                }
            }
        } else {
            previousApp = nil
        }
    }

    /// 停止录制前把正在编辑的文字提交进去
    func commitActiveTextIfNeeded() {
        if editingField != nil {
            commitText(cancel: false)
        }
    }

    func cancelActiveTextEditing() {
        if editingField != nil {
            commitText(cancel: false)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitText(cancel: false)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            commitText(cancel: true)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if editingField != nil {
            commitText(cancel: false)
        }
    }
}
