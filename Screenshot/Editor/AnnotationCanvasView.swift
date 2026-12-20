//
//  AnnotationCanvasView.swift
//  职责：标注编辑器的 AppKit 画布（放在 NSScrollView 中作为 documentView）。
//  职责细节：
//  - 负责绘制底图 + 已提交标注 + 正在拖拽的草稿 + 选中框/8 个手柄；
//  - 鼠标：指针工具下选中/拖动/手柄缩放；标注工具下拖拽创建；文字工具点击后就地输入；
//  - 键盘：Delete 删除、Cmd+Z / Cmd+Shift+Z 撤销重做、Esc 取消选中/退出当前工具、方向键微移选中项；
//  - 缩放平移：Cmd+滚轮或双指捏合缩放（以鼠标位置为锚点），普通滚轮/触控板平移由 NSScrollView 处理；
//  - 文字编辑：NSTextField 作为子视图叠加在标注位置，实时同步内容与位置。
//

import AppKit
import CoreGraphics
import Foundation

final class AnnotationCanvasView: NSView, NSTextFieldDelegate {
    static let contentInset: CGFloat = 36

    let store: AnnotationStore

    private enum DragState {
        case none
        case drawing(draft: Annotation, start: CGPoint)
        case moving(id: UUID, initial: Annotation, startPoint: CGPoint)
        case resizing(id: UUID, initial: Annotation, handle: EditHandle, startPoint: CGPoint)
    }

    private var dragState: DragState = .none
    private var draftAnnotation: Annotation?
    /// 图像在 documentView 中的左上角（视图坐标）。视图大于"图像+边距"时通过该偏移实现居中。
    private(set) var imageOrigin: CGPoint = CGPoint(x: AnnotationCanvasView.contentInset, y: AnnotationCanvasView.contentInset)
    private var textField: NSTextField?
    private var trackingArea: NSTrackingArea?

    init(store: AnnotationStore) {
        self.store = store
        super.init(frame: NSRect(origin: .zero, size: CGSize(width: CGFloat(store.pixelWidth) * store.zoom + 2 * Self.contentInset,
                                                            height: CGFloat(store.pixelHeight) * store.zoom + 2 * Self.contentInset)))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - 坐标换算

    private func imagePoint(from event: NSEvent) -> CGPoint {
        let viewPoint = convert(event.locationInWindow, from: nil)
        return imagePoint(fromViewPoint: viewPoint)
    }

    private func imagePoint(fromViewPoint p: CGPoint) -> CGPoint {
        let zoom = max(store.zoom, 0.0001)
        return CGPoint(x: (p.x - imageOrigin.x) / zoom, y: (p.y - imageOrigin.y) / zoom)
    }

    private func clampToImage(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), CGFloat(store.pixelWidth)),
                y: min(max(p.y, 0), CGFloat(store.pixelHeight)))
    }

    // MARK: - 框架同步

    /// documentView 至少与可视区域等大；图像比可视区域小时在视图中居中显示
    func expectedDocumentSize(visibleSize: CGSize) -> CGSize {
        let imgW = CGFloat(store.pixelWidth) * store.zoom
        let imgH = CGFloat(store.pixelHeight) * store.zoom
        return CGSize(width: max(visibleSize.width, imgW + 2 * Self.contentInset),
                      height: max(visibleSize.height, imgH + 2 * Self.contentInset))
    }

    func layoutDocument(visibleSize: CGSize) {
        let imgW = CGFloat(store.pixelWidth) * store.zoom
        let imgH = CGFloat(store.pixelHeight) * store.zoom
        let size = expectedDocumentSize(visibleSize: visibleSize)
        if frame.size != size {
            frame = CGRect(origin: .zero, size: size)
        }
        // 水平方向在左右悬浮工具栏之间的可用画布区域内居中；图片超出可视区域时退回常规边距布局
        let leftReserve: CGFloat = 72
        let rightReserve: CGFloat = 236
        let usableW = visibleSize.width - leftReserve - rightReserve
        let newX: CGFloat
        if size.width > imgW + 2 * Self.contentInset + 0.5, usableW > 80 {
            newX = leftReserve + (usableW - imgW) / 2
        } else {
            newX = (size.width - imgW) / 2
        }
        let newOrigin = CGPoint(x: newX, y: (size.height - imgH) / 2)
        if imageOrigin != newOrigin {
            imageOrigin = newOrigin
            if let id = store.editingTextID, let ann = store.annotation(with: id) {
                updateTextFieldFrame(ann)
            }
        }
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let zoom = max(store.zoom, 0.0001)
        let imageW = CGFloat(store.pixelWidth)
        let imageH = CGFloat(store.pixelHeight)

        // 画布空隙背景
        NSColor(calibratedWhite: 0.13, alpha: 1).setFill()
        bounds.fill()

        ctx.saveGState()
        ctx.translateBy(x: imageOrigin.x, y: imageOrigin.y)
        ctx.scaleBy(x: zoom, y: zoom)

        // 底图
        AnnotationRenderer.drawBase(store.baseImage, in: ctx, rect: CGRect(x: 0, y: 0, width: imageW, height: imageH))

        // 已提交标注 + 正在编辑的文字（隐藏原文字，由输入框显示）
        AnnotationRenderer.draw(annotations: store.annotations,
                                editingTextID: store.editingTextID,
                                in: ctx,
                                baseImage: store.baseImage,
                                imageWidth: imageW,
                                imageHeight: imageH,
                                imageScale: store.imageScale)

        // 拖拽创建中的草稿
        if let draft = draftAnnotation {
            AnnotationRenderer.draw(annotation: draft, in: ctx,
                                    baseImage: store.baseImage,
                                    imageWidth: imageW, imageHeight: imageH,
                                    imageScale: store.imageScale)
        }

        // 选中框与手柄（绘制工具保持激活时，选中已有标注也显示手柄）
        if store.editingTextID == nil,
           let ann = store.selectedAnnotation,
           ann.kind != .textWatermark, ann.kind != .imageWatermark {
            drawSelection(for: ann, zoom: zoom, in: ctx)
        }

        ctx.restoreGState()
    }

    private func drawSelection(for ann: Annotation, zoom: CGFloat, in ctx: CGContext) {
        let b = ann.bounds
        let pad: CGFloat = 3 / zoom
        let outline = b.insetBy(dx: -pad, dy: -pad)
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(3 / zoom)
        ctx.stroke(outline)
        ctx.setStrokeColor(NSColor.systemBlue.cgColor)
        ctx.setLineWidth(1.5 / zoom)
        ctx.stroke(outline)

        let handleSize: CGFloat = 8 / zoom
        for (_, point) in store.handles(for: ann) {
            let r = CGRect(x: point.x - handleSize / 2, y: point.y - handleSize / 2, width: handleSize, height: handleSize)
            let path = CGPath(roundedRect: r, cornerWidth: 2 / zoom, cornerHeight: 2 / zoom, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.5 / zoom)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // MARK: - 鼠标事件

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        commitTextEditorIfNeeded()

        let p = imagePoint(from: event)
        let zoom = max(store.zoom, 0.0001)
        let imageRect = CGRect(x: 0, y: 0, width: CGFloat(store.pixelWidth), height: CGFloat(store.pixelHeight))

        switch store.activeTool {
        case .pointer:
            guard imageRect.insetBy(dx: -10 / zoom, dy: -10 / zoom).contains(p) else {
                store.select(nil)
                needsDisplay = true
                return
            }
            // 双击文字：进入编辑
            if event.clickCount >= 2, let hit = store.hitTest(at: p, tolerance: max(4, 6 / zoom)),
               let ann = store.annotation(with: hit), ann.kind == .text {
                store.select(hit)
                store.beginTextEditing(hit)
                syncTextEditor()
                needsDisplay = true
                return
            }
            // 手柄命中（优先）
            if let (id, handle) = store.hitHandle(at: p, tolerance: max(4, 9 / zoom)),
               let initial = store.annotation(with: id) {
                store.select(id)
                store.beginMutation()
                dragState = .resizing(id: id, initial: initial, handle: handle, startPoint: p)
                needsDisplay = true
                return
            }
            // 标注命中 → 选中并准备拖动
            if let hit = store.hitTest(at: p, tolerance: max(3, 6 / zoom)),
               let initial = store.annotation(with: hit) {
                store.select(hit)
                if initial.kind == .textWatermark || initial.kind == .imageWatermark {
                    needsDisplay = true
                    return
                }
                store.beginMutation()
                dragState = .moving(id: hit, initial: initial, startPoint: p)
                needsDisplay = true
                return
            }
            store.select(nil)
            needsDisplay = true

        case .annotation(let kind):
            let clampedPoint = clampToImage(p)
            let hitTolerance = max(4, 9 / zoom)

            // 1) 已选中标注的手柄：绘制工具保持激活时也能直接缩放
            if let (id, handle) = store.hitHandle(at: clampedPoint, tolerance: hitTolerance),
               let initial = store.annotation(with: id) {
                store.select(id)
                store.beginMutation()
                dragState = .resizing(id: id, initial: initial, handle: handle, startPoint: clampedPoint)
                needsDisplay = true
                return
            }

            // 2) 点中已有标注：保持当前工具不变，直接选中/拖动/删除；双击文字直接编辑
            if let hit = store.hitTestForToolSelection(at: clampedPoint, tolerance: hitTolerance),
               let initial = store.annotation(with: hit) {
                store.select(hit)
                if event.clickCount >= 2, initial.kind == .text {
                    store.beginTextEditing(hit)
                    syncTextEditor()
                    needsDisplay = true
                    return
                }
                if initial.kind == .textWatermark || initial.kind == .imageWatermark {
                    needsDisplay = true
                    return
                }
                store.beginMutation()
                dragState = .moving(id: hit, initial: initial, startPoint: clampedPoint)
                needsDisplay = true
                return
            }

            // 3) 空白处：按当前激活工具创建新标注
            switch kind {
            case .text, .number, .textWatermark:
                store.createClickAnnotation(kind: kind, at: clampedPoint)
                if kind == .text {
                    syncTextEditor()
                }
                needsDisplay = true
            case .imageWatermark:
                // 图片水印通过工具栏按钮触发（打开选择图片面板），不在此处理
                break
            default:
                let draft = store.makeDraft(kind: kind, at: clampedPoint)
                draftAnnotation = draft
                dragState = .drawing(draft: draft, start: clampedPoint)
                needsDisplay = true
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = imagePoint(from: event)
        let zoom = max(store.zoom, 0.0001)
        let shift = event.modifierFlags.contains(.shift)

        switch dragState {
        case .none:
            break

        case .drawing(var draft, let start):
            let current = clampToImage(p)
            switch draft.kind {
            case .line, .arrow:
                var end = current
                if shift {
                    let dx = end.x - start.x
                    let dy = end.y - start.y
                    let angle = atan2(dy, dx)
                    let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
                    let length = hypot(dx, dy)
                    end = CGPoint(x: start.x + cos(snapped) * length, y: start.y + sin(snapped) * length)
                    end = clampToImage(end)
                }
                draft.end = end
            case .pen:
                if let last = draft.points.last {
                    if hypot(current.x - last.x, current.y - last.y) >= max(1, 1.5 / zoom) {
                        draft.points.append(current)
                    }
                } else {
                    draft.points.append(current)
                }
            case .mosaic:
                if let last = draft.points.last {
                    if hypot(current.x - last.x, current.y - last.y) >= max(1, 2 / zoom) {
                        draft.points.append(current)
                    }
                } else {
                    draft.points.append(current)
                }
                store.updateMosaicRect(&draft)
            default:
                var w = abs(current.x - start.x)
                var h = abs(current.y - start.y)
                if shift {
                    let side = max(w, h)
                    w = side
                    h = side
                }
                let x = current.x >= start.x ? start.x : start.x - w
                let y = current.y >= start.y ? start.y : start.y - h
                draft.rect = CGRect(x: x, y: y, width: w, height: h)
            }
            draftAnnotation = draft
            dragState = .drawing(draft: draft, start: start)
            needsDisplay = true

        case .moving(let id, let initial, let startPoint):
            var delta = CGPoint(x: p.x - startPoint.x, y: p.y - startPoint.y)
            if shift {
                if abs(delta.x) > abs(delta.y) { delta.y = 0 } else { delta.x = 0 }
            }
            let updated = store.translated(initial, delta: delta)
            store.liveUpdate { arr in
                if let idx = arr.firstIndex(where: { $0.id == id }) { arr[idx] = updated }
            }
            needsDisplay = true

        case .resizing(let id, let initial, let handle, _):
            let current = clampToImage(p)
            let updated: Annotation
            switch handle {
            case .lineStart:
                var ann = initial
                ann.start = current
                updated = ann
            case .lineEnd:
                var ann = initial
                ann.end = current
                updated = ann
            case .box(let boxHandle):
                let old = initial.bounds
                let minSize: CGFloat = max(2, 4 / zoom)
                var minX = old.minX
                var maxX = old.maxX
                var minY = old.minY
                var maxY = old.maxY
                switch boxHandle {
                case .topLeft: minX = current.x; minY = current.y
                case .top: minY = current.y
                case .topRight: maxX = current.x; minY = current.y
                case .right: maxX = current.x
                case .bottomRight: maxX = current.x; maxY = current.y
                case .bottom: maxY = current.y
                case .bottomLeft: minX = current.x; maxY = current.y
                case .left: minX = current.x
                }
                let rect = CGRect(x: min(minX, maxX),
                                  y: min(minY, maxY),
                                  width: max(abs(maxX - minX), minSize),
                                  height: max(abs(maxY - minY), minSize))
                let clamped = clampRectToImage(rect)
                updated = store.resized(initial, handle: handle, newBounds: clamped)
            }
            store.liveUpdate { arr in
                if let idx = arr.firstIndex(where: { $0.id == id }) { arr[idx] = updated }
            }
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch dragState {
        case .drawing(let draft, _):
            finalizeDraft(draft)
        case .moving, .resizing:
            store.endMutation()
            store.syncStyleFromSelection()
        case .none:
            break
        }
        dragState = .none
        draftAnnotation = nil
        needsDisplay = true
    }

    private func clampRectToImage(_ rect: CGRect) -> CGRect {
        let std = rect.standardized
        let maxW = CGFloat(store.pixelWidth)
        let maxH = CGFloat(store.pixelHeight)
        var minX = max(0, std.minX)
        var minY = max(0, std.minY)
        var maxX = min(maxW, std.maxX)
        var maxY = min(maxH, std.maxY)
        if maxX - minX < 1 { maxX = min(maxW, minX + 1) }
        if maxY - minY < 1 { maxY = min(maxH, minY + 1) }
        if maxX > maxW { maxX = maxW; minX = max(0, maxX - max(1, std.width)) }
        if maxY > maxH { maxY = maxH; minY = max(0, maxY - max(1, std.height)) }
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    private func finalizeDraft(_ draft: Annotation) {
        let zoom = max(store.zoom, 0.0001)
        var ann = draft
        switch ann.kind {
        case .line, .arrow:
            let len = hypot(ann.end.x - ann.start.x, ann.end.y - ann.start.y)
            guard len * zoom >= 5 else { return }
            ann.start = clampToImage(ann.start)
            ann.end = clampToImage(ann.end)
        case .pen:
            guard ann.points.count >= 2 else { return }
        case .mosaic:
            guard !ann.points.isEmpty else { return }
        default:
            let clipped = ann.rect.intersection(CGRect(x: 0, y: 0, width: CGFloat(store.pixelWidth), height: CGFloat(store.pixelHeight)))
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ann.rect = clipped
        }
        store.addAnnotation(ann)
    }

    // MARK: - 滚轮 / 捏合缩放

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let delta = event.scrollingDeltaY
            if abs(delta) > 0.001 {
                let factor: CGFloat
                if event.hasPreciseScrollingDeltas {
                    factor = exp(delta * 0.01)
                } else {
                    factor = exp(delta * 0.12)
                }
                let anchor = imagePoint(from: event)
                applyZoom(store.zoom * factor, anchorImagePoint: anchor)
            }
            return
        }
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        let anchor = imagePoint(from: event)
        let factor = 1 + event.magnification
        if factor > 0.1 {
            applyZoom(store.zoom * factor, anchorImagePoint: anchor)
        }
    }

    /// 以指定图像点为锚点缩放（保持锚点在屏幕上的位置不变）
    func applyZoom(_ newZoom: CGFloat, anchorImagePoint: CGPoint?) {
        let clamped = min(max(newZoom, 0.05), 6)
        let old = store.zoom
        guard abs(clamped - old) > 0.0001 else {
            if let scrollView = enclosingScrollView {
                layoutDocument(visibleSize: scrollView.contentView.bounds.size)
            }
            return
        }
        let anchor = anchorImagePoint ?? CGPoint(x: CGFloat(store.pixelWidth) / 2, y: CGFloat(store.pixelHeight) / 2)

        guard let scrollView = enclosingScrollView else {
            store.zoom = clamped
            return
        }
        let clip = scrollView.contentView
        let visible = clip.bounds.size
        let oldOrigin = clip.bounds.origin
        let anchorOldDoc = CGPoint(x: imageOrigin.x + anchor.x * old, y: imageOrigin.y + anchor.y * old)
        let offset = CGPoint(x: anchorOldDoc.x - oldOrigin.x, y: anchorOldDoc.y - oldOrigin.y)

        store.zoom = clamped
        layoutDocument(visibleSize: visible)

        let anchorNewDoc = CGPoint(x: imageOrigin.x + anchor.x * clamped, y: imageOrigin.y + anchor.y * clamped)
        var newOrigin = CGPoint(x: anchorNewDoc.x - offset.x, y: anchorNewDoc.y - offset.y)
        newOrigin.x = max(0, min(newOrigin.x, max(0, frame.width - visible.width)))
        newOrigin.y = max(0, min(newOrigin.y, max(0, frame.height - visible.height)))
        clip.scroll(to: newOrigin)
        scrollView.reflectScrolledClipView(clip)
        needsDisplay = true
        syncTextEditor()
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = event.keyCode

        if flags.contains(.command), keyCode == 6 { // Z
            if flags.contains(.shift) {
                store.redo()
            } else {
                store.undo()
            }
            needsDisplay = true
            return
        }

        switch keyCode {
        case 51, 117: // Delete / Forward Delete
            if store.selectedID != nil {
                store.deleteSelected()
                needsDisplay = true
                return
            }
        case 53: // Esc
            if store.editingTextID != nil {
                window?.makeFirstResponder(self)
                return
            }
            if store.selectedID != nil {
                store.select(nil)
            } else if store.activeTool != .pointer {
                store.setTool(.pointer)
            }
            needsDisplay = true
            return
        case 123, 124, 125, 126: // 方向键微移选中标注
            if let selected = store.selectedAnnotation {
                let step: CGFloat = flags.contains(.shift) ? 10 : 1
                var dx: CGFloat = 0
                var dy: CGFloat = 0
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
                needsDisplay = true
                return
            }
        default:
            break
        }
        super.keyDown(with: event)
    }

    // MARK: - 鼠标样式

    override func mouseMoved(with event: NSEvent) {
        guard store.editingTextID == nil else { return }
        let p = imagePoint(from: event)
        let zoom = max(store.zoom, 0.0001)
        switch store.activeTool {
        case .annotation:
            if store.hitHandle(at: p, tolerance: max(4, 9 / zoom)) != nil {
                NSCursor.crosshair.set()
            } else if store.hitTestForToolSelection(at: p, tolerance: max(4, 9 / zoom)) != nil {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        case .pointer:
            if store.hitHandle(at: p, tolerance: max(4, 9 / zoom)) != nil {
                NSCursor.crosshair.set()
            } else if store.hitTest(at: p, tolerance: max(3, 6 / zoom)) != nil {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    // MARK: - 画布内文字编辑（NSTextField）

    func syncTextEditor() {
        guard let id = store.editingTextID, let ann = store.annotation(with: id) else {
            teardownTextEditor()
            return
        }
        if textField == nil {
            let field = NSTextField(frame: .zero)
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.isEditable = true
            field.isSelectable = true
            field.cell?.wraps = false
            field.cell?.isScrollable = true
            field.delegate = self
            field.stringValue = ann.text
            addSubview(field)
            textField = field
            updateTextFieldFrame(ann)
            window?.makeFirstResponder(field)
            if let editor = field.currentEditor() as? NSTextView {
                let length = (ann.text as NSString).length
                editor.selectedRange = NSRange(location: length, length: 0)
            }
        } else {
            updateTextFieldFrame(ann)
            if let field = textField, field.currentEditor() == nil, field.stringValue != ann.text {
                field.stringValue = ann.text
            }
        }
    }

    private func updateTextFieldFrame(_ ann: Annotation) {
        guard let field = textField else { return }
        let zoom = max(store.zoom, 0.0001)
        let fontPx = max(ann.fontSize * store.imageScale * zoom, 6)
        field.font = NSFont.systemFont(ofSize: fontPx, weight: .semibold)
        field.textColor = ann.color.nsColor
        let r = ann.rect
        let width = max(r.width * zoom + 40, 90)
        let height = max(r.height * zoom + 8, fontPx * 1.4)
        field.frame = CGRect(x: imageOrigin.x + r.minX * zoom - 2,
                             y: imageOrigin.y + r.minY * zoom - 3,
                             width: width,
                             height: height)
    }

    private func teardownTextEditor() {
        if let field = textField {
            field.delegate = nil
            field.removeFromSuperview()
            textField = nil
        }
    }

    private func commitTextEditorIfNeeded() {
        guard store.editingTextID != nil || textField != nil else { return }
        let wasFocused = (textField?.currentEditor() != nil)
        if wasFocused {
            window?.makeFirstResponder(self)
        }
        if store.editingTextID != nil {
            store.finishTextEditing()
        }
        teardownTextEditor()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = textField, let id = store.editingTextID else { return }
        store.updateTextLive(id: id, text: field.stringValue)
        if let ann = store.annotation(with: id) {
            updateTextFieldFrame(ann)
        }
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if store.editingTextID != nil {
            store.finishTextEditing()
        }
        teardownTextEditor()
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }
}
