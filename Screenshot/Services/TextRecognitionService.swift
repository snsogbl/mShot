//
//  TextRecognitionService.swift
//  职责：截图文字提取（OCR）。
//  - 使用系统 Vision 框架 VNRecognizeTextRequest（零第三方依赖，完全本地离线）
//  - 支持中英文混合识别，按从上到下、从左到右顺序输出文本
//  - OCRResultPanelController / TextResultView：悬浮结果面板，文本可选中，支持一键复制全部
//

import AppKit
import Combine
import CoreGraphics
import SwiftUI
import Vision
import VisionKit

/// 供 ImageAnalysisOverlayView 使用：contentsRect 必须是"unit 坐标空间"(0...1) 中图片占视图的比例，
/// 当 overlay 视图恰好覆盖整张图片时返回 [0,0,1,1]；返回像素尺寸会导致识别覆盖层完全不显示。
@MainActor
final class ContentsRectOverlayDelegate: NSObject, ImageAnalysisOverlayViewDelegate {
    var contentsRect: CGRect

    init(contentsRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
        self.contentsRect = contentsRect
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        contentsRect
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView,
                     shouldBeginAt point: CGPoint,
                     forAnalysisType analysisType: ImageAnalysisOverlayView.InteractionTypes) -> Bool {
        overlayView.hasInteractiveItem(at: point) || overlayView.hasActiveTextSelection
    }
}

// MARK: - 统一 OCR 调度（文字识别 / 自动打码共用同一条 Vision 串行管线）

enum OCRTaskPriority {
    case background
    case interactive
}

/// 异步互斥闸门：保证同一时刻只有一个 Vision OCR 相关任务运行；
/// 交互式（用户点「提取文字」）优先于后台（自动打码）。
final class OCRGate: @unchecked Sendable {
    static let shared = OCRGate()

    private struct Waiter {
        let priority: OCRTaskPriority
        let continuation: CheckedContinuation<Void, Never>
    }

    private let lock = NSLock()
    private var busy = false
    private var waiters: [Waiter] = []

    private init() {}

    func acquire(priority: OCRTaskPriority) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !busy {
                busy = true
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(Waiter(priority: priority, continuation: continuation))
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
            return
        }
        // 优先唤醒交互式任务（同优先级保持先来先服务）；busy 保持为 true 直接移交给下一个
        var bestIndex = 0
        for i in 1..<waiters.count {
            let a = waiters[i].priority
            let b = waiters[bestIndex].priority
            if a == .interactive && b == .background { bestIndex = i }
        }
        let next = waiters.remove(at: bestIndex)
        lock.unlock()
        next.continuation.resume()
    }
}

/// Vision OCR 识别出的一行文字（保留 VNRecognizedText 以支持按子范围求精确矩形）
struct OCRRecognizedLine {
    let candidate: VNRecognizedText
    let box: CGRect
    let text: String
}

/// 统一 OCR 引擎：文字识别与自动打码共用同一套配置、串行闸门与最近一次结果缓存。
/// - 同一张图刚自动打码完再点「提取文字」直接命中缓存，不会重复跑 Vision
/// - 所有请求串行执行，避免与 VisionKit ImageAnalyzer / 文字识别并发争抢同一 Vision 状态
enum OCRTextEngine {
    private static let cacheLock = NSLock()
    private static var cachedImage: CGImage?
    private static var cachedLines: [OCRRecognizedLine]?

    private static func cachedResult(for image: CGImage) -> [OCRRecognizedLine]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cachedImage, cachedImage === image, let cachedLines {
            return cachedLines
        }
        return nil
    }

    private static func store(_ lines: [OCRRecognizedLine], for image: CGImage) {
        cacheLock.lock()
        cachedImage = image
        cachedLines = lines
        cacheLock.unlock()
    }

    static func recognizeLines(in image: CGImage,
                               priority: OCRTaskPriority,
                               isCancelled: (@Sendable () -> Bool)? = nil) async throws -> [OCRRecognizedLine] {
        if isCancelled?() == true { return [] }
        if let cached = cachedResult(for: image) { return cached }

        let task = Task.detached(priority: priority == .interactive ? .userInitiated : .utility) { () -> Result<[OCRRecognizedLine], Error> in
            await OCRGate.shared.acquire(priority: priority)
            defer { OCRGate.shared.release() }

            if isCancelled?() == true { return .success([]) }
            if let cached = cachedResult(for: image) { return .success(cached) }

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            // 不启用 automaticallyDetectsLanguage：避免与 VisionKit 实时文字识别使用不同模型变体、
            // 在 ANE 上反复编译/切换模型导致识别长时间卡住
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
                let lines: [OCRRecognizedLine] = (request.results ?? []).compactMap { obs in
                    guard let candidate = obs.topCandidates(1).first else { return nil }
                    let text = candidate.string
                    guard !text.isEmpty else { return nil }
                    return OCRRecognizedLine(candidate: candidate, box: obs.boundingBox, text: text)
                }
                store(lines, for: image)
                return .success(lines)
            } catch {
                return .failure(error)
            }
        }
        switch await task.value {
        case .success(let lines): return lines
        case .failure(let error): throw error
        }
    }
}

enum OCRTimeoutError: LocalizedError, Equatable {
    case timedOut

    var errorDescription: String? {
        switch self {
        case .timedOut: return "文字识别超时，请重试"
        }
    }
}

private final class OCRTimeoutGate<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<T, Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: result)
    }
}

/// 给 OCR 调用加超时保护，避免底层识别请求异常时界面一直停留在“识别中”
func withOCRTimeout<T>(_ seconds: TimeInterval,
                       _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let gate = OCRTimeoutGate<T>(continuation)
        Task {
            do {
                let value = try await operation()
                gate.finish(.success(value))
            } catch {
                gate.finish(.failure(error))
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
            gate.finish(.failure(OCRTimeoutError.timedOut))
        }
    }
}

@MainActor
final class TextRecognitionService {
    static let shared = TextRecognitionService()

    private init() {}

    /// 识别 CGImage 中的文字（async，后台线程执行 Vision 请求）
    func recognizeText(in image: CGImage) async throws -> String {
        let lines = try await withOCRTimeout(12.0) {
            try await OCRTextEngine.recognizeLines(in: image, priority: .interactive)
        }
        var items: [(box: CGRect, text: String)] = []
        items.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            items.append((line.box, trimmed))
        }
        // Vision 归一化坐标原点在左下角：midY 越大越靠上
        items.sort { a, b in
            if abs(a.box.midY - b.box.midY) > 0.012 {
                return a.box.midY > b.box.midY
            }
            return a.box.minX < b.box.minX
        }
        return items.map { $0.text }.joined(separator: "\n")
    }
}

@MainActor
final class OCRResultModel: ObservableObject {
    @Published var isLoading: Bool = true
    @Published var text: String = ""
    @Published var errorMessage: String?
}

@MainActor
final class OCRResultPanelController {
    static let shared = OCRResultPanelController()

    private var panel: NSPanel?
    private var model: OCRResultModel?

    private init() {}

    /// 对指定图片执行 OCR 并弹出结果面板（面板层级高于截图遮罩，可正常交互）
    func extractText(from image: CGImage) {
        let model = OCRResultModel()
        self.model = model
        presentPanel(model: model)
        Task { @MainActor [weak self, weak model] in
            do {
                let text = try await TextRecognitionService.shared.recognizeText(in: image)
                guard let model else { return }
                model.text = text
                model.isLoading = false
            } catch {
                guard let model else { return }
                model.errorMessage = "识别失败：\(error.localizedDescription)"
                model.isLoading = false
            }
            _ = self
        }
    }

    private func presentPanel(model: OCRResultModel) {
        let root = OCRResultView(model: model,
                                 onCopy: { [weak model] in
                                     guard let model, !model.text.isEmpty else { return }
                                     let pb = NSPasteboard.general
                                     pb.clearContents()
                                     pb.setString(model.text, forType: .string)
                                     ToastPresenter.shared.show("已复制提取的文字（\(model.text.count) 字）")
                                 },
                                 onClose: { [weak self] in
                                     self?.dismiss()
                                 })
        let hosting = NSHostingView(rootView: root)
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize

        let p: NSPanel
        if let existing = panel {
            p = existing
        } else {
            p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: max(size.width, 480), height: max(size.height, 300)),
                        styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
            p.title = "提取文字"
            p.isReleasedWhenClosed = false
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.becomesKeyOnlyIfNeeded = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
            p.isOpaque = false
            p.backgroundColor = .clear
            panel = p
        }
        p.contentView = hosting
        p.setContentSize(CGSize(width: max(size.width, 480), height: max(size.height, 300)))
        let screen = ScreenGeometry.screen(containing: NSEvent.mouseLocation)
            ?? NSScreen.main ?? NSScreen.screens.first
        if let screen {
            let visible = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: visible.midX - p.frame.width / 2,
                                     y: visible.midY - p.frame.height / 2))
        }
        AppActivation.bringToFront()
        p.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel = nil
        model = nil
    }
}

private struct OCRResultView: View {
    @ObservedObject var model: OCRResultModel
    let onCopy: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "text.viewfinder")
                    .foregroundStyle(Color.accentColor)
                Text("提取文字")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if !model.isLoading, model.errorMessage == nil {
                    Text("\(model.text.count) 字")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if model.isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在识别文字…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else if let error = model.errorMessage {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
            } else if model.text.isEmpty {
                Text("未识别到文字")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 140, alignment: .center)
            } else {
                ScrollView {
                    Text(model.text)
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(minHeight: 180, idealHeight: 220, maxHeight: 320)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            }

            HStack {
                Text("可选中部分文字，或点击复制全部")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onCopy()
                } label: {
                    Label("复制全部", systemImage: "doc.on.doc")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.isLoading || model.text.isEmpty)

                Button {
                    onClose()
                } label: {
                    Text("关闭")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 480)
        .background(GlassBarBackground(cornerRadius: 14))
    }
}
