//
//  RecordingExporter.swift
//  职责：把中间录制视频 + 时间轴离线渲染导出为 GIF 或 MP4（可裁剪、缩放、叠加可视化效果）。
//  - 读取中间 .mov（H.264）→ 按目标帧率取帧 → 叠加效果 → 编码
//  - GIF：ImageIO 动图（循环播放、逐帧延时）
//  - MP4：AVAssetWriter H.264（+ 可选 AAC 音频轨道重编码）
//  - 全程在后台线程执行，支持进度回调与取消
//

import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class ExportCancelToken {
    private let lock = NSLock()
    private var flag = false

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        let v = flag
        lock.unlock()
        return v
    }
}

enum RecordingExporter {
    struct Options {
        var format: RecordingExportFormat = .gif
        /// 输出分辨率相对录制原像素的比例（0.25...1.0）
        var scale: Double = 1.0
        /// 导出帧率（GIF 建议 12/15，MP4 建议 30）
        var fps: Int = 15
        /// 裁剪起点（秒，媒体时间）
        var trimStart: Double = 0
        /// 裁剪终点（秒，媒体时间）
        var trimEnd: Double = 0
        var overlay: RecordingOverlaySettings = RecordingOverlaySettings()
        /// 编辑器中对镜头的逐点击设置与自定义区域放大片段
        var zoomEdits: RecordingZoomEdits = .empty
        var directory: URL
        var namePrefix: String = "Recording"
    }

    struct ExportResult {
        let url: URL
        let width: Int
        let height: Int
        let duration: Double
        let fileSize: Int64
    }

    enum ExportError: LocalizedError {
        case cancelled
        case noVideoTrack
        case readerFailed(String)
        case writerFailed(String)
        case encoderFailed
        case bufferFailed

        var errorDescription: String? {
            switch self {
            case .cancelled: return "已取消导出。"
            case .noVideoTrack: return "录制文件中没有视频轨道。"
            case .readerFailed(let msg): return "读取录制画面失败：\(msg)"
            case .writerFailed(let msg): return "写入导出文件失败：\(msg)"
            case .encoderFailed: return "GIF 编码失败。"
            case .bufferFailed: return "无法创建导出像素缓冲。"
            }
        }
    }

    /// 按格式给出推荐帧率
    static func defaultFPS(for format: RecordingExportFormat) -> Int {
        switch format {
        case .gif: return 15
        case .mp4: return 30
        }
    }

    /// 计算输出像素尺寸（偶数对齐，H.264 要求）
    static func outputSize(regionCG: CGRect, pointScale: CGFloat, scale: Double) -> (width: Int, height: Int) {
        let fullW = max(2, regionCG.width * pointScale)
        let fullH = max(2, regionCG.height * pointScale)
        var w = Int((fullW * scale).rounded())
        var h = Int((fullH * scale).rounded())
        w = max(2, w - (w % 2))
        h = max(2, h - (h % 2))
        return (w, h)
    }

    // MARK: - 入口

    /// 同步阻塞执行（请在后台任务调用）
    static func export(intermediateURL: URL,
                       timeline: RecordingTimeline,
                       options: Options,
                       cancelToken: ExportCancelToken,
                       progress: @escaping (Double) -> Void) async throws -> ExportResult {
        switch options.format {
        case .gif:
            return try exportGIF(intermediateURL: intermediateURL, timeline: timeline,
                                 options: options, cancelToken: cancelToken, progress: progress)
        case .mp4:
            return try exportMP4(intermediateURL: intermediateURL, timeline: timeline,
                                 options: options, cancelToken: cancelToken, progress: progress)
        }
    }

    // MARK: - 公共：输出路径

    private static let nameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    private static func destinationURL(options: Options) throws -> URL {
        try FileManager.default.createDirectory(at: options.directory, withIntermediateDirectories: true)
        let base = options.namePrefix + "_" + nameFormatter.string(from: Date())
        var url = options.directory.appendingPathComponent("\(base).\(options.format.fileExtension)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = options.directory.appendingPathComponent("\(base)_\(counter).\(options.format.fileExtension)")
            counter += 1
        }
        return url
    }

    // MARK: - 帧读取器

    /// 顺序读取源视频帧，并按目标时间点推进当前帧
    private final class VideoFrameReader {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let ciContext: CIContext
        private(set) var currentImage: CGImage?
        private var nextPTS: Double?
        private var nextImage: CGImage?
        private var reachedEnd = false

        init(asset: AVAsset, track: AVAssetTrack, start: Double, duration: Double) throws {
            do {
                let reader = try AVAssetReader(asset: asset)
                reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                               duration: CMTime(seconds: duration, preferredTimescale: 600))
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ])
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    throw ExportError.readerFailed("无法添加视频输出")
                }
                reader.add(output)
                guard reader.startReading() else {
                    throw ExportError.readerFailed(reader.error?.localizedDescription ?? "未知错误")
                }
                self.reader = reader
                self.output = output
                self.ciContext = CIContext(options: [.useSoftwareRenderer: false])
                try loadFirst()
            } catch let e as ExportError {
                throw e
            } catch {
                throw ExportError.readerFailed(error.localizedDescription)
            }
        }

        private func image(from sampleBuffer: CMSampleBuffer) -> CGImage? {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
            let ci = CIImage(cvPixelBuffer: pixelBuffer)
            return ciContext.createCGImage(ci, from: ci.extent)
        }

        private func readNext() -> (Double, CGImage)? {
            guard !reachedEnd else { return nil }
            guard let sb = output.copyNextSampleBuffer() else {
                reachedEnd = true
                return nil
            }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
            guard let img = image(from: sb) else { return readNext() }
            return (pts, img)
        }

        private func loadFirst() throws {
            guard let first = readNext() else {
                throw ExportError.readerFailed(reader.error?.localizedDescription ?? "无法读取首帧")
            }
            currentImage = first.1
            if let next = readNext() {
                nextPTS = next.0
                nextImage = next.1
            }
        }

        /// 读取直到包含 targetAbs 时间点的帧，并更新 currentImage
        func advance(toAbsTime targetAbs: Double) {
            while let nPts = nextPTS, nPts <= targetAbs, let nImg = nextImage {
                currentImage = nImg
                if let next = readNext() {
                    nextPTS = next.0
                    nextImage = next.1
                } else {
                    nextPTS = nil
                    nextImage = nil
                }
            }
        }

        func cancel() {
            if reader.status == .reading {
                reader.cancelReading()
            }
        }
    }

    // MARK: - GIF

    private static func exportGIF(intermediateURL: URL,
                                  timeline: RecordingTimeline,
                                  options: Options,
                                  cancelToken: ExportCancelToken,
                                  progress: @escaping (Double) -> Void) throws -> ExportResult {
        let asset = AVURLAsset(url: intermediateURL)
        let videoTracks = asset.tracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw ExportError.noVideoTrack }

        // GIF 帧延时精度为 1/100 秒：先量化延时，再按实际帧率采样渲染，保证动画时长与节奏一致
        let requestedFPS = max(2, min(options.fps, 30))
        let delayCentiseconds = max(2, Int((100.0 / Double(requestedFPS)).rounded()))
        let fps = 100.0 / Double(delayCentiseconds)
        let trimStart = max(0, min(options.trimStart, timeline.duration))
        let trimEnd = max(trimStart + 0.05, min(options.trimEnd, timeline.duration))
        let duration = trimEnd - trimStart
        let frameCount = max(1, Int(ceil(duration * fps)))

        let size = outputSize(regionCG: timeline.regionCG, pointScale: timeline.pointScale, scale: options.scale)
        let outW = size.width
        let outH = size.height

        let url = try destinationURL(options: options)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL,
                                                               UTType.gif.identifier as CFString,
                                                               frameCount, nil) else {
            throw ExportError.encoderFailed
        }
        let globalProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
            kCGImagePropertyGIFHasGlobalColorMap: false
        ]
        CGImageDestinationSetProperties(destination, globalProps as CFDictionary)

        let frameDelay = Double(delayCentiseconds) / 100.0
        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
                kCGImagePropertyGIFDelayTime: frameDelay
            ]
        ]

        let reader: VideoFrameReader
        do {
            reader = try VideoFrameReader(asset: asset, track: videoTrack,
                                          start: trimStart, duration: duration)
        } catch let e as ExportError {
            throw e
        } catch {
            throw ExportError.readerFailed(error.localizedDescription)
        }
        defer { reader.cancel() }
        let cameraPlan = RecordingCameraPlan.build(timeline: timeline, settings: options.overlay, zoomEdits: options.zoomEdits)

        for i in 0..<frameCount {
            if cancelToken.isCancelled {
                try? FileManager.default.removeItem(at: url)
                throw ExportError.cancelled
            }
            let outTime = Double(i) / fps
            let absTime = trimStart + outTime
            reader.advance(toAbsTime: absTime)
            guard let base = reader.currentImage else { continue }
            guard let rendered = RecordingOverlayRenderer.renderFrame(base: base,
                                                                     timeline: timeline,
                                                                     settings: options.overlay,
                                                                     at: absTime,
                                                                     outputWidth: outW,
                                                                     outputHeight: outH,
                                                                     cameraPlan: cameraPlan) else { continue }
            CGImageDestinationAddImage(destination, rendered, frameProps as CFDictionary)
            progress(min(1.0, Double(i + 1) / Double(frameCount)))
        }

        guard CGImageDestinationFinalize(destination) else {
            throw ExportError.encoderFailed
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return ExportResult(url: url, width: outW, height: outH, duration: duration, fileSize: fileSize)
    }

    // MARK: - MP4

    private static func exportMP4(intermediateURL: URL,
                                  timeline: RecordingTimeline,
                                  options: Options,
                                  cancelToken: ExportCancelToken,
                                  progress: @escaping (Double) -> Void) throws -> ExportResult {
        let asset = AVURLAsset(url: intermediateURL)
        let videoTracks = asset.tracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw ExportError.noVideoTrack }

        let fps = max(5, min(options.fps, 60))
        let trimStart = max(0, min(options.trimStart, timeline.duration))
        let trimEnd = max(trimStart + 0.05, min(options.trimEnd, timeline.duration))
        let duration = trimEnd - trimStart
        let frameCount = max(1, Int(ceil(duration * Double(fps))))

        let size = outputSize(regionCG: timeline.regionCG, pointScale: timeline.pointScale, scale: options.scale)
        let outW = size.width
        let outH = size.height

        let url = try destinationURL(options: options)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            throw ExportError.writerFailed(error.localizedDescription)
        }

        let bitrate = max(1_500_000, Int(Double(outW * outH * fps) * 0.12))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: max(1, fps * 2),
                AVVideoExpectedSourceFrameRateKey: fps
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput,
                                                           sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        guard writer.canAdd(videoInput) else {
            throw ExportError.writerFailed("无法添加视频轨道")
        }
        writer.add(videoInput)

        // 音频轨道（可选）
        var audioInput: AVAssetWriterInput?
        var audioReader: AVAssetReader?
        var audioOutput: AVAssetReaderTrackOutput?
        var hasAudio = false
        if timeline.hasAudio, let audioTrack = asset.tracks(withMediaType: .audio).first {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                if let r = try? AVAssetReader(asset: asset) {
                    r.timeRange = CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                                              duration: CMTime(seconds: duration, preferredTimescale: 600))
                    let pcmSettings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatLinearPCM,
                        AVSampleRateKey: 48000,
                        AVNumberOfChannelsKey: 2,
                        AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true,
                        AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false
                    ]
                    let out = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: pcmSettings)
                    out.alwaysCopiesSampleData = false
                    if r.canAdd(out) {
                        r.add(out)
                        if r.startReading() {
                            audioInput = input
                            audioReader = r
                            audioOutput = out
                            hasAudio = true
                        }
                    }
                }
            }
        }

        guard writer.startWriting() else {
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "未知错误")
        }
        writer.startSession(atSourceTime: .zero)

        // 音频写入线程（无音频时不创建信号量，避免消耗后计数小于初始值触发 libdispatch 断言）
        var audioDone: DispatchSemaphore?
        if hasAudio, let audioInput, let audioOutput {
            let semaphore = DispatchSemaphore(value: 0)
            audioDone = semaphore
            let shiftedStart = CMTime(seconds: trimStart, preferredTimescale: 48000)
            DispatchQueue.global(qos: .userInitiated).async {
                defer { semaphore.signal() }
                while let sb = audioOutput.copyNextSampleBuffer() {
                    if cancelToken.isCancelled { break }
                    let pts = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sb), shiftedStart)
                    let newPTS = CMTimeMaximum(pts, .zero)
                    let dur = CMSampleBufferGetDuration(sb)
                    var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: newPTS, decodeTimeStamp: .invalid)
                    var shifted: CMSampleBuffer?
                    if CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                                             sampleBuffer: sb,
                                                             sampleTimingEntryCount: 1,
                                                             sampleTimingArray: &timing,
                                                             sampleBufferOut: &shifted) == noErr,
                       let shifted {
                        while !audioInput.isReadyForMoreMediaData {
                            if cancelToken.isCancelled || writer.status == .failed || writer.status == .cancelled { break }
                            usleep(3000)
                        }
                        if cancelToken.isCancelled || writer.status == .failed || writer.status == .cancelled { break }
                        audioInput.append(shifted)
                    }
                }
                audioInput.markAsFinished()
            }
        }

        let reader: VideoFrameReader
        do {
            reader = try VideoFrameReader(asset: asset, track: videoTrack,
                                          start: trimStart, duration: duration)
        } catch {
            writer.cancelWriting()
            audioReader?.cancelReading()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        defer { reader.cancel() }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let cameraPlan = RecordingCameraPlan.build(timeline: timeline, settings: options.overlay, zoomEdits: options.zoomEdits)

        for i in 0..<frameCount {
            if cancelToken.isCancelled {
                reader.cancel()
                audioReader?.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: url)
                throw ExportError.cancelled
            }
            let outTime = Double(i) / Double(fps)
            let absTime = trimStart + outTime
            reader.advance(toAbsTime: absTime)
            guard let base = reader.currentImage,
                  let rendered = RecordingOverlayRenderer.renderFrame(base: base,
                                                                       timeline: timeline,
                                                                       settings: options.overlay,
                                                                       at: absTime,
                                                                       outputWidth: outW,
                                                                       outputHeight: outH,
                                                                       cameraPlan: cameraPlan) else { continue }

            while !videoInput.isReadyForMoreMediaData {
                if cancelToken.isCancelled || writer.status == .failed { break }
                usleep(3000)
            }
            if cancelToken.isCancelled || writer.status == .failed { break }
            guard let pool = adaptor.pixelBufferPool else {
                throw ExportError.bufferFailed
            }
            var pixelBufferOut: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBufferOut)
            guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
                throw ExportError.bufferFailed
            }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
               let ctx = CGContext(data: baseAddress,
                                   width: outW,
                                   height: outH,
                                   bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                   space: colorSpace,
                                   bitmapInfo: bitmapInfo) {
                ctx.draw(rendered, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let pts = CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps))
            adaptor.append(pixelBuffer, withPresentationTime: pts)
            progress(min(1.0, Double(i + 1) / Double(frameCount) * 0.98))
        }

        videoInput.markAsFinished()
        audioDone?.wait()
        let finishSemaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
            finishSemaphore.signal()
        }
        finishSemaphore.wait()
        if writer.status == .failed {
            try? FileManager.default.removeItem(at: url)
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "未知错误")
        }
        progress(1.0)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return ExportResult(url: url, width: outW, height: outH, duration: duration, fileSize: fileSize)
    }

}
