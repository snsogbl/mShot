//
//  RecordingAudioMixer.swift
//  职责：把系统声音（48k 立体声 float PCM）与麦克风（48k 单声道 PCM）按时间轴混合成
//        单条 48k 立体声 PCM，再交给 AVAssetWriter 编码为 AAC。
//  - 所有状态在内部串行队列访问，可由系统声音/麦克风两个采集队列并发投递
//  - 按时间轴帧号叠加，不依赖两路回调到达顺序，避免同时录音时丢帧或错位
//

import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation

final class RecordingAudioMixer {
    enum Source: Hashable {
        case system
        case microphone
    }

    static let sampleRate = 48000
    private static let chunkFrames = 960 // 20ms @ 48k

    private let input: AVAssetWriterInput
    private let queue = DispatchQueue(label: "mShot.recording.audio.mixer")
    private let formatDescription: CMAudioFormatDescription?
    private let sources: Set<Source>
    private let microphoneGain: Float
    private let systemGain: Float

    // 以下状态只在 queue 上访问
    private var pending: [Float] = []      // 交错立体声，pendingStartFrame 为 pending[0] 对应的绝对帧号
    private var pendingStartFrame = 0
    private var emitCursorFrame = 0
    private var systemEndFrame: Int?
    private var microphoneEndFrame: Int?
    private var isFailed = false
    private var isFinished = false

    init(input: AVAssetWriterInput,
         sources: Set<Source> = [.system, .microphone],
         microphoneGain: Float = 1,
         systemGain: Float = 1) {
        self.input = input
        self.sources = sources
        self.microphoneGain = max(0, microphoneGain)
        self.systemGain = max(0, systemGain)
        self.formatDescription = Self.makeFormatDescription()
    }

    /// 投递一个采集到的音频缓冲；startMediaTime 为该缓冲起点对应的录制媒体时间（秒）
    func ingest(_ sampleBuffer: CMSampleBuffer, source: Source, startMediaTime: Double) {
        queue.async { [weak self] in
            self?.process(sampleBuffer, source: source, startMediaTime: startMediaTime)
        }
    }

    /// 停止采集后调用：把尚未写出的尾部数据全部刷入 writer，并等待所有已投递缓冲处理完
    func finish() {
        queue.sync {
            guard !isFinished else { return }
            isFinished = true
            emitReady(flush: true)
        }
    }

    /// 取消录制：丢弃缓冲，不再写入
    func cancel() {
        queue.sync {
            isFinished = true
            pending.removeAll()
        }
    }

    // MARK: - 队列内处理

    private func process(_ sampleBuffer: CMSampleBuffer, source: Source, startMediaTime: Double) {
        guard !isFinished, !isFailed else { return }
        guard let decoded = Self.decodeStereoPCM(from: sampleBuffer) else { return }
        let frames = decoded.frames
        guard frames > 0 else { return }

        let startFrame = Int((startMediaTime * Double(Self.sampleRate)).rounded())
        let endFrame = startFrame + frames

        switch source {
        case .system:
            systemEndFrame = max(systemEndFrame ?? endFrame, endFrame)
        case .microphone:
            microphoneEndFrame = max(microphoneEndFrame ?? endFrame, endFrame)
        }

        // 只混合尚未写出的时间区间
        guard endFrame > pendingStartFrame else {
            emitReady(flush: false)
            return
        }
        let skipFrames = max(0, pendingStartFrame - startFrame)
        guard skipFrames < frames else {
            emitReady(flush: false)
            return
        }
        let writeStartFrame = startFrame + skipFrames
        let writeFrames = frames - skipFrames

        let neededFrames = writeStartFrame + writeFrames - pendingStartFrame
        let neededSamples = max(0, neededFrames * 2 - pending.count)
        if neededSamples > 0 {
            pending.append(contentsOf: repeatElement(Float(0), count: neededSamples))
        }

        let offsetSamples = (writeStartFrame - pendingStartFrame) * 2
        let sourceOffsetSamples = skipFrames * 2
        let count = writeFrames * 2
        let gain: Float = source == .microphone ? microphoneGain : systemGain
        decoded.samples.withUnsafeBufferPointer { src in
            let base = src.baseAddress!.advanced(by: sourceOffsetSamples)
            for i in 0..<count {
                pending[offsetSamples + i] += base[i] * gain
            }
        }

        emitReady(flush: false)
    }

    private func endFrame(for source: Source) -> Int? {
        switch source {
        case .system: return systemEndFrame
        case .microphone: return microphoneEndFrame
        }
    }

    private func emitReady(flush: Bool) {
        let safeEnd: Int
        if flush {
            let ends = sources.compactMap { endFrame(for: $0) }
            safeEnd = ends.max() ?? 0
        } else {
            // 非刷尾阶段必须所有启用的音源都已到达同一时间点，保证同一帧已混合完整
            var minEnd: Int?
            for source in sources {
                guard let end = endFrame(for: source) else { return }
                minEnd = min(minEnd ?? end, end)
            }
            safeEnd = minEnd ?? 0
        }
        guard safeEnd > emitCursorFrame else { return }

        while !isFailed, emitCursorFrame + Self.chunkFrames <= safeEnd {
            if !emitChunk(frames: Self.chunkFrames) { break }
        }
        if flush, !isFailed, emitCursorFrame < safeEnd {
            _ = emitChunk(frames: safeEnd - emitCursorFrame)
        }
        compactConsumed()
    }

    private func emitChunk(frames: Int) -> Bool {
        guard frames > 0 else { return true }
        // 等待 writer 就绪（短暂自旋；音频缓冲都在后台队列，不阻塞主线程）
        var waited = 0
        while !input.isReadyForMoreMediaData && waited < 100 {
            usleep(1000)
            waited += 1
        }
        guard input.isReadyForMoreMediaData else { return false }

        let offsetFrames = emitCursorFrame - pendingStartFrame
        guard offsetFrames >= 0 else { return false }
        let offsetSamples = offsetFrames * 2
        var chunk = [Float](repeating: 0, count: frames * 2)
        if offsetSamples < pending.count {
            let available = min(frames * 2, pending.count - offsetSamples)
            for i in 0..<available {
                let v = pending[offsetSamples + i]
                chunk[i] = min(1, max(-1, v))
            }
        }
        let pts = CMTime(value: CMTimeValue(emitCursorFrame), timescale: CMTimeScale(Self.sampleRate))
        guard let sampleBuffer = Self.makeSampleBuffer(samples: chunk, frames: frames,
                                                       pts: pts, formatDescription: formatDescription) else {
            isFailed = true
            return false
        }
        if input.append(sampleBuffer) {
            emitCursorFrame += frames
            return true
        } else {
            isFailed = true
            return false
        }
    }

    private func compactConsumed() {
        let dropFrames = emitCursorFrame - pendingStartFrame
        guard dropFrames > 0 else { return }
        let dropSamples = min(pending.count, dropFrames * 2)
        if dropSamples > 0 {
            pending.removeFirst(dropSamples)
            pendingStartFrame += dropSamples / 2
        }
    }

    // MARK: - PCM 解码（float32 / int16，单声道/立体声，交错/分离）

    private static func decodeStereoPCM(from sampleBuffer: CMSampleBuffer) -> (frames: Int, samples: [Float])? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(asbd.mChannelsPerFrame)
        let bits = Int(asbd.mBitsPerChannel)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard frames > 0, channels == 1 || channels == 2, bits == 16 || (bits == 32 && isFloat) else { return nil }

        let listSize = MemoryLayout<AudioBufferList>.size + max(0, channels - 1) * MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let ablPointer = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retainedBlockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPointer,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &retainedBlockBuffer)
        guard status == noErr else { return nil }
        _ = retainedBlockBuffer // 保持数据有效直到本函数结束
        let list = UnsafeMutableAudioBufferListPointer(ablPointer)
        guard list.count > 0 else { return nil }

        var out = [Float](repeating: 0, count: frames * 2)
        func fillFloat(interleaved: Bool) {
            if interleaved || list.count < channels {
                guard let data = list[0].mData else { return }
                let ptr = data.assumingMemoryBound(to: Float.self)
                let available = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
                for f in 0..<frames {
                    if channels == 1 {
                        let idx = f
                        guard idx < available else { break }
                        let v = ptr[idx]
                        out[f * 2] = v
                        out[f * 2 + 1] = v
                    } else {
                        let idx = f * 2
                        guard idx + 1 < available else { break }
                        out[f * 2] = ptr[idx]
                        out[f * 2 + 1] = ptr[idx + 1]
                    }
                }
            } else {
                guard let leftData = list[0].mData else { return }
                let leftPtr = leftData.assumingMemoryBound(to: Float.self)
                let leftAvail = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
                let rightPtr: UnsafePointer<Float>?
                let rightAvail: Int
                if channels > 1, list.count > 1, let rightData = list[1].mData {
                    rightPtr = UnsafePointer(rightData.assumingMemoryBound(to: Float.self))
                    rightAvail = Int(list[1].mDataByteSize) / MemoryLayout<Float>.size
                } else {
                    rightPtr = nil
                    rightAvail = leftAvail
                }
                for f in 0..<frames {
                    let l = f < leftAvail ? leftPtr[f] : 0
                    let r = (f < rightAvail ? rightPtr?[f] : nil) ?? l
                    out[f * 2] = l
                    out[f * 2 + 1] = r
                }
            }
        }
        func fillInt16(interleaved: Bool) {
            func norm(_ v: Int16) -> Float { Float(v) / 32768.0 }
            if interleaved || list.count < channels {
                guard let data = list[0].mData else { return }
                let ptr = data.assumingMemoryBound(to: Int16.self)
                let available = Int(list[0].mDataByteSize) / MemoryLayout<Int16>.size
                for f in 0..<frames {
                    if channels == 1 {
                        let idx = f
                        guard idx < available else { break }
                        let v = norm(ptr[idx])
                        out[f * 2] = v
                        out[f * 2 + 1] = v
                    } else {
                        let idx = f * 2
                        guard idx + 1 < available else { break }
                        out[f * 2] = norm(ptr[idx])
                        out[f * 2 + 1] = norm(ptr[idx + 1])
                    }
                }
            } else {
                guard let leftData = list[0].mData else { return }
                let leftPtr = leftData.assumingMemoryBound(to: Int16.self)
                let leftAvail = Int(list[0].mDataByteSize) / MemoryLayout<Int16>.size
                let rightPtr: UnsafePointer<Int16>?
                let rightAvail: Int
                if channels > 1, list.count > 1, let rightData = list[1].mData {
                    rightPtr = UnsafePointer(rightData.assumingMemoryBound(to: Int16.self))
                    rightAvail = Int(list[1].mDataByteSize) / MemoryLayout<Int16>.size
                } else {
                    rightPtr = nil
                    rightAvail = leftAvail
                }
                for f in 0..<frames {
                    let l = f < leftAvail ? norm(leftPtr[f]) : 0
                    let r = (f < rightAvail ? rightPtr.map { norm($0[f]) } : nil) ?? l
                    out[f * 2] = l
                    out[f * 2 + 1] = r
                }
            }
        }

        let planar = isNonInterleaved || list.count >= channels
        if isFloat {
            fillFloat(interleaved: !planar)
        } else {
            fillInt16(interleaved: !planar)
        }
        return (frames, out)
    }

    // MARK: - 构造输出 SampleBuffer

    private static func makeFormatDescription() -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                    asbd: &asbd,
                                                    layoutSize: 0,
                                                    layout: nil,
                                                    magicCookieSize: 0,
                                                    magicCookie: nil,
                                                    extensions: nil,
                                                    formatDescriptionOut: &desc)
        return status == noErr ? desc : nil
    }

    private static func makeSampleBuffer(samples: [Float], frames: Int,
                                         pts: CMTime,
                                         formatDescription: CMAudioFormatDescription?) -> CMSampleBuffer? {
        guard let formatDescription, frames > 0 else { return nil }
        let byteCount = frames * 2 * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        guard CMBlockBufferAssureBlockMemory(blockBuffer) == kCMBlockBufferNoErr else { return nil }
        var dataPointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                          totalLengthOut: nil, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
              let dataPointer else { return nil }
        let dest = UnsafeMutableRawPointer(dataPointer).bindMemory(to: Float.self, capacity: frames * 2)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                dest.update(from: base, count: frames * 2)
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: frames,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer)
        return status == noErr ? sampleBuffer : nil
    }
}
