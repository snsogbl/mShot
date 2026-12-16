//
//  LongImageStitcher.swift
//  职责：统一的长截图拼接引擎（逻辑长图 + 视口偏移模型）。
//
//  设计要点：
//  1. 横向长图先把帧顺时针旋转 90°，让左右滚动变成上下滚动，完全复用同一套纵向匹配；
//     最终导出时再逆时针旋转回来。
//  2. 两帧先做差异检测：取变化像素外接矩形；变化区域过小视为无滚动。
//     固定表头、冻结列、固定水印、滚动条等不变区域会被差异框自然排除。
//  3. 在差异区域内用行签名 + 行能量权重 + 活跃列过滤，同时搜索正向/反向位移。
//  4. 维护“逻辑长图 + 当前视口偏移”：
//     - 新帧超出尾部：追加新内容
//     - 新帧超出头部：前插新内容并整体平移坐标
//     - 新帧完全落在已拼范围内：只移动视口，不重复拼接、不增加尺寸
//  5. 匹配失败不覆盖上一帧成功画面，便于用户滚回最后一次成功位置继续。
//

import Foundation
import CoreGraphics

extension RGBAImage {
    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// 顺时针旋转 90°：原 x 轴变成新 y 轴（原右侧 → 新底部）
    func rotated90Clockwise() -> RGBAImage? {
        let oldW = width, oldH = height
        let newW = oldH, newH = oldW
        guard oldW > 0, oldH > 0, pixels.count == oldW * oldH * 4 else { return nil }
        var out = [UInt8](repeating: 0, count: newW * newH * 4)
        let src = pixels
        out.withUnsafeMutableBufferPointer { dstBuf in
            src.withUnsafeBufferPointer { srcBuf in
                guard let dst = dstBuf.baseAddress, let sp = srcBuf.baseAddress else { return }
                for y in 0..<oldH {
                    let srcRow = y * oldW * 4
                    for x in 0..<oldW {
                        // dest(x' = oldH-1-y, y' = x) = src(x, y)
                        let xp = oldH - 1 - y
                        let yp = x
                        let s = srcRow + x * 4
                        let d = (yp * newW + xp) * 4
                        dst[d] = sp[s]
                        dst[d + 1] = sp[s + 1]
                        dst[d + 2] = sp[s + 2]
                        dst[d + 3] = sp[s + 3]
                    }
                }
            }
        }
        return RGBAImage(width: newW, height: newH, pixels: out)
    }

    /// 逆时针旋转 90°：顺时针的逆变换（横向长图导出 / 预览还原）
    func rotated90CounterClockwise() -> RGBAImage? {
        let oldW = width, oldH = height
        let newW = oldH, newH = oldW
        guard oldW > 0, oldH > 0, pixels.count == oldW * oldH * 4 else { return nil }
        var out = [UInt8](repeating: 0, count: newW * newH * 4)
        let src = pixels
        out.withUnsafeMutableBufferPointer { dstBuf in
            src.withUnsafeBufferPointer { srcBuf in
                guard let dst = dstBuf.baseAddress, let sp = srcBuf.baseAddress else { return }
                for yd in 0..<newH {
                    let dstRow = yd * newW * 4
                    let srcX = oldW - 1 - yd
                    for xd in 0..<newW {
                        // dest(xd, yd) = src(srcX = oldW-1-yd, srcY = xd)
                        let s = (xd * oldW + srcX) * 4
                        let d = dstRow + xd * 4
                        dst[d] = sp[s]
                        dst[d + 1] = sp[s + 1]
                        dst[d + 2] = sp[s + 2]
                        dst[d + 3] = sp[s + 3]
                    }
                }
            }
        }
        return RGBAImage(width: newW, height: newH, pixels: out)
    }
}

struct LongPreviewSliceResult {
    let image: CGImage
    let sliceStart: Int
    let sliceLength: Int
    let totalExtent: Int
}

enum LongStitchOutcome {
    /// 长图尺寸增加：shift 为有符号视口位移（正=向下/向右滚），added 为新增像素，prepended 表示在头部前插
    case extended(shift: Int, overlap: Int, added: Int, prepended: Bool)
    /// 新帧完全落在已拼接范围内：只移动当前视口，不新增像素
    case moved(shift: Int, overlap: Int)
    /// 画面没有变化（可能到尽头或出现小幅动画）
    case noMovement
    /// 对齐失败
    case failed
    /// 达到最大拼接范围
    case limitReached
}

@MainActor
final class LongImageStitcher {
    let direction: ScrollDirection
    let maxTotalExtent: Int

    /// 逻辑长图，统一存放为“竖向坐标”：
    /// - vertical：width = 选区宽，height = 拼接总长
    /// - horizontal：先旋转 90°，width = 选区高，height = 拼接总宽
    private var canvas: RGBAImage
    /// 上一帧成功匹配的完整帧（同样统一为竖向坐标）
    private var previousOriented: RGBAImage
    private let minOverlapPx: Int
    private let signatureSamples = 40

    /// 原始单帧沿滚动轴的长度（选区视口在该方向上的像素长度）
    private let fullFrameLength: Int
    /// 固定表头/固定列（或固定页脚）占用滚动轴两端的像素数（首帧稳定后确定）
    private var fixedTop: Int = 0
    private var fixedBottom: Int = 0
    private var fixedInitialized = false
    /// 当前滚动内容相对初始内容起点的偏移
    private var contentOffset: Int = 0

    /// 可移动内容区域的长度
    private var movingLength: Int {
        max(1, fullFrameLength - fixedTop - fixedBottom)
    }

    init?(firstFrame: CGImage, direction: ScrollDirection, minOverlapPx: Int, maxTotalExtent: Int = 30000) {
        guard let raw = RGBAImage(cgImage: firstFrame) else { return nil }
        let oriented: RGBAImage?
        switch direction {
        case .vertical:
            oriented = raw
        case .horizontal:
            oriented = raw.rotated90Clockwise()
        }
        guard let oriented, oriented.width > 0, oriented.height > 0 else { return nil }
        self.direction = direction
        self.canvas = oriented
        self.previousOriented = oriented
        self.minOverlapPx = max(8, minOverlapPx)
        self.maxTotalExtent = maxTotalExtent
        self.fullFrameLength = oriented.height
        self.contentOffset = 0
    }

    // MARK: - 对外尺寸（按最终展示方向）

    var canvasWidth: Int {
        direction == .vertical ? canvas.width : canvas.height
    }

    var canvasHeight: Int {
        direction == .vertical ? canvas.height : canvas.width
    }

    /// 滚动轴总长度
    var totalExtent: Int { canvas.height }
    /// 当前帧沿滚动轴的长度
    var frameExtent: Int { currentViewportLength }

    /// 当前选区视口在最终展示方向上的像素尺寸（始终按完整选区）
    var viewportPixelSize: (width: Int, height: Int) {
        if direction == .vertical {
            return (canvas.width, fullFrameLength)
        } else {
            return (fullFrameLength, canvas.width)
        }
    }
    /// 当前视口起点（最终展示方向的坐标：vertical 为 y，horizontal 为 x）
    var currentViewportStart: Int { fixedTop + contentOffset }
    var currentViewportLength: Int { movingLength }

    func currentImage() -> CGImage? {
        if direction == .vertical {
            return canvas.toCGImage()
        }
        return canvas.rotated90CounterClockwise()?.toCGImage()
    }

    /// 生成当前视口附近的拼接预览切片（最终展示方向），带上下文长度 contextFactor 倍视口；
    /// 图片按固定预览窗尺寸等比缩放，不会把整张很长的图压成一条细线。
    func makePreviewSlice(contextFactor: CGFloat,
                          panelPointSize: CGSize,
                          backingScale: CGFloat = 2.0) -> LongPreviewSliceResult? {
        let total = totalExtent
        let cross = canvas.width
        guard total > 0, cross > 0, movingLength > 0, fullFrameLength > 0,
              panelPointSize.width > 1, panelPointSize.height > 1 else { return nil }

        let desiredLen = min(total, max(1, Int((CGFloat(fullFrameLength) * contextFactor).rounded())))
        let maxStart = max(0, total - desiredLen)
        let visStart = currentViewportStart
        let visLen = currentViewportLength
        let sliceStart = min(max(0, visStart + visLen / 2 - desiredLen / 2), maxStart)

        let sliceW = direction == .vertical ? cross : desiredLen
        let sliceH = direction == .vertical ? desiredLen : cross
        let fit = min(panelPointSize.width / CGFloat(sliceW), panelPointSize.height / CGFloat(sliceH))
        let tw = max(1, Int((CGFloat(sliceW) * fit * backingScale).rounded()))
        let th = max(1, Int((CGFloat(sliceH) * fit * backingScale).rounded()))

        let srcW = canvas.width, srcH = canvas.height
        let src = canvas.pixels
        var out = [UInt8](repeating: 255, count: tw * th * 4)

        out.withUnsafeMutableBufferPointer { dstBuf in
            src.withUnsafeBufferPointer { srcBuf in
                guard let dst = dstBuf.baseAddress, let sp = srcBuf.baseAddress else { return }
                for ty in 0..<th {
                    // 目标像素对应的最终图坐标范围
                    let fy0 = CGFloat(ty) * CGFloat(sliceH) / CGFloat(th)
                    let fy1 = CGFloat(ty + 1) * CGFloat(sliceH) / CGFloat(th)
                    for tx in 0..<tw {
                        let fx0 = CGFloat(tx) * CGFloat(sliceW) / CGFloat(tw)
                        let fx1 = CGFloat(tx + 1) * CGFloat(sliceW) / CGFloat(tw)

                        // 映射到 ori 坐标范围
                        let ox0: CGFloat, ox1: CGFloat
                        let sy0: CGFloat, sy1: CGFloat
                        if direction == .vertical {
                            // 最终坐标与逻辑长图坐标一致
                            ox0 = fx0
                            ox1 = fx1
                            sy0 = CGFloat(sliceStart) + fy0
                            sy1 = CGFloat(sliceStart) + fy1
                        } else {
                            // 横向：逻辑长图 y 对应最终 x；逻辑长图 x 对应最终 y 的翻转
                            sy0 = CGFloat(sliceStart) + fx0
                            sy1 = CGFloat(sliceStart) + fx1
                            ox0 = CGFloat(cross) - fy1
                            ox1 = CGFloat(cross) - fy0
                        }

                        let sx0 = max(0, min(srcW - 1, Int(ox0)))
                        let sx1 = max(sx0 + 1, min(srcW, Int(ox1.rounded(.up))))
                        let ry0 = max(0, min(srcH - 1, Int(sy0)))
                        let ry1 = max(ry0 + 1, min(srcH, Int(sy1.rounded(.up))))
                        let sxStep = max(1, (sx1 - sx0) / 4)
                        let syStep = max(1, (ry1 - ry0) / 4)
                        var r = 0, g = 0, b = 0, a = 0, n = 0
                        var sy = ry0
                        while sy < ry1 {
                            var sx = sx0
                            while sx < sx1 {
                                let o = (sy * srcW + sx) * 4
                                r += Int(sp[o]); g += Int(sp[o + 1]); b += Int(sp[o + 2]); a += Int(sp[o + 3])
                                n += 1
                                sx += sxStep
                            }
                            sy += syStep
                        }
                        let d = (ty * tw + tx) * 4
                        if n > 0 {
                            dst[d] = UInt8(r / n)
                            dst[d + 1] = UInt8(g / n)
                            dst[d + 2] = UInt8(b / n)
                            dst[d + 3] = UInt8(a / n)
                        }
                    }
                }
            }
        }
        guard let image = RGBAImage(width: tw, height: th, pixels: out).toCGImage() else { return nil }
        return LongPreviewSliceResult(image: image,
                                      sliceStart: sliceStart,
                                      sliceLength: desiredLen,
                                      totalExtent: total)
    }

    // MARK: - 核心处理

    func process(frame: CGImage, expectedShift: Int? = nil) -> LongStitchOutcome {
        guard let raw = RGBAImage(cgImage: frame) else { return .failed }
        let next: RGBAImage
        switch direction {
        case .vertical:
            next = raw
        case .horizontal:
            guard let rotated = raw.rotated90Clockwise() else { return .failed }
            next = rotated
        }
        guard next.width == canvas.width, next.height == fullFrameLength else { return .failed }
        guard let diff = Self.diffRect(prev: previousOriented, next: next) else {
            previousOriented = next
            return .noMovement
        }

        // 第一次检测到有效滚动时确定固定表头/固定列/固定页脚高度
        let candidateTop = fixedInitialized ? fixedTop : diff.topFixed
        let candidateBottom = fixedInitialized ? fixedBottom : diff.bottomFixed
        let candidateMoving = max(8, fullFrameLength - candidateTop - candidateBottom)

        let movingY0 = candidateTop
        let movingY1 = fullFrameLength - candidateBottom
        let clippedY0 = max(diff.rect.y, movingY0)
        let clippedY1 = min(diff.rect.y + diff.rect.h, movingY1)
        guard clippedY1 > clippedY0 else {
            previousOriented = next
            return .noMovement
        }
        let rect = (x: diff.rect.x, y: clippedY0, w: diff.rect.w, h: clippedY1 - clippedY0)

        let maxScaledShift = max(1, (candidateMoving * 2) / 3)
        let effectiveMinOverlap = max(4, min(minOverlapPx, max(4, candidateMoving / 4)))
        let overlapCap = max(1, candidateMoving - effectiveMinOverlap)
        let roiOverlapCap = max(1, rect.h - 8)
        let maxShift = max(0, min(maxScaledShift, overlapCap, roiOverlapCap))
        guard maxShift >= 1 else {
            previousOriented = next
            return .noMovement
        }

        guard let signedShift = Self.findBestSignedShift(prev: previousOriented,
                                                         next: next,
                                                         rect: rect,
                                                         maxShift: maxShift,
                                                         signatureSamples: signatureSamples,
                                                         expectedShift: expectedShift) else {
            // 失败时不更新 previousOriented，下一次仍以最后一次成功画面作为基准
            return .failed
        }

        if !fixedInitialized {
            fixedTop = candidateTop
            fixedBottom = candidateBottom
            if fixedBottom > 0 {
                // 初次拼接前把固定页脚从初始画布底部去掉，后续只拼接滚动内容
                let removeBytes = fixedBottom * canvas.width * 4
                if removeBytes < canvas.pixels.count {
                    canvas.pixels.removeLast(removeBytes)
                    canvas.height -= fixedBottom
                } else {
                    fixedBottom = 0
                }
            }
            fixedInitialized = true
            contentOffset = 0
        }

        let w = canvas.width
        let M = movingLength
        let existingContentLength = max(0, canvas.height - fixedTop)
        let newOffset = contentOffset + signedShift

        if newOffset < 0 {
            // 向上/向左滚动越过头部：新内容出现在移动区域顶部（固定表头下方）
            let prependCount = -newOffset
            guard prependCount < M, prependCount <= movingLength else { return .failed }
            guard canvas.height + prependCount <= maxTotalExtent else { return .limitReached }
            let startRow = fixedTop
            let endRow = startRow + prependCount
            guard startRow >= 0, endRow <= fullFrameLength - fixedBottom else { return .failed }
            let startOffset = startRow * w * 4
            let endOffset = endRow * w * 4
            guard endOffset <= next.pixels.count else { return .failed }
            var newPixels = [UInt8]()
            newPixels.reserveCapacity(canvas.pixels.count + (endOffset - startOffset))
            // 固定表头/冻结列保持在最顶部（最左侧）只出现一次，新内容插在它后面
            let headerBytes = fixedTop * w * 4
            newPixels.append(contentsOf: canvas.pixels[0..<min(headerBytes, canvas.pixels.count)])
            newPixels.append(contentsOf: next.pixels[startOffset..<endOffset])
            if headerBytes < canvas.pixels.count {
                newPixels.append(contentsOf: canvas.pixels[headerBytes...])
            }
            canvas.pixels = newPixels
            canvas.height += prependCount
            contentOffset = 0
            previousOriented = next
            return .extended(shift: signedShift,
                             overlap: M - abs(signedShift),
                             added: prependCount,
                             prepended: true)
        }

        let newEnd = newOffset + M
        if newEnd <= existingContentLength {
            // 新帧完全落在已拼接内容范围内：只移动视口
            contentOffset = newOffset
            previousOriented = next
            return .moved(shift: signedShift, overlap: M - abs(signedShift))
        }

        // 向下/向右滚动：从新帧移动区域的底部取新增内容追加到画布尾部
        let appendCount = newEnd - existingContentLength
        guard appendCount > 0, appendCount <= M else { return .failed }
        guard canvas.height + appendCount <= maxTotalExtent else { return .limitReached }
        let movingEndRow = fullFrameLength - fixedBottom
        let startRow = movingEndRow - appendCount
        guard startRow >= fixedTop, movingEndRow <= fullFrameLength else { return .failed }
        let startOffset = startRow * w * 4
        let endOffset = movingEndRow * w * 4
        guard endOffset <= next.pixels.count else { return .failed }
        canvas.pixels.append(contentsOf: next.pixels[startOffset..<endOffset])
        canvas.height += appendCount
        contentOffset = newOffset
        previousOriented = next
        return .extended(shift: signedShift,
                         overlap: M - abs(signedShift),
                         added: appendCount,
                         prepended: false)
    }

    // MARK: - 差异检测

    private struct DiffInfo {
        let rect: (x: Int, y: Int, w: Int, h: Int)
        let topFixed: Int
        let bottomFixed: Int
        let changedPixels: Int
    }

    /// 返回两帧变化像素的行范围/外接矩形，并区分顶部/底部固定区域（固定表头、固定列、固定页脚）。
    private static func diffRect(prev: RGBAImage, next: RGBAImage) -> DiffInfo? {
        let w = prev.width, h = prev.height
        let pp = prev.pixels, np = next.pixels
        guard pp.count == np.count, w > 0, h > 0 else { return nil }

        var rowCounts = [Int](repeating: 0, count: h)
        var rowMinX = [Int](repeating: w, count: h)
        var rowMaxX = [Int](repeating: -1, count: h)

        pp.withUnsafeBufferPointer { pBuf in
            np.withUnsafeBufferPointer { nBuf in
                guard let p = pBuf.baseAddress, let n = nBuf.baseAddress else { return }
                for y in 0..<h {
                    let row = y * w * 4
                    var cnt = 0
                    var minX = w
                    var maxX = -1
                    for x in 0..<w {
                        let o = row + x * 4
                        let lp = 77 * Int(p[o]) + 150 * Int(p[o + 1]) + 29 * Int(p[o + 2])
                        let ln = 77 * Int(n[o]) + 150 * Int(n[o + 1]) + 29 * Int(n[o + 2])
                        let dl = abs(lp - ln) >> 8
                        if dl > 10 {
                            cnt += 1
                            if x < minX { minX = x }
                            maxX = x
                        }
                    }
                    rowCounts[y] = cnt
                    rowMinX[y] = minX
                    rowMaxX[y] = maxX
                }
            }
        }

        // 单行变化像素超过行宽约 0.5% 才视为"移动行"，过滤固定表头内的小动态噪点
        let rowThreshold = max(4, w / 200)
        var firstMoving = -1
        var lastMoving = -1
        var minX = w
        var maxX = -1
        var changedPixels = 0
        for y in 0..<h where rowCounts[y] >= rowThreshold {
            if firstMoving < 0 { firstMoving = y }
            lastMoving = y
            if rowMinX[y] < minX { minX = rowMinX[y] }
            if rowMaxX[y] > maxX { maxX = rowMaxX[y] }
            changedPixels += rowCounts[y]
        }
        guard firstMoving >= 0, lastMoving >= firstMoving, maxX >= minX else { return nil }

        let rw = maxX - minX + 1
        let rh = lastMoving - firstMoving + 1
        let area = Double(rw * rh)
        let frameArea = Double(w * h)
        guard area >= frameArea * 0.04, changedPixels >= max(24, Int(frameArea * 0.0004)) else { return nil }

        // 顶部固定区域需要包含可见内容才算固定表头/固定列；纯空白行视为可滚动空白，不当作固定区域
        var topFixed = firstMoving
        if topFixed > 0 {
            let nonBg = Self.nonBackgroundFraction(image: next, yStart: 0, yEnd: topFixed)
            if nonBg < 0.004 { topFixed = 0 }
        }
        var bottomFixed = h - 1 - lastMoving
        if bottomFixed > 0 {
            let nonBg = Self.nonBackgroundFraction(image: next, yStart: lastMoving + 1, yEnd: h)
            if nonBg < 0.004 { bottomFixed = 0 }
        }

        return DiffInfo(rect: (minX, firstMoving, rw, rh),
                        topFixed: topFixed,
                        bottomFixed: bottomFixed,
                        changedPixels: changedPixels)
    }

    private static func nonBackgroundFraction(image: RGBAImage, yStart: Int, yEnd: Int) -> Double {
        let w = image.width
        let px = image.pixels
        guard yEnd > yStart, w > 0 else { return 0 }
        let rowStep = max(1, (yEnd - yStart) / 16)
        let colStep = max(1, w / 64)
        var total = 0
        var content = 0
        var y = yStart
        while y < yEnd {
            let row = y * w * 4
            var x = 0
            while x < w {
                let o = row + x * 4
                let dev = abs(255 - Int(px[o])) + abs(255 - Int(px[o + 1])) + abs(255 - Int(px[o + 2]))
                if dev > 36 { content += 1 }
                total += 1
                x += colStep
            }
            y += rowStep
        }
        return total > 0 ? Double(content) / Double(total) : 0
    }

    // MARK: - 行签名与有符号位移搜索

    private static func signatures(of image: RGBAImage, rect: (x: Int, y: Int, w: Int, h: Int), samples: Int) -> [UInt8] {
        let w = image.width
        let px = image.pixels
        let rw = rect.w, rh = rect.h
        var xs = [Int](repeating: 0, count: samples)
        if samples > 1 {
            for j in 0..<samples {
                xs[j] = rect.x + min(rw - 1, (j * (rw - 1)) / (samples - 1))
            }
        }
        var result = [UInt8]()
        result.reserveCapacity(rh * samples * 3)
        for i in 0..<rh {
            let y = rect.y + i
            let rowOffset = y * w * 4
            for j in 0..<samples {
                let off = rowOffset + xs[j] * 4
                result.append(px[off])
                result.append(px[off + 1])
                result.append(px[off + 2])
            }
        }
        return result
    }

    private static func rowEnergies(signatures: [UInt8], rows: Int, stride: Int) -> [Double] {
        var energies = [Double](repeating: 0, count: rows)
        let channelCount = stride / 3
        guard channelCount > 0 else { return energies }
        for y in 0..<rows {
            let off = y * stride
            var sum = 0.0
            var sq = 0.0
            for j in 0..<channelCount {
                let k = off + j * 3
                let g = (Double(signatures[k]) + Double(signatures[k + 1]) + Double(signatures[k + 2])) / 3.0
                sum += g
                sq += g * g
            }
            let mean = sum / Double(channelCount)
            let variance = max(0, sq / Double(channelCount) - mean * mean)
            energies[y] = sqrt(variance)
        }
        return energies
    }

    private struct SignedMatch {
        let shift: Int
        let error: Double
    }

    private static func findBestSignedShift(prev: RGBAImage,
                                            next: RGBAImage,
                                            rect: (x: Int, y: Int, w: Int, h: Int),
                                            maxShift: Int,
                                            signatureSamples: Int,
                                            expectedShift: Int?) -> Int? {
        let ps = signatures(of: prev, rect: rect, samples: signatureSamples)
        let ns = signatures(of: next, rect: rect, samples: signatureSamples)
        let h = rect.h
        let stride = signatureSamples * 3
        guard ps.count == h * stride, ns.count == h * stride, h > 2, stride > 0, maxShift >= 1 else { return nil }

        let energies = rowEnergies(signatures: ns, rows: h, stride: stride)

        // 活跃列过滤：同位置基本没变化的列（固定列/空白列）不参与匹配
        var columnWeights = [Double](repeating: 0, count: signatureSamples)
        let colRowStep = max(1, h / 80)
        for j in 0..<signatureSamples {
            var diffSum = 0.0
            var count = 0
            var y = 0
            while y < h {
                let off = y * stride + j * 3
                diffSum += Double(abs(Int(ps[off]) - Int(ns[off])))
                diffSum += Double(abs(Int(ps[off + 1]) - Int(ns[off + 1])))
                diffSum += Double(abs(Int(ps[off + 2]) - Int(ns[off + 2])))
                count += 3
                y += colRowStep
            }
            let meanDiff = diffSum / Double(max(1, count))
            columnWeights[j] = meanDiff > 0.35 ? 1.0 : 0.0
        }
        let active = columnWeights.reduce(0, +)
        if active < Double(signatureSamples) * 0.12 {
            columnWeights = [Double](repeating: 1.0, count: signatureSamples)
        }
        let activeColumns = max(1.0, columnWeights.reduce(0, +))
        let activeStrideBytes = activeColumns * 3.0

        /// 有符号位移 s：
        /// s > 0：内容上移（向下/向右滚），prev[s+i] == next[i]
        /// s < 0：内容下移（向上/向左滚），prev[i] == next[a+i]（a = -s）
        func error(for s: Int, sampleRows: Int) -> Double? {
            let a = abs(s)
            guard a >= 1, a <= maxShift else { return nil }
            let overlap = h - a
            guard overlap >= max(2, min(8, h / 2)) else { return nil }
            let count = min(overlap, sampleRows)
            let step = max(1, overlap / max(1, count))
            var weightedSum = 0.0
            var weightSum = 0.0
            var i = 0
            var checked = 0
            while i < overlap && checked < count {
                let prevRow: Int
                let nextRow: Int
                if s > 0 {
                    prevRow = s + i
                    nextRow = i
                } else {
                    prevRow = i
                    nextRow = a + i
                }
                let aOff = prevRow * stride
                let bOff = nextRow * stride
                var rowSum = 0
                for j in 0..<signatureSamples where columnWeights[j] > 0 {
                    let k = j * 3
                    rowSum += abs(Int(ps[aOff + k]) - Int(ns[bOff + k]))
                    rowSum += abs(Int(ps[aOff + k + 1]) - Int(ns[bOff + k + 1]))
                    rowSum += abs(Int(ps[aOff + k + 2]) - Int(ns[bOff + k + 2]))
                }
                let rowErr = Double(rowSum) / activeStrideBytes
                let weight = 1.0 + min(energies[nextRow], 90.0) / 18.0
                weightedSum += rowErr * weight
                weightSum += weight
                i += step
                checked += 1
            }
            return weightSum > 0 ? weightedSum / weightSum : nil
        }

        // 粗筛：正反两个方向全部候选
        var coarse: [SignedMatch] = []
        let keep = 14
        for a in 1...maxShift {
            for s in [a, -a] {
                guard let e = error(for: s, sampleRows: 96) else { continue }
                let m = SignedMatch(shift: s, error: e)
                if coarse.count < keep {
                    coarse.append(m)
                    coarse.sort { $0.error < $1.error }
                } else if e < (coarse.last?.error ?? .greatestFiniteMagnitude) {
                    coarse[keep - 1] = m
                    coarse.sort { $0.error < $1.error }
                }
            }
        }
        guard !coarse.isEmpty else { return nil }

        // 密集复验
        var best: SignedMatch?
        for candidate in coarse {
            guard let e = error(for: candidate.shift, sampleRows: 160) else { continue }
            let refined = SignedMatch(shift: candidate.shift, error: e)
            if let current = best {
                if e < current.error - 0.04 {
                    best = refined
                } else if abs(e - current.error) <= 0.04 {
                    if let exp = expectedShift, abs(exp) >= 1 {
                        if abs(refined.shift - exp) < abs(current.shift - exp) { best = refined }
                    } else if abs(refined.shift) > abs(current.shift) {
                        best = refined
                    }
                }
            } else {
                best = refined
            }
        }
        guard let best, best.error <= 12 else { return nil }
        return best.shift
    }

    // MARK: - 预览缩略图

    private static func downscale(_ image: RGBAImage, maxDimension: CGFloat) -> RGBAImage? {
        let sw = image.width, sh = image.height
        guard sw > 0, sh > 0, maxDimension > 1 else { return nil }
        let scale = min(1.0, maxDimension / max(CGFloat(sw), CGFloat(sh)))
        let tw = max(1, Int((CGFloat(sw) * scale).rounded()))
        let th = max(1, Int((CGFloat(sh) * scale).rounded()))
        if tw == sw, th == sh { return image }
        var out = [UInt8](repeating: 255, count: tw * th * 4)
        let src = image.pixels
        out.withUnsafeMutableBufferPointer { dstBuf in
            src.withUnsafeBufferPointer { srcBuf in
                guard let dst = dstBuf.baseAddress, let sp = srcBuf.baseAddress else { return }
                for ty in 0..<th {
                    let sy0 = (ty * sh) / th
                    let sy1 = max(sy0 + 1, min(sh, ((ty + 1) * sh + th - 1) / th))
                    let syStep = max(1, (sy1 - sy0) / 4)
                    for tx in 0..<tw {
                        let sx0 = (tx * sw) / tw
                        let sx1 = max(sx0 + 1, min(sw, ((tx + 1) * sw + tw - 1) / tw))
                        let sxStep = max(1, (sx1 - sx0) / 4)
                        var r = 0, g = 0, b = 0, a = 0, n = 0
                        var sy = sy0
                        while sy < sy1 {
                            var sx = sx0
                            while sx < sx1 {
                                let o = (sy * sw + sx) * 4
                                r += Int(sp[o]); g += Int(sp[o + 1]); b += Int(sp[o + 2]); a += Int(sp[o + 3])
                                n += 1
                                sx += sxStep
                            }
                            sy += syStep
                        }
                        let d = (ty * tw + tx) * 4
                        if n > 0 {
                            dst[d] = UInt8(r / n)
                            dst[d + 1] = UInt8(g / n)
                            dst[d + 2] = UInt8(b / n)
                            dst[d + 3] = UInt8(a / n)
                        }
                    }
                }
            }
        }
        return RGBAImage(width: tw, height: th, pixels: out)
    }
}
