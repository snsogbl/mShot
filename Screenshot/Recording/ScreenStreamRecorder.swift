//
//  ScreenStreamRecorder.swift
//  职责：ScreenCaptureKit 区域流式录制，实时写入中间 .mov 文件。
//  - 视频：SCStream(.screen) → AVAssetWriter(H.264) 像素缓冲适配器
//  - 音频：可选麦克风（AVCaptureSession）或系统声音（SCStream .audio），默认不录
//  - 通过 RecordingClock 统一媒体时间，暂停期间丢弃帧与音频，恢复后时间轴无缝续接
//  - 过滤器中排除本应用自身，保证红框/控制条/倒计时不会被录进画面
//

import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import ScreenCaptureKit

/// 共享录制时钟：统一视频帧、音频与输入事件的媒体时间（已剔除暂停区间）
final class RecordingClock {
    private let lock = NSLock()
    private var startHost: Double?
    private var openPauseStart: Double?
    private var intervals: [(start: Double, end: Double)] = []
    private var pausedAccum: Double = 0
    private var finalizedDuration: Double?

    @discardableResult
    func start(at host: Double = CACurrentMediaTime()) -> Double {
        lock.lock()
        startHost = host
        openPauseStart = nil
        intervals.removeAll()
        pausedAccum = 0
        finalizedDuration = nil
        lock.unlock()
        return host
    }

    var startHostTime: Double? {
        lock.lock()
        let v = startHost
        lock.unlock()
        return v
    }

    func pause(at host: Double = CACurrentMediaTime()) {
        lock.lock()
        if openPauseStart == nil { openPauseStart = host }
        lock.unlock()
    }

    func resume(at host: Double = CACurrentMediaTime()) {
        lock.lock()
        if let s = openPauseStart {
            intervals.append((s, host))
            pausedAccum += max(0, host - s)
            openPauseStart = nil
        }
        lock.unlock()
    }

    var isPaused: Bool {
        lock.lock()
        let p = openPauseStart != nil
        lock.unlock()
        return p
    }

    /// 当前媒体时间（暂停中返回 nil）
    func currentMediaTime(at host: Double = CACurrentMediaTime()) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard openPauseStart == nil, let startHost else { return nil }
        return max(0, host - startHost - pausedAccum)
    }

    /// 把 host 时间换算为媒体时间；若该事件发生在暂停期间则返回 nil
    func convert(host: Double) -> Double? {
        guard let media = convertUnclamped(host: host) else { return nil }
        return max(0, media)
    }

    /// 同 convert，但不把录制开始前的负值截断为 0（供音频按采样点精确对齐/裁剪）
    func convertUnclamped(host: Double) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let startHost else { return nil }
        if let s = openPauseStart, host >= s { return nil }
        for (s, e) in intervals {
            if host >= s && host <= e { return nil }
        }
        var paused = 0.0
        for (s, e) in intervals where host > e {
            paused += (e - s)
        }
        return host - startHost - paused
    }

    /// 结束录制并冻结时长
    @discardableResult
    func finalize(at host: Double = CACurrentMediaTime()) -> Double {
        lock.lock()
        if let s = openPauseStart {
            intervals.append((s, host))
            pausedAccum += max(0, host - s)
            openPauseStart = nil
        }
        let duration: Double
        if let startHost {
            duration = max(0, host - startHost - pausedAccum)
        } else {
            duration = 0
        }
        finalizedDuration = duration
        lock.unlock()
        return duration
    }
}

final class ScreenStreamRecorder: NSObject {
    struct Configuration {
        let regionCG: CGRect          // 整数点对齐、CG 全局坐标（左上原点）
        let displayID: CGDirectDisplayID
        let scale: CGFloat
        let pixelWidth: Int
        let pixelHeight: Int
        let fps: Int
        let audioSource: RecordingAudioSource
        let microphoneGain: Double
        let systemAudioGain: Double
        let outputURL: URL
    }

    enum RecorderError: LocalizedError {
        case noDisplay
        case permissionDenied
        case microphoneDenied
        case writerSetupFailed(String)
        case startFailed(String)

        var errorDescription: String? {
            switch self {
            case .noDisplay:
                return "找不到录制区域所在的显示器，请检查多屏配置后重试。"
            case .permissionDenied:
                return "未获得屏幕录制权限。请到 系统设置 → 隐私与安全性 → 屏幕录制 授权后重试。"
            case .microphoneDenied:
                return "未获得麦克风权限。请到 系统设置 → 隐私与安全性 → 麦克风 授权后重试，或在录制选项中选择「不录音频」。"
            case .writerSetupFailed(let msg):
                return "无法创建录制文件：\(msg)"
            case .startFailed(let msg):
                return "无法开始录制：\(msg)"
            }
        }
    }

    let config: Configuration
    let clock: RecordingClock
    var onStreamStoppedWithError: ((Error) -> Void)?

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var captureSession: AVCaptureSession?
    private var micOutput: AVCaptureAudioDataOutput?
    private var audioMixer: RecordingAudioMixer?

    private let videoQueue = DispatchQueue(label: "mShot.recording.video")
    private let audioQueue = DispatchQueue(label: "mShot.recording.audio")
    private let micQueue = DispatchQueue(label: "mShot.recording.mic")
    private let stateLock = NSLock()
    private var lastVideoPTS: Double = -1
    private var hasWrittenFrame = false
    private var isStopping = false
    // 冷启动首帧保护：SCStream 刚启动时偶尔会先吐出一帧全黑/空白画面，丢弃后再开始计时与写入
    private var awaitingFirstUsableFrame = true
    private var warmupDeadline: Double = 0
    private var firstUsableFrameReady = false

    init(config: Configuration, clock: RecordingClock) {
        self.config = config
        self.clock = clock
        super.init()
    }

    // MARK: - 启动

    /// 启动采集，返回实际开始录制的 host 时间
    @discardableResult
    func start() async throws -> Double {
        if !CGPreflightScreenCaptureAccess() {
            if !CGRequestScreenCaptureAccess() {
                throw RecorderError.permissionDenied
            }
        }

        // 麦克风权限在启动流之前处理，避免录到一半失败
        if config.audioSource.usesMicrophone {
            try await requestMicrophoneAccess()
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw RecorderError.startFailed(error.localizedDescription)
        }

        guard let display = content.displays.first(where: { $0.displayID == config.displayID }) else {
            throw RecorderError.noDisplay
        }
        guard let screen = ScreenGeometry.screen(for: config.displayID) else {
            throw RecorderError.noDisplay
        }
        let screenFrameCG = ScreenGeometry.cgRect(fromAppKit: screen.frame)
        let localRect = CGRect(x: config.regionCG.minX - screenFrameCG.minX,
                               y: config.regionCG.minY - screenFrameCG.minY,
                               width: config.regionCG.width,
                               height: config.regionCG.height)

        try setupWriter()
        if config.audioSource != .none, let audioInput {
            var sources: Set<RecordingAudioMixer.Source> = []
            if config.audioSource.usesSystemAudio { sources.insert(.system) }
            if config.audioSource.usesMicrophone { sources.insert(.microphone) }
            audioMixer = RecordingAudioMixer(input: audioInput,
                                             sources: sources,
                                             microphoneGain: Float(config.microphoneGain),
                                             systemGain: Float(config.systemAudioGain))
        }

        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        let streamConfig = SCStreamConfiguration()
        streamConfig.sourceRect = localRect
        streamConfig.width = config.pixelWidth
        streamConfig.height = config.pixelHeight
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        streamConfig.queueDepth = 5
        streamConfig.showsCursor = true
        streamConfig.captureResolution = .best
        streamConfig.backgroundColor = .clear
        if config.audioSource.usesSystemAudio {
            streamConfig.capturesAudio = true
            streamConfig.sampleRate = 48000
            streamConfig.channelCount = 2
            streamConfig.excludesCurrentProcessAudio = true
        }

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            if config.audioSource.usesSystemAudio {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }
        } catch {
            writer?.cancelWriting()
            throw RecorderError.startFailed(error.localizedDescription)
        }

        if config.audioSource.usesMicrophone {
            try await startMicrophoneCapture()
        }

        // 先不启动时钟，等第一帧可用画面到达后再开始计时与写入
        stateLock.lock()
        awaitingFirstUsableFrame = true
        firstUsableFrameReady = false
        warmupDeadline = CACurrentMediaTime() + 0.45
        stateLock.unlock()
        do {
            try await stream.startCapture()
        } catch {
            stopMicrophoneCapture()
            audioMixer?.cancel()
            audioMixer = nil
            writer?.cancelWriting()
            throw RecorderError.startFailed(error.localizedDescription)
        }
        self.stream = stream

        // 等待首帧有效画面（通常 < 100ms）；超时则强制开始，后续帧按正常时间写入
        let waitDeadline = Date().addingTimeInterval(1.2)
        while Date() < waitDeadline {
            stateLock.lock()
            let ready = firstUsableFrameReady
            stateLock.unlock()
            if ready { break }
            try? await Task.sleep(nanoseconds: 4_000_000)
        }
        stateLock.lock()
        if !firstUsableFrameReady {
            awaitingFirstUsableFrame = false
            firstUsableFrameReady = true
            stateLock.unlock()
            clock.start()
        } else {
            stateLock.unlock()
        }
        return clock.startHostTime ?? CACurrentMediaTime()
    }

    private func setupWriter() throws {
        let url = config.outputURL
        try? FileManager.default.removeItem(at: url)
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            let bitrate = max(2_000_000, config.pixelWidth * config.pixelHeight * config.fps / 5)
            let compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: max(1, config.fps * 2),
                AVVideoExpectedSourceFrameRateKey: config.fps
            ]
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: config.pixelWidth,
                AVVideoHeightKey: config.pixelHeight,
                AVVideoCompressionPropertiesKey: compression
            ]
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(videoInput) else {
                throw RecorderError.writerSetupFailed("无法添加视频轨道")
            }
            writer.add(videoInput)

            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: videoInput,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: config.pixelWidth,
                    kCVPixelBufferHeightKey as String: config.pixelHeight,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:]
                ])

            if config.audioSource != .none {
                // 统一编码为 AAC：系统声音原始缓冲是 32-bit float PCM，直接 passthrough
                // 会导致 AVAssetWriter 拒绝写入并让整个 writer 失败（视频帧也随之写不进去）。
                // 所有音源都先经混音器统一输出 48k 立体声 PCM（单声道麦克风复制到左右声道）
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128000
                ]
                let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                audioInput.expectsMediaDataInRealTime = true
                if writer.canAdd(audioInput) {
                    writer.add(audioInput)
                    self.audioInput = audioInput
                }
            }

            guard writer.startWriting() else {
                throw RecorderError.writerSetupFailed(writer.error?.localizedDescription ?? "未知错误")
            }
            writer.startSession(atSourceTime: .zero)

            self.writer = writer
            self.videoInput = videoInput
            self.pixelAdaptor = adaptor
        } catch let err as RecorderError {
            throw err
        } catch {
            throw RecorderError.writerSetupFailed(error.localizedDescription)
        }
    }

    // MARK: - 暂停 / 恢复

    func pause() {
        clock.pause()
    }

    func resume() {
        clock.resume()
    }

    // MARK: - 停止

    /// 停止录制并完成文件写入，返回有效时长（秒）
    @discardableResult
    func stop() async -> Double {
        stateLock.lock()
        if isStopping {
            stateLock.unlock()
            return 0
        }
        isStopping = true
        stateLock.unlock()

        let duration = clock.finalize()

        if let stream {
            _ = try? await stream.stopCapture()
        }
        self.stream = nil
        stopMicrophoneCapture()
        audioMixer?.finish()
        audioMixer = nil

        guard let writer else { return duration }
        if writer.status == .writing {
            stateLock.lock()
            let wrote = hasWrittenFrame
            stateLock.unlock()
            videoInput?.markAsFinished()
            audioInput?.markAsFinished()
            if !wrote {
                writer.cancelWriting()
            } else {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    writer.finishWriting {
                        cont.resume()
                    }
                }
            }
        }
        self.writer = nil
        self.videoInput = nil
        self.pixelAdaptor = nil
        self.audioInput = nil
        return duration
    }

    // MARK: - 麦克风

    private func requestMicrophoneAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            let granted = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            }
            if !granted { throw RecorderError.microphoneDenied }
        default:
            throw RecorderError.microphoneDenied
        }
    }

    private func startMicrophoneCapture() async throws {
        guard let device = AVCaptureDevice.default(for: .audio) else {
            throw RecorderError.microphoneDenied
        }
        let session = AVCaptureSession()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw RecorderError.startFailed("无法添加麦克风输入")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(self, queue: micQueue)
        guard session.canAddOutput(output) else {
            throw RecorderError.startFailed("无法添加麦克风输出")
        }
        session.addOutput(output)
        session.commitConfiguration()

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                session.startRunning()
                cont.resume()
            }
        }
        self.captureSession = session
        self.micOutput = output
    }

    private func stopMicrophoneCapture() {
        guard let session = captureSession else { return }
        micOutput?.setSampleBufferDelegate(nil, queue: nil)
        captureSession = nil
        micOutput = nil
        DispatchQueue.global(qos: .utility).async {
            session.stopRunning()
        }
    }

    // MARK: - 采样处理

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()

        stateLock.lock()
        let waiting = awaitingFirstUsableFrame
        let deadline = warmupDeadline
        stateLock.unlock()

        if waiting {
            // 丢弃冷启动阶段的全黑空白帧（超过预热时限则接受，兼容本来就是纯黑画面的场景）
            if now < deadline, Self.isBlankFrame(imageBuffer) {
                return
            }
            stateLock.lock()
            if awaitingFirstUsableFrame {
                awaitingFirstUsableFrame = false
                stateLock.unlock()
                clock.start(at: now)
                stateLock.lock()
                firstUsableFrameReady = true
                stateLock.unlock()
            } else {
                stateLock.unlock()
            }
        }

        guard let clockTime = clock.currentMediaTime() else { return }

        stateLock.lock()
        if isStopping || clockTime <= lastVideoPTS {
            stateLock.unlock()
            return
        }
        lastVideoPTS = clockTime
        stateLock.unlock()

        guard let adaptor = pixelAdaptor, let input = videoInput, input.isReadyForMoreMediaData else { return }
        let pts = CMTime(seconds: clockTime, preferredTimescale: 600)
        if adaptor.append(imageBuffer, withPresentationTime: pts) {
            stateLock.lock()
            hasWrittenFrame = true
            stateLock.unlock()
        }
    }

    private func audioStartMediaTime(for sampleBuffer: CMSampleBuffer) -> Double? {
        let duration = CMTimeGetSeconds(CMSampleBufferGetDuration(sampleBuffer))
        let dur = (duration.isFinite && duration > 0) ? duration : (1.0 / 48000.0)
        // 采集缓冲自带的 PTS 与 host clock（CACurrentMediaTime）同源且逐缓冲严格连续；
        // 用它对齐可以避免回调线程调度抖动造成缓冲重叠/空隙（听感上就是杂音、爆音）。
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if pts.isValid, pts.seconds > 0, abs(pts.seconds - CACurrentMediaTime()) < 30 {
            if let media = clock.convertUnclamped(host: pts.seconds) {
                return media
            }
            // PTS 落在暂停区间：丢弃该缓冲
            return nil
        }
        // 兜底：极少数没有 host PTS 的缓冲按回调时间倒推
        let now = CACurrentMediaTime()
        guard let media = clock.currentMediaTime(at: now) else { return nil }
        return media - dur
    }

    /// 采集到的音频缓冲统一交给混音器按时间轴混合并写入 AAC 音轨
    private func handleCapturedAudio(_ sampleBuffer: CMSampleBuffer, source: RecordingAudioMixer.Source) {
        stateLock.lock()
        let mixer = isStopping ? nil : audioMixer
        stateLock.unlock()
        guard let mixer else { return }
        guard let start = audioStartMediaTime(for: sampleBuffer) else { return }
        mixer.ingest(sampleBuffer, source: source, startMediaTime: start)
    }

    /// 抽样检测 BGRA 像素缓冲是否为全黑/空白帧（冷启动首帧常见）
    private static func isBlankFrame(_ pixelBuffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return false }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return true }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0 else { return true }

        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        let stepX = max(1, width / 24)
        let stepY = max(1, height / 24)
        var y = 0
        while y < height {
            let row = ptr.advanced(by: y * bytesPerRow)
            var x = 0
            while x < width {
                let pixel = row.advanced(by: x * 4)
                // BGRA：任一颜色通道明显非黑即视为有画面内容
                if pixel[0] > 4 || pixel[1] > 4 || pixel[2] > 4 {
                    return false
                }
                x += stepX
            }
            y += stepY
        }
        return true
    }

}

// MARK: - SCStreamOutput / SCStreamDelegate

extension ScreenStreamRecorder: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        switch outputType {
        case .screen:
            // 只处理完整帧
            guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let attachments = attachmentsArray.first,
                  let statusRaw = attachments[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete else { return }
            handleVideo(sampleBuffer)
        case .audio:
            handleCapturedAudio(sampleBuffer, source: .system)
        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamStoppedWithError?(error)
    }
}

// MARK: - 麦克风输出

extension ScreenStreamRecorder: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        handleCapturedAudio(sampleBuffer, source: .microphone)
    }
}
