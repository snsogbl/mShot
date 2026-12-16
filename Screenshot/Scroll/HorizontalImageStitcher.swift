//
//  HorizontalImageStitcher.swift
//  职责：横向滚动长截图拼接（与纵向 ImageStitcher 同一套行/列签名 + 稳定帧 + 预期位移思路）。
//
//  支持左右两个方向：
//  - 内容向左移动（用户向右滚动）：新内容从右侧出现 → 把新帧最右侧 d 列追加到画布右边
//  - 内容向右移动（用户向左滚动）：新内容从左侧出现 → 把新帧最左侧 d 列前插到画布左边
//
//  算法：
//  1. 对每列沿高度均匀采样 40 行 RGB 作为"列签名"（忽略底部约 3% 横向滚动条区域）
//  2. 采样行活跃度过滤：上下位置不变的行（固定页眉/页脚/横向滚动条）不参与匹配
//  3. 列能量加权：有文字/线条的高对比列权重更高
//  4. 有符号位移 s（s>0 内容右移，s<0 内容左移）先在预期位移附近搜索，
//     重复排版时优先靠近预期位移的匹配；未对齐时返回 .failed
//

import Foundation
import CoreGraphics

@MainActor
final class HorizontalImageStitcher {
    private(set) var canvas: RGBAImage
    private var previous: RGBAImage
    private let minOverlapPx: Int
    /// 首次成功匹配的方向：-1 = 内容向左（用户向右滚，追加右列），+1 = 内容向右（用户向左滚，前插左列）
    private(set) var lockedSign: Int = 0

    var width: Int { canvas.width }
    var height: Int { canvas.height }

    init?(firstFrame: CGImage, minOverlapPx: Int) {
        guard let first = RGBAImage(cgImage: firstFrame) else { return nil }
        self.canvas = first
        self.previous = first
        self.minOverlapPx = max(8, minOverlapPx)
    }

    func currentImage() -> CGImage? {
        canvas.toCGImage()
    }

    func append(frame: CGImage, expectedShift: Int? = nil) -> StitchOutcome {
        guard let next = RGBAImage(cgImage: frame) else { return .failed }
        guard next.width == previous.width, next.height == previous.height else { return .failed }
        let w = next.width
        if Self.framesNearlyEqual(prev: previous, next: next) {
            return .noMovement
        }
        let effectiveMinOverlap = max(4, min(minOverlapPx, max(4, w / 2)))
        guard let match = Self.findBestShift(prev: previous,
                                             next: next,
                                             minOverlap: effectiveMinOverlap,
                                             expectedShift: expectedShift),
              match.matchRate >= 0.55,
              match.mae <= 32,
              match.shift != 0,
              abs(match.shift) <= w else {
            return .failed
        }
        let s = match.shift
        let sign = s > 0 ? 1 : -1
        if lockedSign == 0 {
            lockedSign = sign
        } else if sign != lockedSign {
            // 与首次滚动方向相反：不拼接，和上下滚动"只认一个方向"的行为保持一致
            return .wrongDirection
        }
        let absShift = abs(s)
        if s > 0 {
            // 内容向右移动（视图向左滚）：新内容在 next 最左侧 s 列，前插到画布左边
            canvas.appendLeftColumns(from: next, count: absShift)
        } else {
            // 内容向左移动（视图向右滚）：新内容在 next 最右侧 d 列，追加到画布右边
            canvas.appendRightColumns(from: next, count: absShift)
        }
        previous = next
        return .matched(shift: absShift, overlap: w - absShift)
    }

    // MARK: - 2D 采样比对（避免表格类重复列导致 1D 签名误匹配）

    private static func framesNearlyEqual(prev: RGBAImage, next: RGBAImage) -> Bool {
        let w = prev.width, h = prev.height
        let usableH = max(4, Int(CGFloat(h) * 0.95))
        let colStep = max(1, w / 80)
        let rowStep = max(1, usableH / 80)
        var changed = 0
        var total = 0
        var y = 0
        while y < usableH {
            var x = 0
            while x < w {
                let off = (y * w + x) * 4
                let d = abs(Int(prev.pixels[off]) - Int(next.pixels[off]))
                    + abs(Int(prev.pixels[off + 1]) - Int(next.pixels[off + 1]))
                    + abs(Int(prev.pixels[off + 2]) - Int(next.pixels[off + 2]))
                if d > 36 { changed += 1 }
                total += 1
                x += colStep
            }
            y += rowStep
        }
        guard total > 0 else { return true }
        // 只有极少量像素变化才算画面没变（避免稀疏表格的大幅滚动被误判为没动）
        return Double(changed) / Double(total) < 0.0008
    }

    private struct Match {
        let shift: Int // 有符号：>0 内容右移（前插左列），<0 内容左移（追加右列）
        let score: Double
        let mae: Double
        let matchRate: Double
    }

    private static func lumaAndContrast(_ img: RGBAImage) -> (luma: [Double], contrast: [Double]) {
        let w = img.width, h = img.height
        let px = img.pixels
        var luma = [Double](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let o = i * 4
            luma[i] = (Double(px[o]) + Double(px[o + 1]) + Double(px[o + 2])) / 3.0
        }
        var contrast = [Double](repeating: 0, count: w * h)
        for y in 0..<h {
            let yUp = min(h - 1, y + 2) * w
            let yDn = max(0, y - 2) * w
            let row = y * w
            for x in 0..<w {
                let c = luma[row + x]
                let dx = abs(c - luma[row + min(w - 1, x + 2)]) + abs(c - luma[row + max(0, x - 2)])
                let dy = abs(c - luma[yUp + x]) + abs(c - luma[yDn + x])
                contrast[row + x] = (dx + dy) / 4.0
            }
        }
        return (luma, contrast)
    }

    private static func findBestShift(prev: RGBAImage,
                                      next: RGBAImage,
                                      minOverlap: Int,
                                      expectedShift: Int?) -> Match? {
        let w = prev.width
        let h = prev.height
        let usableH = max(4, Int(CGFloat(h) * 0.95))
        let maxShift = w - minOverlap
        guard maxShift >= 1, usableH > 16 else { return nil }
        let prevPx = prev.pixels
        let nextPx = next.pixels

        let (prevLuma, prevContrast) = lumaAndContrast(prev)
        let (nextLuma, nextContrast) = lumaAndContrast(next)

        // 静态区域过滤：同屏幕位置不变且有可见内容的列/行（冻结列、固定表头页脚、滚动条）
        let sampleRowStep = max(1, usableH / 48)
        var colStatic = [Bool](repeating: false, count: w)
        for x in 0..<w {
            var diffSum = 0.0, nonWhite = 0.0
            var count = 0
            var y = 0
            while y < usableH {
                let off = (y * w + x) * 4
                diffSum += abs(Double(prevPx[off]) - Double(nextPx[off]))
                diffSum += abs(Double(prevPx[off + 1]) - Double(nextPx[off + 1]))
                diffSum += abs(Double(prevPx[off + 2]) - Double(nextPx[off + 2]))
                nonWhite += Double(255 - Int(prevPx[off])) + Double(255 - Int(prevPx[off + 1])) + Double(255 - Int(prevPx[off + 2]))
                count += 3
                y += sampleRowStep
            }
            if count > 0, nonWhite / Double(count) > 8.0, diffSum / Double(count) <= 0.6 {
                colStatic[x] = true
            }
        }
        let sampleColStep = max(1, w / 48)
        var rowStatic = [Bool](repeating: false, count: usableH)
        for y in 0..<usableH {
            var diffSum = 0.0, nonWhite = 0.0
            var count = 0
            var x = 0
            while x < w {
                let off = (y * w + x) * 4
                diffSum += abs(Double(prevPx[off]) - Double(nextPx[off]))
                diffSum += abs(Double(prevPx[off + 1]) - Double(nextPx[off + 1]))
                diffSum += abs(Double(prevPx[off + 2]) - Double(nextPx[off + 2]))
                nonWhite += Double(255 - Int(prevPx[off])) + Double(255 - Int(prevPx[off + 1])) + Double(255 - Int(prevPx[off + 2]))
                count += 3
                x += sampleColStep
            }
            if count > 0, nonWhite / Double(count) > 8.0, diffSum / Double(count) <= 0.6 {
                rowStatic[y] = true
            }
        }

        // 只比较"有对比度"的像素（文字/数字/网格线边缘），避免大片空白背景稀释误差
        func evaluate(_ s: Int, xStep: Int, yStep: Int) -> (score: Double, mae: Double, matchRate: Double, samples: Int)? {
            let overlap = w - abs(s)
            guard overlap >= minOverlap, overlap > 0 else { return nil }
            let xStart = s > 0 ? s : 0
            let xEnd = s > 0 ? w : w + s
            var sampleCount = 0
            var matchCount = 0
            var diffSum = 0.0
            var y = 4
            while y < usableH - 4 {
                if !rowStatic[y] {
                    var x = xStart
                    while x < xEnd {
                        let prevX = x - s
                        if !colStatic[x], !colStatic[prevX] {
                            let idx = y * w + x
                            let cn = nextContrast[idx]
                            let cp = prevContrast[y * w + prevX]
                            if max(cn, cp) >= 5.0 {
                                let d = abs(prevLuma[y * w + prevX] - nextLuma[idx])
                                diffSum += d
                                if d <= 20.0 { matchCount += 1 }
                                sampleCount += 1
                            }
                        }
                        x += xStep
                    }
                }
                y += yStep
            }
            guard sampleCount > 0 else { return nil }
            let mae = diffSum / Double(sampleCount)
            let matchRate = Double(matchCount) / Double(sampleCount)
            // 对比度像素上的匹配率 + 平均亮度误差，越小越好
            let score = mae + (1.0 - matchRate) * 20.0
            return (score, mae, matchRate, sampleCount)
        }

        let allShifts = Array(-maxShift...maxShift).filter { $0 != 0 }
        // 1) 粗筛：稀疏采样，保留 top 12
        var coarse: [(shift: Int, score: Double)] = []
        let keep = 12
        for s in allShifts {
            guard let r = evaluate(s, xStep: 4, yStep: 4) else { continue }
            if coarse.count < keep {
                coarse.append((s, r.score))
                coarse.sort { $0.score < $1.score }
            } else if r.score < (coarse.last?.score ?? .greatestFiniteMagnitude) {
                coarse[keep - 1] = (s, r.score)
                coarse.sort { $0.score < $1.score }
            }
        }
        guard !coarse.isEmpty else { return nil }
        // 2) 密集复验 top 候选 + 预期位移幅度先验（只作小惩罚，不限制搜索范围）
        let expMag = expectedShift.map { abs($0) } ?? 0
        var best: Match?
        for c in coarse {
            guard let r = evaluate(c.shift, xStep: 2, yStep: 2), r.samples >= 12 else { continue }
            var score = r.score
            if expMag > 0 {
                let relDiff = min(1.0, abs(Double(abs(c.shift) - expMag)) / Double(max(expMag, 1)))
                score += 0.8 * relDiff
            }
            let m = Match(shift: c.shift, score: score, mae: r.mae, matchRate: r.matchRate)
            if let current = best {
                if score < current.score - 0.02 {
                    best = m
                } else if abs(score - current.score) <= 0.02 && abs(c.shift) > abs(current.shift) {
                    best = m
                }
            } else {
                best = m
            }
        }
        return best
    }

}

extension RGBAImage {
    /// 把 next 最右侧 count 列追加到画布右边
    mutating func appendRightColumns(from next: RGBAImage, count: Int) {
        guard height == next.height, count > 0, count <= next.width else { return }
        let newW = width + count
        let h = height
        let srcX = next.width - count
        var out = [UInt8](repeating: 0, count: newW * h * 4)
        for y in 0..<h {
            let dstRow = y * newW * 4
            let selfRow = y * width * 4
            let nextRow = y * next.width * 4 + srcX * 4
            out.replaceSubrange(dstRow..<(dstRow + width * 4), with: pixels[selfRow..<(selfRow + width * 4)])
            let addStart = dstRow + width * 4
            out.replaceSubrange(addStart..<(addStart + count * 4), with: next.pixels[nextRow..<(nextRow + count * 4)])
        }
        width = newW
        pixels = out
    }

    /// 把 next 最左侧 count 列前插到画布左边
    mutating func appendLeftColumns(from next: RGBAImage, count: Int) {
        guard height == next.height, count > 0, count <= next.width else { return }
        let newW = width + count
        let h = height
        var out = [UInt8](repeating: 0, count: newW * h * 4)
        for y in 0..<h {
            let dstRow = y * newW * 4
            let selfRow = y * width * 4
            let nextRow = y * next.width * 4
            out.replaceSubrange(dstRow..<(dstRow + count * 4), with: next.pixels[nextRow..<(nextRow + count * 4)])
            let selfStart = dstRow + count * 4
            out.replaceSubrange(selfStart..<(selfStart + width * 4), with: pixels[selfRow..<(selfRow + width * 4)])
        }
        width = newW
        pixels = out
    }
}
