//
//  RecordingEditorView.swift
//  职责：录制完成后的编辑器界面（SwiftUI）与预览播放器（AVPlayerLayer + 透明效果叠加层）。
//  - 左侧：视频预览（实时叠加键盘/鼠标效果）+ 播放控制 + 时间轴（裁剪区间、事件标记）
//  - 右侧：导出格式（GIF 默认 / MP4）、分辨率、帧率、裁剪、可视化效果调整、导出进度
//

import AppKit
import AVFoundation
import Combine
import QuartzCore
import SwiftUI

enum ExportScalePreset: String, CaseIterable, Identifiable {
    case fit720
    case full
    case threeQuarter
    case half

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fit720: return "自适应（宽 ≤ 720px）"
        case .full: return "100% 原始尺寸"
        case .threeQuarter: return "75%"
        case .half: return "50%"
        }
    }

    func scale(fullWidth: CGFloat) -> Double {
        switch self {
        case .fit720: return min(1.0, 720.0 / max(fullWidth, 1))
        case .full: return 1.0
        case .threeQuarter: return 0.75
        case .half: return 0.5
        }
    }
}

struct EditorClickCue: Identifiable, Equatable {
    let id: Int          // pointerEvents 中第几次按下事件
    let time: Double
    let capturePoint: CGPoint
}

enum ZoomCueSelection: Equatable {
    case click(Int)
    case region(UUID)
}

@MainActor
final class RecordingEditorModel: ObservableObject {
    let intermediateURL: URL
    let timeline: RecordingTimeline
    let player: AVPlayer
    private let playerItem: AVPlayerItem
    let timelineClickCues: [EditorClickCue]

    @Published var exportFormat: RecordingExportFormat
    @Published var overlaySettings: RecordingOverlaySettings {
        didSet { rebuildCameraPlan() }
    }
    @Published var zoomEdits: RecordingZoomEdits = .empty {
        didSet { rebuildCameraPlan() }
    }
    @Published private(set) var cameraPlan: RecordingCameraPlan
    @Published var selectedZoomCue: ZoomCueSelection? = nil
    @Published var isPickingRegion: Bool = false
    @Published var pickInitialRect: CGRect? = nil
    private var editingRegionID: UUID? = nil
    @Published var scalePreset: ExportScalePreset
    @Published var fps: Int
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double
    @Published var currentTime: Double = 0
    @Published var isPlaying: Bool = false
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0
    @Published var exportedURL: URL?
    @Published var errorMessage: String?
    /// 首帧封面图：AVPlayer 初次加载完成前/停留在 0 秒时显示，避免预览第一帧黑屏
    @Published var posterImage: CGImage?

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var cancelToken: ExportCancelToken?

    init(intermediateURL: URL, timeline: RecordingTimeline) {
        self.intermediateURL = intermediateURL
        self.timeline = timeline
        let item = AVPlayerItem(url: intermediateURL)
        self.playerItem = item
        self.player = AVPlayer(playerItem: item)
        self.player.actionAtItemEnd = .pause
        let settings = AppSettings.shared
        let initialOverlay = settings.recordingOverlaySettings
        self.exportFormat = settings.recordingDefaultFormat
        self.overlaySettings = initialOverlay
        // 预计算可放大的点击（按下事件落在录制区域内）
        var cues: [EditorClickCue] = []
        let capW = max(1, timeline.regionCG.width * timeline.pointScale)
        let capH = max(1, timeline.regionCG.height * timeline.pointScale)
        var downIndex = 0
        for action in timeline.pointerEvents where action.phase == .down {
            let currentIndex = downIndex
            downIndex += 1
            let point = timeline.localPixelPoint(fromCG: action.location)
            if point.x >= 0, point.x <= capW, point.y >= 0, point.y <= capH {
                cues.append(EditorClickCue(id: currentIndex, time: action.time, capturePoint: point))
            }
        }
        self.timelineClickCues = cues
        self.cameraPlan = RecordingCameraPlan.build(timeline: timeline, settings: initialOverlay, zoomEdits: .empty)
        let fullWidth = timeline.regionCG.width * timeline.pointScale
        if settings.recordingDefaultFormat == .gif {
            self.scalePreset = .fit720
            self.fps = 15
        } else {
            self.scalePreset = fullWidth <= 1920 ? .full : .fit720
            self.fps = 30
        }
        self.trimEnd = max(0.1, timeline.duration)
        // 主线程预热按键显示名（后台导出线程不再触碰 TIS 输入源接口）
        Hotkey.prewarmKeyNames(timeline.keyEvents.map { $0.keyCode })

        let interval = CMTime(value: 1, timescale: 30)
        self.timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite {
                    self.currentTime = max(0, min(sec, self.timeline.duration))
                }
                if self.isPlaying, self.currentTime >= self.trimEnd - 0.03 {
                    self.player.pause()
                    self.isPlaying = false
                }
            }
        }
        self.endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                                  object: item,
                                                                  queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = false
                self.currentTime = self.timeline.duration
            }
        }
        // 生成首帧封面（同时用于预热播放器首帧解码）
        Task { @MainActor [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: intermediateURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            if let result = try? await generator.image(at: .zero) {
                self.posterImage = result.image
            }
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    var fullCaptureWidth: CGFloat {
        max(1, timeline.regionCG.width * timeline.pointScale)
    }

    var fullCaptureHeight: CGFloat {
        max(1, timeline.regionCG.height * timeline.pointScale)
    }

    var outputSize: (width: Int, height: Int) {
        RecordingExporter.outputSize(regionCG: timeline.regionCG,
                                     pointScale: timeline.pointScale,
                                     scale: scalePreset.scale(fullWidth: fullCaptureWidth))
    }

    var estimatedSizeText: String {
        let size = outputSize
        let duration = max(0.05, trimEnd - trimStart)
        if exportFormat == .mp4 {
            let bitrate = max(1_500_000, Int(Double(size.width * size.height * fps) * 0.12))
            let audioBitrate = timeline.hasAudio ? 128_000 : 0
            let bytes = Double(bitrate + audioBitrate) / 8.0 * duration
            return String(format: "≈ %.1f MB", bytes / 1_048_576.0)
        } else {
            // GIF 体积与画面内容强相关，给一个经验区间
            let pixels = Double(size.width * size.height)
            let rough = pixels * Double(fps) * duration * 0.06
            return String(format: "≈ %.1f–%.1f MB（取决于画面变化）", rough / 1_048_576.0 * 0.5, rough / 1_048_576.0 * 1.6)
        }
    }

    func setFormat(_ format: RecordingExportFormat) {
        guard format != exportFormat else { return }
        exportFormat = format
        fps = RecordingExporter.defaultFPS(for: format)
        if format == .gif {
            if scalePreset == .full && fullCaptureWidth > 960 { scalePreset = .fit720 }
            // 开启镜头放大时 GIF 使用 25fps（GIF 延时 4cs 精确帧率），减少缩放/平移的逐帧顿挫
            if overlaySettings.showClickZoom || !zoomEdits.customRegions.isEmpty { fps = 25 }
        }
    }

    private func rebuildCameraPlan() {
        cameraPlan = RecordingCameraPlan.build(timeline: timeline, settings: overlaySettings, zoomEdits: zoomEdits)
    }

    private func pausePlaybackIfNeeded() {
        if isPlaying {
            player.pause()
            isPlaying = false
        }
    }

    // MARK: - 逐点击镜头设置

    func clickOverride(_ index: Int) -> ClickZoomOverride? {
        zoomEdits.clickOverrides.first { $0.clickIndex == index }
    }

    func clickIsEnabled(_ index: Int) -> Bool {
        clickOverride(index)?.isEnabled ?? true
    }

    func clickEffectiveScale(_ index: Int) -> Double {
        clickOverride(index)?.scale ?? overlaySettings.clickZoomScale
    }

    func clickEffectiveHold(_ index: Int) -> Double {
        clickOverride(index)?.hold ?? overlaySettings.clickZoomHold
    }

    func clickHasCustomSettings(_ index: Int) -> Bool {
        guard let o = clickOverride(index) else { return false }
        return o.scale != nil || o.hold != nil
    }

    private func mutateClickOverride(_ index: Int, _ body: (inout ClickZoomOverride) -> Void) {
        var overrides = zoomEdits.clickOverrides
        var o = overrides.first(where: { $0.clickIndex == index }) ?? ClickZoomOverride(clickIndex: index)
        body(&o)
        if o.isEnabled && o.scale == nil && o.hold == nil {
            overrides.removeAll { $0.clickIndex == index }
        } else if let i = overrides.firstIndex(where: { $0.clickIndex == index }) {
            overrides[i] = o
        } else {
            overrides.append(o)
        }
        zoomEdits.clickOverrides = overrides
    }

    func setClickEnabled(_ index: Int, _ enabled: Bool) {
        mutateClickOverride(index) { $0.isEnabled = enabled }
    }

    func setClickScale(_ index: Int, _ scale: Double) {
        mutateClickOverride(index) { $0.scale = min(max(scale, 1.2), 2.5) }
    }

    func setClickHold(_ index: Int, _ hold: Double) {
        mutateClickOverride(index) { $0.hold = min(max(hold, 0.4), 3.0) }
    }

    func resetClickCustom(_ index: Int) {
        var overrides = zoomEdits.clickOverrides
        guard let i = overrides.firstIndex(where: { $0.clickIndex == index }) else { return }
        if overrides[i].isEnabled {
            overrides.remove(at: i)
        } else {
            overrides[i].scale = nil
            overrides[i].hold = nil
        }
        zoomEdits.clickOverrides = overrides
    }

    func isClickSuppressed(_ cue: EditorClickCue) -> Bool {
        guard overlaySettings.showClickZoom, clickIsEnabled(cue.id) else { return false }
        return zoomEdits.customRegions.contains {
            $0.isEnabled && cue.time >= $0.startTime - 0.001 && cue.time < $0.endTime - 0.001
        }
    }

    // MARK: - 自定义区域放大

    func customRegion(id: UUID) -> CustomZoomRegion? {
        zoomEdits.customRegions.first { $0.id == id }
    }

    func autoScaleForNormalizedRect(_ rect: CGRect) -> Double {
        let rectW = max(1, rect.width * fullCaptureWidth)
        let rectH = max(1, rect.height * fullCaptureHeight)
        let fit = min(Double(fullCaptureWidth) / (Double(rectW) * 1.15),
                      Double(fullCaptureHeight) / (Double(rectH) * 1.15))
        return min(2.5, max(1.2, fit))
    }

    private func otherRegions(than id: UUID) -> [CustomZoomRegion] {
        zoomEdits.customRegions.filter { $0.id != id }.sorted { $0.startTime < $1.startTime }
    }

    func maxCustomRegionDuration(id: UUID) -> Double {
        guard let r = customRegion(id: id) else { return 2.0 }
        let nextStart = otherRegions(than: id).first { $0.startTime > r.startTime }?.startTime ?? timeline.duration
        return max(0.3, min(timeline.duration, nextStart) - r.startTime)
    }

    func beginRegionPicking(existingID: UUID? = nil) {
        if isExporting { return }
        if let id = existingID, let r = customRegion(id: id) {
            pausePlaybackIfNeeded()
            selectedZoomCue = .region(id)
            editingRegionID = id
            pickInitialRect = r.rect
            isPickingRegion = true
            return
        }
        pausePlaybackIfNeeded()
        let total = timeline.duration
        guard total > 0.4 else {
            ToastPresenter.shared.show("录制时长太短，无法添加区域放大", duration: 2.2)
            return
        }
        let start = min(max(0, currentTime), max(0, total - 0.3))
        // 若当前时间已落在已有区域放大片段内，直接选中已有片段，避免时间重叠
        if let containing = zoomEdits.customRegions.first(where: { start >= $0.startTime - 0.05 && start < $0.endTime }) {
            selectedZoomCue = .region(containing.id)
            seek(to: containing.startTime + min(0.55, containing.duration * 0.5))
            ToastPresenter.shared.show("该时间点已有区域放大，已选中该片段，可拖动调整时间", duration: 2.4)
            return
        }
        editingRegionID = nil
        pickInitialRect = nil
        selectedZoomCue = nil
        isPickingRegion = true
    }

    func cancelRegionPicking() {
        isPickingRegion = false
        pickInitialRect = nil
        editingRegionID = nil
    }

    func finishRegionPicking(normalizedRect rect: CGRect) {
        guard isPickingRegion else { return }
        defer {
            isPickingRegion = false
            pickInitialRect = nil
            editingRegionID = nil
        }
        if exportFormat == .gif, fps < 25 { fps = 25 }
        if let existingID = editingRegionID,
           let idx = zoomEdits.customRegions.firstIndex(where: { $0.id == existingID }) {
            var updated = zoomEdits.customRegions
            updated[idx].rect = rect
            updated[idx].scale = autoScaleForNormalizedRect(rect)
            zoomEdits.customRegions = updated
            selectedZoomCue = .region(existingID)
            let r = updated[idx]
            seek(to: r.startTime + min(0.55, r.duration * 0.5))
            return
        }
        // 新建：默认持续 2 秒，若与后续区域冲突则截短，不足则提示
        let total = timeline.duration
        let others = zoomEdits.customRegions.sorted { $0.startTime < $1.startTime }
        var start = min(max(0, currentTime), max(0, total - 0.3))
        if let containing = others.first(where: { start >= $0.startTime - 0.05 && start < $0.endTime }) {
            start = containing.endTime
        }
        guard start < total - 0.3 else {
            ToastPresenter.shared.show("当前位置无法添加区域放大，请把播放头移到更早的位置", duration: 2.4)
            return
        }
        var duration = min(2.0, total - start)
        if let next = others.first(where: { $0.startTime > start }) {
            duration = min(duration, next.startTime - start)
        }
        guard duration >= 0.35 else {
            ToastPresenter.shared.show("距离下一个区域放大太近，请换个时间点", duration: 2.4)
            return
        }
        let scale = autoScaleForNormalizedRect(rect)
        let region = CustomZoomRegion(startTime: start, duration: duration, rect: rect, scale: scale, isEnabled: true)
        var regions = zoomEdits.customRegions
        regions.append(region)
        regions.sort { $0.startTime < $1.startTime }
        zoomEdits.customRegions = regions
        selectedZoomCue = .region(region.id)
        seek(to: region.startTime + min(0.55, region.duration * 0.5))
    }

    func moveCustomRegion(id: UUID, start: Double) {
        guard let idx = zoomEdits.customRegions.firstIndex(where: { $0.id == id }) else { return }
        let r = zoomEdits.customRegions[idx]
        let others = otherRegions(than: id)
        let prevEnd = others.filter { $0.startTime < r.startTime - 0.001 }.map { $0.endTime }.max() ?? 0
        let nextStart = others.filter { $0.startTime > r.startTime + 0.001 }.map { $0.startTime }.min() ?? timeline.duration
        let maxStart = max(prevEnd, nextStart - r.duration)
        var regions = zoomEdits.customRegions
        regions[idx].startTime = min(max(prevEnd, start), maxStart)
        zoomEdits.customRegions = regions
    }

    /// 设定区域放大片段的起止时间（输入时间轴上的左右边缘拖拽 / 时长滑杆），自动夹紧到相邻片段之间
    func setCustomRegionRange(id: UUID, start: Double, end: Double) {
        guard let idx = zoomEdits.customRegions.firstIndex(where: { $0.id == id }) else { return }
        let r = zoomEdits.customRegions[idx]
        let others = otherRegions(than: id)
        let prevEnd = others.filter { $0.startTime < r.startTime - 0.001 }.map { $0.endTime }.max() ?? 0
        let nextStart = others.filter { $0.startTime > r.startTime + 0.001 }.map { $0.startTime }.min() ?? timeline.duration
        let minStart = max(0, prevEnd)
        let maxEnd = max(minStart + 0.3, min(timeline.duration, nextStart))
        var newStart = min(max(minStart, start), maxEnd - 0.3)
        var newEnd = min(max(newStart + 0.3, end), maxEnd)
        if newEnd - newStart < 0.3 {
            newEnd = min(maxEnd, newStart + 0.3)
            newStart = max(minStart, newEnd - 0.3)
        }
        var regions = zoomEdits.customRegions
        regions[idx].startTime = newStart
        regions[idx].duration = newEnd - newStart
        zoomEdits.customRegions = regions
    }

    func setCustomRegionDuration(id: UUID, duration: Double) {
        guard let r = customRegion(id: id) else { return }
        setCustomRegionRange(id: id, start: r.startTime, end: r.startTime + max(0.3, duration))
    }

    func setCustomRegionScale(id: UUID, _ scale: Double) {
        guard let idx = zoomEdits.customRegions.firstIndex(where: { $0.id == id }) else { return }
        var regions = zoomEdits.customRegions
        regions[idx].scale = min(max(scale, 1.0), 3.0)
        zoomEdits.customRegions = regions
    }

    func setCustomRegionEnabled(id: UUID, _ enabled: Bool) {
        guard let idx = zoomEdits.customRegions.firstIndex(where: { $0.id == id }) else { return }
        var regions = zoomEdits.customRegions
        regions[idx].isEnabled = enabled
        zoomEdits.customRegions = regions
    }

    func deleteCustomRegion(id: UUID) {
        var regions = zoomEdits.customRegions
        regions.removeAll { $0.id == id }
        zoomEdits.customRegions = regions
        if case .region(let selID)? = selectedZoomCue, selID == id {
            selectedZoomCue = nil
        }
    }

    func selectZoomCue(_ selection: ZoomCueSelection?) {
        selectedZoomCue = selection
        guard !isPickingRegion, let selection else { return }
        switch selection {
        case .click(let index):
            guard let cue = timelineClickCues.first(where: { $0.id == index }) else { return }
            seek(to: min(cue.time + 0.55, max(0, timeline.duration - 0.001)))
        case .region(let id):
            guard let r = customRegion(id: id) else { return }
            seek(to: r.startTime + min(0.55, r.duration * 0.5))
        }
    }

    func togglePlay() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if currentTime < trimStart || currentTime >= trimEnd - 0.03 {
                seek(to: trimStart)
            }
            player.play()
            isPlaying = true
        }
    }

    func seek(to time: Double) {
        let clamped = max(0, min(time, timeline.duration))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setTrimStartFromPlayhead() {
        trimStart = min(currentTime, trimEnd - 0.1)
    }

    func setTrimEndFromPlayhead() {
        trimEnd = max(currentTime, trimStart + 0.1)
    }

    func resetTrim() {
        trimStart = 0
        trimEnd = max(0.1, timeline.duration)
    }

    func startExport() {
        guard !isExporting else { return }
        errorMessage = nil
        isExporting = true
        exportProgress = 0
        let token = ExportCancelToken()
        cancelToken = token
        let start = max(0, min(trimStart, timeline.duration - 0.05))
        let end = max(start + 0.05, min(trimEnd, timeline.duration))
        let options = RecordingExporter.Options(format: exportFormat,
                                                scale: scalePreset.scale(fullWidth: fullCaptureWidth),
                                                fps: fps,
                                                trimStart: start,
                                                trimEnd: end,
                                                overlay: overlaySettings,
                                                zoomEdits: zoomEdits,
                                                directory: AppSettings.shared.resolvedSaveDirectoryURL())
        let timeline = self.timeline
        let url = intermediateURL
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try await RecordingExporter.export(intermediateURL: url,
                                                                timeline: timeline,
                                                                options: options,
                                                                cancelToken: token) { progress in
                    DispatchQueue.main.async {
                        Task { @MainActor in
                            self?.exportProgress = progress
                        }
                    }
                }
                await MainActor.run {
                    self?.isExporting = false
                    self?.exportProgress = 1
                    self?.exportedURL = result.url
                    ToastPresenter.shared.show("已保存：\(result.url.lastPathComponent)")
                }
            } catch {
                await MainActor.run {
                    self?.isExporting = false
                    self?.exportProgress = 0
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    if message != RecordingExporter.ExportError.cancelled.errorDescription {
                        self?.errorMessage = message
                    }
                }
            }
        }
    }

    func cancelExport() {
        cancelToken?.cancel()
    }

    func revealExported() {
        guard let url = exportedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyExportedFile() {
        guard let url = exportedURL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        ToastPresenter.shared.show("已复制文件：\(url.lastPathComponent)")
    }

    /// 窗口关闭时清理临时录制（仅当已成功导出）
    func cleanupTempIfNeeded() {
        player.pause()
        if exportedURL != nil {
            let dir = intermediateURL.deletingLastPathComponent()
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

// MARK: - 预览播放器

final class RecordingOverlayCanvasView: NSView {
    weak var model: RecordingEditorModel?
    var timeline: RecordingTimeline?
    /// 预览刷新时钟（60Hz）写入的时间，避免只依赖 30Hz 的模型时间导致镜头步进抖动
    var previewTime: Double?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let model, let timeline, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let captureW = max(1, timeline.regionCG.width * timeline.pointScale)
        let captureH = max(1, timeline.regionCG.height * timeline.pointScale)
        let aspect = captureW / captureH
        let viewW = bounds.width
        let viewH = bounds.height
        guard viewW > 1, viewH > 1 else { return }
        // 与 AVPlayerLayer.resizeAspect 保持一致
        let fitW: CGFloat
        let fitH: CGFloat
        if viewW / viewH > aspect {
            fitH = viewH
            fitW = fitH * aspect
        } else {
            fitW = viewW
            fitH = fitW / aspect
        }
        let rect = CGRect(x: (viewW - fitW) / 2, y: (viewH - fitH) / 2, width: fitW, height: fitH)
        let captureSize = CGSize(width: captureW, height: captureH)
        let time = previewTime ?? model.currentTime
        if model.isPickingRegion { return }
        let camera = model.cameraPlan.state(at: time)
        let zoom = max(1, camera.zoom)
        let fitScaleX = fitW / captureW
        let fitScaleY = fitH / captureH

        ctx.saveGState()
        ctx.clip(to: rect)

        // 录制标注 + 鼠标类效果跟随智能镜头变换
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: fitScaleX * zoom, y: fitScaleY * zoom)
        ctx.translateBy(x: -camera.viewportOrigin.x, y: -camera.viewportOrigin.y)
        RecordingOverlayRenderer.drawAnnotations(in: ctx, timeline: timeline, at: time, baseImage: nil)
        RecordingOverlayRenderer.drawPointerOverlays(in: ctx,
                                                     timeline: timeline,
                                                     settings: model.overlaySettings,
                                                     at: time)
        ctx.restoreGState()

        // 键盘徽章固定在角落，不随镜头放大
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: fitScaleX, y: fitScaleY)
        RecordingOverlayRenderer.drawKeyboardOverlays(in: ctx,
                                                      canvasSize: captureSize,
                                                      timeline: timeline,
                                                      settings: model.overlaySettings,
                                                      at: time)
        ctx.restoreGState()

        ctx.restoreGState()
    }
}

final class RecordingPreviewPlayerView: NSView {
    override func makeBackingLayer() -> CALayer {
        let playerLayer = AVPlayerLayer()
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.clear.cgColor
        return playerLayer
    }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }
}

final class RecordingPreviewClipView: NSView {
    override var isFlipped: Bool { true }
}

final class RecordingRegionPickerView: NSView {
    weak var model: RecordingEditorModel?
    private var dragStart: CGPoint?
    private var draftRect: CGRect?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden ? nil : super.hitTest(point)
    }

    func resetDraft() {
        dragStart = nil
        draftRect = nil
        needsDisplay = true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    private func fitRect() -> CGRect {
        guard let model else { return bounds }
        let captureW = max(1, model.fullCaptureWidth)
        let captureH = max(1, model.fullCaptureHeight)
        let viewW = bounds.width
        let viewH = bounds.height
        guard viewW > 1, viewH > 1 else { return .zero }
        let aspect = captureW / captureH
        let fitW: CGFloat
        let fitH: CGFloat
        if viewW / viewH > aspect {
            fitH = viewH
            fitW = fitH * aspect
        } else {
            fitW = viewW
            fitH = fitW / aspect
        }
        return CGRect(x: (viewW - fitW) / 2, y: (viewH - fitH) / 2, width: fitW, height: fitH)
    }

    private func clampedPoint(_ p: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(p.x, rect.minX), rect.maxX), y: min(max(p.y, rect.minY), rect.maxY))
    }

    private func normalizedRect(from viewRect: CGRect) -> CGRect? {
        let fit = fitRect()
        let clipped = viewRect.intersection(fit)
        guard !clipped.isNull, clipped.width >= 6, clipped.height >= 6 else { return nil }
        return CGRect(x: (clipped.minX - fit.minX) / fit.width,
                      y: (clipped.minY - fit.minY) / fit.height,
                      width: clipped.width / fit.width,
                      height: clipped.height / fit.height)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let fit = fitRect()
        let p = clampedPoint(convert(event.locationInWindow, from: nil), in: fit)
        dragStart = p
        draftRect = CGRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let fit = fitRect()
        let p = clampedPoint(convert(event.locationInWindow, from: nil), in: fit)
        draftRect = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                           width: abs(p.x - start.x), height: abs(p.y - start.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let d = draftRect, let model, let norm = normalizedRect(from: d),
              norm.width >= 0.02, norm.height >= 0.02 else {
            dragStart = nil
            draftRect = nil
            needsDisplay = true
            return
        }
        dragStart = nil
        draftRect = nil
        model.finishRegionPicking(normalizedRect: norm)
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            model?.cancelRegionPicking()
            return
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let model, model.isPickingRegion, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let fit = fitRect()
        let selectionViewRect: CGRect?
        if let draft = draftRect, draft.width > 1, draft.height > 1 {
            selectionViewRect = draft
        } else if let preset = model.pickInitialRect, fit.width > 1 {
            selectionViewRect = CGRect(x: fit.minX + preset.minX * fit.width,
                                       y: fit.minY + preset.minY * fit.height,
                                       width: preset.width * fit.width,
                                       height: preset.height * fit.height)
        } else {
            selectionViewRect = nil
        }

        // 压暗选区外区域（even-odd 挖空选区）
        let mask = CGMutablePath()
        mask.addRect(bounds)
        if let sel = selectionViewRect {
            mask.addRect(sel.intersection(bounds))
        }
        ctx.saveGState()
        ctx.addPath(mask)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.52).cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        if let sel = selectionViewRect {
            let rect = sel.intersection(fit)
            guard !rect.isNull, rect.width > 1, rect.height > 1 else { return }
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(4)
            ctx.stroke(rect)
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(2)
            ctx.stroke(rect)
            // 四角手柄
            let handleSize: CGFloat = 8
            for corner in [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                           CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)] {
                let r = CGRect(x: corner.x - handleSize / 2, y: corner.y - handleSize / 2,
                               width: handleSize, height: handleSize)
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fill(r)
                ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
                ctx.setLineWidth(1.5)
                ctx.stroke(r)
            }
            ctx.restoreGState()
        }
    }
}

final class RecordingPreviewNSView: NSView {
    private let clipView = RecordingPreviewClipView()
    private let playerView = RecordingPreviewPlayerView()
    private let posterView = NSImageView()
    let overlayView = RecordingOverlayCanvasView()
    let pickerView = RecordingRegionPickerView()

    var playerLayer: AVPlayerLayer { playerView.playerLayer }

    private var captureSize: CGSize = .zero
    private var cameraState: RecordingCameraState?
    private var refreshTimer: Timer?
    private var lastPosterImage: CGImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor

        clipView.wantsLayer = true
        clipView.layer?.masksToBounds = true
        clipView.layer?.backgroundColor = NSColor.black.cgColor
        addSubview(clipView)

        playerView.wantsLayer = true
        clipView.addSubview(playerView)

        // 首帧封面层位于播放画面之上、效果层之下，避免加载初期黑屏
        posterView.imageScaling = .scaleAxesIndependently
        posterView.imageAlignment = .alignCenter
        posterView.isEditable = false
        posterView.animates = false
        posterView.isHidden = true
        clipView.addSubview(posterView)

        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(overlayView)

        pickerView.isHidden = true
        addSubview(pickerView)
    }

    func updatePoster(_ image: CGImage?, visible: Bool) {
        if let image, lastPosterImage !== image {
            lastPosterImage = image
            posterView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
        let hidden = !visible || image == nil
        if posterView.isHidden != hidden { posterView.isHidden = hidden }
    }

    func updateCamera(_ state: RecordingCameraState, captureSize: CGSize) {
        self.cameraState = state
        self.captureSize = captureSize
        applyCameraFrames()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startRefreshTimer()
        } else {
            stopRefreshTimer()
        }
    }

    private func startRefreshTimer() {
        guard refreshTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.syncPreviewTime()
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// 以 60Hz 读取播放器当前时间，同步驱动镜头变换、效果重绘与封面显隐
    func syncPreviewTime() {
        guard let model = overlayView.model, let timeline = overlayView.timeline else { return }
        let duration = max(timeline.duration, 0.001)
        let playerSeconds = model.player.currentTime().seconds
        let time: Double
        if model.isPlaying, playerSeconds.isFinite {
            time = max(0, min(playerSeconds, duration))
        } else {
            time = max(0, min(model.currentTime, duration))
        }
        overlayView.previewTime = time
        let capSize = CGSize(width: max(1, timeline.regionCG.width * timeline.pointScale),
                             height: max(1, timeline.regionCG.height * timeline.pointScale))
        pickerView.model = model
        let picking = model.isPickingRegion
        if pickerView.isHidden == picking {
            pickerView.isHidden = !picking
            if picking {
                pickerView.resetDraft()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.pickerView.model?.isPickingRegion == true else { return }
                    self.window?.makeFirstResponder(self.pickerView)
                }
            }
        }
        if picking {
            pickerView.needsDisplay = true
            updateCamera(RecordingCameraState.identity(captureSize: capSize), captureSize: capSize)
        } else {
            updateCamera(model.cameraPlan.state(at: time), captureSize: capSize)
        }
        overlayView.needsDisplay = true
        updatePoster(model.posterImage, visible: !model.isPlaying && time <= 0.001)
    }

    private func applyCameraFrames() {
        let viewW = bounds.width
        let viewH = bounds.height
        guard viewW > 1, viewH > 1, captureSize.width > 1, captureSize.height > 1 else { return }
        let aspect = captureSize.width / captureSize.height
        let fitW: CGFloat
        let fitH: CGFloat
        if viewW / viewH > aspect {
            fitH = viewH
            fitW = fitH * aspect
        } else {
            fitW = viewW
            fitH = fitW / aspect
        }
        let fitRect = CGRect(x: (viewW - fitW) / 2, y: (viewH - fitH) / 2, width: fitW, height: fitH)
        let state = cameraState ?? RecordingCameraState.identity(captureSize: captureSize)
        let zoom = max(1, state.zoom)
        let scale = fitW / captureSize.width
        let originX = -state.viewportOrigin.x * scale * zoom
        let originY = -state.viewportOrigin.y * scale * zoom
        let videoFrame = CGRect(x: originX, y: originY, width: fitW * zoom, height: fitH * zoom)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipView.frame = fitRect
        playerView.frame = videoFrame
        posterView.frame = videoFrame
        CATransaction.commit()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        overlayView.frame = bounds
        pickerView.frame = bounds
        applyCameraFrames()
    }
}

struct RecordingPreviewContainer: NSViewRepresentable {
    @ObservedObject var model: RecordingEditorModel

    func makeNSView(context: Context) -> RecordingPreviewNSView {
        let view = RecordingPreviewNSView(frame: .zero)
        view.playerLayer.player = model.player
        view.overlayView.model = model
        view.overlayView.timeline = model.timeline
        view.pickerView.model = model
        return view
    }

    func updateNSView(_ nsView: RecordingPreviewNSView, context: Context) {
        if nsView.playerLayer.player !== model.player {
            nsView.playerLayer.player = model.player
        }
        nsView.overlayView.model = model
        nsView.overlayView.timeline = model.timeline
        // 设置变化时立即同步一次；播放/暂停期间的平滑刷新由 60Hz 定时器驱动
        nsView.syncPreviewTime()
    }
}

// MARK: - 编辑器主视图

struct RecordingEditorView: View {
    @ObservedObject var model: RecordingEditorModel
    @State private var activeTrimHandle: Int? = nil
    @State private var zoomRegionDragInitialStart: Double? = nil
    @State private var zoomRegionResizeInitialStart: Double? = nil
    @State private var zoomRegionResizeInitialEnd: Double? = nil

    var body: some View {
        HStack(spacing: 0) {
            leftPane
            Divider()
            rightPane
                .frame(width: 310)
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.12, alpha: 1)))
        .preferredColorScheme(.dark)
    }

    // MARK: 左侧预览 + 时间轴

    private var leftPane: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                RecordingPreviewContainer(model: model)
                if model.isPickingRegion {
                    HStack(spacing: 8) {
                        Image(systemName: "viewfinder")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                        Text("拖动框选要放大的区域")
                            .font(.system(size: 12, weight: .medium))
                        Button("取消") {
                            model.cancelRegionPicking()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(GlassBarBackground(cornerRadius: 12))
                    .padding(.top, 22)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(14)

            playbackBar
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
                .allowsHitTesting(!model.isPickingRegion)
        }
    }

    private var playbackBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    model.togglePlay()
                } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.space, modifiers: [])
                .help("播放 / 暂停（空格）")

                HStack(spacing: 4) {
                    Text(timeText(model.currentTime))
                    Text("/").foregroundStyle(.secondary)
                    Text(timeText(model.timeline.duration)).foregroundStyle(.secondary)
                }
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .fixedSize()

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Image(systemName: "timeline.selection")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text("裁剪 \(timeText(model.trimStart)) – \(timeText(model.trimEnd))")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                    Text("· \(timeText(model.trimEnd - model.trimStart))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary.opacity(0.75))
                        .lineLimit(1)
                        .fixedSize()
                    Button("重置") {
                        model.resetTrim()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(model.trimStart <= 0.001 && model.trimEnd >= model.timeline.duration - 0.001)
                    .help("恢复完整时长")
                }
            }

            // 镜头轨：点击放大标记 + 自定义区域放大片段（可选中单独设置 / 拖动调整）
            zoomTrackBar
                .frame(height: 44)

            // 时间轴：拖手柄裁剪区间，点击/拖动轨道定位；蓝色=按键，橙色=点击
            eventTimelineBar
                .frame(height: 54)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }

    private var zoomTrackBar: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let height = max(geo.size.height, 1)
            let inset: CGFloat = 10
            let trackW = max(width - inset * 2, 1)
            let duration = max(model.timeline.duration, 0.01)
            let xFor: (Double) -> CGFloat = { t in
                inset + CGFloat(min(max(t / duration, 0), 1)) * trackW
            }
            let playheadX = xFor(model.currentTime)
            let selectedRegionID: UUID? = {
                if case .region(let id)? = model.selectedZoomCue { return id }
                return nil
            }()
            let selectedClickIndex: Int? = {
                if case .click(let idx)? = model.selectedZoomCue { return idx }
                return nil
            }()

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
                    .frame(width: width, height: height)

                // 选中的点击镜头：显示其生效时长区间
                if let clickIndex = selectedClickIndex,
                   let cue = model.timelineClickCues.first(where: { $0.id == clickIndex }),
                   model.overlaySettings.showClickZoom, model.clickIsEnabled(clickIndex) {
                    let hold = model.clickEffectiveHold(clickIndex)
                    let x0 = xFor(cue.time)
                    let x1 = xFor(cue.time + hold)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.accentColor.opacity(0.20))
                        .frame(width: max(4, x1 - x0), height: 8)
                        .position(x: (x0 + x1) / 2, y: 35)
                        .allowsHitTesting(false)
                }

                // 区域镜头片段
                ForEach(model.zoomEdits.customRegions) { region in
                    let x0 = xFor(region.startTime)
                    let x1 = xFor(region.endTime)
                    let blockW = max(14, x1 - x0)
                    let isSelected = selectedRegionID == region.id
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(region.isEnabled ? Color.accentColor.opacity(isSelected ? 0.62 : 0.34) : Color.gray.opacity(0.3))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(isSelected ? Color.white : Color.accentColor.opacity(0.9),
                                              lineWidth: isSelected ? 1.5 : 1)
                        )
                        .overlay(alignment: .leading) {
                            if blockW > 34 {
                                Text(region.isEnabled ? "区域" : "区域·关")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                                    .padding(.leading, 5)
                            }
                        }
                        .frame(width: blockW, height: 20)
                        .contentShape(Rectangle())
                        .position(x: x0 + blockW / 2, y: 13)
                        .onTapGesture {
                            model.selectZoomCue(.region(region.id))
                        }
                        .gesture(
                            DragGesture(minimumDistance: 3, coordinateSpace: .named("zoomTrack"))
                                .onChanged { value in
                                    if zoomRegionDragInitialStart == nil {
                                        zoomRegionDragInitialStart = region.startTime
                                        model.selectZoomCue(.region(region.id))
                                    }
                                    let delta = Double(value.translation.width / trackW) * duration
                                    model.moveCustomRegion(id: region.id,
                                                           start: (zoomRegionDragInitialStart ?? region.startTime) + delta)
                                }
                                .onEnded { _ in zoomRegionDragInitialStart = nil }
                        )
                        .help("区域放大 \(timeText(region.startTime))–\(timeText(region.endTime)) · 拖动移动，选中后拖两侧边缘调整时长")
                }

                // 选中区域镜头的左右边缘缩放手柄
                if let regionID = selectedRegionID,
                   let region = model.customRegion(id: regionID) {
                    let x0 = xFor(region.startTime)
                    let x1 = xFor(region.endTime)
                    zoomEdgeHandle()
                        .position(x: x0, y: 13)
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("zoomTrack"))
                                .onChanged { value in
                                    if zoomRegionResizeInitialStart == nil {
                                        zoomRegionResizeInitialStart = region.startTime
                                        zoomRegionResizeInitialEnd = region.endTime
                                        model.selectZoomCue(.region(regionID))
                                    }
                                    let delta = Double(value.translation.width / trackW) * duration
                                    let start = (zoomRegionResizeInitialStart ?? region.startTime) + delta
                                    let end = zoomRegionResizeInitialEnd ?? region.endTime
                                    model.setCustomRegionRange(id: regionID, start: start, end: end)
                                }
                                .onEnded { _ in
                                    zoomRegionResizeInitialStart = nil
                                    zoomRegionResizeInitialEnd = nil
                                }
                        )
                        .help("拖动调整区域放大开始时间")

                    zoomEdgeHandle()
                        .position(x: x1, y: 13)
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("zoomTrack"))
                                .onChanged { value in
                                    if zoomRegionResizeInitialStart == nil {
                                        zoomRegionResizeInitialStart = region.startTime
                                        zoomRegionResizeInitialEnd = region.endTime
                                        model.selectZoomCue(.region(regionID))
                                    }
                                    let delta = Double(value.translation.width / trackW) * duration
                                    let start = zoomRegionResizeInitialStart ?? region.startTime
                                    let end = (zoomRegionResizeInitialEnd ?? region.endTime) + delta
                                    model.setCustomRegionRange(id: regionID, start: start, end: end)
                                }
                                .onEnded { _ in
                                    zoomRegionResizeInitialStart = nil
                                    zoomRegionResizeInitialEnd = nil
                                }
                        )
                        .help("拖动调整区域放大结束时间")
                }

                // 点击镜头标记（每次点击一个圆点）
                ForEach(model.timelineClickCues) { cue in
                    let isSelected = selectedClickIndex == cue.id
                    let enabled = model.overlaySettings.showClickZoom && model.clickIsEnabled(cue.id)
                    let suppressed = model.isClickSuppressed(cue)
                    Button {
                        model.selectZoomCue(.click(cue.id))
                    } label: {
                        ZStack {
                            Circle()
                                .fill(enabled ? Color.accentColor : Color.gray.opacity(0.45))
                            if !enabled {
                                Image(systemName: "slash")
                                    .font(.system(size: 7, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                        }
                        .frame(width: isSelected ? 14 : 10, height: isSelected ? 14 : 10)
                        .overlay(
                            Circle()
                                .strokeBorder(isSelected ? Color.white : Color.black.opacity(0.35),
                                              lineWidth: isSelected ? 2 : 1)
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(Color.accentColor, lineWidth: isSelected ? 2 : 0)
                                .padding(-2.5)
                        )
                        .opacity(suppressed ? 0.32 : 1)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .position(x: xFor(cue.time), y: 35)
                    .help("\(timeText(cue.time)) 点击放大\(enabled ? "" : "（已关闭）")\(suppressed ? " · 已被区域放大覆盖" : "") · 点击单独设置")
                }

                // 播放头
                Rectangle()
                    .fill(Color.white.opacity(0.85))
                    .frame(width: 1.5, height: height)
                    .position(x: playheadX, y: height / 2)
                    .allowsHitTesting(false)
            }
            .coordinateSpace(name: "zoomTrack")
        }
        .help("镜头轨：圆点=点击放大（可逐个设置），色块=区域放大（可拖动移动、拖边缘改时长）")
    }

    private func zoomEdgeHandle() -> some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
                .frame(width: 16, height: 22)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(Color.white)
                .frame(width: 5, height: 16)
                .shadow(color: .black.opacity(0.45), radius: 1.5, y: 1)
        }
        .contentShape(Rectangle())
    }

    private var eventTimelineBar: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let height = max(geo.size.height, 1)
            let inset: CGFloat = 10
            let trackW = max(width - inset * 2, 1)
            let duration = max(model.timeline.duration, 0.01)
            let trackH: CGFloat = 40
            let trackY = (height - trackH) / 2

            let startX = inset + CGFloat(min(max(model.trimStart / duration, 0), 1)) * trackW
            let endX = inset + CGFloat(min(max(model.trimEnd / duration, 0), 1)) * trackW
            let playheadX = inset + CGFloat(min(max(model.currentTime / duration, 0), 1)) * trackW

            ZStack(alignment: .topLeading) {
                // 轨道背景 + 裁剪高亮 + 裁剪外压暗 + 事件刻度
                Canvas { context, _ in
                    let trackRect = CGRect(x: inset, y: trackY, width: trackW, height: trackH)
                    context.fill(Path(roundedRect: trackRect, cornerRadius: 6, style: .continuous),
                                 with: .color(.white.opacity(0.07)))

                    let trimRect = CGRect(x: startX, y: trackY, width: max(1, endX - startX), height: trackH)
                    context.fill(Path(roundedRect: trimRect, cornerRadius: 3, style: .continuous),
                                 with: .color(.accentColor.opacity(0.18)))

                    if startX > inset + 0.5 {
                        let leftDim = CGRect(x: inset, y: trackY, width: startX - inset, height: trackH)
                        context.fill(Path(roundedRect: leftDim, cornerRadius: 6, style: .continuous), with: .color(.black.opacity(0.42)))
                    }
                    if endX < inset + trackW - 0.5 {
                        let rightDim = CGRect(x: endX, y: trackY, width: inset + trackW - endX, height: trackH)
                        context.fill(Path(roundedRect: rightDim, cornerRadius: 6, style: .continuous), with: .color(.black.opacity(0.42)))
                    }

                    // 事件刻度：上半区按键（蓝），下半区点击（橙）
                    for e in model.timeline.keyEvents where e.isDown && !e.isRepeat {
                        let x = inset + CGFloat(min(max(e.time / duration, 0), 1)) * trackW
                        guard x >= startX - 0.5, x <= endX + 0.5 else { continue }
                        var path = Path()
                        path.move(to: CGPoint(x: x, y: trackY + 4))
                        path.addLine(to: CGPoint(x: x, y: trackY + trackH * 0.42))
                        context.stroke(path, with: .color(.blue.opacity(0.85)), lineWidth: 1)
                    }
                    for e in model.timeline.pointerEvents where e.phase == .down {
                        let x = inset + CGFloat(min(max(e.time / duration, 0), 1)) * trackW
                        guard x >= startX - 0.5, x <= endX + 0.5 else { continue }
                        var path = Path()
                        path.move(to: CGPoint(x: x, y: trackY + trackH * 0.58))
                        path.addLine(to: CGPoint(x: x, y: trackY + trackH - 4))
                        context.stroke(path, with: .color(.orange.opacity(0.85)), lineWidth: 1)
                    }
                }
                .allowsHitTesting(false)

                // 点击 / 拖动轨道定位播放头
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: width, height: height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("editorTimeline"))
                        .onChanged { value in
                            let ratio = min(max((value.location.x - inset) / trackW, 0), 1)
                            model.seek(to: Double(ratio) * model.timeline.duration)
                        })

                // 播放头
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: trackH + 8)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .position(x: playheadX, y: height / 2)
                    .allowsHitTesting(false)

                // 左侧裁剪手柄（起点）
                trimHandle(isLeft: true, isActive: activeTrimHandle == 0, height: height)
                    .position(x: startX, y: height / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("editorTimeline"))
                        .onChanged { value in
                            activeTrimHandle = 0
                            if model.isPlaying { model.togglePlay() }
                            let ratio = min(max((value.location.x - inset) / trackW, 0), 1)
                            let t = Double(ratio) * model.timeline.duration
                            model.trimStart = min(max(0, t), model.trimEnd - 0.1)
                            // 拖动裁剪起点时实时刷新预览画面到该时间点
                            model.seek(to: model.trimStart)
                        }
                        .onEnded { _ in activeTrimHandle = nil })

                // 右侧裁剪手柄（终点）
                trimHandle(isLeft: false, isActive: activeTrimHandle == 1, height: height)
                    .position(x: endX, y: height / 2)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("editorTimeline"))
                        .onChanged { value in
                            activeTrimHandle = 1
                            if model.isPlaying { model.togglePlay() }
                            let ratio = min(max((value.location.x - inset) / trackW, 0), 1)
                            let t = Double(ratio) * model.timeline.duration
                            model.trimEnd = max(model.trimStart + 0.1, min(model.timeline.duration, t))
                            // 拖动裁剪终点时实时刷新预览画面到该时间点（避免直接 seek 到视频末尾黑帧）
                            model.seek(to: max(0, min(model.trimEnd - 0.001, model.timeline.duration - 0.001)))
                        }
                        .onEnded { _ in activeTrimHandle = nil })
            }
            .coordinateSpace(name: "editorTimeline")
        }
        .help("拖动左右白色手柄裁剪区间 · 点击或拖动轨道定位 · 蓝色=按键，橙色=点击")
    }

    private func trimHandle(isLeft: Bool, isActive: Bool, height: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(isActive ? Color.accentColor : Color.white)
                .frame(width: 10, height: 34)
                .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                .overlay(
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill((isActive ? Color.white : Color.black).opacity(0.35))
                        .frame(width: 1.5, height: 14)
                )
        }
        .frame(width: 26, height: height)
        .contentShape(Rectangle())
        .help(isLeft ? "拖动调整裁剪起点（入点）" : "拖动调整裁剪终点（出点）")
    }

    // MARK: 右侧导出面板

    private var rightPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("导出设置")
                    .font(.system(size: 14, weight: .semibold))

                editorSection("格式") {
                    Picker("", selection: Binding(get: { model.exportFormat }, set: { model.setFormat($0) })) {
                        ForEach(RecordingExportFormat.allCases) { format in
                            Text(format.shortTitle).tag(format)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                }

                editorSection("分辨率") {
                    Picker("", selection: $model.scalePreset) {
                        ForEach(ExportScalePreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }

                editorSection("帧率") {
                    Picker("", selection: $model.fps) {
                        ForEach(fpsOptions, id: \.self) { value in
                            Text("\(value) fps").tag(value)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                }

                editorSection("输出信息") {
                    VStack(alignment: .leading, spacing: 4) {
                        infoLine("尺寸", "\(model.outputSize.width) × \(model.outputSize.height) px")
                        infoLine("时长", timeText(model.trimEnd - model.trimStart))
                        infoLine("预计大小", model.estimatedSizeText)
                        if model.timeline.hasAudio {
                            infoLine("音频", model.exportFormat == .gif ? "GIF 不包含音频" : "包含（AAC）")
                        } else {
                            infoLine("音频", "无")
                        }
                    }
                }

                editorSection("画面效果") {
                    VStack(alignment: .leading, spacing: 8) {
                        effectToggle("键盘按键显示", isOn: $model.overlaySettings.showKeyboard)
                        effectToggle("鼠标点击涟漪", isOn: $model.overlaySettings.showClicks)
                        effectToggle("鼠标移动轨迹", isOn: $model.overlaySettings.showTrail)
                        effectToggle("光标高亮光环", isOn: $model.overlaySettings.showCursorHighlight)

                        HStack {
                            Text("按键位置")
                                .font(.system(size: 12))
                            Spacer()
                            Picker("", selection: $model.overlaySettings.corner) {
                                ForEach(RecordingOverlayCorner.allCases) { corner in
                                    Text(corner.title).tag(corner)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 100)
                            .controlSize(.small)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("按键停留时长").font(.system(size: 12))
                                Spacer()
                                Text(String(format: "%.1fs", model.overlaySettings.keyDisplayDuration))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $model.overlaySettings.keyDisplayDuration, in: 0.5...3.0, step: 0.1)
                                .controlSize(.small)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("轨迹拖尾时长").font(.system(size: 12))
                                Spacer()
                                Text(String(format: "%.2fs", model.overlaySettings.trailDuration))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $model.overlaySettings.trailDuration, in: 0.2...1.5, step: 0.05)
                                .controlSize(.small)
                        }
                    }
                }

                editorSection("镜头") {
                    VStack(alignment: .leading, spacing: 9) {
                        effectToggle("点击区自动放大", isOn: clickZoomToggleBinding())
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("默认倍率").font(.system(size: 12))
                                Spacer()
                                Text(String(format: "%.1fx", model.overlaySettings.clickZoomScale))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $model.overlaySettings.clickZoomScale, in: 1.2...2.5, step: 0.05)
                                .controlSize(.small)
                                .disabled(!model.overlaySettings.showClickZoom)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("默认停留时长").font(.system(size: 12))
                                Spacer()
                                Text(String(format: "%.1fs", model.overlaySettings.clickZoomHold))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $model.overlaySettings.clickZoomHold, in: 0.4...3.0, step: 0.1)
                                .controlSize(.small)
                                .disabled(!model.overlaySettings.showClickZoom)
                        }
                        Button {
                            model.beginRegionPicking()
                        } label: {
                            Label("添加区域放大", systemImage: "plus.viewfinder")
                                .font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(model.isPickingRegion || model.isExporting)
                        .help("把播放头移到开始放大的时间点，然后在预览画面上框选要放大的区域")

                        Text("在上方镜头轨选中圆点（点击放大）或色块（区域放大）可单独设置。区域放大在生效时间内优先于点击放大；把播放头移到目标时间后也可点「添加区域放大」手动框选画面。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if let selection = model.selectedZoomCue {
                            Divider().opacity(0.6)
                            switch selection {
                            case .click(let index):
                                if let cue = model.timelineClickCues.first(where: { $0.id == index }) {
                                    VStack(alignment: .leading, spacing: 7) {
                                        HStack {
                                            Label("点击放大", systemImage: "cursorarrow.click.2")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            Text(timeText(cue.time))
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                        effectToggle("本次点击放大", isOn: Binding(
                                            get: { model.clickIsEnabled(index) },
                                            set: { model.setClickEnabled(index, $0) }))
                                        sliderControlRow(title: "倍率",
                                                         valueText: String(format: "%.2fx", model.clickEffectiveScale(index)),
                                                         value: Binding(get: { model.clickEffectiveScale(index) },
                                                                        set: { model.setClickScale(index, $0) }),
                                                         range: 1.2...2.5, step: 0.05,
                                                         disabled: !model.clickIsEnabled(index) || !model.overlaySettings.showClickZoom)
                                        sliderControlRow(title: "停留时长",
                                                         valueText: String(format: "%.1fs", model.clickEffectiveHold(index)),
                                                         value: Binding(get: { model.clickEffectiveHold(index) },
                                                                        set: { model.setClickHold(index, $0) }),
                                                         range: 0.4...3.0, step: 0.1,
                                                         disabled: !model.clickIsEnabled(index) || !model.overlaySettings.showClickZoom)
                                        if model.clickHasCustomSettings(index) {
                                            HStack {
                                                Text("已自定义")
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(.orange)
                                                Spacer()
                                                Button("恢复默认") { model.resetClickCustom(index) }
                                                    .buttonStyle(.bordered)
                                                    .controlSize(.mini)
                                            }
                                        } else {
                                            Text("当前跟随默认倍率与停留时长")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                        }
                                        if !model.overlaySettings.showClickZoom {
                                            Text("「点击区自动放大」已关闭，本次点击放大当前不生效。")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            case .region(let id):
                                if let region = model.customRegion(id: id) {
                                    let maxStart = max(0.05, model.timeline.duration - region.duration)
                                    let maxDur = max(0.35, model.maxCustomRegionDuration(id: id))
                                    VStack(alignment: .leading, spacing: 7) {
                                        HStack {
                                            Label("区域放大", systemImage: "viewfinder")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            Text("\(timeText(region.startTime)) – \(timeText(region.endTime))")
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                        effectToggle("启用区域放大", isOn: Binding(
                                            get: { model.customRegion(id: id)?.isEnabled ?? true },
                                            set: { model.setCustomRegionEnabled(id: id, $0) }))
                                        sliderControlRow(title: "开始时间",
                                                         valueText: timeText(region.startTime),
                                                         value: Binding(get: { model.customRegion(id: id)?.startTime ?? region.startTime },
                                                                        set: { model.moveCustomRegion(id: id, start: $0) }),
                                                         range: 0...maxStart, step: 0.05,
                                                         disabled: !region.isEnabled)
                                        sliderControlRow(title: "持续时长",
                                                         valueText: timeText(region.duration),
                                                         value: Binding(get: { model.customRegion(id: id)?.duration ?? region.duration },
                                                                        set: { model.setCustomRegionDuration(id: id, duration: $0) }),
                                                         range: 0.3...maxDur, step: 0.1,
                                                         disabled: !region.isEnabled)
                                        sliderControlRow(title: "放大倍率",
                                                         valueText: String(format: "%.2fx", region.scale),
                                                         value: Binding(get: { model.customRegion(id: id)?.scale ?? region.scale },
                                                                        set: { model.setCustomRegionScale(id: id, $0) }),
                                                         range: 1.0...3.0, step: 0.05,
                                                         disabled: !region.isEnabled)
                                        HStack(spacing: 6) {
                                            Button {
                                                model.beginRegionPicking(existingID: id)
                                            } label: {
                                                Label("重新框选", systemImage: "viewfinder")
                                                    .font(.system(size: 11.5))
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .disabled(model.isExporting)
                                            Spacer()
                                            Button(role: .destructive) {
                                                model.deleteCustomRegion(id: id)
                                            } label: {
                                                Label("删除", systemImage: "trash")
                                                    .font(.system(size: 11.5))
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .disabled(model.isExporting)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        } else {
                            Text("尚未选中镜头：点击镜头轨上的圆点或色块进行单独设置。")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if let error = model.errorMessage {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                exportArea

                Text("预览已实时叠加效果；更改设置无需重新录制。关闭窗口后会清理已导出录制的临时文件。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private var exportArea: some View {
        if model.isExporting {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: model.exportProgress)
                    .controlSize(.small)
                HStack {
                    Text("正在导出 \(Int((model.exportProgress * 100).rounded()))%")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { model.cancelExport() }
                        .controlSize(.small)
                }
            }
        } else {
            VStack(spacing: 8) {
                Button {
                    model.startExport()
                } label: {
                    Label("导出 \(model.exportFormat.shortTitle)", systemImage: "square.and.arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                if let url = model.exportedURL {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(url.lastPathComponent)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    HStack(spacing: 8) {
                        Button {
                            model.revealExported()
                        } label: {
                            Label("在 Finder 中显示", systemImage: "folder")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            model.copyExportedFile()
                        } label: {
                            Label("复制文件", systemImage: "doc.on.doc")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    // MARK: 组件

    private var fpsOptions: [Int] {
        model.exportFormat == .gif ? [10, 12, 15, 20, 25] : [15, 24, 30, 60]
    }

    private func editorSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func effectToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .font(.system(size: 12))
    }

    private func infoLine(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    private func sliderControlRow(title: String, valueText: String, value: Binding<Double>,
                                  range: ClosedRange<Double>, step: Double, disabled: Bool = false) -> some View {
        // 防御：SwiftUI Slider 遇到非法区间（NaN / 上下界相等 / 当前值越界）会直接 trap 闪退，
        // 这里统一归一化范围并夹紧绑定值，任何动态区间都不会导致崩溃
        let safeStep = (step.isFinite && step > 0.0001) ? step : 0.05
        var lower = range.lowerBound.isFinite ? range.lowerBound : 0
        var upper = range.upperBound.isFinite ? range.upperBound : lower + safeStep
        if upper < lower { swap(&lower, &upper) }
        if upper - lower < safeStep { upper = lower + safeStep }
        let lowerBound = lower
        let upperBound = upper
        let safeValue = Binding<Double>(
            get: {
                let v = value.wrappedValue
                guard v.isFinite else { return lowerBound }
                return min(max(v, lowerBound), upperBound)
            },
            set: { newValue in
                guard newValue.isFinite else { return }
                value.wrappedValue = min(max(newValue, lowerBound), upperBound)
            })
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: safeValue, in: lowerBound...upperBound, step: safeStep)
                .controlSize(.small)
                .disabled(disabled)
        }
    }

    private func clickZoomToggleBinding() -> Binding<Bool> {
        Binding(get: { model.overlaySettings.showClickZoom },
                set: { newValue in
                    model.overlaySettings.showClickZoom = newValue
                    // 开启点击放大时若导出 GIF，自动提高到 25fps 让放大动画更顺滑
                    if newValue, model.exportFormat == .gif, model.fps < 25 {
                        model.fps = 25
                    }
                })
    }

    private func timeText(_ seconds: Double) -> String {
        let value = max(0, seconds.isFinite ? seconds : 0)
        let total = Int(value.rounded(.down))
        let m = total / 60
        let s = total % 60
        let tenths = Int(((value - floor(value)) * 10).rounded(.down))
        return String(format: "%02d:%02d.%d", m, s, tenths)
    }
}
