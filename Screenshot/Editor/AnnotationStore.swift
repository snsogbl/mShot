//
//  AnnotationStore.swift
//  职责：标注编辑器的状态中心（ObservableObject）。
//  管理：标注列表、选中项、当前工具与样式、缩放、撤销/重做栈、文本编辑状态，
//        以及新增/删除/移动/缩放/图层顺序/样式修改等所有可撤销操作。
//  撤销策略：拖拽与滑块用 beginMutation/endMutation 合并为一步；离散操作用 updateWithUndo 记一步。
//  坐标：图像像素坐标（左上原点），缩放只发生在画布视图层。
//

import AppKit
import Combine
import CoreGraphics
import Foundation

enum EditHandle: Hashable {
    case box(ResizeHandle)
    case lineStart
    case lineEnd
}

enum LayerDirection {
    case up
    case down
    case front
    case back
}

@MainActor
final class AnnotationStore: ObservableObject {
    private(set) var baseImage: CGImage
    private(set) var imageScale: CGFloat
    private(set) var pixelWidth: Int
    private(set) var pixelHeight: Int
    let settings: AppSettings

    @Published private(set) var annotations: [Annotation] = []
    @Published var selectedID: UUID?
    @Published var activeTool: EditorTool = .pointer
    /// 合并工具组上次选择的形态（例如画笔/直线组记住直线），键为组默认工具的 rawValue
    @Published private var toolVariantSelections: [String: AnnotationKind] = [:]
    @Published var currentColor: RGBAColor
    @Published var currentLineWidth: CGFloat
    @Published var currentFontSize: CGFloat = 18
    @Published var currentBlockSize: CGFloat
    @Published var currentMosaicBrush: CGFloat = 24
    @Published var currentWatermarkOpacity: Double = 0.55
    @Published var currentMagnifierZoom: CGFloat
    @Published var zoom: CGFloat = 1.0
    @Published var editingTextID: UUID?
    /// 刚创建的序号标记 id：用于让内联样式栏自动聚焦其「编号图注」输入框
    @Published var numberNoteFocusID: UUID?
    @Published private(set) var canUndo: Bool = false
    @Published private(set) var canRedo: Bool = false
    /// 请求画布重新适配窗口（工具栏"适应窗口"按钮）
    @Published var fitRequestToken = UUID()
    /// 自动打码识别中
    @Published private(set) var isAutoRedacting: Bool = false
    /// 当前仍处于"自动打码"状态（可整体取消）的标注数量
    @Published private(set) var autoRedactedCount: Int = 0

    private var undoStack: [[Annotation]] = []
    private var redoStack: [[Annotation]] = []
    private var pendingUndo: [Annotation]?
    private let maxUndoCount = 60
    private var autoRedactIDs: Set<UUID> = []
    private var autoRedactTask: Task<Void, Never>?
    private var autoRedactCancellation: AutoRedactCancellationToken?
    private var autoRedactGeneration = UUID()

    init(baseImage: CGImage, imageScale: CGFloat, settings: AppSettings) {
        self.baseImage = baseImage
        self.imageScale = max(0.5, imageScale)
        self.pixelWidth = baseImage.width
        self.pixelHeight = baseImage.height
        self.settings = settings
        self.currentColor = settings.defaultAnnotationColor
        self.currentLineWidth = CGFloat(max(1, settings.arrowThickness))
        self.currentBlockSize = CGFloat(max(2, settings.mosaicBlockSize))
        self.currentMagnifierZoom = CGFloat(max(1.1, settings.magnifierZoom))
    }

    var selectedAnnotation: Annotation? {
        guard let id = selectedID else { return nil }
        return annotations.first(where: { $0.id == id })
    }

    var imageRect: CGRect {
        CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
    }

    func annotation(with id: UUID) -> Annotation? {
        annotations.first(where: { $0.id == id })
    }

    private func index(of id: UUID) -> Int? {
        annotations.firstIndex(where: { $0.id == id })
    }

    /// 重新调整选区后更新底图，并按 transform 把已有标注映射到新的图像坐标
    func replaceBaseImage(_ image: CGImage, imageScale: CGFloat, transform: (inout Annotation) -> Void) {
        cancelAutoRedactDetection()
        baseImage = image
        self.imageScale = max(0.5, imageScale)
        pixelWidth = image.width
        pixelHeight = image.height
        undoStack.removeAll()
        redoStack.removeAll()
        pendingUndo = nil
        updateUndoFlags()
        var copy = annotations
        for i in copy.indices {
            transform(&copy[i])
        }
        annotations = copy
        selectedID = nil
        editingTextID = nil
        refreshAutoRedactedCount()
        objectWillChange.send()
    }

    // MARK: - 撤销 / 重做

    private func updateUndoFlags() {
        if canUndo != !undoStack.isEmpty { canUndo = !undoStack.isEmpty }
        if canRedo != !redoStack.isEmpty { canRedo = !redoStack.isEmpty }
    }

    /// 开始一次连续修改（拖拽/滑块）：记录修改前快照，多次 liveUpdate 在 endMutation 时合并为一步撤销
    func beginMutation() {
        if pendingUndo == nil {
            pendingUndo = annotations
        }
    }

    func endMutation() {
        guard let before = pendingUndo else { return }
        pendingUndo = nil
        if before != annotations {
            // 用户手动拖动/缩放过自动打码马赛克后，转为手动标注，取消自动打码时不再删除它
            convertEditedAutoAnnotations(before: before)
            undoStack.append(before)
            if undoStack.count > maxUndoCount { undoStack.removeFirst(undoStack.count - maxUndoCount) }
            redoStack.removeAll()
            updateUndoFlags()
            refreshAutoRedactedCount()
        }
    }

    private func convertEditedAutoAnnotations(before: [Annotation]) {
        guard !autoRedactIDs.isEmpty else { return }
        let oldByID = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        for ann in annotations where autoRedactIDs.contains(ann.id) {
            if let old = oldByID[ann.id], old != ann {
                autoRedactIDs.remove(ann.id)
            }
        }
    }

    private func refreshAutoRedactedCount() {
        let count = annotations.reduce(0) { $0 + (autoRedactIDs.contains($1.id) ? 1 : 0) }
        if autoRedactedCount != count { autoRedactedCount = count }
    }

    /// 离散操作：自动记录撤销快照后修改
    private func prepareChange() {
        if pendingUndo != nil { return }
        undoStack.append(annotations)
        if undoStack.count > maxUndoCount { undoStack.removeFirst(undoStack.count - maxUndoCount) }
        redoStack.removeAll()
        updateUndoFlags()
    }

    private func replaceAnnotations(_ newValue: [Annotation]) {
        annotations = newValue
        if let id = selectedID, !newValue.contains(where: { $0.id == id }) {
            selectedID = nil
        }
        if let editID = editingTextID, !newValue.contains(where: { $0.id == editID }) {
            editingTextID = nil
        }
        refreshAutoRedactedCount()
    }

    private func updateWithUndo(_ body: (inout [Annotation]) -> Void) {
        prepareChange()
        var copy = annotations
        body(&copy)
        replaceAnnotations(copy)
    }

    /// 手势中的实时修改（不单独记撤销，由 beginMutation/endMutation 包裹）
    func liveUpdate(_ body: (inout [Annotation]) -> Void) {
        var copy = annotations
        body(&copy)
        annotations = copy
    }

    func undo() {
        guard pendingUndo == nil, let previous = undoStack.popLast() else { return }
        redoStack.append(annotations)
        replaceAnnotations(previous)
        updateUndoFlags()
    }

    func redo() {
        guard pendingUndo == nil, let next = redoStack.popLast() else { return }
        undoStack.append(annotations)
        replaceAnnotations(next)
        updateUndoFlags()
    }

    // MARK: - 选中 / 工具栏

    func select(_ id: UUID?) {
        if selectedID == id { return }
        if editingTextID != nil, editingTextID != id {
            finishTextEditing()
        }
        numberNoteFocusID = nil
        selectedID = id
        if let ann = selectedAnnotation {
            syncCurrentStyle(from: ann)
        }
    }

    private func syncCurrentStyle(from ann: Annotation) {
        if ann.usesColor { currentColor = ann.color }
        if ann.usesLineWidth { currentLineWidth = ann.lineWidth }
        if ann.usesFontSize { currentFontSize = ann.fontSize }
        if ann.kind == .mosaic {
            currentBlockSize = ann.blockSize
            currentMosaicBrush = ann.lineWidth
        }
        if ann.kind == .textWatermark || ann.kind == .imageWatermark {
            currentWatermarkOpacity = ann.color.a
        }
        if ann.kind == .magnifier { currentMagnifierZoom = ann.magnifierZoom }
    }

    func syncStyleFromSelection() {
        if let ann = selectedAnnotation {
            syncCurrentStyle(from: ann)
        }
    }

    func setTool(_ tool: EditorTool) {
        if editingTextID != nil { finishTextEditing() }
        activeTool = tool
        if tool == .pointer {
            // 保持当前选中，方便继续调整
        } else {
            selectedID = nil
        }
    }

    // MARK: - 合并工具（画笔/直线、空心矩形/实心矩形）

    func preferredKind(for item: AnnotationToolItem) -> AnnotationKind {
        toolVariantSelections[item.defaultKind.rawValue] ?? item.defaultKind
    }

    func activeKind(in item: AnnotationToolItem) -> AnnotationKind? {
        if case .annotation(let kind) = activeTool, item.kinds.contains(kind) {
            return kind
        }
        return nil
    }

    /// 点击工具栏合并按钮：使用该组当前记住的形态（默认画笔 / 空心矩形）
    func selectGroupedTool(_ item: AnnotationToolItem) {
        selectToolVariant(preferredKind(for: item))
    }

    /// 切换合并工具形态并激活该工具
    func selectToolVariant(_ kind: AnnotationKind) {
        if let group = AnnotationKind.mergedGroup(containing: kind) {
            toolVariantSelections[group.defaultKind.rawValue] = kind
        }
        setTool(.annotation(kind))
    }

    func resetStyleFromSettings() {
        currentColor = settings.defaultAnnotationColor
        currentLineWidth = CGFloat(settings.arrowThickness)
        currentBlockSize = CGFloat(settings.mosaicBlockSize)
        currentMagnifierZoom = CGFloat(settings.magnifierZoom)
    }

    // MARK: - 几何辅助

    /// 某个标注的缩放手柄（图像坐标）
    func handles(for ann: Annotation) -> [(EditHandle, CGPoint)] {
        if ann.kind == .textWatermark || ann.kind == .imageWatermark { return [] }
        if ann.kind == .line || ann.kind == .arrow {
            return [(.lineStart, ann.start), (.lineEnd, ann.end)]
        }
        let r = ann.bounds
        let midX = r.midX
        let midY = r.midY
        // 图像坐标 y 向下：top = minY，bottom = maxY
        return [
            (.box(.topLeft), CGPoint(x: r.minX, y: r.minY)),
            (.box(.top), CGPoint(x: midX, y: r.minY)),
            (.box(.topRight), CGPoint(x: r.maxX, y: r.minY)),
            (.box(.right), CGPoint(x: r.maxX, y: midY)),
            (.box(.bottomRight), CGPoint(x: r.maxX, y: r.maxY)),
            (.box(.bottom), CGPoint(x: midX, y: r.maxY)),
            (.box(.bottomLeft), CGPoint(x: r.minX, y: r.maxY)),
            (.box(.left), CGPoint(x: r.minX, y: midY))
        ]
    }

    /// 命中选中标注的手柄
    func hitHandle(at point: CGPoint, tolerance: CGFloat) -> (UUID, EditHandle)? {
        guard let id = selectedID, let ann = annotation(with: id) else { return nil }
        let handles = handles(for: ann)
        var best: (EditHandle, CGFloat)?
        for (handle, pt) in handles {
            let d = hypot(point.x - pt.x, point.y - pt.y)
            if d <= tolerance, d < (best?.1 ?? .greatestFiniteMagnitude) {
                best = (handle, d)
            }
        }
        if let best { return (id, best.0) }
        return nil
    }

    /// 工具激活时点击已有标注的命中测试：只认实际可见/可交互区域，避免大矩形内部抢走点击。
    func hitTestForToolSelection(at point: CGPoint, tolerance: CGFloat) -> UUID? {
        let tol = max(1, tolerance)
        // 马赛克工具激活时跳过已有马赛克：允许在同一片区域反复涂抹叠加，
        // 而不是点中旧马赛克后变成选中/拖动。需要选中/移动马赛克时切到「选择」工具。
        let skippingMosaic = activeTool == .annotation(.mosaic)
        for ann in annotations.reversed() {
            if skippingMosaic, ann.kind == .mosaic { continue }
            let lw = max(1, ann.lineWidth * imageScale)
            switch ann.kind {
            case .line, .arrow:
                let limit = max(lw / 2 + tol * 0.5, tol)
                if distanceToSegment(point, ann.start, ann.end) <= limit { return ann.id }
            case .pen:
                let limit = max(lw / 2 + tol * 0.5, tol)
                if ann.points.count == 1 {
                    if hypot(point.x - ann.points[0].x, point.y - ann.points[0].y) <= limit { return ann.id }
                } else if ann.points.count > 1 {
                    for i in 1..<ann.points.count {
                        if distanceToSegment(point, ann.points[i - 1], ann.points[i]) <= limit { return ann.id }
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
            default:
                let pad = max(tol, 2) + (ann.kind == .number ? 0 : 2)
                if ann.bounds.insetBy(dx: -pad, dy: -pad).contains(point) { return ann.id }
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

    /// 命中标注（从最上层往下找）
    func hitTest(at point: CGPoint, tolerance: CGFloat) -> UUID? {
        for ann in annotations.reversed() {
            if ann.kind == .line || ann.kind == .arrow {
                let lwPx = max(4, ann.lineWidth * imageScale)
                if distanceToSegment(point, ann.start, ann.end) <= tolerance + lwPx / 2 {
                    return ann.id
                }
            } else if ann.kind == .pen {
                if ann.bounds.insetBy(dx: -tolerance - max(4, ann.lineWidth * imageScale) / 2,
                                      dy: -tolerance - max(4, ann.lineWidth * imageScale) / 2).contains(point) {
                    return ann.id
                }
            } else {
                let pad = max(tolerance, 2) + (ann.kind == .number ? 0 : 2)
                if ann.bounds.insetBy(dx: -pad, dy: -pad).contains(point) {
                    return ann.id
                }
            }
        }
        return nil
    }

    private func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        if len2 <= 0.0001 { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        let proj = CGPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(p.x - proj.x, p.y - proj.y)
    }

    // MARK: - 新增

    func nextNumber() -> Int {
        let maxNumber = annotations.compactMap { $0.kind == .number ? $0.number : nil }.max() ?? 0
        return maxNumber + 1
    }

    /// 创建拖拽类标注的初始草稿（由画布在拖拽过程中更新，松手后提交）
    func makeDraft(kind: AnnotationKind, at point: CGPoint) -> Annotation {
        var ann = Annotation(kind: kind)
        ann.color = currentColor
        ann.lineWidth = currentLineWidth
        ann.fontSize = currentFontSize
        ann.blockSize = currentBlockSize
        ann.magnifierZoom = currentMagnifierZoom
        switch kind {
        case .line, .arrow:
            ann.start = point
            ann.end = point
        case .pen:
            ann.points = [point]
        case .mosaic:
            ann.lineWidth = currentMosaicBrush
            ann.points = [point]
            let r = max(1, ann.lineWidth * imageScale / 2) + 1
            ann.rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
        default:
            ann.rect = CGRect(origin: point, size: .zero)
        }
        return ann
    }

    /// 根据涂抹轨迹点与画笔宽度更新马赛克包围盒（图像像素坐标）
    func updateMosaicRect(_ ann: inout Annotation) {
        guard ann.kind == .mosaic, !ann.points.isEmpty else { return }
        var minX = ann.points[0].x, maxX = ann.points[0].x
        var minY = ann.points[0].y, maxY = ann.points[0].y
        for p in ann.points.dropFirst() {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        let radius = max(1, ann.lineWidth * imageScale / 2) + 1
        ann.rect = CGRect(x: minX - radius, y: minY - radius,
                          width: max(maxX - minX, 0.5) + radius * 2,
                          height: max(maxY - minY, 0.5) + radius * 2)
    }

    /// 新增标注：默认保持当前工具不切换到指针（方便连续绘制同一类标注），也不自动选中
    func addAnnotation(_ ann: Annotation, select: Bool = false, switchToPointerTool: Bool = false) {
        prepareChange()
        numberNoteFocusID = nil
        var newValue = annotations
        newValue.append(ann)
        replaceAnnotations(newValue)
        if select {
            selectedID = ann.id
            syncCurrentStyle(from: ann)
        } else {
            selectedID = nil
        }
        if switchToPointerTool {
            activeTool = .pointer
        }
    }

    /// 点击创建：序号 / 文字 / 文字水印
    @discardableResult
    func createClickAnnotation(kind: AnnotationKind, at point: CGPoint) -> UUID? {
        switch kind {
        case .number:
            let fontPx = currentFontSize * imageScale
            let d = fontPx * 1.7
            var ann = makeDraft(kind: .number, at: point)
            ann.fontSize = currentFontSize
            ann.number = nextNumber()
            ann.rect = CGRect(x: point.x - d / 2, y: point.y - d / 2, width: d, height: d)
            clampInsideImage(&ann)
            // 自动选中刚放置的序号，方便直接在样式栏/右侧面板填写「编号图注」
            addAnnotation(ann, select: true)
            numberNoteFocusID = ann.id
            return ann.id

        case .text:
            let fontSize = currentFontSize
            let measured = TextMetrics.measure(" ", fontSizePx: fontSize * imageScale, weight: .semibold).size
            var ann = makeDraft(kind: .text, at: point)
            ann.fontSize = fontSize
            ann.text = ""
            ann.rect = CGRect(origin: point, size: CGSize(width: max(measured.width, fontSize * imageScale * 0.5), height: measured.height))
            clampInsideImage(&ann)
            addAnnotation(ann, select: false, switchToPointerTool: false)
            // 立即进入输入状态（新增时撤销已由 addAnnotation 记录，不再重复记一步）；
            // 输入完成后保持当前文字工具，方便连续添加文字
            beginTextEditing(ann.id, isNew: true)
            return ann.id

        case .textWatermark:
            let fontSize = max(currentFontSize * 1.5, 26)
            let text = "仅供内部使用"
            let measured = TextMetrics.measure(text, fontSizePx: fontSize * imageScale, weight: .bold).size
            var ann = makeDraft(kind: .textWatermark, at: point)
            ann.fontSize = fontSize
            ann.text = text
            ann.color = currentColor.withAlpha(currentWatermarkOpacity)
            ann.isTiled = true
            ann.rect = CGRect(x: point.x - measured.width / 2, y: point.y - measured.height / 2, width: measured.width, height: measured.height)
            clampInsideImage(&ann)
            // 文字水印创建后自动选中（但保持文字水印工具激活），这样控制条/属性面板会立刻出现文字内容输入框
            addAnnotation(ann, select: true, switchToPointerTool: false)
            return ann.id

        default:
            return nil
        }
    }

    /// 图片水印：OpenPanel 选择图片后调用
    @discardableResult
    func addImageWatermark(data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return false }
        let maxW = CGFloat(pixelWidth) * 0.28
        let maxH = CGFloat(pixelHeight) * 0.28
        let aspect = CGFloat(w / h)
        var targetW = maxW
        var targetH = targetW / aspect
        if targetH > maxH {
            targetH = maxH
            targetW = targetH * aspect
        }
        let margin = 28 * imageScale
        var ann = makeDraft(kind: .imageWatermark, at: .zero)
        ann.imageData = data
        ann.isTiled = true
        ann.color = ann.color.withAlpha(currentWatermarkOpacity)
        ann.rect = CGRect(x: CGFloat(pixelWidth) - targetW - margin,
                          y: CGFloat(pixelHeight) - targetH - margin,
                          width: targetW,
                          height: targetH)
        clampInsideImage(&ann)
        // 图片水印添加后切到指针并自动选中，方便立即拖动/缩放手柄调整位置
        addAnnotation(ann, select: true, switchToPointerTool: true)
        return true
    }

    // MARK: - 删除 / 图层

    func deleteSelected() {
        guard let id = selectedID, index(of: id) != nil else { return }
        if editingTextID == id { editingTextID = nil }
        updateWithUndo { arr in arr.removeAll(where: { $0.id == id }) }
        selectedID = nil
    }

    /// 取消刚由单击创建的标注（例如序号工具下双击确认截图时，第一下单击产生的临时序号）。
    /// 只有在它确实是最近一次且唯一新增的标注时才移除，不污染撤销栈。
    @discardableResult
    func discardLastCreatedAnnotation(id: UUID) -> Bool {
        guard pendingUndo == nil,
              annotations.last?.id == id,
              let previous = undoStack.last,
              previous.count == annotations.count - 1,
              !previous.contains(where: { $0.id == id }) else { return false }
        undoStack.removeLast()
        redoStack.removeAll()
        replaceAnnotations(previous)
        if numberNoteFocusID == id { numberNoteFocusID = nil }
        updateUndoFlags()
        return true
    }

    func moveLayer(_ direction: LayerDirection) {
        guard let id = selectedID, let idx = index(of: id) else { return }
        let count = annotations.count
        var target: Int
        switch direction {
        case .up: target = min(count - 1, idx + 1)
        case .down: target = max(0, idx - 1)
        case .front: target = count - 1
        case .back: target = 0
        }
        guard target != idx else { return }
        updateWithUndo { arr in
            let item = arr.remove(at: idx)
            let insertAt = max(0, min(arr.count, target))
            arr.insert(item, at: insertAt)
        }
    }

    // MARK: - 拖动 / 缩放几何

    /// 平移标注（自动限制在图像范围内）
    func translated(_ initial: Annotation, delta: CGPoint) -> Annotation {
        // 水印始终平铺整张图，不可调整位置
        guard initial.kind != .textWatermark, initial.kind != .imageWatermark else { return initial }
        var ann = initial
        let b = initial.bounds
        var dx = delta.x
        var dy = delta.y
        if b.width <= CGFloat(pixelWidth) {
            dx = min(max(dx, -b.minX), CGFloat(pixelWidth) - b.maxX)
        }
        if b.height <= CGFloat(pixelHeight) {
            dy = min(max(dy, -b.minY), CGFloat(pixelHeight) - b.maxY)
        }
        switch ann.kind {
        case .line, .arrow:
            ann.start = CGPoint(x: initial.start.x + dx, y: initial.start.y + dy)
            ann.end = CGPoint(x: initial.end.x + dx, y: initial.end.y + dy)
        case .pen:
            ann.points = initial.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        case .mosaic:
            if !initial.points.isEmpty {
                ann.points = initial.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            }
            ann.rect = initial.rect.offsetBy(dx: dx, dy: dy)
        default:
            ann.rect = initial.rect.offsetBy(dx: dx, dy: dy)
        }
        return ann
    }

    /// 根据拖拽后的新包围框缩放手柄对应的标注
    func resized(_ initial: Annotation, handle: EditHandle, newBounds: CGRect) -> Annotation {
        guard initial.kind != .textWatermark, initial.kind != .imageWatermark else { return initial }
        var ann = initial
        let old = initial.bounds
        let new = newBounds.standardized
        switch handle {
        case .lineStart:
            ann.start = CGPoint(x: new.minX, y: new.minY)
        case .lineEnd:
            ann.end = CGPoint(x: new.maxX, y: new.maxY)
        case .box:
            switch ann.kind {
            case .pen, .mosaic:
                let sx = old.width > 0.01 ? new.width / old.width : 1
                let sy = old.height > 0.01 ? new.height / old.height : 1
                if !initial.points.isEmpty {
                    ann.points = initial.points.map {
                        CGPoint(x: new.minX + ($0.x - old.minX) * sx,
                                y: new.minY + ($0.y - old.minY) * sy)
                    }
                }
                if ann.kind == .mosaic {
                    let avg = (sx + sy) / 2
                    ann.lineWidth = min(max(initial.lineWidth * avg, 4), 80)
                    ann.rect = new
                }
            case .text, .textWatermark:
                let factor = old.height > 0.01 ? new.height / old.height : 1
                let newFont = min(max(initial.fontSize * factor, 8), 220)
                ann.fontSize = newFont
                let measured = TextMetrics.measure(initial.text.isEmpty ? " " : initial.text,
                                                   fontSizePx: newFont * imageScale,
                                                   weight: TextMetrics.weight(for: initial.kind)).size
                ann.rect = CGRect(x: new.minX, y: new.minY,
                                  width: max(measured.width, newFont * imageScale * 0.35),
                                  height: measured.height)
            case .number:
                let factor = old.height > 0.01 ? new.height / old.height : 1
                let newFont = min(max(initial.fontSize * factor, 8), 220)
                let d = newFont * imageScale * 1.7
                ann.fontSize = newFont
                ann.rect = CGRect(x: new.midX - d / 2, y: new.midY - d / 2, width: d, height: d)
            default:
                ann.rect = new
            }
        }
        return ann
    }

    private func clampInsideImage(_ ann: inout Annotation) {
        ann = translated(ann, delta: .zero)
    }

    // MARK: - 样式修改（作用到选中标注并同步为新标注默认值）

    func applyColor(_ color: RGBAColor) {
        currentColor = color
        guard let id = selectedID, let idx = index(of: id) else { return }
        let ann = annotations[idx]
        guard ann.usesColor else { return }
        var newColor = color
        if ann.kind == .textWatermark {
            newColor = color.withAlpha(min(ann.color.a, 0.8))
        }
        guard newColor != ann.color else { return }
        updateWithUndo { arr in arr[idx].color = newColor }
    }

    func applyLineWidth(_ width: CGFloat) {
        let clamped = min(max(width, 1), 24)
        currentLineWidth = clamped
        guard let id = selectedID, let idx = index(of: id), annotations[idx].usesLineWidth else { return }
        guard annotations[idx].lineWidth != clamped else { return }
        updateWithUndo { arr in arr[idx].lineWidth = clamped }
    }

    func applyFontSize(_ size: CGFloat) {
        let clamped = min(max(size, 8), 160)
        currentFontSize = clamped
        guard let id = selectedID, let idx = index(of: id), annotations[idx].usesFontSize else { return }
        let initial = annotations[idx]
        guard initial.fontSize != clamped else { return }
        updateWithUndo { arr in
            var ann = initial
            ann.fontSize = clamped
            if ann.kind == .number {
                let d = clamped * self.imageScale * 1.7
                ann.rect = CGRect(x: ann.rect.midX - d / 2, y: ann.rect.midY - d / 2, width: d, height: d)
            } else {
                let measured = TextMetrics.measure(ann.text.isEmpty ? " " : ann.text,
                                                   fontSizePx: clamped * self.imageScale,
                                                   weight: TextMetrics.weight(for: ann.kind)).size
                ann.rect.size = CGSize(width: max(measured.width, clamped * self.imageScale * 0.35), height: measured.height)
            }
            arr[idx] = ann
        }
    }

    func applyBlockSize(_ size: CGFloat) {
        let clamped = min(max(size, 2), 80)
        currentBlockSize = clamped
        guard let id = selectedID, let idx = index(of: id), annotations[idx].kind == .mosaic else { return }
        guard annotations[idx].blockSize != clamped else { return }
        if autoRedactIDs.remove(id) != nil { refreshAutoRedactedCount() }
        updateWithUndo { arr in arr[idx].blockSize = clamped }
    }

    func applyWatermarkOpacity(_ opacity: Double) {
        let clamped = min(max(opacity, 0.05), 1.0)
        currentWatermarkOpacity = clamped
        guard let id = selectedID, let idx = index(of: id) else { return }
        let kind = annotations[idx].kind
        guard kind == .textWatermark || kind == .imageWatermark else { return }
        guard abs(annotations[idx].color.a - clamped) > 0.001 else { return }
        updateWithUndo { arr in
            arr[idx].color = arr[idx].color.withAlpha(clamped)
        }
    }

    func applyMosaicBrushWidth(_ width: CGFloat) {
        let clamped = min(max(width, 4), 80)
        currentMosaicBrush = clamped
        guard let id = selectedID, let idx = index(of: id), annotations[idx].kind == .mosaic else { return }
        guard annotations[idx].lineWidth != clamped else { return }
        if autoRedactIDs.remove(id) != nil { refreshAutoRedactedCount() }
        let initial = annotations[idx]
        updateWithUndo { arr in
            var ann = initial
            ann.lineWidth = clamped
            self.updateMosaicRect(&ann)
            arr[idx] = ann
        }
    }

    func applyMagnifierZoom(_ zoom: CGFloat) {
        let clamped = min(max(zoom, 1.1), 5)
        currentMagnifierZoom = clamped
        guard let id = selectedID, let idx = index(of: id), annotations[idx].kind == .magnifier else { return }
        guard annotations[idx].magnifierZoom != clamped else { return }
        updateWithUndo { arr in arr[idx].magnifierZoom = clamped }
    }

    /// 设置选中序号标记的说明文字（编号图注），导出时按序号汇总到截图右下角
    func applyNumberNote(_ note: String) {
        guard let id = selectedID, let idx = index(of: id), annotations[idx].kind == .number else { return }
        let normalized = note
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let limited = String(normalized.prefix(120))
        let value: String? = limited.isEmpty ? nil : limited
        guard (annotations[idx].numberNote ?? "") != (value ?? "") else { return }
        updateWithUndo { arr in
            arr[idx].numberNote = value
        }
        if numberNoteFocusID == id { numberNoteFocusID = nil }
    }

    func applyText(_ text: String) {
        guard let id = selectedID, let idx = index(of: id), annotations[idx].isTextEditable else { return }
        let initial = annotations[idx]
        guard initial.text != text else { return }
        updateWithUndo { arr in
            var ann = initial
            ann.text = text
            let measured = TextMetrics.measure(text.isEmpty ? " " : text,
                                               fontSizePx: ann.fontSize * self.imageScale,
                                               weight: TextMetrics.weight(for: ann.kind)).size
            ann.rect.size = CGSize(width: max(measured.width, ann.fontSize * self.imageScale * 0.35), height: measured.height)
            arr[idx] = ann
        }
    }

    // MARK: - 画布内文字编辑

    func beginTextEditing(_ id: UUID, isNew: Bool = false) {
        guard let ann = annotation(with: id), ann.kind == .text else { return }
        if editingTextID == id { return }
        if editingTextID != nil { finishTextEditing() }
        selectedID = id
        if !isNew {
            beginMutation()
        }
        editingTextID = id
    }

    func updateTextLive(id: UUID, text: String) {
        guard let idx = index(of: id) else { return }
        liveUpdate { arr in
            arr[idx].text = text
            let ann = arr[idx]
            let measured = TextMetrics.measure(text.isEmpty ? " " : text,
                                               fontSizePx: ann.fontSize * self.imageScale,
                                               weight: .semibold).size
            arr[idx].rect.size = CGSize(width: max(measured.width, ann.fontSize * self.imageScale * 0.5), height: measured.height)
        }
    }

    func finishTextEditing() {
        guard let id = editingTextID else { return }
        editingTextID = nil
        if let idx = index(of: id) {
            let text = annotations[idx].text
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var copy = annotations
                copy.remove(at: idx)
                annotations = copy
                if selectedID == id { selectedID = nil }
            }
        }
        endMutation()
        // 清理"新增空文字后又删除"产生的无意义撤销记录
        if let last = undoStack.last, last == annotations {
            undoStack.removeLast()
            updateUndoFlags()
        }
        // 使用文字工具连续输入时，结束后不保留选中状态（避免显示上一个文字的选中框）
        if activeTool != .pointer, selectedID != nil {
            selectedID = nil
        }
    }

    // MARK: - 自动打码

    /// 标注栏魔法棒按钮：已自动打码时点击取消，否则立即识别并打码（可反复切换）
    func toggleAutoRedact() {
        guard !isAutoRedacting else { return }
        if autoRedactedCount > 0 {
            cancelAutoRedact()
        } else {
            startAutoRedact(showEmptyToast: true, showResultToast: true)
        }
    }

    /// 开始本地自动识别敏感信息并生成马赛克（不阻塞用户操作）。
    /// - Parameter delay: 自动触发时可延迟片刻启动，给用户优先使用文字识别等交互操作的机会
    func startAutoRedact(showEmptyToast: Bool = false, showResultToast: Bool = true, delay: TimeInterval = 0) {
        guard !isAutoRedacting else { return }
        let generation = UUID()
        autoRedactGeneration = generation
        isAutoRedacting = true

        let image = baseImage
        let scale = imageScale
        let keywords = settings.autoRedactKeywordList
        let cancellation = AutoRedactCancellationToken()
        autoRedactCancellation = cancellation
        autoRedactTask = Task { [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
            }
            let result = await AutoRedactService.detectSensitiveRegions(
                in: image,
                imageScale: scale,
                customKeywords: keywords,
                cancellation: cancellation
            )
            guard let self, self.autoRedactGeneration == generation else { return }
            // 先确保结束“识别中”状态，任何异常分支都不会让按钮一直转圈
            self.isAutoRedacting = false
            self.autoRedactTask = nil
            guard !Task.isCancelled else { return }
            guard let matches = result else {
                if showResultToast {
                    ToastPresenter.shared.show("自动打码识别失败或超时，请重试", duration: 2.4)
                }
                return
            }
            self.applyAutoRedactMatches(matches, showEmptyToast: showEmptyToast, showResultToast: showResultToast)
        }
    }

    /// 取消仍在进行的识别任务（仅作废结果，不中断底层 Vision 请求，避免破坏系统 TextRecognition 状态）
    func cancelAutoRedactDetection() {
        guard isAutoRedacting else { return }
        autoRedactGeneration = UUID()
        autoRedactCancellation?.cancel()
        autoRedactCancellation = nil
        autoRedactTask?.cancel()
        autoRedactTask = nil
        isAutoRedacting = false
    }

    private func applyAutoRedactMatches(_ matches: [AutoRedactMatch],
                                        showEmptyToast: Bool,
                                        showResultToast: Bool) {
        let existingRects = annotations.filter { $0.kind == .mosaic }.map { $0.rect }
        let mosaics = AutoRedactService.makeMosaicAnnotations(
            matches: matches,
            existingMosaicRects: existingRects,
            blockSize: currentBlockSize,
            brushWidth: currentMosaicBrush
        )
        guard !mosaics.isEmpty else {
            guard showResultToast else { return }
            if matches.isEmpty {
                if showEmptyToast {
                    ToastPresenter.shared.show("未检测到敏感信息", duration: 1.8)
                }
            } else {
                ToastPresenter.shared.show("检测到的敏感区域已全部打码", duration: 1.8)
            }
            return
        }
        autoRedactIDs.formUnion(mosaics.map { $0.id })
        prepareChange()
        var copy = annotations
        copy.append(contentsOf: mosaics)
        replaceAnnotations(copy)
        if showResultToast {
            ToastPresenter.shared.show("已自动打码 \(mosaics.count) 处敏感信息", duration: 2.2)
        }
    }

    /// 仅移除自动生成的马赛克，保留用户手动添加/修改的标注
    private func cancelAutoRedact() {
        let ids = autoRedactIDs
        guard annotations.contains(where: { ids.contains($0.id) }) else { return }
        updateWithUndo { arr in
            arr.removeAll { ids.contains($0.id) }
        }
        autoRedactIDs.removeAll()
        refreshAutoRedactedCount()
        ToastPresenter.shared.show("已取消自动打码", duration: 1.8)
    }

    // MARK: - 导出

    func renderAnnotatedImage() -> CGImage {
        ImageExporter.renderAnnotated(base: baseImage, imageScale: imageScale, annotations: annotations)
    }

    @discardableResult
    func copyToPasteboard() -> Bool {
        let image = renderAnnotatedImage()
        ImageExporter.copyToPasteboard(image, scale: imageScale)
        PinController.shared.rememberCopiedImage(image, imageScale: imageScale)
        return !annotations.isEmpty
    }

    func saveAnnotated() throws -> URL {
        let image = renderAnnotatedImage()
        return try ImageExporter.save(image: image,
                                      format: settings.exportFormat,
                                      jpegQuality: settings.jpegQuality,
                                      directory: settings.resolvedSaveDirectoryURL(),
                                      namePrefix: "Screenshot",
                                      suffix: "")
    }

    func saveOriginal() throws -> URL {
        try ImageExporter.save(image: baseImage,
                               format: settings.exportFormat,
                               jpegQuality: settings.jpegQuality,
                               directory: settings.resolvedSaveDirectoryURL(),
                               namePrefix: "Screenshot",
                               suffix: "_原图")
    }
}
