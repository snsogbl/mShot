//
//  AnnotationRenderer.swift
//  职责：把标注绘制到 CGContext（供画布实时显示与导出共用）。
//  约定：调用方传入的上下文已经变换为"左上角原点、y 向下、单位为原图像素"的坐标系。
//  这样画布（NSView isFlipped = true）与导出位图上下文可以使用同一套绘制代码。
//

import AppKit
import CoreGraphics
import CoreText
import ImageIO

enum AnnotationRenderer {

    // MARK: - 底图

    /// 在 y 轴向下的上下文中正向绘制 CGImage（内部做一次局部翻转）
    static func drawBase(_ image: CGImage, in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        ctx.restoreGState()
    }

    // MARK: - 标注总入口

    static func draw(annotations: [Annotation],
                     editingTextID: UUID?,
                     in ctx: CGContext,
                     baseImage: CGImage,
                     imageWidth: CGFloat,
                     imageHeight: CGFloat,
                     imageScale: CGFloat) {
        // 多个聚光灯取"并集高亮"：只绘制一次"其余区域变暗"，把所有聚光灯矩形挖空，
        // 避免多个聚光灯互相把对方的亮区再次压暗导致整张图变灰。
        let spotlightHoles = annotations.filter { $0.kind == .spotlight }.map { $0.rect }
        var didDrawSpotlights = false
        for ann in annotations {
            if ann.id == editingTextID && ann.kind == .text { continue }
            if ann.kind == .spotlight {
                if !didDrawSpotlights {
                    didDrawSpotlights = true
                    drawSpotlights(holes: spotlightHoles,
                                   imageWidth: imageWidth,
                                   imageHeight: imageHeight,
                                   in: ctx)
                }
                continue
            }
            draw(annotation: ann, in: ctx, baseImage: baseImage,
                 imageWidth: imageWidth, imageHeight: imageHeight, imageScale: imageScale)
        }
        drawNumberLegend(annotations: annotations,
                         imageWidth: imageWidth,
                         imageHeight: imageHeight,
                         imageScale: imageScale,
                         in: ctx)
    }

    // MARK: - 编号图注（右下角序号说明列表）

    private static func drawNumberLegend(annotations: [Annotation],
                                         imageWidth: CGFloat,
                                         imageHeight: CGFloat,
                                         imageScale: CGFloat,
                                         in ctx: CGContext) {
        struct Entry {
            let number: Int
            let note: String
        }
        let entries: [Entry] = annotations.compactMap { ann in
            guard ann.kind == .number else { return nil }
            let note = (ann.numberNote ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !note.isEmpty else { return nil }
            return Entry(number: ann.number ?? 1, note: note)
        }.sorted { $0.number < $1.number }
        guard !entries.isEmpty, imageWidth > 40, imageHeight > 40 else { return }

        let fontPx = max(11 * imageScale, imageWidth * 0.011)
        let margin = max(16 * imageScale, imageWidth * 0.015)
        let pad = max(8 * imageScale, fontPx * 0.65)
        let rowGap = fontPx * 0.5
        let numberGap = fontPx * 0.5
        let corner = min(pad * 0.7, 10 * imageScale)
        let maxCardWidth = max(fontPx * 8, min(imageWidth * 0.46, imageWidth - margin * 2))

        let textFont = CTFontCreateUIFontForLanguage(.system, fontPx, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, fontPx, nil)
        let numberFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontPx, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontPx, nil)
        let textColor = NSColor.white.withAlphaComponent(0.95)
        let numberColor = NSColor.white

        let numberColumnWidth = entries
            .map { lineTypographicWidth(makeAttributedLine("\($0.number).", font: numberFont, color: numberColor)) }
            .max() ?? fontPx
        let textMaxWidth = max(fontPx * 4, maxCardWidth - pad * 2 - numberColumnWidth - numberGap)

        let textAscent = CTFontGetAscent(textFont)
        let textDescent = CTFontGetDescent(textFont)
        let textLeading = CTFontGetLeading(textFont)
        let lineAdvance = ceil(textAscent + textDescent + textLeading + fontPx * 0.22)
        let numberAscent = CTFontGetAscent(numberFont)
        let numberDescent = CTFontGetDescent(numberFont)

        struct Row {
            let numberLine: CTLine
            let lines: [CTLine]
            let textWidth: CGFloat
            let height: CGFloat
        }
        var rows: [Row] = []
        for entry in entries {
            let numberLine = makeAttributedLine("\(entry.number).", font: numberFont, color: numberColor)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): textFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor.cgColor
            ]
            let attributed = NSAttributedString(string: entry.note, attributes: attrs)
            let typesetter = CTTypesetterCreateWithAttributedString(attributed)
            let nsText = entry.note as NSString
            var lines: [CTLine] = []
            var start = 0
            while start < nsText.length {
                var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(textMaxWidth))
                if count <= 0 { count = 1 }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                lines.append(line)
                start += count
            }
            if lines.isEmpty {
                lines = [makeAttributedLine(entry.note, font: textFont, color: textColor)]
            }
            let maxLineWidth = lines.map { lineTypographicWidth($0) }.max() ?? 0
            let rowLinesHeight = CGFloat(lines.count) * lineAdvance
            let numberHeight = ceil(numberAscent + numberDescent)
            rows.append(Row(numberLine: numberLine,
                            lines: lines,
                            textWidth: maxLineWidth,
                            height: max(rowLinesHeight, numberHeight)))
        }

        let maxTextWidth = rows.map { $0.textWidth }.max() ?? 0
        let cardWidth = ceil(min(maxCardWidth, pad * 2 + numberColumnWidth + numberGap + maxTextWidth))
        let contentHeight = rows.reduce(CGFloat(0)) { $0 + $1.height } + rowGap * CGFloat(max(0, rows.count - 1))
        let cardHeight = ceil(pad * 2 + contentHeight)
        guard cardWidth > 0, cardHeight > 0 else { return }

        let cardX = imageWidth - margin - cardWidth
        let cardY = imageHeight - margin - cardHeight
        let cardRect = CGRect(x: cardX, y: cardY, width: cardWidth, height: cardHeight)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: fontPx * 0.12),
                      blur: fontPx * 0.5,
                      color: NSColor.black.withAlphaComponent(0.32).cgColor)
        ctx.addPath(cardPath)
        ctx.setFillColor(NSColor(calibratedWhite: 0.06, alpha: 0.82).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(cardPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
        ctx.setLineWidth(max(1, 0.8 * imageScale))
        ctx.strokePath()
        ctx.restoreGState()

        var cursorY = cardY + pad
        let numberX = cardX + pad
        let textX = numberX + numberColumnWidth + numberGap
        for row in rows {
            drawLine(row.numberLine, atTopLeft: CGPoint(x: numberX, y: cursorY), ascent: numberAscent, in: ctx)
            var lineY = cursorY
            for line in row.lines {
                drawLine(line, atTopLeft: CGPoint(x: textX, y: lineY), ascent: textAscent, in: ctx)
                lineY += lineAdvance
            }
            cursorY += row.height + rowGap
        }
    }

    private static func makeAttributedLine(_ text: String, font: CTFont, color: NSColor) -> CTLine {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
    }

    private static func lineTypographicWidth(_ line: CTLine) -> CGFloat {
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        return ceil(CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading)))
    }

    /// 所有聚光灯区域共同保持明亮，其余区域统一变暗（支持重叠的聚光灯区域）
    private static func drawSpotlights(holes rawHoles: [CGRect],
                                       imageWidth: CGFloat,
                                       imageHeight: CGFloat,
                                       in ctx: CGContext) {
        let imageRect = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let holes = rawHoles
            .map { $0.intersection(imageRect) }
            .filter { !$0.isNull && $0.width > 1 && $0.height > 1 }
        guard !holes.isEmpty else { return }
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.58).cgColor)
        ctx.fill(imageRect)
        for hole in holes {
            ctx.setBlendMode(.clear)
            ctx.fill(hole)
            ctx.setBlendMode(.normal)
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    static func draw(annotation ann: Annotation,
                     in ctx: CGContext,
                     baseImage: CGImage,
                     imageWidth: CGFloat,
                     imageHeight: CGFloat,
                     imageScale: CGFloat) {
        let color = ann.color.nsColor
        let lw = max(1, ann.lineWidth * imageScale)

        switch ann.kind {
        case .rectangle:
            let r = ann.rect.insetBy(dx: lw / 2, dy: lw / 2)
            guard r.width > 0, r.height > 0 else { return }
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lw)
            ctx.setLineJoin(.miter)
            ctx.stroke(r)
            ctx.restoreGState()

        case .filledRectangle:
            guard ann.rect.width > 0, ann.rect.height > 0 else { return }
            ctx.saveGState()
            ctx.setFillColor(color.cgColor)
            ctx.fill(ann.rect)
            ctx.restoreGState()

        case .ellipse:
            let r = ann.rect.insetBy(dx: lw / 2, dy: lw / 2)
            guard r.width > 0, r.height > 0 else { return }
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lw)
            ctx.strokeEllipse(in: r)
            ctx.restoreGState()

        case .line:
            ctx.saveGState()
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(lw)
            ctx.setLineCap(.round)
            ctx.move(to: ann.start)
            ctx.addLine(to: ann.end)
            ctx.strokePath()
            ctx.restoreGState()

        case .arrow:
            drawArrow(ann, lw: lw, color: color, in: ctx)

        case .pen:
            drawPen(ann, lw: lw, color: color, in: ctx)

        case .number:
            drawNumber(ann, imageScale: imageScale, in: ctx)

        case .text:
            drawText(ann, imageScale: imageScale, bold: false, in: ctx)

        case .textWatermark:
            drawTiledTextWatermark(ann, imageWidth: imageWidth, imageHeight: imageHeight, imageScale: imageScale, in: ctx)

        case .imageWatermark:
            drawTiledImageWatermark(ann, imageWidth: imageWidth, imageHeight: imageHeight, in: ctx)

        case .mosaic:
            drawMosaic(ann, baseImage: baseImage, imageWidth: imageWidth, imageHeight: imageHeight, imageScale: imageScale, in: ctx)

        case .spotlight:
            drawSpotlight(ann, imageWidth: imageWidth, imageHeight: imageHeight, in: ctx)

        case .magnifier:
            drawMagnifier(ann, baseImage: baseImage, imageWidth: imageWidth, imageHeight: imageHeight, lw: lw, color: color, in: ctx)
        }
    }

    // MARK: - 箭头 / 画笔

    private static func drawArrow(_ ann: Annotation, lw: CGFloat, color: NSColor, in ctx: CGContext) {
        let start = ann.start
        let end = ann.end
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 1 else { return }
        let angle = atan2(dy, dx)
        let headLength = min(max(lw * 3.6, 12), max(length * 0.6, 2))
        let headHalfWidth = headLength * 0.42
        let baseCenter = CGPoint(x: end.x - cos(angle) * headLength, y: end.y - sin(angle) * headLength)
        let perp = CGPoint(x: -sin(angle), y: cos(angle))
        let wing1 = CGPoint(x: baseCenter.x + perp.x * headHalfWidth, y: baseCenter.y + perp.y * headHalfWidth)
        let wing2 = CGPoint(x: baseCenter.x - perp.x * headHalfWidth, y: baseCenter.y - perp.y * headHalfWidth)

        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setFillColor(color.cgColor)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)
        ctx.move(to: start)
        ctx.addLine(to: baseCenter)
        ctx.strokePath()

        ctx.move(to: end)
        ctx.addLine(to: wing1)
        ctx.addLine(to: wing2)
        ctx.closePath()
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawPen(_ ann: Annotation, lw: CGFloat, color: NSColor, in ctx: CGContext) {
        let pts = ann.points
        guard pts.count >= 2 else {
            if let p = pts.first {
                ctx.saveGState()
                ctx.setFillColor(color.cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - lw / 2, y: p.y - lw / 2, width: lw, height: lw))
                ctx.restoreGState()
            }
            return
        }
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lw)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: pts[0])
        if pts.count == 2 {
            ctx.addLine(to: pts[1])
        } else {
            for i in 1..<(pts.count - 1) {
                let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
                ctx.addQuadCurve(to: mid, control: pts[i])
            }
            ctx.addLine(to: pts[pts.count - 1])
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: - 文字 / 序号

    /// 在 y 向下上下文中正向绘制一行 CoreText 文字
    private static func drawLine(_ line: CTLine, atTopLeft topLeft: CGPoint, ascent: CGFloat, in ctx: CGContext) {
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: topLeft.x, y: topLeft.y + ascent)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func drawText(_ ann: Annotation, imageScale: CGFloat, bold: Bool, in ctx: CGContext) {
        let text = ann.text
        guard !text.isEmpty else { return }
        let fontPx = max(ann.fontSize * imageScale, 4)
        let weight: NSFont.Weight = bold ? .bold : .semibold
        let attr = TextMetrics.attributedString(text, fontSizePx: fontPx, weight: weight, color: ann.color.nsColor)
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        if ascent <= 0 { ascent = fontPx * 0.8 }
        drawLine(line, atTopLeft: ann.rect.origin, ascent: ascent, in: ctx)
    }

    private static func drawNumber(_ ann: Annotation, imageScale: CGFloat, in ctx: CGContext) {
        let r = ann.rect
        guard r.width > 0, r.height > 0 else { return }
        let color = ann.color.nsColor
        ctx.saveGState()
        ctx.setFillColor(color.cgColor)
        ctx.fillEllipse(in: r)
        ctx.restoreGState()

        let label = "\(ann.number ?? 1)"
        let fontPx = max(ann.fontSize * imageScale, 4)
        let weight: NSFont.Weight = .bold
        let textColor: NSColor = ann.color.luminance > 0.62 ? .black : .white
        let attr = TextMetrics.attributedString(label, fontSizePx: fontPx, weight: weight, color: textColor)
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        if ascent <= 0 { ascent = fontPx * 0.8 }
        let topLeft = CGPoint(x: r.midX - width / 2, y: r.midY - (ascent + descent) / 2)
        drawLine(line, atTopLeft: topLeft, ascent: ascent, in: ctx)
    }

    // MARK: - 图片水印

    private static let watermarkCache = NSCache<NSString, CGImage>()

    static func decodedImage(for ann: Annotation) -> CGImage? {
        guard let data = ann.imageData else { return nil }
        let key = "\(ann.id.uuidString)-\(data.count)" as NSString
        if let cached = watermarkCache.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        watermarkCache.setObject(image, forKey: key)
        return image
    }

    /// 平铺文字水印：沿"左下 → 右上"的 45° 斜线重复铺满整张图
    private static func drawTiledTextWatermark(_ ann: Annotation,
                                               imageWidth: CGFloat,
                                               imageHeight: CGFloat,
                                               imageScale: CGFloat,
                                               in ctx: CGContext) {
        guard !ann.text.isEmpty else { return }
        let fontPx = max(ann.fontSize * imageScale, 6)
        let attr = TextMetrics.attributedString(ann.text, fontSizePx: fontPx, weight: .bold, color: ann.color.nsColor)
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        if ascent <= 0 { ascent = fontPx * 0.8 }
        guard textW > 1 else { return }

        let spacingX = max(textW + fontPx * 2.0, fontPx * 4.0)
        let spacingY = max(fontPx * 3.2, 24)
        let radius = hypot(imageWidth, imageHeight) / 2 + max(spacingX, spacingY)

        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        ctx.translateBy(x: imageWidth / 2, y: imageHeight / 2)
        // y 向下的坐标系里旋转 -45°：文字基线从左下走向右上
        ctx.rotate(by:-CGFloat.pi / 4)
        var row = 0
        var y = -radius
        while y <= radius {
            let offset = (row % 2 == 1) ? spacingX / 2 : 0
            var x = -radius - spacingX + offset
            while x <= radius + spacingX {
                drawLine(line, atTopLeft: CGPoint(x: x, y: y), ascent: ascent, in: ctx)
                x += spacingX
            }
            y += spacingY
            row += 1
        }
        ctx.restoreGState()
    }

    /// 平铺图片水印：同样按左下→右上斜向重复铺满
    private static func drawTiledImageWatermark(_ ann: Annotation,
                                                imageWidth: CGFloat,
                                                imageHeight: CGFloat,
                                                in ctx: CGContext) {
        guard let image = decodedImage(for: ann) else { return }
        let tileW = max(ann.rect.width, 8)
        let tileH = max(ann.rect.height, 8)
        let spacingX = tileW * 1.7
        let spacingY = tileH * 1.9
        let radius = hypot(imageWidth, imageHeight) / 2 + max(spacingX, spacingY)

        ctx.saveGState()
        ctx.clip(to: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        ctx.translateBy(x: imageWidth / 2, y: imageHeight / 2)
        ctx.rotate(by:-CGFloat.pi / 4)
        var row = 0
        var y = -radius
        while y <= radius {
            let offset = (row % 2 == 1) ? spacingX / 2 : 0
            var x = -radius - spacingX + offset
            while x <= radius + spacingX {
                drawBase(image, in: ctx, rect: CGRect(x: x - tileW / 2, y: y - tileH / 2, width: tileW, height: tileH))
                x += spacingX
            }
            y += spacingY
            row += 1
        }
        ctx.restoreGState()
    }

    private static func drawImageWatermark(_ ann: Annotation, in ctx: CGContext) {
        guard let image = decodedImage(for: ann) else { return }
        let target = ann.rect
        guard target.width > 1, target.height > 1, image.width > 0, image.height > 0 else { return }
        let imageAspect = CGFloat(image.width) / CGFloat(image.height)
        let targetAspect = target.width / target.height
        var fit = target
        if imageAspect > targetAspect {
            fit.size.height = target.width / imageAspect
            fit.origin.y = target.midY - fit.height / 2
        } else {
            fit.size.width = target.height * imageAspect
            fit.origin.x = target.midX - fit.width / 2
        }
        drawBase(image, in: ctx, rect: fit)
    }

    // MARK: - 马赛克

    private static func drawMosaic(_ ann: Annotation,
                                   baseImage: CGImage,
                                   imageWidth: CGFloat,
                                   imageHeight: CGFloat,
                                   imageScale: CGFloat,
                                   in ctx: CGContext) {
        let imageRect = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let clipRect = ann.rect.intersection(imageRect)
        guard !clipRect.isNull, clipRect.width >= 2, clipRect.height >= 2 else { return }
        let pixelRect = integralRect(clipRect, maxWidth: baseImage.width, maxHeight: baseImage.height)
        guard pixelRect.width > 0, pixelRect.height > 0,
              let crop = baseImage.cropping(to: pixelRect) else { return }

        let blockPx = max(2, ann.blockSize * imageScale)
        let smallW = max(1, Int(round(CGFloat(pixelRect.width) / blockPx)))
        let smallH = max(1, Int(round(CGFloat(pixelRect.height) / blockPx)))

        guard let smallCtx = CGContext(data: nil,
                                       width: smallW,
                                       height: smallH,
                                       bitsPerComponent: 8,
                                       bytesPerRow: 0,
                                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        smallCtx.interpolationQuality = .medium
        smallCtx.draw(crop, in: CGRect(x: 0, y: 0, width: smallW, height: smallH))
        guard let smallImage = smallCtx.makeImage() else { return }

        let drawRect = CGRect(x: CGFloat(pixelRect.minX), y: CGFloat(pixelRect.minY),
                              width: CGFloat(pixelRect.width), height: CGFloat(pixelRect.height))
        ctx.saveGState()
        if !ann.points.isEmpty {
            // 自由涂抹：沿着拖动轨迹（带圆头圆角的粗线）裁剪出马赛克区域
            let path = smoothPath(ann.points)
            ctx.addPath(path)
            ctx.setLineWidth(max(2, ann.lineWidth * imageScale))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
        } else {
            ctx.clip(to: drawRect)
        }
        ctx.interpolationQuality = .none
        ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(smallImage, in: CGRect(x: 0, y: 0, width: drawRect.width, height: drawRect.height))
        ctx.restoreGState()
    }

    /// 画笔 / 马赛克共用的平滑轨迹路径（中点二次贝塞尔）
    private static func smoothPath(_ pts: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = pts.first else { return path }
        if pts.count == 1 {
            path.move(to: first)
            path.addLine(to: CGPoint(x: first.x + 0.01, y: first.y))
            return path
        }
        path.move(to: first)
        if pts.count == 2 {
            path.addLine(to: pts[1])
            return path
        }
        for i in 1..<(pts.count - 1) {
            let mid = CGPoint(x: (pts[i].x + pts[i + 1].x) / 2, y: (pts[i].y + pts[i + 1].y) / 2)
            path.addQuadCurve(to: mid, control: pts[i])
        }
        path.addLine(to: pts[pts.count - 1])
        return path
    }

    /// 以左上角为原点的整像素矩形（用于 CGImage.cropping）
    private static func integralRect(_ rect: CGRect, maxWidth: Int, maxHeight: Int) -> CGRect {
        let minX = max(0, min(maxWidth, Int(floor(rect.minX))))
        let minY = max(0, min(maxHeight, Int(floor(rect.minY))))
        let maxX = max(minX, min(maxWidth, Int(ceil(rect.maxX))))
        let maxY = max(minY, min(maxHeight, Int(ceil(rect.maxY))))
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - 聚光灯

    private static func drawSpotlight(_ ann: Annotation, imageWidth: CGFloat, imageHeight: CGFloat, in ctx: CGContext) {
        let hole = ann.rect.intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        guard !hole.isNull, hole.width > 1, hole.height > 1 else { return }
        ctx.saveGState()
        let path = CGMutablePath()
        path.addRect(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        path.addRect(hole)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.58).cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }

    // MARK: - 放大镜

    private static func drawMagnifier(_ ann: Annotation,
                                      baseImage: CGImage,
                                      imageWidth: CGFloat,
                                      imageHeight: CGFloat,
                                      lw: CGFloat,
                                      color: NSColor,
                                      in ctx: CGContext) {
        let lens = ann.rect
        guard lens.width > 4, lens.height > 4 else { return }
        let zoom = max(ann.magnifierZoom, 1.05)

        // 源区域：以镜片中心为中心，向底图取景 (镜片尺寸 / 倍率)
        var srcW = lens.width / zoom
        var srcH = lens.height / zoom
        srcW = min(srcW, imageWidth)
        srcH = min(srcH, imageHeight)
        var srcX = lens.midX - srcW / 2
        var srcY = lens.midY - srcH / 2
        srcX = min(max(srcX, 0), max(0, imageWidth - srcW))
        srcY = min(max(srcY, 0), max(0, imageHeight - srcH))

        let cropRect = integralRect(CGRect(x: srcX, y: srcY, width: srcW, height: srcH),
                                    maxWidth: baseImage.width, maxHeight: baseImage.height)
        guard cropRect.width > 0, cropRect.height > 0, let cropped = baseImage.cropping(to: cropRect) else { return }

        ctx.saveGState()
        ctx.addEllipse(in: lens)
        ctx.clip()
        ctx.translateBy(x: lens.minX, y: lens.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: lens.width, height: lens.height))
        ctx.restoreGState()

        // 镜框
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lw)
        let inset = lens.insetBy(dx: lw / 2, dy: lw / 2)
        ctx.strokeEllipse(in: inset)
        ctx.restoreGState()
    }
}
