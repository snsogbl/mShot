//
//  RecordingController.swift
//  职责：录屏会话总控状态机。
//  idle → preparing(选区确认) → countdown(倒计时) → starting → recording ⇄ paused → finishing → (编辑器窗口)
//  负责：区域对齐与单屏限制、控制条/边框/倒计时面板、事件采集与时间轴生成、
//        暂停/恢复、自动停止、临时文件管理与交给编辑器。
//

import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI

@MainActor
final class RecordingController: ObservableObject {
    static let shared = RecordingController()

    @Published private(set) var state: RecordingState = .idle
    @Published var overlaySettings: RecordingOverlaySettings
    @Published var audioSource: RecordingAudioSource
    @Published private(set) var elapsed: Double = 0

    /// 由 AppCoordinator 注入：请求进入录制选区流程
    var onRequestSelection: (() -> Void)?

    private var pendingRegionCG: CGRect?
    private var pendingAppKitRegion: NSRect?
    private var pendingDisplayID: CGDirectDisplayID?
    private var pendingScale: CGFloat = 2

    private var recorder: ScreenStreamRecorder?
    private var clock = RecordingClock()
    private var collector = EventCollector()
    private var monitor: InputEventMonitor?
    private var startedAudioSource: RecordingAudioSource = .none
    private var sessionDirectory: URL?
    private var intermediateURL: URL?
    private var startedRegionCG: CGRect = .zero
    private var startedScale: CGFloat = 2

    private var timer: Timer?
    private var countdownTask: Task<Void, Never>?
    private var setupKeyMonitor: Any?

    private var setupPanel: RecordingHUDPanel?
    private var controlPanel: NSPanel?
    private var borderPanel: NSPanel?
    private var countdownPanel: NSPanel?

    // 录制中实时标注
    let annotationSession = RecordingAnnotationSession()
    private let annotationLayout = RecordingBarLayoutModel()
    private var annotationPanel: RecordingAnnotationOverlayPanel?
    private var annotationCanvasView: RecordingAnnotationCanvasView?
    private var annotationCancellables = Set<AnyCancellable>()
    private var controlBarRegion: NSRect?

    private let overlayLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))

    private init() {
        overlaySettings = AppSettings.shared.recordingOverlaySettings
        audioSource = AppSettings.shared.recordingAudioSource
    }

    // MARK: - 派生状态

    var isPaused: Bool {
        if case .paused = state { return true }
        return false
    }

    var isRecording: Bool {
        switch state {
        case .recording, .paused, .starting: return true
        default: return false
        }
    }

    var elapsedText: String {
        let total = Int(elapsed.rounded(.down))
        let m = total / 60
        let s = total % 60
        if m >= 60 {
            let h = m / 60
            return String(format: "%d:%02d:%02d", h, m % 60, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    var pendingSizeText: String {
        guard let cg = pendingRegionCG else { return "" }
        let w = Int((cg.width * pendingScale).rounded())
        let h = Int((cg.height * pendingScale).rounded())
        let scaleText = pendingScale == 1 ? "1x" : "\(Int(pendingScale.rounded()))x"
        return "\(w) × \(h) px · 单屏 · \(scaleText) · 30 fps"
    }

    // MARK: - 热键入口

    /// 全局录制热键（⌃3）行为：
    /// 空闲 → 进入录制选区；准备/倒计时 → 取消；录制/暂停 → 停止
    func handleRecordHotkey() {
        switch state {
        case .idle:
            onRequestSelection?()
        case .preparing:
            cancelPreparation()
        case .countdown:
            cancelCountdown()
        case .recording, .paused:
            stopRecording()
        case .starting, .finishing, .failed:
            break
        }
    }

    // MARK: - 1. 准备阶段

    /// 从设置页同步本次录制的默认效果与音频选项（进入录制选区前调用）
    func syncDefaultsFromSettings() {
        overlaySettings = AppSettings.shared.recordingOverlaySettings
        audioSource = AppSettings.shared.recordingAudioSource
    }

    func beginPreparation(region appKitRect: NSRect, pixelScale: CGFloat) {
        guard case .idle = state else { return }
        let rect = appKitRect.standardized
        let regionCG0 = ScreenGeometry.cgRect(fromAppKit: rect)
        guard let screen = ScreenGeometry.dominantScreen(for: rect) else {
            ToastPresenter.shared.show("找不到可录制的显示器", duration: 2.4)
            return
        }
        let screenCG = ScreenGeometry.cgRect(fromAppKit: screen.frame)
        let inter = regionCG0.intersection(screenCG)
        guard !inter.isNull, inter.width >= 8, inter.height >= 8 else {
            ToastPresenter.shared.show("录制区域过小，请重新框选", duration: 2.4)
            return
        }
        // 单屏限制 + 向外对齐到整数点，避免 SCStream sourceRect 非整数点导致黑边/重采样
        let screenMinX = floor(screenCG.minX)
        let screenMinY = floor(screenCG.minY)
        let screenMaxX = ceil(screenCG.maxX)
        let screenMaxY = ceil(screenCG.maxY)
        var minX = floor(inter.minX)
        var minY = floor(inter.minY)
        var maxX = ceil(inter.maxX)
        var maxY = ceil(inter.maxY)
        minX = max(minX, screenMinX)
        minY = max(minY, screenMinY)
        maxX = min(maxX, screenMaxX)
        maxY = min(maxY, screenMaxY)
        guard maxX - minX >= 8, maxY - minY >= 8 else {
            ToastPresenter.shared.show("录制区域过小，请重新框选", duration: 2.4)
            return
        }
        let alignedCG = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let alignedAppKit = ScreenGeometry.appKitRect(fromCG: alignedCG)
        if abs(alignedCG.width - regionCG0.width) > 1.5 || abs(alignedCG.height - regionCG0.height) > 1.5 {
            ToastPresenter.shared.show("跨屏或像素对齐的选区已限制在当前屏幕内", duration: 2.4)
        }

        pendingRegionCG = alignedCG
        pendingAppKitRegion = alignedAppKit
        pendingDisplayID = ScreenGeometry.displayID(of: screen)
        pendingScale = screen.backingScaleFactor

        // 一步进入录制：选区确认后直接倒计时开始（默认效果/音频取自「设置 → 录制」或录制选区 HUD 选项，
        // 导出前可在编辑器继续调整，不再弹二次准备条）
        state = .preparing(region: alignedAppKit, scale: pendingScale)
        startFromSetup()
    }

    func cancelPreparation() {
        guard case .preparing = state else { return }
        cleanupPreparation()
        state = .idle
    }

    private func installSetupKeyMonitor() {
        removeSetupKeyMonitor()
        setupKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard case .preparing = self.state else { return event }
            if event.keyCode == 36 || event.keyCode == 76 {
                self.startFromSetup()
                return nil
            }
            if event.keyCode == 53 {
                self.cancelPreparation()
                return nil
            }
            return event
        }
    }

    private func removeSetupKeyMonitor() {
        if let monitor = setupKeyMonitor {
            NSEvent.removeMonitor(monitor)
            setupKeyMonitor = nil
        }
    }

    private func cleanupPreparation() {
        removeSetupKeyMonitor()
        hideBorder()
        setupPanel?.orderOut(nil)
        setupPanel?.contentView = nil
        setupPanel = nil
        pendingRegionCG = nil
        pendingAppKitRegion = nil
        pendingDisplayID = nil
    }

    // MARK: - 2. 倒计时 → 开始

    func startFromSetup() {
        guard case .preparing = state, let appKitRegion = pendingAppKitRegion else { return }
        // 记住本次选项作为下次默认
        AppSettings.shared.recordingOverlaySettings = overlaySettings
        AppSettings.shared.recordingAudioSource = audioSource

        removeSetupKeyMonitor()
        setupPanel?.orderOut(nil)
        setupPanel?.contentView = nil
        setupPanel = nil

        let countdown = AppSettings.shared.recordingCountdownSeconds
        showBorder(region: appKitRegion)
        if countdown <= 0 {
            performStartRecording()
            return
        }
        state = .countdown(remaining: countdown)
        showCountdown(remaining: countdown, region: appKitRegion)
        countdownTask?.cancel()
        countdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var remaining = countdown
            while remaining > 0 {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
                guard case .countdown = self.state else { return }
                remaining -= 1
                if remaining > 0 {
                    self.state = .countdown(remaining: remaining)
                    self.showCountdown(remaining: remaining, region: appKitRegion)
                }
            }
            guard case .countdown = self.state else { return }
            self.performStartRecording()
        }
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        guard case .countdown = state else { return }
        hideCountdown()
        hideBorder()
        pendingRegionCG = nil
        pendingAppKitRegion = nil
        pendingDisplayID = nil
        state = .idle
    }

    // MARK: - 3. 实际开始录制

    private func performStartRecording() {
        guard let regionCG = pendingRegionCG,
              let displayID = pendingDisplayID,
              let appKitRegion = pendingAppKitRegion else { return }
        hideCountdown()
        state = .starting

        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = baseDir.appendingPathComponent("mShot/Recordings", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let videoURL = dir.appendingPathComponent("recording.mov")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            failStart(error: error, region: appKitRegion)
            return
        }

        let scale = pendingScale
        let pixelWidth = Int((regionCG.width * scale).rounded())
        let pixelHeight = Int((regionCG.height * scale).rounded())
        let fps = 30
        let audio = audioSource
        let micVolume = AppSettings.shared.recordingMicrophoneVolume
        let sysVolume = AppSettings.shared.recordingSystemAudioVolume
        let config = ScreenStreamRecorder.Configuration(regionCG: regionCG,
                                                        displayID: displayID,
                                                        scale: scale,
                                                        pixelWidth: max(2, pixelWidth),
                                                        pixelHeight: max(2, pixelHeight),
                                                        fps: fps,
                                                        audioSource: audio,
                                                        microphoneGain: micVolume,
                                                        systemAudioGain: sysVolume,
                                                        outputURL: videoURL)
        let clock = RecordingClock()
        let collector = EventCollector()
        let recorder = ScreenStreamRecorder(config: config, clock: clock)
        let monitor = InputEventMonitor(collector: collector)

        self.clock = clock
        self.collector = collector
        self.monitor = monitor
        self.recorder = recorder
        self.sessionDirectory = dir
        self.intermediateURL = videoURL
        self.startedRegionCG = regionCG
        self.startedScale = scale
        self.startedAudioSource = audio
        self.annotationSession.resetForNewRecording()

        recorder.onStreamStoppedWithError = { [weak self] error in
            DispatchQueue.main.async {
                Task { @MainActor in
                    self?.handleStreamError(error)
                }
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let startHost = try await recorder.start()
                // 启动期间可能已被取消
                guard self.state == .starting else {
                    _ = await recorder.stop()
                    return
                }
                let monitorOK = monitor.start()
                if monitorOK {
                    // 播种初始光标位置，保证开场静止时也有光标高亮
                    let mouseCG = ScreenGeometry.cgPoint(fromAppKit: NSEvent.mouseLocation)
                    self.collector.append(.pointer(hostTime: startHost, phase: .move, button: .left,
                                                   location: mouseCG, clickCount: 1))
                }
                self.elapsed = 0
                self.state = .recording
                self.showControlBar(region: appKitRegion)
                self.startTimer()
            } catch {
                self.failStart(error: error, region: appKitRegion)
            }
        }
    }

    private func failStart(error: Error, region: NSRect) {
        _ = region
        if let dir = sessionDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
        cleanupPanels()
        cleanupRecordingResources()
        state = .idle
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        AppActivation.bringToFront()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "无法开始录制"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    // MARK: - 4. 录制中控制

    func togglePause() {
        switch state {
        case .recording:
            annotationCanvasView?.commitActiveTextIfNeeded()
            clock.pause()
            recorder?.pause()
            state = .paused
        case .paused:
            clock.resume()
            recorder?.resume()
            state = .recording
        default:
            break
        }
        updateAnnotationInteraction()
    }

    func stopRecording() {
        guard state == .recording || state == .paused else { return }
        annotationCanvasView?.commitActiveTextIfNeeded()
        let annotationEvents = annotationSession.snapshotEvents()
        state = .finishing
        timer?.invalidate()
        timer = nil
        monitor?.stop()
        monitor = nil
        hideControlBar()
        hideBorder()
        hideCountdown()

        let recorder = self.recorder
        let clock = self.clock
        let collector = self.collector
        let dir = self.sessionDirectory
        let videoURL = self.intermediateURL
        let regionCG = self.startedRegionCG
        let scale = self.startedScale
        let audio = self.startedAudioSource

        self.recorder = nil
        self.sessionDirectory = nil
        self.intermediateURL = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            let duration = await recorder?.stop() ?? 0
            let rawEvents = collector.drain()
            let timeline = Self.buildTimeline(clock: clock, rawEvents: rawEvents,
                                              duration: duration, regionCG: regionCG,
                                              scale: scale, hasAudio: audio != .none,
                                              annotations: annotationEvents)
            self.finishSession(timeline: timeline, directory: dir, videoURL: videoURL)
        }
    }

    private func finishSession(timeline: RecordingTimeline, directory: URL?, videoURL: URL?) {
        cleanupPreparation()
        cleanupRecordingResources()

        guard let directory, let videoURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: videoURL.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 1024,
              timeline.duration >= 0.15 else {
            if let directory { try? FileManager.default.removeItem(at: directory) }
            state = .idle
            ToastPresenter.shared.show("录制时间过短，已丢弃", duration: 2.2)
            return
        }

        let timelineURL = directory.appendingPathComponent("timeline.json")
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            try encoder.encode(timeline).write(to: timelineURL, options: .atomic)
        } catch {
            // 时间轴写入失败不致命：编辑器直接使用内存中的 timeline
        }

        state = .idle
        RecordingEditorWindowController.shared.open(intermediateURL: videoURL, timeline: timeline)
    }

    private func handleStreamError(_ error: Error) {
        guard state == .recording || state == .paused || state == .starting else { return }
        ToastPresenter.shared.show("录屏异常中断：\(error.localizedDescription)", duration: 3.0)
        if state == .starting {
            cleanupPanels()
            cleanupRecordingResources()
            state = .idle
        } else {
            stopRecording()
        }
    }

    // MARK: - 计时器与自动停止

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        switch state {
        case .recording:
            if let current = clock.currentMediaTime() {
                elapsed = current
            }
            let maxDuration = Double(AppSettings.shared.recordingMaxDurationSeconds)
            if elapsed >= maxDuration {
                ToastPresenter.shared.show("已达到最长录制时长，自动停止", duration: 2.6)
                stopRecording()
            }
        case .paused:
            if let current = clock.currentMediaTime(at: CACurrentMediaTime()) {
                elapsed = current
            }
        default:
            break
        }
    }

    // MARK: - 时间轴构建

    nonisolated private static func buildTimeline(clock: RecordingClock,
                                                  rawEvents: [RawInputEvent],
                                                  duration: Double,
                                                  regionCG: CGRect,
                                                  scale: CGFloat,
                                                  hasAudio: Bool,
                                                  annotations: [RecordingAnnotationEvent]) -> RecordingTimeline {
        var keys: [KeyEvent] = []
        var pointers: [PointerEvent] = []
        for ev in rawEvents {
            switch ev {
            case .key(let host, let keyCode, let modifiers, let isRepeat):
                guard let t = clock.convert(host: host) else { continue }
                keys.append(KeyEvent(time: min(max(0, t), duration),
                                     keyCode: keyCode,
                                     modifiers: modifiers,
                                     isRepeat: isRepeat,
                                     isDown: true))
            case .pointer(let host, let phase, let button, let location, let clickCount):
                guard let t = clock.convert(host: host) else { continue }
                pointers.append(PointerEvent(time: min(max(0, t), duration),
                                             phase: phase,
                                             button: button,
                                             location: location,
                                             clickCount: clickCount))
            }
        }
        keys.sort { $0.time < $1.time }
        pointers.sort { $0.time < $1.time }
        var cleanedAnnotations: [RecordingAnnotationEvent] = []
        for var event in annotations {
            let start = min(max(0, event.startTime), duration)
            if let end = event.endTime {
                event.startTime = start
                event.endTime = min(max(0, end), duration)
                if let e = event.endTime, e > event.startTime + 0.005 {
                    cleanedAnnotations.append(event)
                }
            } else {
                event.startTime = start
                cleanedAnnotations.append(event)
            }
        }
        return RecordingTimeline(regionCG: regionCG,
                                 pointScale: scale,
                                 duration: duration,
                                 keyEvents: keys,
                                 pointerEvents: pointers,
                                 annotations: cleanedAnnotations,
                                 hasAudio: hasAudio)
    }

    // MARK: - 面板：准备条

    private func showSetupPanel(region: NSRect) {
        let panel = RecordingHUDPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 150),
                                      styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered,
                                      defer: false)
        configureFloatingPanel(panel, levelOffset: 2)
        panel.isMovableByWindowBackground = false
        panel.onReturn = { [weak self] in self?.startFromSetup() }
        panel.onEscape = { [weak self] in self?.cancelPreparation() }

        let hosting = NSHostingView(rootView: RecordingSetupBarView(controller: self))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting
        panel.setContentSize(size)
        setupPanel = panel
        positionPanel(panel, relativeTo: region)
        panel.makeKeyAndOrderFront(nil)
    }

    // MARK: - 面板：控制条

    private func showControlBar(region: NSRect) {
        controlBarRegion = region
        annotationLayout.styleBarOnTop = false
        setupAnnotationOverlay(region: region, scale: startedScale)

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 56),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        configureFloatingPanel(panel, levelOffset: 2)
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        let hosting = NSHostingView(rootView: RecordingTopBarView(controller: self,
                                                                  annotation: annotationSession,
                                                                  layout: annotationLayout))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting
        panel.setContentSize(size)
        controlPanel = panel
        positionPanel(panel, relativeTo: region)
        annotationLayout.styleBarOnTop = panel.frame.minY >= region.maxY - 1
        panel.orderFrontRegardless()

        annotationCancellables.removeAll()
        let notifyUI: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                self?.updateAnnotationInteraction()
                self?.syncControlBarLayout()
            }
        }
        annotationSession.$activeTool
            .removeDuplicates()
            .sink { _ in notifyUI() }
            .store(in: &annotationCancellables)
        annotationSession.$isPassThroughMode
            .removeDuplicates()
            .sink { _ in notifyUI() }
            .store(in: &annotationCancellables)
        annotationSession.$selectedAnnotationID
            .removeDuplicates()
            .sink { _ in notifyUI() }
            .store(in: &annotationCancellables)
        updateAnnotationInteraction()
    }

    private func syncControlBarLayout() {
        guard let panel = controlPanel, let region = controlBarRegion,
              let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        guard size.width > 4, size.height > 4 else { return }
        if abs(panel.frame.width - size.width) > 0.5 || abs(panel.frame.height - size.height) > 0.5 {
            content.frame = NSRect(origin: .zero, size: size)
            panel.setContentSize(size)
        }
        positionPanel(panel, relativeTo: region)
        let onTop = panel.frame.minY >= region.maxY - 1
        if annotationLayout.styleBarOnTop != onTop {
            annotationLayout.styleBarOnTop = onTop
        }
    }

    // MARK: - 录制中实时标注

    private func setupAnnotationOverlay(region: NSRect, scale: CGFloat) {
        hideAnnotationOverlay()
        let panel = RecordingAnnotationOverlayPanel(contentRect: region,
                                                   styleMask: [.borderless, .nonactivatingPanel],
                                                   backing: .buffered,
                                                   defer: false)
        configureFloatingPanel(panel, levelOffset: 0)
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        let canvas = RecordingAnnotationCanvasView(frame: NSRect(origin: .zero, size: region.size))
        canvas.configure(regionSize: region.size, pointScale: scale, session: annotationSession)
        panel.contentView = canvas
        panel.setFrame(region, display: true)
        panel.orderFrontRegardless()
        annotationPanel = panel
        annotationCanvasView = canvas

        annotationSession.timeProvider = { [weak self] in
            guard let self else { return nil }
            switch self.state {
            case .recording:
                return self.clock.currentMediaTime()
            case .paused:
                return self.elapsed
            default:
                return nil
            }
        }
        updateAnnotationInteraction()
    }

    private func updateAnnotationInteraction() {
        let canInteract = state == .recording && !annotationSession.isPassThroughMode
        let shouldIgnore = !canInteract
        if annotationPanel?.ignoresMouseEvents != shouldIgnore {
            annotationPanel?.ignoresMouseEvents = shouldIgnore
        }
    }

    private func hideAnnotationOverlay() {
        annotationPanel?.orderOut(nil)
        annotationPanel?.contentView = nil
        annotationPanel = nil
        annotationCanvasView?.tearDown()
        annotationCanvasView = nil
        annotationSession.timeProvider = nil
        annotationCancellables.removeAll()
    }

    // MARK: - 面板：边框 / 倒计时

    private func showBorder(region: NSRect) {
        hideBorder()
        let panel = NSPanel(contentRect: region, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        configureFloatingPanel(panel, levelOffset: 1)
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        let hosting = NSHostingView(rootView: RecordingBorderOverlay(controller: self))
        hosting.frame = NSRect(origin: .zero, size: region.size)
        panel.contentView = hosting
        panel.setFrame(region, display: true)
        panel.orderFrontRegardless()
        borderPanel = panel
    }

    private func showCountdown(remaining: Int, region: NSRect) {
        let panel: NSPanel
        if let existing = countdownPanel {
            panel = existing
        } else {
            panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 140),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            configureFloatingPanel(panel, levelOffset: 2)
            panel.ignoresMouseEvents = true
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            countdownPanel = panel
        }
        let hosting = NSHostingView(rootView: RecordingCountdownView(remaining: remaining))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting
        panel.setContentSize(size)
        let screen = ScreenGeometry.dominantScreen(for: region) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? ScreenGeometry.screensUnion
        let x = min(max(region.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        let y = min(max(region.midY - size.height / 2, visible.minY + 8), visible.maxY - size.height - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.orderFrontRegardless()
    }

    private func configureFloatingPanel(_ panel: NSPanel, levelOffset: Int) {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = NSWindow.Level(rawValue: overlayLevel.rawValue + levelOffset)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
    }

    private func positionPanel(_ panel: NSPanel, relativeTo region: NSRect) {
        let screen = ScreenGeometry.dominantScreen(for: region) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? ScreenGeometry.screensUnion
        let size = panel.frame.size
        let margin: CGFloat = 10
        let x = min(max(region.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        // 全屏录制：控制条固定放在顶部居中（菜单栏下方），可拖动移开
        if let screen {
            let sf = screen.frame
            if abs(region.width - sf.width) < 1.2, abs(region.height - sf.height) < 1.2 {
                let y = visible.maxY - size.height - 8
                panel.setFrameOrigin(NSPoint(x: x, y: y))
                return
            }
        }
        let below = region.minY - margin - size.height
        let above = region.maxY + margin
        let y: CGFloat
        if below >= visible.minY + 4 {
            y = below
        } else if above + size.height <= visible.maxY - 4 {
            y = above
        } else {
            y = max(visible.minY + 8, min(region.minY + margin, visible.maxY - size.height - 8))
        }
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: - 清理

    private func hideControlBar() {
        annotationCancellables.removeAll()
        hideAnnotationOverlay()
        controlPanel?.orderOut(nil)
        controlPanel?.contentView = nil
        controlPanel = nil
        controlBarRegion = nil
    }

    private func hideBorder() {
        borderPanel?.orderOut(nil)
        borderPanel?.contentView = nil
        borderPanel = nil
    }

    private func hideCountdown() {
        countdownPanel?.orderOut(nil)
        countdownPanel?.contentView = nil
        countdownPanel = nil
    }

    private func cleanupPanels() {
        removeSetupKeyMonitor()
        setupPanel?.orderOut(nil)
        setupPanel?.contentView = nil
        setupPanel = nil
        hideControlBar()
        hideBorder()
        hideCountdown()
    }

    private func cleanupRecordingResources() {
        monitor?.stop()
        monitor = nil
        recorder = nil
        pendingRegionCG = nil
        pendingAppKitRegion = nil
        pendingDisplayID = nil
        sessionDirectory = nil
        intermediateURL = nil
        timer?.invalidate()
        timer = nil
        countdownTask?.cancel()
        countdownTask = nil
    }
}
