//
//  AppSettings.swift
//  职责：应用设置数据源（UserDefaults 持久化）与相关枚举。
//  所有面板、截图流程、编辑器、取色器共享同一份 AppSettings。
//

import AppKit
import Carbon.HIToolbox
import Foundation
import ServiceManagement

/// 截图后动作
enum PostCaptureAction: String, Codable, CaseIterable, Identifiable {
    case openEditor
    case copyOriginal
    case save
    case saveAndCopy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openEditor: return "选区内直接标注（推荐）"
        case .copyOriginal: return "复制原图到剪贴板"
        case .save: return "直接保存到文件"
        case .saveAndCopy: return "保存并复制"
        }
    }

    var subtitle: String {
        switch self {
        case .openEditor: return "锁定选区后直接在选区框内标注、复制或保存，不弹出新编辑窗口"
        case .copyOriginal: return "不打开编辑器，直接把干净原图放入剪贴板"
        case .save: return "按设置目录与格式直接写入文件"
        case .saveAndCopy: return "保存文件并把原图放入剪贴板"
        }
    }
}

/// 导出图片格式
enum ExportFormat: String, Codable, CaseIterable, Identifiable {
    case png
    case jpeg

    var id: String { rawValue }

    var title: String {
        switch self {
        case .png: return "PNG（无损）"
        case .jpeg: return "JPEG（体积小）"
        }
    }

    var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    // MARK: 快捷键
    @Published var hotkeys: [HotkeyAction: Hotkey] {
        didSet {
            if let data = try? JSONEncoder().encode(hotkeys) {
                defaults.set(data, forKey: Keys.hotkeys)
            }
        }
    }

    // MARK: 保存与导出
    @Published var saveDirectory: String {
        didSet { defaults.set(saveDirectory, forKey: Keys.saveDirectory) }
    }
    @Published var exportFormat: ExportFormat {
        didSet { defaults.set(exportFormat.rawValue, forKey: Keys.exportFormat) }
    }
    @Published var jpegQuality: Double {
        didSet { defaults.set(jpegQuality, forKey: Keys.jpegQuality) }
    }
    @Published var postCaptureAction: PostCaptureAction {
        didSet { defaults.set(postCaptureAction.rawValue, forKey: Keys.postCaptureAction) }
    }

    // MARK: 滚动长截图参数
    /// 拼接时至少保留的重叠像素（物理像素）
    @Published var scrollOverlap: Int {
        didSet { defaults.set(scrollOverlap, forKey: Keys.scrollOverlap) }
    }

    // MARK: 标注默认样式
    @Published var arrowThickness: Double {
        didSet { defaults.set(arrowThickness, forKey: Keys.arrowThickness) }
    }
    @Published var annotationColorHex: String {
        didSet { defaults.set(annotationColorHex, forKey: Keys.annotationColorHex) }
    }
    @Published var mosaicBlockSize: Double {
        didSet { defaults.set(mosaicBlockSize, forKey: Keys.mosaicBlockSize) }
    }
    @Published var magnifierZoom: Double {
        didSet { defaults.set(magnifierZoom, forKey: Keys.magnifierZoom) }
    }

    // MARK: 选区行为
    @Published var enableWindowSnap: Bool {
        didSet { defaults.set(enableWindowSnap, forKey: Keys.enableWindowSnap) }
    }
    @Published var enableElementRecognition: Bool {
        didSet { defaults.set(enableElementRecognition, forKey: Keys.enableElementRecognition) }
    }

    // MARK: 自动打码
    @Published var autoRedactEnabled: Bool {
        didSet { defaults.set(autoRedactEnabled, forKey: Keys.autoRedactEnabled) }
    }
    @Published var autoRedactCustomKeywords: String {
        didSet { defaults.set(autoRedactCustomKeywords, forKey: Keys.autoRedactCustomKeywords) }
    }

    // MARK: 取色器
    @Published var colorCopyFormat: ColorFormat {
        didSet { defaults.set(colorCopyFormat.rawValue, forKey: Keys.colorCopyFormat) }
    }
    @Published var recentColors: [String] {
        didSet { defaults.set(recentColors, forKey: Keys.recentColors) }
    }

    // MARK: 录屏
    @Published var recordingDefaultFormat: RecordingExportFormat {
        didSet { defaults.set(recordingDefaultFormat.rawValue, forKey: Keys.recordingDefaultFormat) }
    }
    @Published var recordingCountdownSeconds: Int {
        didSet { defaults.set(recordingCountdownSeconds, forKey: Keys.recordingCountdownSeconds) }
    }
    @Published var recordingMaxDurationSeconds: Int {
        didSet { defaults.set(recordingMaxDurationSeconds, forKey: Keys.recordingMaxDurationSeconds) }
    }
    @Published var recordingAudioSource: RecordingAudioSource {
        didSet { defaults.set(recordingAudioSource.rawValue, forKey: Keys.recordingAudioSource) }
    }
    /// 麦克风录制增益（1.0 = 100%，范围 0...4；系统声音通常远大于麦克风，可按需提高）
    @Published var recordingMicrophoneVolume: Double {
        didSet {
            let clamped = min(max(recordingMicrophoneVolume, 0), 4)
            if clamped != recordingMicrophoneVolume {
                recordingMicrophoneVolume = clamped
                return
            }
            defaults.set(recordingMicrophoneVolume, forKey: Keys.recordingMicrophoneVolume)
        }
    }
    /// 系统声音录制增益（1.0 = 100%，范围 0...2）
    @Published var recordingSystemAudioVolume: Double {
        didSet {
            let clamped = min(max(recordingSystemAudioVolume, 0), 2)
            if clamped != recordingSystemAudioVolume {
                recordingSystemAudioVolume = clamped
                return
            }
            defaults.set(recordingSystemAudioVolume, forKey: Keys.recordingSystemAudioVolume)
        }
    }
    @Published var recordingOverlaySettings: RecordingOverlaySettings {
        didSet {
            if let data = try? JSONEncoder().encode(recordingOverlaySettings) {
                defaults.set(data, forKey: Keys.recordingOverlaySettings)
            }
        }
    }

    // MARK: 盯图 / 实时窗口小窗布局
    @Published var pinLayoutMode: PinLayoutMode {
        didSet { defaults.set(pinLayoutMode.rawValue, forKey: Keys.pinLayoutMode) }
    }
    @Published var pinLayoutAnchor: PinCorner {
        didSet { defaults.set(pinLayoutAnchor.rawValue, forKey: Keys.pinLayoutAnchor) }
    }

    // MARK: 开机自启（真实状态由 SMAppService 维护）
    @Published var launchAtLogin: Bool = false

    var defaultAnnotationColor: RGBAColor {
        RGBAColor(hex: annotationColorHex) ?? RGBAColor.palette[0]
    }

    /// 自定义关键词列表：支持换行、中英文逗号、顿号、分号分隔，去重且忽略大小写
    var autoRedactKeywordList: [String] {
        let separators = CharacterSet(charactersIn: "\n\r,，、;；")
        var seen: Set<String> = []
        var result: [String] = []
        for raw in autoRedactCustomKeywords.components(separatedBy: separators) {
            let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else { continue }
            let key = keyword.lowercased()
            if seen.insert(key).inserted {
                result.append(keyword)
            }
        }
        return result
    }

    private enum Keys {
        static let hotkeys = "settings.hotkeys"
        static let saveDirectory = "settings.saveDirectory"
        static let exportFormat = "settings.exportFormat"
        static let jpegQuality = "settings.jpegQuality"
        static let postCaptureAction = "settings.postCaptureAction"
        static let scrollOverlap = "settings.scrollOverlap"
        static let arrowThickness = "settings.arrowThickness"
        static let annotationColorHex = "settings.annotationColorHex"
        static let mosaicBlockSize = "settings.mosaicBlockSize"
        static let magnifierZoom = "settings.magnifierZoom"
        static let enableWindowSnap = "settings.enableWindowSnap"
        static let enableElementRecognition = "settings.enableElementRecognition"
        static let autoRedactEnabled = "settings.autoRedactEnabled"
        static let autoRedactCustomKeywords = "settings.autoRedactCustomKeywords"
        static let colorCopyFormat = "settings.colorCopyFormat"
        static let recentColors = "settings.recentColors"
        static let recordingDefaultFormat = "settings.recordingDefaultFormat"
        static let recordingCountdownSeconds = "settings.recordingCountdownSeconds"
        static let recordingMaxDurationSeconds = "settings.recordingMaxDurationSeconds"
        static let recordingAudioSource = "settings.recordingAudioSource"
        static let recordingMicrophoneVolume = "settings.recordingMicrophoneVolume"
        static let recordingSystemAudioVolume = "settings.recordingSystemAudioVolume"
        static let recordingOverlaySettings = "settings.recordingOverlaySettings"
        static let pinLayoutMode = "settings.pinLayoutMode"
        static let pinLayoutAnchor = "settings.pinLayoutAnchor"
    }

    private init() {
        if let data = defaults.data(forKey: Keys.hotkeys),
           let decoded = try? JSONDecoder().decode([HotkeyAction: Hotkey].self, from: data) {
            var merged = decoded
            // 旧版默认区域截图快捷键 ⌥⇧A → 新版默认 ⌃1（用户自定义过的其它组合保持不变）
            if let region = merged[.region],
               region.keyCode == UInt32(kVK_ANSI_A),
               region.modifiers == UInt32(optionKey | shiftKey) {
                merged[.region] = HotkeyAction.region.defaultHotkey
            }
            // 全局快捷键的 Command 修饰键统一迁移为 Control（如 ⌘1/⌘2/⌘3 → ⌃1/⌃2/⌃3）
            for (action, hotkey) in merged {
                if hotkey.modifiers & UInt32(cmdKey) != 0 {
                    let newModifiers = (hotkey.modifiers & ~UInt32(cmdKey)) | UInt32(controlKey)
                    merged[action] = Hotkey(
                        keyCode: hotkey.keyCode,
                        modifiers: newModifiers,
                        display: Hotkey.displayString(keyCode: hotkey.keyCode, modifiers: newModifiers)
                    )
                }
            }
            for action in HotkeyAction.allCases where merged[action] == nil {
                merged[action] = action.defaultHotkey
            }
            hotkeys = merged
        } else {
            var map: [HotkeyAction: Hotkey] = [:]
            for action in HotkeyAction.allCases { map[action] = action.defaultHotkey }
            hotkeys = map
        }

        let defaultDir = (NSSearchPathForDirectoriesInDomains(.picturesDirectory, .userDomainMask, true).first ?? NSHomeDirectory()) + "/Screenshots"
        saveDirectory = defaults.string(forKey: Keys.saveDirectory) ?? defaultDir
        exportFormat = ExportFormat(rawValue: defaults.string(forKey: Keys.exportFormat) ?? "") ?? .png
        jpegQuality = defaults.object(forKey: Keys.jpegQuality) as? Double ?? 0.9
        postCaptureAction = PostCaptureAction(rawValue: defaults.string(forKey: Keys.postCaptureAction) ?? "") ?? .openEditor
        scrollOverlap = defaults.object(forKey: Keys.scrollOverlap) as? Int ?? 120
        arrowThickness = defaults.object(forKey: Keys.arrowThickness) as? Double ?? 4
        annotationColorHex = defaults.string(forKey: Keys.annotationColorHex) ?? "#FF3B30"
        mosaicBlockSize = defaults.object(forKey: Keys.mosaicBlockSize) as? Double ?? 16
        magnifierZoom = defaults.object(forKey: Keys.magnifierZoom) as? Double ?? 2.0
        if defaults.object(forKey: Keys.enableWindowSnap) == nil {
            enableWindowSnap = true
        } else {
            enableWindowSnap = defaults.bool(forKey: Keys.enableWindowSnap)
        }
        if defaults.object(forKey: Keys.enableElementRecognition) == nil {
            enableElementRecognition = true
        } else {
            enableElementRecognition = defaults.bool(forKey: Keys.enableElementRecognition)
        }
        // 默认关闭，用户可在通用设置中开启
        autoRedactEnabled = defaults.bool(forKey: Keys.autoRedactEnabled)
        autoRedactCustomKeywords = defaults.string(forKey: Keys.autoRedactCustomKeywords) ?? ""
        colorCopyFormat = ColorFormat(rawValue: defaults.string(forKey: Keys.colorCopyFormat) ?? "") ?? .hex
        recentColors = defaults.stringArray(forKey: Keys.recentColors) ?? []
        recordingDefaultFormat = RecordingExportFormat(rawValue: defaults.string(forKey: Keys.recordingDefaultFormat) ?? "") ?? .gif
        let savedCountdown = defaults.object(forKey: Keys.recordingCountdownSeconds) as? Int ?? 3
        recordingCountdownSeconds = [0, 3, 5].contains(savedCountdown) ? savedCountdown : 3
        let savedMaxDuration = defaults.object(forKey: Keys.recordingMaxDurationSeconds) as? Int ?? 300
        recordingMaxDurationSeconds = max(30, min(savedMaxDuration, 1800))
        recordingAudioSource = RecordingAudioSource(rawValue: defaults.string(forKey: Keys.recordingAudioSource) ?? "") ?? .none
        let savedMicVolume = defaults.object(forKey: Keys.recordingMicrophoneVolume) as? Double ?? 1.0
        recordingMicrophoneVolume = min(max(savedMicVolume, 0), 4)
        let savedSysVolume = defaults.object(forKey: Keys.recordingSystemAudioVolume) as? Double ?? 1.0
        recordingSystemAudioVolume = min(max(savedSysVolume, 0), 2)
        if let data = defaults.data(forKey: Keys.recordingOverlaySettings),
           let decoded = try? JSONDecoder().decode(RecordingOverlaySettings.self, from: data) {
            recordingOverlaySettings = decoded
        } else {
            recordingOverlaySettings = RecordingOverlaySettings()
        }
        pinLayoutMode = PinLayoutMode(rawValue: defaults.string(forKey: Keys.pinLayoutMode) ?? "") ?? .vertical
        pinLayoutAnchor = PinCorner(rawValue: defaults.string(forKey: Keys.pinLayoutAnchor) ?? "") ?? .topRight
        refreshLaunchAtLoginStatus()
    }

    // MARK: - 保存目录

    /// 展开 ~ 后的保存目录 URL；保存时按需创建目录
    func resolvedSaveDirectoryURL() -> URL {
        let expanded = (saveDirectory as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func revealSaveDirectoryInFinder() {
        let url = resolvedSaveDirectoryURL()
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - 取色历史

    /// 最近拾取的颜色（最多 12 个，去重、最新在前）
    func addRecentColor(_ hex: String) {
        let normalized = hex.uppercased()
        var list = recentColors.filter { $0.uppercased() != normalized }
        list.insert(normalized, at: 0)
        if list.count > 12 { list = Array(list.prefix(12)) }
        recentColors = list
    }

    // MARK: - 开机自启

    func refreshLaunchAtLoginStatus() {
        let enabled = SMAppService.mainApp.status == .enabled
        if launchAtLogin != enabled { launchAtLogin = enabled }
    }

    /// 返回 nil 表示成功，否则返回错误描述（例如应用未放在 /Applications 或被系统策略限制）
    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> String? {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            let actual = SMAppService.mainApp.status == .enabled
            if launchAtLogin != actual { launchAtLogin = actual }
            return nil
        } catch {
            let actual = SMAppService.mainApp.status == .enabled
            if launchAtLogin != actual { launchAtLogin = actual }
            return error.localizedDescription
        }
    }

    // MARK: - 快捷键工具

    func hotkey(for action: HotkeyAction) -> Hotkey {
        hotkeys[action] ?? action.defaultHotkey
    }

    /// 重置全部快捷键为默认值（调用方负责重新注册并处理冲突）
    func resetHotkeysToDefaults() {
        var map: [HotkeyAction: Hotkey] = [:]
        for action in HotkeyAction.allCases { map[action] = action.defaultHotkey }
        hotkeys = map
    }
}
