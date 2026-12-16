//
//  ImageStitcher.swift
//  职责：滚动长截图的帧对齐与拼接。
//
//  算法参考成熟开源实现（macshot / Snapzy / 行签名拼接方案）并结合本应用精简：
//  1. 每帧转 RGBA8（sRGB，行 0 顶部），忽略右侧约 3% 滚动条区域。
//  2. 每行沿宽度均匀采样 40 列 RGB 作为行签名；同时计算每行"能量"（水平方向对比度），
//     匹配时提高有文字/线条的高对比行的权重，降低纯色背景行对匹配的干扰。
//  3. 假设新帧相对上一帧上移 d 像素：prev[d+i] == next[i]（重叠 h-d）。先对候选 d 稀疏粗筛，
//     再对 top 候选做加权密集复验；支持传入 expectedShift（本轮滚轮预期位移）：
//     重复排版/周期文本时优先选择靠近预期位移的匹配，避免锁到错误周期。
//  4. 固定页眉：整段匹配误差过大时跳过新帧顶部 2.5%~18% 再匹配。
//  5. 拼接时把新帧最后 d 行追加到画布底部，天然消除重叠区域，无接缝、无重复。
//  6. 向上/向下滚动方向由位移符号决定（仅支持内容向上滚动，即长图向下延伸）。
//
//  说明：固定页脚（sticky footer）暂未做裁剪，属于已知局限；自动滚动采用小步长+稳定帧捕获后，
//  绝大多数网页/文档/终端内容拼接可稳定对齐。
//

import Foundation
import CoreGraphics

struct RGBAImage {
    var width: Int
    var height: Int
    var pixels: [UInt8] // RGBA8，行优先，row 0 = 顶部

    init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base,
                                      width: w,
                                      height: h,
                                      bitsPerComponent: 8,
                                      bytesPerRow: w * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        width = w
        height = h
        pixels = data
    }

    func toCGImage() -> CGImage? {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width,
                       height: height,
                       bitsPerComponent: 8,
                       bitsPerPixel: 32,
                       bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider,
                       decode: nil,
                       shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}

enum StitchOutcome {
    /// shift 为新帧相对上一帧的像素位移（即新增行数），overlap 为重叠像素数
    case matched(shift: Int, overlap: Int)
    /// 画面没有变化（可能已滚动到底部）
    case noMovement
    /// 无法找到可靠对齐
    case failed
    /// 与首次滚动的方向相反（长截图锁定单一滚动方向，反向帧不拼接）
    case wrongDirection
}

@MainActor
final class ImageStitcher {
    private(set) var canvas: RGBAImage
    private var previous: RGBAImage
    private var previousSignatures: [UInt8]
    private let minOverlapPx: Int
    private let signatureSamples = 40
    private let usableWidthFraction: CGFloat = 0.97

    var width: Int { canvas.width }
    var height: Int { canvas.height }

    init?(firstFrame: CGImage, minOverlapPx: Int) {
        guard let first = RGBAImage(cgImage: firstFrame) else { return nil }
        self.canvas = first
        self.previous = first
        self.minOverlapPx = max(8, minOverlapPx)
        self.previousSignatures = Self.signatures(of: first, samples: 40, usableFraction: 0.97)
    }

    func currentImage() -> CGImage? {
        canvas.toCGImage()
    }

    /// 两帧差异（0...255，越小越接近）；供稳定帧捕获判断“画面已停止变化”使用
    static func frameDifference(_ a: CGImage, _ b: CGImage) -> Double? {
        guard let ia = RGBAImage(cgImage: a), let ib = RGBAImage(cgImage: b),
              ia.width == ib.width, ia.height == ib.height else { return nil }
        let sa = signatures(of: ia, samples: 24, usableFraction: 0.97)
        let sb = signatures(of: ib, samples: 24, usableFraction: 0.97)
        return difference(a: sa, b: sb, rows: ia.height, stride: 24 * 3)
    }

    func append(frame: CGImage, expectedShift: Int? = nil) -> StitchOutcome {
        guard let next = RGBAImage(cgImage: frame) else { return .failed }
        guard next.width == previous.width, next.height == previous.height else { return .failed }
        let h = next.height
        let w = next.width
        let stride = signatureSamples * 3
        let nextSignatures = Self.signatures(of: next, samples: signatureSamples, usableFraction: usableWidthFraction)

        // 画面没有变化 → 认为到底
        if Self.difference(a: previousSignatures, b: nextSignatures, rows: h, stride: stride) < 0.8 {
            return .noMovement
        }

        let effectiveMinOverlap = max(4, min(minOverlapPx, max(4, h / 2)))

        var best = Self.findBestShift(prev: previousSignatures, next: nextSignatures,
                                      h: h, stride: stride,
                                      minOverlap: effectiveMinOverlap, skipTopRows: 0,
                                      expectedShift: expectedShift)
        // 兼容固定页眉：跳过新帧顶部一段再匹配
        if best == nil || best!.error > 7 {
            let maxSkip = max(4, (h * 18) / 100)
            var skip = max(4, h / 40)
            while skip <= maxSkip {
                if let candidate = Self.findBestShift(prev: previousSignatures, next: nextSignatures,
                                                      h: h, stride: stride,
                                                      minOverlap: effectiveMinOverlap, skipTopRows: skip,
                                                      expectedShift: expectedShift) {
                    if candidate.error < (best?.error ?? .greatestFiniteMagnitude) {
                        best = candidate
                    }
                    if candidate.error < 3 { break }
                }
                skip += max(4, h / 40)
            }
        }

        guard let match = best, match.error <= 12, match.shift > 0 else {
            return .failed
        }
        let d = min(match.shift, h)
        // 只追加新帧最后 d 行，消除重叠区域
        let startOffset = (h - d) * w * 4
        if startOffset < next.pixels.count {
            canvas.pixels.append(contentsOf: next.pixels[startOffset...])
            canvas.height += d
        }
        previous = next
        previousSignatures = nextSignatures
        return .matched(shift: d, overlap: h - d)
    }

    // MARK: - 行签名

    private static func signatures(of image: RGBAImage, samples: Int, usableFraction: CGFloat) -> [UInt8] {
        let w = image.width
        let h = image.height
        let px = image.pixels
        let usableW = max(4, Int(CGFloat(w) * usableFraction))
        var result = [UInt8]()
        result.reserveCapacity(h * samples * 3)
        var xs = [Int](repeating: 0, count: samples)
        if samples > 1 {
            for j in 0..<samples {
                xs[j] = min(usableW - 1, (j * (usableW - 1)) / (samples - 1))
            }
        }
        for y in 0..<h {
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

    private static func difference(a: [UInt8], b: [UInt8], rows: Int, stride: Int) -> Double {
        guard a.count == b.count, a.count == rows * stride, rows > 0 else { return .greatestFiniteMagnitude }
        let rowStep = max(1, rows / 48)
        var sum = 0
        var count = 0
        var y = 0
        while y < rows {
            let off = y * stride
            for k in 0..<stride {
                sum += abs(Int(a[off + k]) - Int(b[off + k]))
            }
            count += stride
            y += rowStep
        }
        return Double(sum) / Double(max(1, count))
    }

    // MARK: - 对齐搜索

    private struct Match {
        let shift: Int
        let error: Double
    }

    /// 每行能量：行内采样颜色的标准差，用于提高有内容/文字行的权重
    private static func rowEnergies(signatures: [UInt8], h: Int, stride: Int) -> [Double] {
        var energies = [Double](repeating: 0, count: h)
        let channelCount = stride / 3
        for y in 0..<h {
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

    private static func findBestShift(prev: [UInt8],
                                      next: [UInt8],
                                      h: Int,
                                      stride: Int,
                                      minOverlap: Int,
                                      skipTopRows: Int,
                                      expectedShift: Int?) -> Match? {
        let requiredRows = minOverlap
        let maxShift = h - requiredRows - skipTopRows
        guard maxShift >= 1 else { return nil }
        let energies = rowEnergies(signatures: next, h: h, stride: stride)
        let sampleCount = stride / 3

        // 列活跃度：同一屏幕位置在前后帧相比几乎不变的列视为静态（侧边栏 / 行号栏 / 纯色背景列），
        // 不参与匹配，避免固定侧栏把真实位移的误差整体抬高导致对齐全失败。
        var columnWeights = [Double](repeating: 0, count: sampleCount)
        let colRowStep = max(1, h / 80)
        for j in 0..<sampleCount {
            var diffSum = 0.0
            var count = 0
            var y = 0
            while y < h {
                let off = y * stride + j * 3
                diffSum += Double(abs(Int(prev[off]) - Int(next[off])))
                diffSum += Double(abs(Int(prev[off + 1]) - Int(next[off + 1])))
                diffSum += Double(abs(Int(prev[off + 2]) - Int(next[off + 2])))
                count += 3
                y += colRowStep
            }
            let meanDiff = diffSum / Double(max(1, count))
            columnWeights[j] = meanDiff > 0.35 ? 1.0 : 0.0
        }
        let activeColumnsCount = columnWeights.reduce(0, +)
        if activeColumnsCount < Double(sampleCount) * 0.12 {
            columnWeights = [Double](repeating: 1.0, count: sampleCount)
        }
        let activeColumns = max(1.0, columnWeights.reduce(0, +))
        let activeStrideBytes = activeColumns * 3.0

        func error(for d: Int, sampleRows: Int) -> Double? {
            let overlap = h - d
            let compareRows = overlap - skipTopRows
            guard compareRows >= requiredRows, compareRows > 0 else { return nil }
            let coarseCount = min(compareRows, sampleRows)
            let step = max(1, compareRows / coarseCount)
            var weightedSum = 0.0
            var weightSum = 0.0
            var i = skipTopRows
            var checked = 0
            while i < overlap && checked < coarseCount {
                let aOff = (d + i) * stride
                let bOff = i * stride
                var rowSum = 0
                for j in 0..<sampleCount where columnWeights[j] > 0 {
                    let k = j * 3
                    rowSum += abs(Int(prev[aOff + k]) - Int(next[bOff + k]))
                    rowSum += abs(Int(prev[aOff + k + 1]) - Int(next[bOff + k + 1]))
                    rowSum += abs(Int(prev[aOff + k + 2]) - Int(next[bOff + k + 2]))
                }
                let rowErr = Double(rowSum) / activeStrideBytes
                let weight = 1.0 + min(energies[i], 90.0) / 18.0
                weightedSum += rowErr * weight
                weightSum += weight
                i += step
                checked += 1
            }
            return weightSum > 0 ? weightedSum / weightSum : nil
        }

        // 候选位移范围：有预期位移时优先在 ±50%（至少 ±60px）内搜索
        var primaryRange: ClosedRange<Int> = 1...maxShift
        var secondaryRange: ClosedRange<Int>? = nil
        if let exp = expectedShift, exp >= 1 {
            let tolerance = max(60, exp / 2)
            let lo = max(1, exp - tolerance)
            let hi = min(maxShift, exp + tolerance)
            if lo <= hi {
                primaryRange = lo...hi
                if lo > 1 || hi < maxShift {
                    secondaryRange = 1...maxShift
                }
            }
        }

        func search(range: ClosedRange<Int>) -> Match? {
            // 1) 稀疏粗筛，保留 top 8
            var coarse: [Match] = []
            let keep = 8
            for d in range {
                guard let e = error(for: d, sampleRows: 10) else { continue }
                let m = Match(shift: d, error: e)
                if coarse.count < keep {
                    coarse.append(m)
                    coarse.sort { $0.error < $1.error }
                } else if e < (coarse.last?.error ?? .greatestFiniteMagnitude) {
                    coarse[keep - 1] = m
                    coarse.sort { $0.error < $1.error }
                }
            }
            guard !coarse.isEmpty else { return nil }
            // 2) 密集复验
            var best: Match?
            for candidate in coarse {
                guard let e = error(for: candidate.shift, sampleRows: 32) else { continue }
                let refined = Match(shift: candidate.shift, error: e)
                if let current = best {
                    if e < current.error - 0.04 {
                        best = refined
                    } else if abs(e - current.error) <= 0.04 {
                        // 误差接近：有预期位移时优先更接近预期，否则优先更大位移（更紧凑）
                        if let exp = expectedShift, exp >= 1 {
                            if abs(refined.shift - exp) < abs(current.shift - exp) { best = refined }
                        } else if refined.shift > current.shift {
                            best = refined
                        }
                    }
                } else {
                    best = refined
                }
            }
            return best
        }

        let primaryBest = search(range: primaryRange)
        if let p = primaryBest, p.error <= 8 {
            return p
        }
        if let secondary = secondaryRange, let fullBest = search(range: secondary) {
            if let p = primaryBest {
                // 全范围明显更优才采用（避免周期文本锁错位置）
                if fullBest.error < p.error - 2.0 { return fullBest }
                return p
            }
            return fullBest
        }
        return primaryBest
    }
}
