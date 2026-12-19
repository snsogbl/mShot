//
//  AutoRedactService.swift
//  职责：本地自动打码识别（Apple Vision OCR + 正则/自定义关键词）。
//  - 100% 离线：复用系统 Vision 文字识别，按行匹配敏感信息并定位到精确文字区域
//  - 支持：邮箱、手机号、身份证号、银行卡号（连续数字需通过 Luhn 校验）、
//          Token / 密钥、密码 / 凭据赋值、用户自定义关键词
//  - 输出图像像素坐标（左上原点，y 向下）的矩形，调用方生成马赛克标注
//

import CoreGraphics
import Foundation
import Vision

enum AutoRedactCategory: String, CaseIterable, Equatable {
    case email
    case phone
    case token
    case credential
    case idCard
    case bankCard
    case custom

    var displayName: String {
        switch self {
        case .email: return "邮箱"
        case .phone: return "手机号"
        case .token: return "Token / 密钥"
        case .credential: return "密码 / 凭据"
        case .idCard: return "身份证号"
        case .bankCard: return "银行卡号"
        case .custom: return "自定义关键词"
        }
    }
}

struct AutoRedactMatch: Equatable {
    let category: AutoRedactCategory
    let matchedText: String
    /// 图像像素坐标（左上原点，y 向下）
    let rect: CGRect
    /// 跨行匹配时其余行对应的区域
    var additionalRects: [CGRect] = []
}

// MARK: - 纯 Swift 敏感文本匹配器

enum SensitiveTextMatcher {
    private struct Rule {
        let category: AutoRedactCategory
        let regex: NSRegularExpression
        /// 要打码的捕获组（0 = 整个匹配，1 = 只打码值）
        let groupIndex: Int
        var validator: ((String) -> Bool)? = nil
    }

    private static let rules: [Rule] = {
        let defs: [(AutoRedactCategory, String, Int, NSRegularExpression.Options)] = [
            // 邮箱
            (.email, #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, 0, []),

            // 常见 Token / JWT
            (.token, #"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"#, 0, []),
            (.token, #"(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"#, 0, []),
            (.token, #"(?<![A-Za-z0-9_\-])sk-(?:proj-|ant-|or-v1-)?[A-Za-z0-9_\-]{16,}"#, 0, []),
            (.token, #"(?<![A-Za-z0-9_])gh[pousr]_[A-Za-z0-9_]{20,}"#, 0, []),
            (.token, #"github_pat_[A-Za-z0-9_]{20,}"#, 0, []),
            (.token, #"xox[baprs]-[A-Za-z0-9\-]{10,}"#, 0, []),
            (.token, #"(?<![A-Za-z0-9])AKIA[0-9A-Z]{16}"#, 0, []),
            (.token, #"(?<![A-Za-z0-9_\-])AIza[0-9A-Za-z_\-]{35}"#, 0, []),
            (.token, #"Bearer\s+([A-Za-z0-9._~+/=\-]{16,})"#, 1, [.caseInsensitive]),

            // 通用密钥/密码赋值（只打码冒号/等号后的值；允许 4 位以上的短密码，如「密码：10939」）
            (.credential, #"(?:api[_\-]?key|access[_\-]?token|secret[_\-]?key|client[_\-]?secret|auth[_\-]?token|password|passwd|private[_\-]?key|密码|口令|密钥|验证码|校验码)\s*[:=：]\s*["']?([^\s"'，,；;]{4,})"#, 1, [.caseInsensitive]),

            // 中国大陆 18 位身份证号（末位兼容 OCR 可能识别的 X/x/×）
            (.idCard, #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx×](?!\d)"#, 0, []),

            // 分组银行卡号：4-4-4-4 及可选尾数 / 4-6-5 Amex
            (.bankCard, #"(?<!\d)\d{4}(?:[ \-]\d{4}){3}(?:[ \-]\d{1,3})?(?!\d)"#, 0, []),
            (.bankCard, #"(?<!\d)\d{4}[ \-]\d{6}[ \-]\d{5}(?!\d)"#, 0, []),

            // 中国大陆手机号（+86 可选，允许空格/横线分隔）
            (.phone, #"(?<!\d)(?:\+?86[\s\-]?)?1[3-9]\d[\s\-]?\d{4}[\s\-]?\d{4}(?!\d)"#, 0, []),

            // 国际 / 北美电话号码
            (.phone, #"(?<!\d)(?:\+\d{1,3}[\s.\-]?)?\(?\d{3}\)?[\s.\-]\d{3}[\s.\-]\d{4}(?!\d)"#, 0, [])
        ]

        var rules: [Rule] = defs.compactMap { category, pattern, group, options in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
            return Rule(category: category, regex: regex, groupIndex: group)
        }
        // 连续 15–19 位数字只有通过 Luhn 校验才判定为银行卡，避免误伤订单号/时间戳
        if let contiguousCard = try? NSRegularExpression(pattern: #"(?<!\d)\d{15,19}(?!\d)"#) {
            rules.append(Rule(category: .bankCard, regex: contiguousCard, groupIndex: 0, validator: SensitiveTextMatcher.isLuhnValid))
        }
        return rules
    }()

    static func isLuhnValid(_ number: String) -> Bool {
        let digits = number.compactMap { $0.wholeNumberValue }
        guard digits.count >= 12 else { return false }
        var sum = 0
        for (offset, digit) in digits.reversed().enumerated() {
            if offset % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }

    struct Span {
        let category: AutoRedactCategory
        let range: Range<String.Index>
        let text: String
    }

    /// 找出文本行内互不重叠的敏感片段
    static func findSpans(in text: String, customKeywords: [String]) -> [Span] {
        guard !text.isEmpty else { return [] }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var raw: [Span] = []

        for rule in rules {
            for match in rule.regex.matches(in: text, options: [], range: nsRange) {
                let idx = rule.groupIndex < match.numberOfRanges ? rule.groupIndex : 0
                let r = match.range(at: idx)
                guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { continue }
                let snippet = String(text[swiftRange])
                guard !snippet.isEmpty else { continue }
                if let validator = rule.validator, !validator(snippet) { continue }
                raw.append(Span(category: rule.category, range: swiftRange, text: snippet))
            }
        }

        // 自定义关键词（不区分大小写，允许重叠后统一去重）
        for keyword in customKeywords {
            guard !keyword.isEmpty else { continue }
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: keyword, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                let snippet = String(text[range])
                if !snippet.isEmpty {
                    raw.append(Span(category: .custom, range: range, text: snippet))
                }
                guard range.upperBound > searchStart else { break }
                searchStart = range.upperBound
            }
        }

        // 重叠去重：起始靠前优先，起始相同则更长的优先
        let sorted = raw.sorted { a, b in
            if a.range.lowerBound != b.range.lowerBound {
                return a.range.lowerBound < b.range.lowerBound
            }
            return text.distance(from: a.range.lowerBound, to: a.range.upperBound)
                > text.distance(from: b.range.lowerBound, to: b.range.upperBound)
        }
        var accepted: [Span] = []
        for candidate in sorted {
            let overlaps = accepted.contains { existing in
                candidate.range.lowerBound < existing.range.upperBound
                    && existing.range.lowerBound < candidate.range.upperBound
            }
            if !overlaps { accepted.append(candidate) }
        }
        return accepted
    }
}

// MARK: - 自动打码服务

/// 自动打码后台 OCR 的取消令牌。
/// 注意：不要调用 VNRequest.cancel() —— 在当前系统上会破坏共享的 TextRecognition 状态，
/// 导致后续文字识别/Vision 请求长时间卡住或失败；这里只标记结果作废，让请求自然结束。
final class AutoRedactCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

enum AutoRedactService {
    /// 首次调用 Vision 需要编译本地模型，给足冷启动时间，但避免界面无限转圈
    private static let detectionTimeout: TimeInterval = 15

    private final class ResumeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[AutoRedactMatch]?, Never>?

        init(_ continuation: CheckedContinuation<[AutoRedactMatch]?, Never>) {
            self.continuation = continuation
        }

        func finish(_ result: [AutoRedactMatch]?) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(returning: result)
        }
    }

    /// 在后台用统一 OCR 引擎识别图像中的敏感区域，返回图像像素坐标（左上原点）。
    /// 与文字识别共用串行闸门与缓存，避免并发争抢 Vision 状态；超时或失败返回 nil。
    static func detectSensitiveRegions(in cgImage: CGImage,
                                       imageScale: CGFloat,
                                       customKeywords: [String],
                                       cancellation: AutoRedactCancellationToken? = nil) async -> [AutoRedactMatch]? {
        await withCheckedContinuation { continuation in
            let gate = ResumeGate(continuation)
            Task.detached(priority: .utility) {
                if cancellation?.isCancelled == true {
                    gate.finish([])
                    return
                }
                let lines: [OCRRecognizedLine]
                do {
                    lines = try await OCRTextEngine.recognizeLines(
                        in: cgImage,
                        priority: .background,
                        isCancelled: { cancellation?.isCancelled == true }
                    )
                } catch {
                    NSLog("[Screenshot] AutoRedact OCR failed: \(error.localizedDescription)")
                    gate.finish(nil)
                    return
                }
                if cancellation?.isCancelled == true {
                    gate.finish([])
                    return
                }
                let result = buildMatches(
                    from: lines,
                    imageWidth: cgImage.width,
                    imageHeight: cgImage.height,
                    imageScale: max(imageScale, 0.5),
                    customKeywords: customKeywords,
                    cancellation: cancellation
                )
                gate.finish(result)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + detectionTimeout) {
                gate.finish(nil)
            }
        }
    }

    private static func buildMatches(from lines: [OCRRecognizedLine],
                                     imageWidth: Int,
                                     imageHeight: Int,
                                     imageScale: CGFloat,
                                     customKeywords: [String],
                                     cancellation: AutoRedactCancellationToken?) -> [AutoRedactMatch] {
        if cancellation?.isCancelled == true { return [] }
        let imageW = CGFloat(imageWidth)
        let imageH = CGFloat(imageHeight)
        let imageRect = CGRect(x: 0, y: 0, width: imageW, height: imageH)
        let padX = max(2.0, 4.0 * imageScale)
        let padY = max(1.5, 2.6 * imageScale)

        // Vision 归一化坐标原点在左下角：midY 越大越靠上，按阅读顺序从上到下、从左到右排列
        let allLines: [OCRRecognizedLine] = lines.sorted { a, b in
            if a.box.midY != b.box.midY { return a.box.midY > b.box.midY }
            return a.box.minX < b.box.minX
        }

        // 过滤编辑器左侧独立行号（如 "6"、"14"），避免干扰跨行号码拼接
        let lines = allLines.filter { line in
            let compact = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isDigitsOnly = !compact.isEmpty && compact.count <= 3 && compact.allSatisfy { $0.isNumber }
            let isLeftGutter = line.box.minX < 0.12 && line.box.width < 0.06
            return !(isDigitsOnly && isLeftGutter)
        }

        // 把同一视觉行上的多段 OCR 结果合并成逻辑行
        struct OCRRow {
            let items: [OCRRecognizedLine]
            let offsets: [Int]   // 每段在 text 中的 UTF-16 起始位置
            let text: String
            let midY: CGFloat
        }

        func makeRow(_ items: [OCRRecognizedLine]) -> OCRRow {
            let ordered = items.sorted { $0.box.minX < $1.box.minX }
            var text = ""
            var offsets: [Int] = []
            var prevMaxX: CGFloat?
            for item in ordered {
                if let prev = prevMaxX, item.box.minX - prev > 0.03 {
                    text += " "
                }
                offsets.append(text.utf16.count)
                text += item.text
                prevMaxX = max(prevMaxX ?? -.greatestFiniteMagnitude, item.box.maxX)
            }
            return OCRRow(items: ordered, offsets: offsets, text: text, midY: ordered.first?.box.midY ?? 0)
        }

        var rows: [OCRRow] = []
        for line in lines {
            if let last = rows.last, abs(last.midY - line.box.midY) <= 0.012 {
                rows[rows.count - 1] = makeRow(last.items + [line])
            } else {
                rows.append(makeRow([line]))
            }
        }

        func pixelRect(for range: Range<String.Index>, in line: OCRRecognizedLine) -> CGRect? {
            let boxNorm: CGRect
            if let subBox = try? line.candidate.boundingBox(for: range) {
                boxNorm = subBox.boundingBox
            } else {
                boxNorm = line.box
            }
            let rawRect = CGRect(
                x: boxNorm.minX * imageW,
                y: (1.0 - boxNorm.maxY) * imageH,
                width: boxNorm.width * imageW,
                height: boxNorm.height * imageH
            )
            let padded = rawRect
                .insetBy(dx: -padX, dy: -padY)
                .intersection(imageRect)
            guard !padded.isNull, padded.width >= 2, padded.height >= 2 else { return nil }
            return padded
        }

        // 逻辑行内 UTF-16 范围 → 对应的图像像素矩形（可能跨多段 OCR 结果）
        func rowPixelRects(for range: NSRange, in row: OCRRow) -> [CGRect] {
            let rStart = range.location
            let rEnd = range.location + range.length
            var rects: [CGRect] = []
            for (idx, item) in row.items.enumerated() {
                let pStart = row.offsets[idx]
                let pEnd = pStart + item.text.utf16.count
                let s = max(rStart, pStart)
                let e = min(rEnd, pEnd)
                guard e > s else { continue }
                let local = NSRange(location: s - pStart, length: e - s)
                guard let swiftRange = Range(local, in: item.text),
                      let rect = pixelRect(for: swiftRange, in: item) else { continue }
                rects.append(rect)
            }
            return rects
        }

        var results: [AutoRedactMatch] = []

        // 1) 单行匹配
        for row in rows {
            for span in SensitiveTextMatcher.findSpans(in: row.text, customKeywords: customKeywords) {
                let ns = NSRange(span.range, in: row.text)
                let rects = rowPixelRects(for: ns, in: row)
                guard let first = rects.first else { continue }
                results.append(AutoRedactMatch(
                    category: span.category,
                    matchedText: span.text,
                    rect: first,
                    additionalRects: Array(rects.dropFirst())
                ))
            }
        }

        // 2) 跨行匹配：长号码（身份证/银行卡/手机号等）可能在行尾被自动换行拆开
        if rows.count >= 2 {
            for idx in 0..<(rows.count - 1) {
                let upper = rows[idx]
                let lower = rows[idx + 1]
                let joined = upper.text + lower.text
                let boundary = upper.text.utf16.count
                for span in SensitiveTextMatcher.findSpans(in: joined, customKeywords: customKeywords) {
                    let spanNS = NSRange(span.range, in: joined)
                    let start = spanNS.location
                    let end = spanNS.location + spanNS.length
                    // 只处理真正跨越两行的匹配，单行内的已在上一步处理
                    guard start < boundary, end > boundary else { continue }

                    var rects: [CGRect] = []
                    let upperEnd = min(end, boundary)
                    if upperEnd > start {
                        rects.append(contentsOf: rowPixelRects(
                            for: NSRange(location: start, length: upperEnd - start),
                            in: upper
                        ))
                    }
                    let lowerStart = max(start, boundary) - boundary
                    let lowerEnd = end - boundary
                    if lowerEnd > lowerStart {
                        rects.append(contentsOf: rowPixelRects(
                            for: NSRange(location: lowerStart, length: lowerEnd - lowerStart),
                            in: lower
                        ))
                    }
                    guard let first = rects.first else { continue }
                    results.append(AutoRedactMatch(
                        category: span.category,
                        matchedText: span.text,
                        rect: first,
                        additionalRects: Array(rects.dropFirst())
                    ))
                }
            }
        }
        return results
    }

    /// 把识别结果转换为自动打码马赛克标注（跳过已被现有马赛克覆盖 ≥75% 的区域）
    static func makeMosaicAnnotations(matches: [AutoRedactMatch],
                                      existingMosaicRects: [CGRect] = [],
                                      blockSize: CGFloat,
                                      brushWidth: CGFloat = 24) -> [Annotation] {
        var result: [Annotation] = []
        var addedRects: [CGRect] = []
        for match in matches {
            for r in [match.rect] + match.additionalRects {
                let covered = (existingMosaicRects + addedRects).contains { existing in
                    let inter = existing.intersection(r)
                    guard !inter.isNull else { return false }
                    let ratio = (inter.width * inter.height) / max(1.0, r.width * r.height)
                    return ratio >= 0.75
                }
                if covered { continue }
                var ann = Annotation(kind: .mosaic)
                ann.rect = r
                ann.blockSize = max(2, blockSize)
                ann.lineWidth = max(4, brushWidth)
                result.append(ann)
                addedRects.append(r)
            }
        }
        return result
    }

    /// 直接生成打码后的图片（用于不进入编辑器的复制/保存/钉图链路）
    static func renderRedacted(image: CGImage,
                               imageScale: CGFloat,
                               matches: [AutoRedactMatch],
                               blockSize: CGFloat) -> CGImage {
        let mosaics = makeMosaicAnnotations(matches: matches, blockSize: blockSize)
        guard !mosaics.isEmpty else { return image }
        return ImageExporter.renderAnnotated(base: image, imageScale: imageScale, annotations: mosaics)
    }
}
