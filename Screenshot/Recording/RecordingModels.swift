//
//  RecordingModels.swift
//  职责：录屏功能的数据模型与配置枚举。
//  - 导出格式（GIF / MP4）
//  - 音频来源（不录音频 / 麦克风 / 系统声音）
//  - 可视化效果配置（键盘按键、鼠标点击、轨迹、光标高亮）
//  - 录制时间轴（键盘事件 + 鼠标事件 + 区域/缩放）
//

import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// 录制导出格式：默认 GIF，另支持 MP4
enum RecordingExportFormat: String, Codable, CaseIterable, Identifiable {
    case gif
    case mp4

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gif: return "GIF（默认）"
        case .mp4: return "MP4 视频"
        }
    }

    var shortTitle: String {
        switch self {
        case .gif: return "GIF"
        case .mp4: return "MP4"
        }
    }

    var fileExtension: String {
        switch self {
        case .gif: return "gif"
        case .mp4: return "mp4"
        }
    }
}

/// 录屏音频来源（默认不录音频；支持麦克风与系统声音同时采集混合）
enum RecordingAudioSource: String, Codable, CaseIterable, Identifiable {
    case none
    case microphone
    case systemAudio
    case microphoneAndSystemAudio

    var id: String { rawValue }

    var usesMicrophone: Bool {
        self == .microphone || self == .microphoneAndSystemAudio
    }

    var usesSystemAudio: Bool {
        self == .systemAudio || self == .microphoneAndSystemAudio
    }

    var title: String {
        switch self {
        case .none: return "不录音频"
        case .microphone: return "麦克风"
        case .systemAudio: return "系统声音（应用内）"
        case .microphoneAndSystemAudio: return "麦克风 + 系统声音"
        }
    }

    var shortTitle: String {
        switch self {
        case .none: return "无音频"
        case .microphone: return "麦克风"
        case .systemAudio: return "系统声音"
        case .microphoneAndSystemAudio: return "麦克风+系统声音"
        }
    }

    var symbolName: String {
        switch self {
        case .none: return "speaker.slash"
        case .microphone: return "mic"
        case .systemAudio: return "speaker.wave.2"
        case .microphoneAndSystemAudio: return "waveform"
        }
    }

    var filledSymbolName: String {
        switch self {
        case .none: return "speaker.slash.fill"
        case .microphone: return "mic.fill"
        case .systemAudio: return "speaker.wave.2.fill"
        case .microphoneAndSystemAudio: return "waveform"
        }
    }
}

/// 键盘按键徽章显示位置
enum RecordingOverlayCorner: String, Codable, CaseIterable, Identifiable {
    case bottomLeft
    case topLeft
    case bottomRight
    case topRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bottomLeft: return "左下角"
        case .topLeft: return "左上角"
        case .bottomRight: return "右下角"
        case .topRight: return "右上角"
        }
    }
}

/// 可视化效果设置（录制后仍可在编辑器中调整，写入导出渲染）
struct RecordingOverlaySettings: Codable, Equatable {
    var showKeyboard: Bool = true
    var showClicks: Bool = true
    var showTrail: Bool = true
    var showCursorHighlight: Bool = true
    var corner: RecordingOverlayCorner = .bottomLeft
    var keyDisplayDuration: Double = 1.2
    var trailDuration: Double = 0.55
    var clickDuration: Double = 0.4
    var accentHex: String = "#0A84FF"
    // 智能镜头：点击区自动放大（默认关闭）；区域放大与点击独立设置由编辑器 RecordingZoomEdits 管理
    var showClickZoom: Bool = false
    var clickZoomScale: Double = 1.6
    var clickZoomHold: Double = 1.2

    init() {}

    private enum CodingKeys: String, CodingKey {
        case showKeyboard, showClicks, showTrail, showCursorHighlight, corner
        case keyDisplayDuration, trailDuration, clickDuration, accentHex
        case showClickZoom, clickZoomScale, clickZoomHold
    }

    /// 兼容旧版本持久化 JSON：缺失的新字段使用默认值
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RecordingOverlaySettings()
        showKeyboard = try c.decodeIfPresent(Bool.self, forKey: .showKeyboard) ?? defaults.showKeyboard
        showClicks = try c.decodeIfPresent(Bool.self, forKey: .showClicks) ?? defaults.showClicks
        showTrail = try c.decodeIfPresent(Bool.self, forKey: .showTrail) ?? defaults.showTrail
        showCursorHighlight = try c.decodeIfPresent(Bool.self, forKey: .showCursorHighlight) ?? defaults.showCursorHighlight
        corner = try c.decodeIfPresent(RecordingOverlayCorner.self, forKey: .corner) ?? defaults.corner
        keyDisplayDuration = try c.decodeIfPresent(Double.self, forKey: .keyDisplayDuration) ?? defaults.keyDisplayDuration
        trailDuration = try c.decodeIfPresent(Double.self, forKey: .trailDuration) ?? defaults.trailDuration
        clickDuration = try c.decodeIfPresent(Double.self, forKey: .clickDuration) ?? defaults.clickDuration
        accentHex = try c.decodeIfPresent(String.self, forKey: .accentHex) ?? defaults.accentHex
        showClickZoom = try c.decodeIfPresent(Bool.self, forKey: .showClickZoom) ?? defaults.showClickZoom
        clickZoomScale = try c.decodeIfPresent(Double.self, forKey: .clickZoomScale) ?? defaults.clickZoomScale
        clickZoomHold = try c.decodeIfPresent(Double.self, forKey: .clickZoomHold) ?? defaults.clickZoomHold
    }
}

/// 智能镜头：某一时刻的镜头状态（坐标均为录制像素坐标，左上原点）
struct RecordingCameraState {
    let zoom: CGFloat
    let center: CGPoint
    let viewportOrigin: CGPoint

    /// 等效于不缩放的静态镜头
    static func identity(captureSize: CGSize) -> RecordingCameraState {
        RecordingCameraState(zoom: 1,
                             center: CGPoint(x: captureSize.width / 2, y: captureSize.height / 2),
                             viewportOrigin: .zero)
    }
}

/// 智能镜头计划：由点击事件离线预计算的关键帧，渲染时按时间查找插值。
/// 当前用于「点击区自动放大」，后续「输入区放大」可复用同一镜头计划。
struct RecordingCameraPlan {
    struct Keyframe {
        let time: Double
        let zoom: CGFloat
        let center: CGPoint
    }

    let captureSize: CGSize
    let keyframes: [Keyframe]

    var isZoomed: Bool { !keyframes.isEmpty }

    static func build(timeline: RecordingTimeline,
                      settings: RecordingOverlaySettings,
                      zoomEdits: RecordingZoomEdits = .empty) -> RecordingCameraPlan {
        let capW = max(1, timeline.regionCG.width * timeline.pointScale)
        let capH = max(1, timeline.regionCG.height * timeline.pointScale)
        let size = CGSize(width: capW, height: capH)
        let captureRect = CGRect(x: 0, y: 0, width: capW, height: capH)
        struct Demand {
            let center: CGPoint
            let zoom: CGFloat
        }

        // 自动点击镜头（可被每个点击的单独配置禁用 / 覆盖倍率和停留时长）
        var clickCues: [(time: Double, point: CGPoint, scale: CGFloat, hold: Double)] = []
        if settings.showClickZoom {
            var clickIndex = 0
            for action in timeline.pointerEvents where action.phase == .down {
                let currentIndex = clickIndex
                clickIndex += 1
                let override = zoomEdits.clickOverrides.first { $0.clickIndex == currentIndex }
                if let override, !override.isEnabled { continue }
                let rawScale = override?.scale ?? settings.clickZoomScale
                let scale = CGFloat(min(max(rawScale, 1.0), 3.0))
                guard scale > 1.01 else { continue }
                let hold = max(0.15, override?.hold ?? settings.clickZoomHold)
                let point = timeline.localPixelPoint(fromCG: action.location)
                let inside = point.x >= 0 && point.x <= capW && point.y >= 0 && point.y <= capH
                if inside {
                    clickCues.append((time: max(0, action.time), point: point, scale: scale, hold: hold))
                }
            }
            clickCues.sort { $0.time < $1.time }
        }

        // 手动区域镜头：按片段起止时间生效
        var regionCues: [(start: Double, end: Double, demand: Demand)] = []
        for region in zoomEdits.customRegions where region.isEnabled {
            let zoom = CGFloat(min(max(region.scale, 1.0), 3.0))
            guard zoom > 1.01 else { continue }
            let rectPx = CGRect(x: region.rect.minX * capW,
                                y: region.rect.minY * capH,
                                width: region.rect.width * capW,
                                height: region.rect.height * capH)
            let clipped = rectPx.intersection(captureRect)
            guard !clipped.isNull, clipped.width >= 8, clipped.height >= 8 else { continue }
            let start = max(0, region.startTime)
            let duration = max(0.05, region.duration)
            let center = CGPoint(x: clipped.midX, y: clipped.midY)
            regionCues.append((start: start, end: start + duration, demand: Demand(center: center, zoom: zoom)))
        }
        regionCues.sort { $0.start < $1.start }

        guard !clickCues.isEmpty || !regionCues.isEmpty else {
            return RecordingCameraPlan(captureSize: size, keyframes: [])
        }

        let lastClickEnd = clickCues.map { $0.time + $0.hold }.max() ?? 0
        let lastRegionEnd = regionCues.map { $0.end }.max() ?? 0
        let duration = max(timeline.duration, max(lastClickEnd, lastRegionEnd))
        let dt = 1.0 / 60.0
        let omega: CGFloat = 7.2
        let centerPoint = CGPoint(x: capW / 2, y: capH / 2)

        func clampCenter(_ point: CGPoint, zoom: CGFloat) -> CGPoint {
            let z = max(1, zoom)
            let halfW = capW / (2 * z)
            let halfH = capH / (2 * z)
            return CGPoint(x: min(max(point.x, halfW), capW - halfW),
                           y: min(max(point.y, halfH), capH - halfH))
        }

        func springStep(current: CGFloat, velocity: CGFloat, target: CGFloat) -> (value: CGFloat, velocity: CGFloat) {
            let x = current - target
            let e = exp(-omega * CGFloat(dt))
            let temp = (velocity + omega * x) * CGFloat(dt)
            let newValue = target + (x + temp) * e
            let newVelocity = (velocity - omega * temp) * e
            return (newValue, newVelocity)
        }

        var frames: [Keyframe] = []
        var currentZoom: CGFloat = 1
        var zoomVelocity: CGFloat = 0
        var rawCenter = centerPoint
        var centerVelocityX: CGFloat = 0
        var centerVelocityY: CGFloat = 0
        var clickIndex = -1
        var t = 0.0

        while t <= duration + 0.0001 {
            // 鼠标命中测试用点击按时间推进
            while clickIndex + 1 < clickCues.count, clickCues[clickIndex + 1].time <= t {
                clickIndex += 1
            }

            var rawZoom: CGFloat = 1
            var targetCenter = centerPoint

            // 区域镜头优先于自动点击镜头；多个区域重叠时以更晚开始的为准
            if let activeRegion = regionCues.last(where: { $0.start <= t && t < $0.end }) {
                rawZoom = activeRegion.demand.zoom
                targetCenter = activeRegion.demand.center
            } else if clickIndex >= 0 {
                let cue = clickCues[clickIndex]
                if t < cue.time + cue.hold {
                    rawZoom = cue.scale
                    targetCenter = cue.point
                }
            }

            // 缩放弹簧
            let z = springStep(current: currentZoom, velocity: zoomVelocity, target: rawZoom)
            currentZoom = z.value
            zoomVelocity = z.velocity
            if rawZoom == 1, abs(currentZoom - 1) < 0.001, abs(zoomVelocity) < 0.02 {
                currentZoom = 1
                zoomVelocity = 0
            }

            // 平移弹簧（未夹紧的原始中心，避免边界夹紧影响速度连续性）
            let cx = springStep(current: rawCenter.x, velocity: centerVelocityX, target: targetCenter.x)
            let cy = springStep(current: rawCenter.y, velocity: centerVelocityY, target: targetCenter.y)
            rawCenter = CGPoint(x: cx.value, y: cy.value)
            centerVelocityX = cx.velocity
            centerVelocityY = cy.velocity
            if rawZoom == 1, abs(rawCenter.x - centerPoint.x) < 0.02, abs(rawCenter.y - centerPoint.y) < 0.02,
               abs(centerVelocityX) < 0.02, abs(centerVelocityY) < 0.02 {
                rawCenter = centerPoint
                centerVelocityX = 0
                centerVelocityY = 0
            }

            let clamped = clampCenter(rawCenter, zoom: currentZoom)
            frames.append(Keyframe(time: t, zoom: currentZoom, center: clamped))
            t += dt
        }
        return RecordingCameraPlan(captureSize: size, keyframes: frames)
    }

    func state(at time: Double) -> RecordingCameraState {
        guard let first = keyframes.first, let last = keyframes.last else {
            return RecordingCameraState.identity(captureSize: captureSize)
        }
        if time <= first.time {
            return makeState(zoom: first.zoom, center: first.center)
        }
        if time >= last.time {
            return makeState(zoom: last.zoom, center: last.center)
        }
        // 二分查找所在区间并线性插值
        var lo = 0
        var hi = keyframes.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if keyframes[mid].time <= time {
                lo = mid
            } else {
                hi = mid
            }
        }
        let a = keyframes[lo]
        let b = keyframes[hi]
        let span = max(b.time - a.time, 0.0001)
        let f = CGFloat(min(max((time - a.time) / span, 0), 1))
        let zoom = a.zoom + (b.zoom - a.zoom) * f
        let center = CGPoint(x: a.center.x + (b.center.x - a.center.x) * f,
                             y: a.center.y + (b.center.y - a.center.y) * f)
        return makeState(zoom: zoom, center: center)
    }

    private func makeState(zoom rawZoom: CGFloat, center rawCenter: CGPoint) -> RecordingCameraState {
        let z = max(1, rawZoom)
        let halfW = captureSize.width / (2 * z)
        let halfH = captureSize.height / (2 * z)
        let center = CGPoint(x: min(max(rawCenter.x, halfW), max(halfW, captureSize.width - halfW)),
                             y: min(max(rawCenter.y, halfH), max(halfH, captureSize.height - halfH)))
        let origin = CGPoint(x: center.x - halfW, y: center.y - halfH)
        return RecordingCameraState(zoom: z, center: center, viewportOrigin: origin)
    }
}

/// 键盘事件（只记录 keyCode 与修饰键，不记录输入的文字内容）
struct KeyEvent: Codable, Equatable {
    /// 媒体时间（秒），已剔除暂停区间
    var time: Double
    var keyCode: UInt32
    /// Carbon 修饰键掩码（cmdKey / optionKey / controlKey / shiftKey）
    var modifiers: UInt32
    var isRepeat: Bool = false
    var isDown: Bool = true

    /// 转成键帽标签数组，例如 ["⌘", "⇧", "S"]
    func keyLabels() -> [String] {
        var labels: [String] = []
        if modifiers & UInt32(controlKey) != 0 { labels.append("⌃") }
        if modifiers & UInt32(optionKey) != 0 { labels.append("⌥") }
        if modifiers & UInt32(shiftKey) != 0 { labels.append("⇧") }
        if modifiers & UInt32(cmdKey) != 0 { labels.append("⌘") }
        let name = Hotkey.keyName(for: keyCode)
        if !name.isEmpty { labels.append(name) }
        return labels
    }
}

enum PointerPhase: String, Codable {
    case move
    case down
    case up
    case drag
}

enum PointerButton: String, Codable {
    case left
    case right
    case other
}

/// 鼠标事件（location 为 CoreGraphics 全局坐标，左上原点、单位 pt）
struct PointerEvent: Codable, Equatable {
    var time: Double
    var phase: PointerPhase
    var button: PointerButton = .left
    var location: CGPoint
    var clickCount: Int = 1
}

/// 单个点击的镜头覆盖设置（不存在覆盖时跟随全局默认并启用）
struct ClickZoomOverride: Codable, Equatable {
    /// 对应时间轴中第几次鼠标按下事件（pointerEvents 中 phase == .down 的顺序下标）
    var clickIndex: Int
    var isEnabled: Bool = true
    /// nil 表示跟随全局默认倍率
    var scale: Double? = nil
    /// nil 表示跟随全局默认停留时长
    var hold: Double? = nil
}

/// 手动框选的区域放大片段（在指定时间段把镜头对准选定区域）
struct CustomZoomRegion: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    /// 片段开始时间（媒体时间，秒）
    var startTime: Double
    /// 持续时间（秒，含缓入缓出）
    var duration: Double
    /// 目标区域：相对录制画面归一化坐标（0...1，左上原点，y 向下）
    var rect: CGRect
    var scale: Double
    var isEnabled: Bool = true

    var endTime: Double { startTime + duration }
}

/// 编辑器中对镜头的手动编辑（逐点击设置 + 自定义区域放大片段）
struct RecordingZoomEdits: Equatable {
    var clickOverrides: [ClickZoomOverride] = []
    var customRegions: [CustomZoomRegion] = []

    static let empty = RecordingZoomEdits()
}

/// 录制过程中边录边画的标注事件：从 startTime 开始显示，直到 endTime（撤销/清空）为止
struct RecordingAnnotationEvent: Codable, Equatable, Identifiable {
    var id: UUID { annotation.id }
    /// 标注几何坐标为录制画面捕获像素坐标（左上原点）；线宽/字号等仍为 pt
    var annotation: Annotation
    /// 开始出现的时间（按下鼠标 / 点击文字工具）
    var startTime: Double
    /// 操作完成时间（拖拽松手 / 文字提交）；与 startTime 相同表示瞬时出现
    var finishTime: Double = 0
    /// nil 表示一直显示到录制结束
    var endTime: Double?
    /// 拖拽类标注的起始点（用于按时间还原逐渐画出的动画）
    var drawStartPoint: CGPoint? = nil
    /// 选中后拖动移动的原位置几何（非 nil 时按 startTime→finishTime 平移插值）
    var moveFromAnnotation: Annotation? = nil
}

/// 录制时间轴：一次录制的全部输入事件与区域信息
struct RecordingTimeline: Codable {
    /// 录制区域（CG 全局坐标，左上原点、单位 pt，已对齐整数点）
    var regionCG: CGRect
    /// 屏幕缩放系数（Retina 通常为 2）
    var pointScale: CGFloat
    /// 有效录制时长（秒，已剔除暂停区间）
    var duration: Double
    var keyEvents: [KeyEvent]
    var pointerEvents: [PointerEvent]
    var annotations: [RecordingAnnotationEvent] = []
    var hasAudio: Bool

    static func empty(regionCG: CGRect, pointScale: CGFloat) -> RecordingTimeline {
        RecordingTimeline(regionCG: regionCG, pointScale: pointScale, duration: 0,
                          keyEvents: [], pointerEvents: [], annotations: [], hasAudio: false)
    }

    /// 把区域内的 CG 全局点换算为录制像素坐标（左上原点）
    func localPixelPoint(fromCG point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - regionCG.minX) * pointScale,
                y: (point.y - regionCG.minY) * pointScale)
    }
}

/// 录制会话状态
enum RecordingState: Equatable {
    case idle
    case preparing(region: NSRect, scale: CGFloat)
    case countdown(remaining: Int)
    case starting
    case recording
    case paused
    case finishing
    case failed(String)
}
