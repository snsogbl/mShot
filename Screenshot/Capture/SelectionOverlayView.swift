//
//  SelectionOverlayView.swift
//  职责：单块屏幕上的选区遮罩视图（AppKit 自绘，isFlipped = true，左上原点）。
//  绘制内容：半透明遮罩 + 选区挖空、高亮悬浮窗口/元素、边框与 8 个缩放手柄、
//            实时像素尺寸标签、顶部操作提示、无障碍识别降级提示。
//  多屏：每块屏幕一个视图，共享同一个 SelectionSession；坐标一律用屏幕局部坐标绘制。
//

import AppKit
import CoreGraphics
import CoreText
import Foundation

final class SelectionOverlayView: NSView, NSTextFieldDelegate {
    private let session: SelectionSession
    private let screen: NSScreen
    private var trackingArea: NSTrackingArea?
    private var inlineTextField: NSTextField?

    init(frame frameRect: NSRect, session: SelectionSession, screen: NSScreen) {
        self.session = session
        self.screen = screen
        super.init(frame: frameRect)
        wantsLayer = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    /// 应用非激活状态下的第一次点击也直接交给遮罩处理（避免第一次点击只激活应用而丢失）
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

    // MARK: - 坐标转换

    /// AppKit 全局矩形 → 本视图局部坐标（flipped，左上原点，y 向下）
    private func localRect(fromGlobal rect: NSRect) -> CGRect {
        let f = screen.frame
        return CGRect(x: rect.minX - f.minX,
                      y: f.maxY - rect.maxY,
                      width: rect.width,
                      height: rect.height)
    }

    private func localPoint(fromGlobal point: CGPoint) -> CGPoint {
        let f = screen.frame
        return CGPoint(x: point.x - f.minX, y: f.maxY - point.y)
    }

    // MARK: - 鼠标 / 键盘

    override func mouseEntered(with event: NSEvent) {
        if session.phase == .annotating {
            updateInlineCursor(at: NSEvent.mouseLocation)
            return
        }
        if !session.pickingColorLocked, session.phase == .selecting {
            session.mouseMoved(at: NSEvent.mouseLocation)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        if session.phase == .annotating {
            updateInlineCursor(at: p)
            return
        }
        if session.phase != .selecting { return }
        if !session.pickingColorLocked {
            session.mouseMoved(at: p)
        }
        updateCursor(at: p)
    }

    override func mouseDown(with event: NSEvent) {
        if session.isTextExtractionActive { return }
        if session.phase == .annotating {
            AppActivation.bringToFront()
            window?.makeKey()
            window?.makeFirstResponder(self)
            commitInlineTextEditorIfNeeded()
            session.inlineMouseDown(at: NSEvent.mouseLocation, clickCount: event.clickCount)
            updateInlineCursor(at: NSEvent.mouseLocation)
            return
        }
        guard session.phase == .selecting else { return }
        AppActivation.bringToFront()
        window?.makeKey()
        window?.makeFirstResponder(self)
        session.mouseDown(at: NSEvent.mouseLocation, clickCount: event.clickCount)
        updateCursor(at: NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) {
        if session.isTextExtractionActive { return }
        if session.phase == .annotating {
            session.inlineMouseDragged(to: NSEvent.mouseLocation)
            return
        }
        guard session.phase == .selecting else { return }
        session.mouseDragged(to: NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        if session.isTextExtractionActive { return }
        if session.phase == .annotating {
            session.inlineMouseUp(at: NSEvent.mouseLocation)
            updateInlineCursor(at: NSEvent.mouseLocation)
            return
        }
        guard session.phase == .selecting else { return }
        session.mouseUp(at: NSEvent.mouseLocation)
        updateCursor(at: NSEvent.mouseLocation)
    }

    override func keyDown(with event: NSEvent) {
        if session.isTextExtractionActive { return }
        if session.phase == .annotating {
            if session.handleInlineKeyDown(event) { return }
            super.keyDown(with: event)
            return
        }
        guard session.phase == .selecting else { return }
        if session.handleKeyDown(event) { return }
        super.keyDown(with: event)
    }

    // MARK: - 选区内直接标注：光标 / 文字编辑

    private func updateInlineCursor(at globalPoint: CGPoint) {
        guard let store = session.annotationStore else { return }
        switch store.activeTool {
        case .annotation:
            guard let img = session.inlineImagePoint(fromAppKit: globalPoint) else {
                NSCursor.arrow.set()
                return
            }
            if store.hitHandle(at: img, tolerance: session.inlineTolerance(viewPoints: 9)) != nil {
                NSCursor.crosshair.set()
            } else if store.hitTestForToolSelection(at: img, tolerance: session.inlineTolerance(viewPoints: 9)) != nil {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        case .pointer:
            if let rect = session.selectionRect,
               session.selectionHandleHit(at: globalPoint, rect: rect) != nil {
                NSCursor.crosshair.set()
                return
            }
            guard let img = session.inlineImagePoint(fromAppKit: globalPoint) else {
                NSCursor.arrow.set()
                return
            }
            if store.hitHandle(at: img, tolerance: session.inlineTolerance(viewPoints: 9)) != nil {
                NSCursor.crosshair.set()
            } else if store.hitTest(at: img, tolerance: session.inlineTolerance(viewPoints: 6)) != nil {
                NSCursor.openHand.set()
            } else if let rect = session.selectionRect, rect.contains(globalPoint) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    func syncInlineTextEditor(session: SelectionSession) {
        guard session.phase == .annotating,
              let store = session.annotationStore,
              let id = store.editingTextID,
              let ann = store.annotation(with: id),
              let selGlobal = session.selectionRect,
              let hostScreen = ScreenGeometry.dominantScreen(for: selGlobal),
              hostScreen == screen else {
            teardownInlineTextEditor()
            return
        }
        if inlineTextField == nil {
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
            inlineTextField = field
            updateInlineTextFrame(store: store, session: session)
            window?.makeFirstResponder(field)
            if let editor = field.currentEditor() as? NSTextView {
                let length = (ann.text as NSString).length
                editor.selectedRange = NSRange(location: length, length: 0)
            }
        } else {
            updateInlineTextFrame(store: store, session: session)
            if let field = inlineTextField, field.currentEditor() == nil, field.stringValue != ann.text {
                field.stringValue = ann.text
            }
        }
    }

    private func updateInlineTextFrame(store: AnnotationStore, session: SelectionSession) {
        guard let field = inlineTextField,
              let id = store.editingTextID,
              let ann = store.annotation(with: id),
              let selGlobal = session.selectionRect else { return }
        let localSel = localRect(fromGlobal: selGlobal)
        let sx = localSel.width / CGFloat(max(store.pixelWidth, 1))
        let sy = localSel.height / CGFloat(max(store.pixelHeight, 1))
        let fontPx = max(ann.fontSize * store.imageScale * sx, 6)
        field.font = NSFont.systemFont(ofSize: fontPx, weight: .semibold)
        field.textColor = ann.color.nsColor
        let r = ann.rect
        field.frame = CGRect(x: localSel.minX + r.minX * sx - 2,
                             y: localSel.minY + r.minY * sy - 3,
                             width: max(r.width * sx + 40, 90),
                             height: max(r.height * sy + 8, fontPx * 1.4))
    }

    private func teardownInlineTextEditor() {
        if let field = inlineTextField {
            field.delegate = nil
            field.removeFromSuperview()
            inlineTextField = nil
        }
    }

    private func commitInlineTextEditorIfNeeded() {
        guard session.annotationStore?.editingTextID != nil || inlineTextField != nil else { return }
        if let field = inlineTextField, field.currentEditor() != nil {
            window?.makeFirstResponder(self)
        }
        if let store = session.annotationStore, store.editingTextID != nil {
            store.finishTextEditing()
        }
        teardownInlineTextEditor()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = inlineTextField,
              let store = session.annotationStore,
              let id = store.editingTextID else { return }
        store.updateTextLive(id: id, text: field.stringValue)
        updateInlineTextFrame(store: store, session: session)
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if let store = session.annotationStore, store.editingTextID != nil {
            store.finishTextEditing()
        }
        teardownInlineTextEditor()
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

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func updateCursor(at p: CGPoint) {
        if session.isAdjusting, let r = session.selectionRect, r.contains(p) {
            NSCursor.arrow.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    // MARK: - 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let screenFrame = screen.frame
        let boundsRect = bounds

        // 0) 截图选区冻结画面：整屏快照铺在遮罩下面，遮罩只压暗选区外，
        //    选区挖空处仍显示冻结画面（不是后面的实时桌面），因此菜单/悬浮提示也会被定住
        if session.shouldShowFrozenBackground, let frozen = session.frozenImage(for: screen) {
            ctx.saveGState()
            ctx.interpolationQuality = .high
            ctx.translateBy(x: boundsRect.minX, y: boundsRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(frozen, in: CGRect(origin: .zero, size: boundsRect.size))
            ctx.restoreGState()
        }

        // 1) 半透明遮罩 + 选区挖空（even-odd）
        var activeSelectionLocal: CGRect?
        if let sel = session.selectionRect, sel.width > 0.5, sel.height > 0.5,
           (session.isAdjusting || session.isDragging || session.phase != .selecting) {
            let local = localRect(fromGlobal: sel)
            let inter = local.intersection(boundsRect)
            if !inter.isNull, inter.width > 0.5, inter.height > 0.5 {
                activeSelectionLocal = inter
            }
        }
        // 空闲框选阶段：鼠标悬浮命中的窗口/元素区域直接透明（不压暗），只压暗周围
        var hoverCutLocal: CGRect?
        if activeSelectionLocal == nil,
           session.phase == .selecting,
           !session.isAdjusting,
           session.selectionRect == nil,
           let cand = session.hoverCandidate {
            let clipped = cand.rect.intersection(screenFrame)
            if !clipped.isNull, clipped.width > 1, clipped.height > 1 {
                let lr = localRect(fromGlobal: clipped).intersection(boundsRect)
                if !lr.isNull, lr.width > 1, lr.height > 1 {
                    hoverCutLocal = lr
                }
            }
        }
        let mask = CGMutablePath()
        mask.addRect(boundsRect)
        if let cut = activeSelectionLocal {
            mask.addRect(cut)
        } else if let hoverCut = hoverCutLocal {
            mask.addRect(hoverCut)
        }
        ctx.saveGState()
        ctx.addPath(mask)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.36).cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // 1.5) 选区内直接标注：冻结底图 + 标注内容
        // 调整选区时（拖动/重新捕获）：不画冻结底图（透出实时画面），但按旧选区屏幕坐标继续绘制标注，
        // 松手重新捕获后标注仍锚定在屏幕同一位置，全程不闪烁不消失。
        if let cut = activeSelectionLocal,
           session.phase == .annotating,
           let store = session.annotationStore {
            let baseRect = session.annotationBaseRect ?? session.selectionRect ?? .zero
            let localBase = localRect(fromGlobal: baseRect)
            let sx = localBase.width / CGFloat(max(store.pixelWidth, 1))
            let sy = localBase.height / CGFloat(max(store.pixelHeight, 1))
            ctx.saveGState()
            ctx.clip(to: cut)
            ctx.translateBy(x: localBase.minX, y: localBase.minY)
            ctx.scaleBy(x: sx, y: sy)
            let imgRect = CGRect(x: 0, y: 0, width: CGFloat(store.pixelWidth), height: CGFloat(store.pixelHeight))
            if !session.isInlineSelectionAdjusting {
                ctx.saveGState()
                ctx.setFillColor(NSColor.black.cgColor)
                ctx.fill(CGRect(x: 0, y: 0, width: localBase.width / max(sx, 0.0001), height: localBase.height / max(sy, 0.0001)))
                ctx.restoreGState()
                AnnotationRenderer.drawBase(store.baseImage, in: ctx, rect: imgRect)
            }
            AnnotationRenderer.draw(annotations: store.annotations,
                                    editingTextID: store.editingTextID,
                                    in: ctx,
                                    baseImage: store.baseImage,
                                    imageWidth: imgRect.width,
                                    imageHeight: imgRect.height,
                                    imageScale: store.imageScale)
            if let draft = session.inlineDraft {
                AnnotationRenderer.draw(annotation: draft, in: ctx,
                                        baseImage: store.baseImage,
                                        imageWidth: imgRect.width,
                                        imageHeight: imgRect.height,
                                        imageScale: store.imageScale)
            }
            if store.editingTextID == nil,
               let ann = store.selectedAnnotation,
               ann.kind != .textWatermark, ann.kind != .imageWatermark {
                drawInlineSelection(for: ann, store: store, sx: sx, sy: sy, in: ctx)
            }
            ctx.restoreGState()
        }

        // 1.6) 文字识别中的提示（捕获过程不再显示提示）
        if session.textExtractionLoading, let cut = activeSelectionLocal {
            drawCenterPill(text: "正在识别文字…", in: cut, ctx: ctx, within: boundsRect)
        }

        // 2) 悬浮高亮（窗口 / 界面元素）
        if session.phase == .selecting, !session.isAdjusting, session.selectionRect == nil, let cand = session.hoverCandidate {
            let clipped = cand.rect.intersection(screenFrame)
            if !clipped.isNull, clipped.width > 1, clipped.height > 1 {
                let lr = localRect(fromGlobal: clipped)
                if lr.width > 1, lr.height > 1 {
                    // 区域已从遮罩挖空（完全透明），这里只画描边，不再叠加半透明填充
                    ctx.saveGState()
                    ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
                    ctx.setLineWidth(3)
                    ctx.stroke(lr)
                    ctx.setStrokeColor((cand.kind == .element ? NSColor.systemBlue : NSColor.white).cgColor)
                    ctx.setLineWidth(1.5)
                    ctx.stroke(lr)
                    ctx.restoreGState()

                    // 标签
                    let scale = ScreenGeometry.dominantScreen(for: cand.rect)?.backingScaleFactor ?? screen.backingScaleFactor
                    let pxW = Int((cand.rect.width * scale).rounded())
                    let pxH = Int((cand.rect.height * scale).rounded())
                    let text = "\(cand.label)   \(pxW) × \(pxH) px"
                    let aboveY = lr.minY - 26
                    let labelPoint = aboveY >= 6 ? CGPoint(x: lr.minX, y: aboveY) : CGPoint(x: lr.minX + 4, y: lr.minY + 4)
                    drawPill(text: text, at: labelPoint, in: ctx, within: boundsRect)
                }
            }
        }

        // 3) 选区边框 + 手柄 + 尺寸标签
        if let cut = activeSelectionLocal {
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.5).cgColor)
            ctx.setLineWidth(3)
            ctx.stroke(cut)
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(cut)
            ctx.restoreGState()

            let showSelectionHandles: Bool = {
                if session.phase == .selecting, session.isAdjusting { return true }
                if session.phase == .annotating,
                   let store = session.annotationStore,
                   store.activeTool == .pointer,
                   store.selectedAnnotation == nil,
                   !session.isRecapturingInline,
                   !session.isTextExtractionActive { return true }
                return false
            }()
            if showSelectionHandles, let globalSel = session.selectionRect {
                for (_, pt) in session.handlePoints(for: globalSel) {
                    let lp = localPoint(fromGlobal: pt)
                    guard boundsRect.insetBy(dx: -5, dy: -5).contains(lp) else { continue }
                    let hr = CGRect(x: lp.x - 4, y: lp.y - 4, width: 8, height: 8)
                    ctx.saveGState()
                    let path = CGPath(roundedRect: hr, cornerWidth: 2, cornerHeight: 2, transform: nil)
                    ctx.addPath(path)
                    ctx.setFillColor(NSColor.white.cgColor)
                    ctx.fillPath()
                    ctx.addPath(path)
                    ctx.setStrokeColor(NSColor.systemBlue.cgColor)
                    ctx.setLineWidth(1.5)
                    ctx.strokePath()
                    ctx.restoreGState()
                }

                if session.phase == .selecting, let px = session.pixelSelection() {
                    let text = "\(px.width) × \(px.height) px"
                    let aboveY = cut.minY - 26
                    let point = aboveY >= 6 ? CGPoint(x: cut.minX, y: aboveY) : CGPoint(x: cut.minX + 4, y: cut.minY + 4)
                    drawPill(text: text, at: point, in: ctx, within: boundsRect)
                }
            }
        }

        // 4) 顶部操作提示（仅在鼠标所在屏幕绘制一次；进入选区调整/标注阶段后由 HUD/工具栏接管提示）
        let mouse = NSEvent.mouseLocation
        if session.phase == .selecting, screen.frame.contains(mouse), !session.isAdjusting {
            var hint = session.mode.hintText
            if session.accessibilityUnavailable {
                hint += "  ·  ⚠︎ 元素识别需辅助功能权限，当前仅识别窗口"
            }
            let topInset = max(screen.safeAreaInsets.top,
                               screen.frame.maxY - screen.visibleFrame.maxY,
                               14)
            drawHintPill(text: hint, in: ctx, within: boundsRect, topInset: topInset)
        }

        // 5) 取色放大镜（区域截图时跟随鼠标显示，按 C 复制颜色、↑ 切格式、P 切坐标）
        // 选区调整阶段隐藏，避免挡住选区边缘手柄（截图与录制选区通用；窗口实时小窗选区不显示）
        if session.phase == .selecting, !session.isAdjusting, session.mode != .liveWindow,
           screen.frame.contains(mouse) {
            drawColorLoupe(ctx: ctx, within: boundsRect, mouse: mouse)
        }
    }

    private func drawColorLoupe(ctx: CGContext, within bounds: CGRect, mouse: CGPoint) {
        guard let sample = session.colorSample(at: mouse) else { return }
        let buffer = sample.buffer
        let center = sample.pixel
        let color = sample.color
        let local = localPoint(fromGlobal: mouse)

        let gridRadius = 7
        let cellSize: CGFloat = 9
        let gridSide = CGFloat(gridRadius * 2 + 1) * cellSize // 135
        let pad: CGFloat = 8
        let panelW = gridSide + pad * 2 // 151
        let infoH: CGFloat = 82
        let panelH = pad + gridSide + 6 + infoH + pad
        var px = local.x + 22
        var py = local.y + 22
        if px + panelW > bounds.maxX - 8 { px = local.x - 22 - panelW }
        if py + panelH > bounds.maxY - 8 { py = local.y - 22 - panelH }
        px = max(8, min(px, bounds.maxX - panelW - 8))
        py = max(8, min(py, bounds.maxY - panelH - 8))
        let panelRect = CGRect(x: px, y: py, width: panelW, height: panelH)
        let gridRect = CGRect(x: panelRect.minX + pad, y: panelRect.minY + pad, width: gridSide, height: gridSide)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 4), blur: 12, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        let bgPath = CGPath(roundedRect: panelRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.94).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        // 像素网格
        ctx.saveGState()
        ctx.clip(to: gridRect)
        ctx.interpolationQuality = .none
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(gridRect)
        for gy in -gridRadius...gridRadius {
            for gx in -gridRadius...gridRadius {
                let c = (buffer.color(atPixelX: center.x + gx, pixelY: center.y + gy) ?? RGBAColor(r: 0, g: 0, b: 0)).nsColor
                let rect = CGRect(x: gridRect.minX + CGFloat(gx + gridRadius) * cellSize,
                                  y: gridRect.minY + CGFloat(gy + gridRadius) * cellSize,
                                  width: cellSize + 0.5, height: cellSize + 0.5)
                ctx.setFillColor(c.cgColor)
                ctx.fill(rect)
            }
        }
        // 细网格线（在纯色区域也能看清像素格）
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.14).cgColor)
        ctx.setLineWidth(0.5)
        for i in 1..<(gridRadius * 2 + 1) {
            let x = gridRect.minX + CGFloat(i) * cellSize
            ctx.move(to: CGPoint(x: x, y: gridRect.minY))
            ctx.addLine(to: CGPoint(x: x, y: gridRect.maxY))
            let y = gridRect.minY + CGFloat(i) * cellSize
            ctx.move(to: CGPoint(x: gridRect.minX, y: y))
            ctx.addLine(to: CGPoint(x: gridRect.maxX, y: y))
        }
        ctx.strokePath()
        // 十字准线 + 中心像素框
        let centerMidX = gridRect.minX + (CGFloat(gridRadius) + 0.5) * cellSize
        let centerMidY = gridRect.minY + (CGFloat(gridRadius) + 0.5) * cellSize
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.38).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: gridRect.minX, y: centerMidY))
        ctx.addLine(to: CGPoint(x: gridRect.maxX, y: centerMidY))
        ctx.move(to: CGPoint(x: centerMidX, y: gridRect.minY))
        ctx.addLine(to: CGPoint(x: centerMidX, y: gridRect.maxY))
        ctx.strokePath()
        let centerRect = CGRect(x: gridRect.minX + CGFloat(gridRadius) * cellSize,
                                y: gridRect.minY + CGFloat(gridRadius) * cellSize,
                                width: cellSize, height: cellSize)
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.8).cgColor)
        ctx.setLineWidth(3)
        ctx.stroke(centerRect.insetBy(dx: 1.5, dy: 1.5))
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(centerRect.insetBy(dx: 1.5, dy: 1.5))
        ctx.restoreGState()

        // 边框
        ctx.saveGState()
        let borderPath = CGPath(roundedRect: gridRect.insetBy(dx: -0.5, dy: -0.5), cornerWidth: 1, cornerHeight: 1, transform: nil)
        ctx.addPath(borderPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()

        // 信息区（使用 CoreText 直接绘制，避免 NSStringDrawing 与字体属性桥接的潜在异常）
        let coord = session.colorDisplayCoordinate(at: mouse, screen: sample.screen, pixel: center)
        let coordText = "(\(coord.x), \(coord.y))"
        let monoFont = Self.monospacedFont(size: 12, bold: true)
        let coordWidth = measureText(coordText, font: monoFont).width
        let infoTop = gridRect.maxY + 8
        drawTextTopLeft(coordText, font: monoFont, color: .white,
                        at: CGPoint(x: panelRect.midX - coordWidth / 2, y: infoTop), in: ctx)

        // 色块 + 当前格式色值
        let valueText = session.colorFormat.value(for: color)
        let valueWidth = measureText(valueText, font: monoFont).width
        let swatchSide: CGFloat = 14
        let valueRowY = infoTop + 20
        let rowWidth = swatchSide + 6 + valueWidth
        let rowStartX = panelRect.midX - rowWidth / 2
        let swatchRect = CGRect(x: rowStartX, y: valueRowY + 1, width: swatchSide, height: swatchSide)
        let swatchPath = CGPath(roundedRect: swatchRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
        ctx.saveGState()
        ctx.addPath(swatchPath)
        ctx.setFillColor(color.nsColor.cgColor)
        ctx.fillPath()
        ctx.addPath(swatchPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
        drawTextTopLeft(valueText, font: monoFont, color: .white,
                        at: CGPoint(x: rowStartX + swatchSide + 6, y: valueRowY), in: ctx)

        let hintFont = Self.systemFont(size: 11)
        let hints = ["↑: 切换颜色格式", "C: 复制颜色值", "P: 切换全局/相对坐标"]
        var hintY = valueRowY + 22
        for line in hints {
            drawTextTopLeft(line, font: hintFont, color: NSColor.white.withAlphaComponent(0.78),
                            at: CGPoint(x: panelRect.minX + 12, y: hintY), in: ctx)
            hintY += 15
        }
    }

    // MARK: - CoreText 文本工具（直接绘制，避免 NSStringDrawing 属性桥接异常）

    private static func systemFont(size: CGFloat) -> CTFont {
        CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    private static func monospacedFont(size: CGFloat, bold: Bool) -> CTFont {
        CTFontCreateWithName((bold ? "Menlo-Bold" : "Menlo-Regular") as CFString, size, nil)
    }

    private func makeLine(_ text: String, font: CTFont, color: NSColor) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    private func measureText(_ text: String, font: CTFont) -> CGSize {
        let line = makeLine(text, font: font, color: .white)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return CGSize(width: ceil(width), height: ceil(ascent + descent))
    }

    private func drawTextTopLeft(_ text: String, font: CTFont, color: NSColor, at point: CGPoint, in ctx: CGContext) {
        let line = makeLine(text, font: font, color: color)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        ctx.saveGState()
        ctx.translateBy(x: point.x, y: point.y + ascent)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private func drawInlineSelection(for ann: Annotation, store: AnnotationStore, sx: CGFloat, sy: CGFloat, in ctx: CGContext) {
        let ppp = max(min(sx, sy), 0.0001) // 视图点 / 图像像素
        let v = 1.0 / ppp // 一个视图点对应的图像像素数
        let b = ann.bounds
        let pad: CGFloat = 3 * v
        let outline = b.insetBy(dx: -pad, dy: -pad)
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(3 * v)
        ctx.stroke(outline)
        ctx.setStrokeColor(NSColor.systemBlue.cgColor)
        ctx.setLineWidth(1.5 * v)
        ctx.stroke(outline)
        let hs = 8 * v
        for (_, point) in store.handles(for: ann) {
            let r = CGRect(x: point.x - hs / 2, y: point.y - hs / 2, width: hs, height: hs)
            let path = CGPath(roundedRect: r, cornerWidth: 2 * v, cornerHeight: 2 * v, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillPath()
            ctx.addPath(path)
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.5 * v)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawCenterPill(text: String, in rect: CGRect, ctx: CGContext, within bounds: CGRect) {
        let font = Self.systemFont(size: 12.5)
        let textSize = measureText(text, font: font)
        let padX: CGFloat = 12, padY: CGFloat = 6
        let boxW = textSize.width + padX * 2
        let boxH = textSize.height + padY * 2
        let box = CGRect(x: rect.midX - boxW / 2, y: rect.midY - boxH / 2, width: boxW, height: boxH)
        ctx.saveGState()
        let path = CGPath(roundedRect: box, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.78).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        drawTextTopLeft(text, font: font, color: .white, at: CGPoint(x: box.minX + padX, y: box.minY + padY), in: ctx)
    }

    // MARK: - 标签绘制

    private func drawPill(text: String, at point: CGPoint, in ctx: CGContext, within bounds: CGRect) {
        let font = Self.systemFont(size: 12)
        let textSize = measureText(text, font: font)
        let padX: CGFloat = 8
        let padY: CGFloat = 5
        let boxW = textSize.width + padX * 2
        let boxH = textSize.height + padY * 2
        var origin = point
        if origin.x + boxW > bounds.maxX - 6 { origin.x = bounds.maxX - 6 - boxW }
        if origin.x < 6 { origin.x = 6 }
        if origin.y < 6 { origin.y = 6 }
        if origin.y + boxH > bounds.maxY - 6 { origin.y = bounds.maxY - 6 - boxH }
        let rect = CGRect(x: origin.x, y: origin.y, width: boxW, height: boxH)
        ctx.saveGState()
        let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.78).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        drawTextTopLeft(text, font: font, color: .white, at: CGPoint(x: rect.minX + padX, y: rect.minY + padY), in: ctx)
    }

    private func drawHintPill(text: String, in ctx: CGContext, within bounds: CGRect, topInset: CGFloat) {
        let font = Self.systemFont(size: 12.5)
        let textSize = measureText(text, font: font)
        let padX: CGFloat = 12
        let padY: CGFloat = 6
        let boxW = min(bounds.width - 20, textSize.width + padX * 2)
        let boxH = textSize.height + padY * 2
        let rect = CGRect(x: (bounds.width - boxW) / 2, y: topInset + 10, width: boxW, height: boxH)
        ctx.saveGState()
        let path = CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.66).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        drawTextTopLeft(text, font: font, color: .white, at: CGPoint(x: rect.minX + padX, y: rect.minY + padY), in: ctx)
    }
}
