//
//  RecordingOverlayRenderer.swift
//  职责：把录制时间轴中的键盘/鼠标事件按时间点渲染为可视化效果。
//  - 画布坐标约定：左上原点、y 向下、单位为录制像素；调用方可通过 CTM 缩放输出尺寸
//  - renderFrame：底图 + 叠加效果 → 新 CGImage（导出用）
//  - drawOverlays：仅绘制叠加效果（编辑器透明预览层用）
//

import AppKit
import CoreGraphics
import CoreText
import Foundation

enum RecordingOverlayRenderer {

    // MARK: - 整帧渲染

    /// 渲染一帧（底图 + 智能镜头 + 效果层），可缩放到目标输出尺寸
    static func renderFrame(base: CGImage,
                            timeline: RecordingTimeline,
                            settings: RecordingOverlaySettings,
                            at time: Double,
                            outputWidth: Int? = nil,
                            outputHeight: Int? = nil,
                            cameraPlan: RecordingCameraPlan? = nil) -> CGImage? {
        let srcW = base.width
        let srcH = base.height
        let outW = max(1, outputWidth ?? srcW)
        let outH = max(1, outputHeight ?? Int((CGFloat(outW) * CGFloat(srcH) / CGFloat(max(srcW, 1))).rounded()))
        guard let ctx = CGContext(data: nil,
                                  width: outW,
                                  height: outH,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        // 切换为左上原点、y 向下
        ctx.translateBy(x: 0, y: CGFloat(outH))
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high

        let captureSize = CGSize(width: CGFloat(srcW), height: CGFloat(srcH))
        let camera = cameraPlan?.state(at: time) ?? RecordingCameraState.identity(captureSize: captureSize)
        let zoom = max(1, camera.zoom)
        let outScaleX = CGFloat(outW) / CGFloat(max(srcW, 1))
        let outScaleY = CGFloat(outH) / CGFloat(max(srcH, 1))

        // 1) 底图：应用智能镜头裁切/缩放变换（1 单位 = 录制像素）
        ctx.saveGState()
        ctx.scaleBy(x: outScaleX * zoom, y: outScaleY * zoom)
        ctx.translateBy(x: -camera.viewportOrigin.x, y: -camera.viewportOrigin.y)
        AnnotationRenderer.drawBase(base, in: ctx, rect: CGRect(x: 0, y: 0, width: captureSize.width, height: captureSize.height))
        // 1.5) 录制中边录边画的标注（跟随镜头缩放，与录制画面内容一体）
        drawAnnotations(in: ctx, timeline: timeline, at: time, baseImage: base)
        ctx.restoreGState()

        // 2) 鼠标类效果：跟随镜头一起缩放/平移，保证与画面中的光标位置对齐
        ctx.saveGState()
        ctx.scaleBy(x: outScaleX * zoom, y: outScaleY * zoom)
        ctx.translateBy(x: -camera.viewportOrigin.x, y: -camera.viewportOrigin.y)
        drawPointerOverlays(in: ctx, timeline: timeline, settings: settings, at: time)
        ctx.restoreGState()

        // 3) 键盘徽章：固定在画面角落，不随镜头放大，避免遮挡被放大的内容
        ctx.saveGState()
        ctx.scaleBy(x: outScaleX, y: outScaleY)
        drawKeyboardOverlays(in: ctx, canvasSize: captureSize, timeline: timeline, settings: settings, at: time)
        ctx.restoreGState()
        return ctx.makeImage()
    }

    // MARK: - 录制标注渲染

    private static let blankBaseImage: CGImage? = {
        let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return ctx?.makeImage()
    }()

    /// 在当前已变换为「左上原点、y 向下、1 单位 = 录制像素」的上下文中绘制该时刻可见的录制标注
    static func drawAnnotations(in ctx: CGContext,
                                timeline: RecordingTimeline,
                                at time: Double,
                                baseImage: CGImage?) {
        let active: [Annotation] = timeline.annotations.compactMap { event in
            animatedAnnotation(for: event, at: time)
        }
        guard !active.isEmpty else { return }
        let img = baseImage ?? blankBaseImage
        guard let base = img else { return }
        let w = timeline.regionCG.width * timeline.pointScale
        let h = timeline.regionCG.height * timeline.pointScale
        AnnotationRenderer.draw(annotations: active,
                                editingTextID: nil,
                                in: ctx,
                                baseImage: base,
                                imageWidth: w,
                                imageHeight: h,
                                imageScale: timeline.pointScale)
    }

    /// 按录制时的操作过程还原标注的生成动画：
    /// 箭头/直线从起点伸出，形状从起点逐渐拉大，画笔逐段显现，文字逐字打出，序号瞬时出现。
    private static func animatedAnnotation(for event: RecordingAnnotationEvent, at time: Double) -> Annotation? {
        guard time >= event.startTime else { return nil }
        if let end = event.endTime, time >= end { return nil }
        let finish = max(event.finishTime, event.startTime)
        if time >= finish { return event.annotation }
        let span = finish - event.startTime
        let progress = span > 0.001 ? max(0, min(1, (time - event.startTime) / span)) : 1
        let f = CGFloat(progress)

        // 拖动移动已有标注：按拖动持续时间从原位置平移到新位置
        if let from = event.moveFromAnnotation {
            let dx = (event.annotation.bounds.minX - from.bounds.minX) * f
            let dy = (event.annotation.bounds.minY - from.bounds.minY) * f
            return translated(from, dx: dx, dy: dy)
        }

        var ann = event.annotation
        switch ann.kind {
        case .arrow, .line:
            ann.end = CGPoint(x: ann.start.x + (ann.end.x - ann.start.x) * f,
                              y: ann.start.y + (ann.end.y - ann.start.y) * f)
        case .rectangle, .filledRectangle, .ellipse, .spotlight:
            let p0 = event.drawStartPoint ?? CGPoint(x: ann.rect.minX, y: ann.rect.minY)
            ann.rect = CGRect(x: p0.x + (ann.rect.minX - p0.x) * f,
                              y: p0.y + (ann.rect.minY - p0.y) * f,
                              width: ann.rect.width * f,
                              height: ann.rect.height * f)
            if ann.rect.width < 0.5 || ann.rect.height < 0.5 { return nil }
        case .pen:
            let total = ann.points.count
            guard total >= 2 else { return nil }
            let pos = f * CGFloat(total - 1)
            let idx = Int(pos.rounded(.down))
            var revealed = Array(ann.points.prefix(min(idx + 1, total)))
            let frac = pos - CGFloat(idx)
            if idx + 1 < total, frac > 0.001 {
                let a = ann.points[idx]
                let b = ann.points[idx + 1]
                revealed.append(CGPoint(x: a.x + (b.x - a.x) * frac,
                                        y: a.y + (b.y - a.y) * frac))
            }
            guard revealed.count >= 2 else { return nil }
            ann.points = revealed
        case .text:
            let chars = Array(ann.text)
            guard !chars.isEmpty else { return nil }
            let count = Int((CGFloat(chars.count) * f).rounded(.up))
            guard count > 0 else { return nil }
            ann.text = String(chars.prefix(min(count, chars.count)))
        default:
            break
        }
        return ann
    }

    private static func translated(_ ann: Annotation, dx: CGFloat, dy: CGFloat) -> Annotation {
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

    // MARK: - 仅叠加效果

    /// 在已变换为「左上原点、y 向下、1 单位 = 录制像素」的上下文中绘制全部效果层（无镜头缩放场景）
    static func drawOverlays(in ctx: CGContext,
                             canvasSize: CGSize,
                             timeline: RecordingTimeline,
                             settings: RecordingOverlaySettings,
                             at time: Double) {
        drawPointerOverlays(in: ctx, timeline: timeline, settings: settings, at: time)
        drawKeyboardOverlays(in: ctx, canvasSize: canvasSize, timeline: timeline, settings: settings, at: time)
    }

    /// 鼠标轨迹 / 光标高亮 / 点击涟漪（坐标单位：录制像素，调用方可附加镜头变换）
    static func drawPointerOverlays(in ctx: CGContext,
                                    timeline: RecordingTimeline,
                                    settings: RecordingOverlaySettings,
                                    at time: Double) {
        let unit = max(0.5, timeline.pointScale)
        let cursor = cursorLocation(at: time, timeline: timeline)

        if settings.showTrail, let cursor {
            drawTrail(in: ctx, timeline: timeline, settings: settings, at: time,
                      cursor: cursor, unit: unit)
        }
        if settings.showCursorHighlight, let cursor {
            drawCursorHighlight(in: ctx, cursor: cursor, timeline: timeline, at: time, unit: unit, accent: accentColor(settings))
        }
        if settings.showClicks {
            drawClickRipples(in: ctx, timeline: timeline, settings: settings, at: time, unit: unit)
        }
    }

    /// 键盘按键徽章（固定在画面角落，不随镜头缩放）
    static func drawKeyboardOverlays(in ctx: CGContext,
                                     canvasSize: CGSize,
                                     timeline: RecordingTimeline,
                                     settings: RecordingOverlaySettings,
                                     at time: Double) {
        guard settings.showKeyboard else { return }
        let unit = max(0.5, timeline.pointScale)
        drawKeyboard(in: ctx, canvasSize: canvasSize, timeline: timeline, settings: settings, at: time, unit: unit)
    }

    // MARK: - 光标位置与颜色

    private static func accentColor(_ settings: RecordingOverlaySettings) -> RGBAColor {
        RGBAColor(hex: settings.accentHex) ?? RGBAColor(hex: "#0A84FF")!
    }

    static func cursorLocation(at time: Double, timeline: RecordingTimeline) -> CGPoint? {
        var latest: CGPoint?
        for e in timeline.pointerEvents {
            if e.time > time { break }
            latest = timeline.localPixelPoint(fromCG: e.location)
        }
        if latest == nil, let first = timeline.pointerEvents.first {
            latest = timeline.localPixelPoint(fromCG: first.location)
        }
        return latest
    }

    // MARK: - 鼠标轨迹

    private static func drawTrail(in ctx: CGContext,
                                  timeline: RecordingTimeline,
                                  settings: RecordingOverlaySettings,
                                  at time: Double,
                                  cursor: CGPoint,
                                  unit: CGFloat) {
        let window = max(0.15, settings.trailDuration)
        let start = time - window
        var points: [(point: CGPoint, time: Double)] = []
        for e in timeline.pointerEvents {
            if e.time > time { break }
            guard e.time >= start else { continue }
            guard e.phase == .move || e.phase == .drag else { continue }
            points.append((timeline.localPixelPoint(fromCG: e.location), e.time))
        }
        guard points.count >= 2 else { return }

        // 采样过多时等距抽稀，保持曲线顺滑且绘制开销可控
        let maxPoints = 140
        if points.count > maxPoints {
            let stride = Double(points.count) / Double(maxPoints)
            var sampled: [(point: CGPoint, time: Double)] = []
            var i = 0.0
            while Int(i) < points.count {
                sampled.append(points[Int(i)])
                i += stride
            }
            points = sampled
        }
        points.append((cursor, time))

        let accent = accentColor(settings).nsColor
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for idx in 1..<points.count {
            let p0 = points[idx - 1]
            let p1 = points[idx]
            let age = max(0, time - p1.time)
            let progress = min(1, max(0, 1 - age / window)) // 1=最新
            let alpha = 0.55 * progress * progress
            guard alpha > 0.01 else { continue }
            let width = (1.5 + 3.0 * progress) * unit
            ctx.setStrokeColor(accent.withAlphaComponent(alpha).cgColor)
            ctx.setLineWidth(width)
            ctx.move(to: p0.point)
            ctx.addLine(to: p1.point)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    // MARK: - 光标高亮

    private static func drawCursorHighlight(in ctx: CGContext,
                                            cursor: CGPoint,
                                            timeline: RecordingTimeline,
                                            at time: Double,
                                            unit: CGFloat,
                                            accent: RGBAColor) {
        // 按下时略微收缩，形成按压反馈
        var pressScale: CGFloat = 1
        if let down = timeline.pointerEvents.last(where: { $0.time <= time && $0.phase == .down }) {
            let age = time - down.time
            if age >= 0 && age < 0.18 {
                pressScale = 0.86 + 0.14 * CGFloat(age / 0.18)
            }
        }
        let radius = 13 * unit * pressScale
        ctx.saveGState()
        // 柔光底
        ctx.setFillColor(accent.nsColor.withAlphaComponent(0.26).cgColor)
        ctx.fillEllipse(in: CGRect(x: cursor.x - radius * 1.25, y: cursor.y - radius * 1.25,
                                   width: radius * 2.5, height: radius * 2.5))
        // 深色外描边 + 白色内描边
        ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.38).cgColor)
        ctx.setLineWidth(4.2 * unit)
        ctx.strokeEllipse(in: CGRect(x: cursor.x - radius, y: cursor.y - radius,
                                     width: radius * 2, height: radius * 2))
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(2.0 * unit)
        ctx.strokeEllipse(in: CGRect(x: cursor.x - radius, y: cursor.y - radius,
                                     width: radius * 2, height: radius * 2))
        ctx.restoreGState()
    }

    // MARK: - 点击涟漪

    private static func drawClickRipples(in ctx: CGContext,
                                         timeline: RecordingTimeline,
                                         settings: RecordingOverlaySettings,
                                         at time: Double,
                                         unit: CGFloat) {
        let duration = max(0.15, settings.clickDuration)
        for e in timeline.pointerEvents {
            if e.time > time { break }
            let age = time - e.time
            guard e.phase == .down, age >= 0, age < duration else { continue }
            let progress = CGFloat(age / duration)
            let eased = 1 - pow(1 - progress, 3) // easeOutCubic
            let center = timeline.localPixelPoint(fromCG: e.location)

            let color: NSColor
            switch e.button {
            case .left: color = accentColor(settings).nsColor
            case .right: color = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.1, alpha: 1)
            case .other: color = NSColor(srgbRed: 0.72, green: 0.42, blue: 1.0, alpha: 1)
            }
            let alpha = pow(1 - progress, 1.4)

            let baseRadius = CGFloat(9 + 24 * eased) * unit
            drawRippleRing(in: ctx, center: center, radius: baseRadius,
                           color: color, alpha: 0.9 * alpha, lineWidth: 3.2 * unit * (1 - 0.4 * progress))
            // 双击：第二圈稍晚展开
            if e.clickCount >= 2 {
                let secondRadius = CGFloat(9 + 24 * eased) * unit * 0.72
                drawRippleRing(in: ctx, center: center, radius: secondRadius,
                               color: color, alpha: 0.65 * alpha, lineWidth: 2.2 * unit)
            }
            // 中心按压点
            let dotR = 3.5 * unit * (1 - progress * 0.5)
            ctx.saveGState()
            ctx.setFillColor(color.withAlphaComponent(0.85 * alpha).cgColor)
            ctx.fillEllipse(in: CGRect(x: center.x - dotR, y: center.y - dotR,
                                       width: dotR * 2, height: dotR * 2))
            ctx.restoreGState()
        }
    }

    private static func drawRippleRing(in ctx: CGContext,
                                       center: CGPoint,
                                       radius: CGFloat,
                                       color: NSColor,
                                       alpha: CGFloat,
                                       lineWidth: CGFloat) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius,
                          width: radius * 2, height: radius * 2)
        ctx.saveGState()
        // 白色底描边提升在深浅背景上的可读性
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(alpha * 0.55).cgColor)
        ctx.setLineWidth(lineWidth + 2.0)
        ctx.strokeEllipse(in: rect)
        ctx.setStrokeColor(color.withAlphaComponent(alpha).cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.strokeEllipse(in: rect)
        ctx.restoreGState()
    }

    // MARK: - 键盘按键

    private static func drawKeyboard(in ctx: CGContext,
                                     canvasSize: CGSize,
                                     timeline: RecordingTimeline,
                                     settings: RecordingOverlaySettings,
                                     at time: Double,
                                     unit: CGFloat) {
        let hold = max(0.3, settings.keyDisplayDuration)
        let fade = 0.2
        var active: [(event: KeyEvent, age: Double)] = []
        for e in timeline.keyEvents {
            if e.time > time { break }
            guard e.isDown, !e.isRepeat else { continue }
            let age = time - e.time
            if age >= 0, age < hold {
                active.append((e, age))
            }
        }
        guard !active.isEmpty else { return }
        active.sort { $0.age < $1.age }
        let shown = Array(active.prefix(3))

        let keyHeight: CGFloat = 32 * unit
        let keyPadH: CGFloat = 9 * unit
        let keyGap: CGFloat = 5 * unit
        let chipPad: CGFloat = 6 * unit
        let chipGap: CGFloat = 8 * unit
        let margin: CGFloat = 20 * unit
        let fontSize: CGFloat = 15 * unit
        let font: CTFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)

        // 先测量每组宽度
        let chipHeight = keyHeight + chipPad * 2
        let layouts: [(labels: [String], keyWidths: [CGFloat], width: CGFloat)] = shown.compactMap { item in
            let labels = item.event.keyLabels()
            guard !labels.isEmpty else { return nil }
            let keyWidths = labels.map { label in
                max(keyHeight, measureText(label, font: font) + keyPadH * 2)
            }
            let keysWidth = keyWidths.reduce(0, +) + keyGap * CGFloat(max(0, keyWidths.count - 1))
            return (labels, keyWidths, keysWidth + chipPad * 2)
        }
        guard !layouts.isEmpty else { return }

        let isLeft = settings.corner == .bottomLeft || settings.corner == .topLeft
        let isBottom = settings.corner == .bottomLeft || settings.corner == .bottomRight

        for (index, layout) in layouts.enumerated() {
            let item = shown[min(index, shown.count - 1)]
            let age = item.age
            let alpha: CGFloat = age > hold - fade ? CGFloat(max(0, (hold - age) / fade)) : 1
            guard alpha > 0.01 else { continue }
            // 按下 120ms 回弹
            let bounce: CGFloat
            if age < 0.12 {
                let p = CGFloat(age / 0.12)
                bounce = 0.92 + 0.08 * (1 - pow(1 - p, 3))
            } else {
                bounce = 1
            }

            let chipW = layout.width
            let chipX: CGFloat = isLeft ? margin : canvasSize.width - margin - chipW
            let stackIndex = CGFloat(index)
            let chipY: CGFloat = isBottom
                ? canvasSize.height - margin - chipHeight - stackIndex * (chipHeight + chipGap)
                : margin + stackIndex * (chipHeight + chipGap)

            ctx.saveGState()
            // 以左侧角为锚点做按压回弹
            let anchorX = isLeft ? chipX : chipX + chipW
            let anchorY = chipY + chipHeight / 2
            ctx.translateBy(x: anchorX, y: anchorY)
            ctx.scaleBy(x: bounce, y: bounce)
            ctx.translateBy(x: -anchorX, y: -anchorY)
            ctx.setAlpha(alpha)

            // 深色玻璃底
            let chipRect = CGRect(x: chipX, y: chipY, width: chipW, height: chipHeight)
            let chipPath = CGPath(roundedRect: chipRect, cornerWidth: 10 * unit, cornerHeight: 10 * unit, transform: nil)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: 2 * unit), blur: 8 * unit,
                          color: NSColor.black.withAlphaComponent(0.35).cgColor)
            ctx.addPath(chipPath)
            ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.72).cgColor)
            ctx.fillPath()
            ctx.restoreGState()
            ctx.addPath(chipPath)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
            ctx.setLineWidth(1 * unit)
            ctx.strokePath()

            // 键帽
            var x = chipX + chipPad
            let keyY = chipY + chipPad
            let keyWidths = layout.keyWidths
            for (li, label) in layout.labels.enumerated() {
                let w = keyWidths[li]
                let keyRect = CGRect(x: x, y: keyY, width: w, height: keyHeight)
                // 键帽底部厚度
                let depth = 2.2 * unit
                let bottomRect = keyRect.offsetBy(dx: 0, dy: depth)
                ctx.addPath(CGPath(roundedRect: bottomRect, cornerWidth: 6 * unit, cornerHeight: 6 * unit, transform: nil))
                ctx.setFillColor(NSColor(calibratedWhite: 0.72, alpha: 0.95).cgColor)
                ctx.fillPath()
                // 键帽面
                let facePath = CGPath(roundedRect: keyRect, cornerWidth: 6 * unit, cornerHeight: 6 * unit, transform: nil)
                ctx.addPath(facePath)
                ctx.setFillColor(NSColor(calibratedWhite: 0.98, alpha: 0.97).cgColor)
                ctx.fillPath()
                ctx.addPath(facePath)
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.12).cgColor)
                ctx.setLineWidth(1 * unit)
                ctx.strokePath()

                let center = CGPoint(x: keyRect.midX, y: keyRect.midY - 0.5 * unit)
                drawText(label, font: font, color: NSColor(calibratedWhite: 0.12, alpha: 1),
                         centeredAt: center, in: ctx)
                x += w + keyGap
            }
            ctx.restoreGState()
        }
    }

    // MARK: - 文本工具

    private static func makeLine(_ text: String, font: CTFont, color: NSColor?) -> CTLine {
        var attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ]
        if let color {
            attrs[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color.cgColor
        }
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    }

    private static func measureText(_ text: String, font: CTFont) -> CGFloat {
        let line = makeLine(text, font: font, color: nil)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        return ceil(CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading)))
    }

    private static func drawText(_ text: String, font: CTFont, color: NSColor, centeredAt center: CGPoint, in ctx: CGContext) {
        let line = makeLine(text, font: font, color: color)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        ctx.saveGState()
        ctx.translateBy(x: center.x - width / 2, y: center.y + (ascent - descent) / 2)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
