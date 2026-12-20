//
//  SettingsPanelView.swift
//  职责：点击状态栏相机图标弹出的设置面板（MenuBarExtra .window）。
//  五个标签页：通用（保存/格式/动作/取色/选区/自启）、快捷键、长截图、标注默认样式、权限。
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case shortcuts
    case record
    case scroll
    case annotation
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .shortcuts: return "快捷键"
        case .record: return "录制"
        case .scroll: return "长截图"
        case .annotation: return "标注"
        case .permissions: return "权限"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .shortcuts: return "keyboard"
        case .record: return "record.circle"
        case .scroll: return "arrow.up.arrow.down"
        case .annotation: return "pencil.tip"
        case .permissions: return "lock.shield"
        }
    }
}

struct SettingsPanelView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var permissions = PermissionManager.shared
    @ObservedObject private var hotkeyManager = HotkeyManager.shared
    @ObservedObject private var updater = UpdateChecker.shared

    @State private var selectedTab: SettingsTab = .general
    @State private var alertMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
            Divider()
            ScrollView {
                Group {
                    switch selectedTab {
                    case .general: generalTab
                    case .shortcuts: shortcutsTab
                    case .record: recordingTab
                    case .scroll: scrollTab
                    case .annotation: annotationTab
                    case .permissions: permissionsTab
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 480, height: 580)
        .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好") { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(spacing: 10) {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.accentColor))
            VStack(alignment: .leading, spacing: 1) {
                Text("墨截")
                    .font(.system(size: 15, weight: .semibold))
                Text("原生截图 · 标注 · 滚动长图 · 取色 · 录屏")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()

            Button {
                NSApp.terminate(nil)
            } label: {
                Text("退出").font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("退出墨截")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 14, weight: .medium))
                        Text(tab.title)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(active ? Color.accentColor.opacity(0.12) : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    // MARK: - 通用

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsSection("保存与导出") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("保存目录")
                        .font(.system(size: 12.5))
                    HStack(spacing: 8) {
                        Text(abbreviatedPath(settings.saveDirectory))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
                        Button("选择…") { chooseSaveDirectory() }
                            .controlSize(.small)
                        Button("打开") { settings.revealSaveDirectoryInFinder() }
                            .controlSize(.small)
                    }
                }

                SettingRowLabel(title: "导出格式") {
                    Picker("", selection: $settings.exportFormat) {
                        ForEach(ExportFormat.allCases) { format in
                            Text(format == .png ? "PNG" : "JPEG").tag(format)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 140)
                    .controlSize(.small)
                }

                if settings.exportFormat == .jpeg {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("JPEG 质量").font(.system(size: 12.5))
                            Spacer()
                            Text("\(Int((settings.jpegQuality * 100).rounded()))%")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.jpegQuality, in: 0.3...1.0, step: 0.01)
                            .controlSize(.small)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    SettingRowLabel(title: "截图后动作") {
                        Picker("", selection: $settings.postCaptureAction) {
                            ForEach(PostCaptureAction.allCases) { action in
                                Text(action.title).tag(action)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                        .controlSize(.small)
                    }
                    Text(settings.postCaptureAction.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SettingsSection("自动打码") {
                Toggle(isOn: $settings.autoRedactEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("自动打码敏感信息").font(.system(size: 12.5))
                        Text("截图后自动本地识别并打码手机号、邮箱、身份证号、银行卡号、Token / 密码等敏感信息；标注栏的魔法棒按钮可随时取消或重新打码。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                VStack(alignment: .leading, spacing: 4) {
                    Text("自定义关键词")
                        .font(.system(size: 12.5))
                    TextField("多个关键词用逗号或换行分隔，例如：项目代号、内部编号", text: $settings.autoRedactCustomKeywords, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .lineLimit(2...4)
                    Text("除内置规则外，命中的自定义关键词也会被打码（不区分大小写）。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SettingsSection("取色器") {
                SettingRowLabel(title: "默认复制格式") {
                    Picker("", selection: $settings.colorCopyFormat) {
                        ForEach(ColorFormat.allCases) { format in
                            Text(format.title).tag(format)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("最近拾取颜色")
                            .font(.system(size: 12.5))
                        Spacer()
                        if !settings.recentColors.isEmpty {
                            Button("清空") { settings.recentColors.removeAll() }
                                .controlSize(.mini)
                                .buttonStyle(.link)
                        }
                    }
                    if settings.recentColors.isEmpty {
                        Text("暂无记录，使用取色器后会自动保存在这里。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(24), spacing: 8), count: 10), alignment: .leading, spacing: 8) {
                            ForEach(settings.recentColors, id: \.self) { hex in
                                Button {
                                    copyRecentColor(hex)
                                } label: {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(RGBAColor(hex: hex)?.swiftUIColor ?? Color.gray)
                                        .frame(width: 24, height: 24)
                                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help("点击复制 \(hex)")
                            }
                        }
                    }
                }
            }

            SettingsSection("选区行为") {
                Toggle(isOn: $settings.enableWindowSnap) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("自动识别窗口并吸附").font(.system(size: 12.5))
                        Text("鼠标悬浮自动高亮窗口，拖拽时吸附到窗口边界；点击高亮窗口可直接选中其区域。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle(isOn: $settings.enableElementRecognition) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("界面元素识别").font(.system(size: 12.5))
                        Text("自动识别按钮、输入框等界面元素并优先高亮/吸附，需要辅助功能权限；未授权时自动降级为窗口识别并提示。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsSection("启动") {
                Toggle(isOn: Binding(get: { settings.launchAtLogin }, set: { newValue in
                    if let error = settings.setLaunchAtLogin(newValue) {
                        alertMessage = "设置开机自启失败：\(error)"
                    }
                })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("开机自启").font(.system(size: 12.5))
                        Text("由系统登录项（SMAppService）管理；开发运行时如提示失败，将应用移至“应用程序”后再试。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsSection("版本与更新") {
                if UpdateChecker.isAppStoreBuild {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("当前版本 \(UpdateChecker.currentVersionDisplay)")
                            .font(.system(size: 12.5))
                        Text("App Store 版本由 App Store 自动更新。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前版本 \(UpdateChecker.currentVersionDisplay)")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("启动后每天自动检查；发现新版本自动下载、验证、安装并重启")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button {
                            Task { await updater.checkManually() }
                        } label: {
                            HStack(spacing: 4) {
                                if updater.isBusy {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.7)
                                }
                                Text(updater.isBusy ? "处理中…" : "检查更新")
                                    .font(.system(size: 12))
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(updater.isBusy)
                        .help("从 GitHub Releases 检查并在有新版本时自动下载、验证、安装")
                    }

                    updateStatusView
                }
            }
        }
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch updater.status {
        case .idle:
            EmptyView()
        case .checking:
            updateCheckNotice(icon: "arrow.triangle.2.circlepath",
                              tint: .accentColor,
                              text: "正在检查更新…")
        case .upToDate(let latestTag):
            updateCheckNotice(icon: "checkmark.circle.fill",
                              tint: .green,
                              text: "已是最新版本（当前 \(UpdateChecker.currentVersionDisplay)，GitHub 最新 \(latestTag)）")
        case .available(let version, let tagName, let canAutoInstall):
            updateCheckNotice(icon: "info.circle.fill",
                              tint: .accentColor,
                              text: canAutoInstall
                                ? "发现新版本 \(tagName)（\(version)）"
                                : "发现新版本 \(tagName)（\(version)）。开发版不自动替换，请安装正式版。")
        case .downloading(let version, let tagName, let progress):
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                    Text("发现新版本 \(tagName)（\(version)），正在下载更新…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if let progress {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
                Text("下载完成后会自动验证签名、安装并重启应用，无需手动下载。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor.opacity(0.10)))
        case .verifying(_, let tagName):
            updateCheckNotice(icon: "checkmark.shield",
                              tint: .accentColor,
                              text: "正在验证新版本 \(tagName) 的签名与完整性…")
        case .waitingToInstall(_, let tagName):
            updateCheckNotice(icon: "clock.arrow.circlepath",
                              tint: .accentColor,
                              text: "新版本 \(tagName) 已下载完成，将在当前操作结束后自动安装并重启…")
        case .installing(_, let tagName):
            updateCheckNotice(icon: "arrow.down.circle.fill",
                              tint: .accentColor,
                              text: "正在安装新版本 \(tagName) 并重启应用…")
        case .failed(let message):
            updateCheckNotice(icon: "exclamationmark.triangle.fill",
                              tint: .orange,
                              text: "自动更新失败：\(message)")
        }
    }

    private func updateCheckNotice(icon: String, tint: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint.opacity(0.10)))
    }

    // MARK: - 快捷键

    private var shortcutsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsSection("全局快捷键") {
                VStack(spacing: 2) {
                    ForEach(Array(HotkeyAction.allCases.enumerated()), id: \.element) { index, action in
                        HStack(spacing: 10) {
                            Image(systemName: action.symbolName)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(action.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                Text(action.subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            KeyRecorderView(hotkey: settings.hotkey(for: action),
                                            onRecord: { newHotkey in
                                                if let error = HotkeyManager.shared.updateHotkey(for: action, to: newHotkey, in: settings) {
                                                    alertMessage = error
                                                }
                                            },
                                            onInvalid: { message in
                                                alertMessage = message
                                            })
                                .frame(width: 156, height: 28)
                        }
                        .padding(.vertical, 6)
                        if index < HotkeyAction.allCases.count - 1 {
                            Divider().opacity(0.6)
                        }
                    }
                }
            }

            HStack {
                Button {
                    if let error = HotkeyManager.shared.resetToDefaults(in: settings) {
                        alertMessage = error
                    }
                } label: {
                    Label("恢复默认快捷键", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }

            Text("点击右侧快捷键框后按下新组合（需包含 ⌘ / ⌥ / ⌃）；Esc 取消录入。若与其它应用或系统快捷键冲突，会弹窗提示并保留原设置。默认：区域截图 ⌃1，钉图 ⌃2，区域录制 ⌃3，窗口小窗 ⌃4。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 录制

    private var recordingTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsSection("导出默认") {
                SettingRowLabel(title: "默认导出格式") {
                    Picker("", selection: $settings.recordingDefaultFormat) {
                        ForEach(RecordingExportFormat.allCases) { format in
                            Text(format.shortTitle).tag(format)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 120)
                    .controlSize(.small)
                }
                Text("录制完成后在编辑器里仍可切换 GIF / MP4 导出；导出目录沿用「通用」页的保存目录（文件名 Recording_时间）。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSection("录制行为") {
                SettingRowLabel(title: "开始前倒计时") {
                    Picker("", selection: $settings.recordingCountdownSeconds) {
                        Text("立即开始").tag(0)
                        Text("3 秒").tag(3)
                        Text("5 秒").tag(5)
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .controlSize(.small)
                }
                SettingRowLabel(title: "最长录制时长") {
                    Picker("", selection: $settings.recordingMaxDurationSeconds) {
                        Text("1 分钟").tag(60)
                        Text("3 分钟").tag(180)
                        Text("5 分钟").tag(300)
                        Text("10 分钟").tag(600)
                        Text("30 分钟").tag(1800)
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .controlSize(.small)
                }
                SettingRowLabel(title: "音频") {
                    Picker("", selection: $settings.recordingAudioSource) {
                        ForEach(RecordingAudioSource.allCases) { source in
                            Text(source.title).tag(source)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                    .controlSize(.small)
                }
                if settings.recordingAudioSource.usesMicrophone {
                    SettingRowLabel(title: "麦克风音量") {
                        HStack(spacing: 8) {
                            Slider(value: $settings.recordingMicrophoneVolume, in: 0...4, step: 0.05)
                                .frame(width: 130)
                            Text("\(Int((settings.recordingMicrophoneVolume * 100).rounded()))%")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 42, alignment: .trailing)
                        }
                    }
                }
                if settings.recordingAudioSource.usesSystemAudio {
                    SettingRowLabel(title: "系统声音音量") {
                        HStack(spacing: 8) {
                            Slider(value: $settings.recordingSystemAudioVolume, in: 0...2, step: 0.05)
                                .frame(width: 130)
                            Text("\(Int((settings.recordingSystemAudioVolume * 100).rounded()))%")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 42, alignment: .trailing)
                        }
                    }
                }
                Text("默认不录音频；可在录制选区 HUD 中临时切换。选择「麦克风 + 系统声音」会同时采集并混合人声与外部播放的声音；系统声音是应用数字输出，通常明显大于经过空气衰减的麦克风，可降低系统声音或提高麦克风音量来平衡。系统声音仅捕获本应用之外正在播放的声音，麦克风首次使用需授权。GIF 不包含音频。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSection("画面可视化默认效果") {
                Toggle("键盘按键显示", isOn: $settings.recordingOverlaySettings.showKeyboard)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12.5))
                Toggle("鼠标点击涟漪", isOn: $settings.recordingOverlaySettings.showClicks)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12.5))
                Toggle("鼠标移动轨迹", isOn: $settings.recordingOverlaySettings.showTrail)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12.5))
                Toggle("光标高亮光环", isOn: $settings.recordingOverlaySettings.showCursorHighlight)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12.5))

                SettingRowLabel(title: "按键徽章位置") {
                    Picker("", selection: $settings.recordingOverlaySettings.corner) {
                        ForEach(RecordingOverlayCorner.allCases) { corner in
                            Text(corner.title).tag(corner)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 100)
                    .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("按键停留时长").font(.system(size: 12.5))
                        Spacer()
                        Text(String(format: "%.1fs", settings.recordingOverlaySettings.keyDisplayDuration))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.recordingOverlaySettings.keyDisplayDuration, in: 0.5...3.0, step: 0.1)
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("轨迹拖尾时长").font(.system(size: 12.5))
                        Spacer()
                        Text(String(format: "%.2fs", settings.recordingOverlaySettings.trailDuration))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.recordingOverlaySettings.trailDuration, in: 0.2...1.5, step: 0.05)
                        .controlSize(.small)
                }
                Text("录制时只采集按键 keyCode 与鼠标位置，不记录输入的文字内容。导出前可在编辑器里按本次录制单独调整，无需重新录制。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSection("智能镜头") {
                Toggle("点击区自动放大", isOn: $settings.recordingOverlaySettings.showClickZoom)
                    .toggleStyle(.switch).controlSize(.small).font(.system(size: 12.5))
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("放大倍率").font(.system(size: 12.5))
                        Spacer()
                        Text(String(format: "%.1fx", settings.recordingOverlaySettings.clickZoomScale))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.recordingOverlaySettings.clickZoomScale, in: 1.2...2.5, step: 0.1)
                        .controlSize(.small)
                        .disabled(!settings.recordingOverlaySettings.showClickZoom)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("停留时长").font(.system(size: 12.5))
                        Spacer()
                        Text(String(format: "%.1fs", settings.recordingOverlaySettings.clickZoomHold))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.recordingOverlaySettings.clickZoomHold, in: 0.4...3.0, step: 0.1)
                        .controlSize(.small)
                        .disabled(!settings.recordingOverlaySettings.showClickZoom)
                }
                Text("默认关闭。点击后会平滑放大到点击位置，保持一段时间后缩回；连续点击平滑跟随。仅影响导出与编辑器预览；在编辑器中可对每次点击单独开关、调整倍率和停留时长，也可以手动框选添加区域放大。放大时建议使用 MP4 30/60fps 或 GIF 25fps。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSection("权限提示") {
                VStack(alignment: .leading, spacing: 6) {
                    tipLine("键盘/鼠标可视化依赖「辅助功能」权限（全局监听输入事件）；未授权时仍可正常录屏，只是不显示按键与点击效果。")
                    tipLine("录制区域需位于单块屏幕内；跨屏选区会自动限制到当前主屏幕。麦克风与系统声音需要系统授权（首次使用时弹窗）。")
                }
            }
        }
    }

    // MARK: - 长截图

    private var scrollTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsSection("拼接参数") {
                SettingSlider(title: "重叠像素",
                              valueText: "\(settings.scrollOverlap) px",
                              value: Binding(get: { Double(settings.scrollOverlap) },
                                             set: { settings.scrollOverlap = Int($0.rounded()) }),
                              range: 24...600,
                              step: 4)
                Text("拼接时相邻帧要求保留的最小重叠区域（像素）。选区较小时会限制可接受的最大单次滚动距离；值越大对齐越稳，默认 120 px。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SettingsSection("使用提示") {
                VStack(alignment: .leading, spacing: 6) {
                    tipLine("长截图会自动连续抓帧；在选区内正常滚动即可，无需开启自动滚动或点击“捕获下一帧”。")
                    tipLine("长截图期间会临时拦截鼠标移动事件，避免目标窗口出现悬停高亮影响拼接；滚轮滚动与指针移动仍正常。")
                    tipLine("工具栏和预览窗会固定在合适位置且不抢焦点；按 Esc 可退出，点“完成”进入标注编辑。")
                    tipLine("已支持上下/左右滚动、反向回看以及固定表头、左侧冻结列；页面中的动态视频或轮播仍可能影响匹配。")
                }
            }
        }
    }

    // MARK: - 标注默认样式

    private var annotationTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsSection("默认样式预设") {
                SettingSlider(title: "箭头 / 线条粗细",
                              valueText: String(format: "%.1f pt", settings.arrowThickness),
                              value: $settings.arrowThickness,
                              range: 1...12,
                              step: 0.5)

                VStack(alignment: .leading, spacing: 6) {
                    Text("默认颜色")
                        .font(.system(size: 12.5))
                    HStack(spacing: 8) {
                        ForEach(Array(RGBAColor.palette.enumerated()), id: \.offset) { _, color in
                            let selected = color.hexString == settings.annotationColorHex.uppercased()
                            Button {
                                settings.annotationColorHex = color.hexString
                            } label: {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(color.swiftUIColor)
                                    .frame(width: 24, height: 24)
                                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.18), lineWidth: selected ? 2 : 1))
                            }
                            .buttonStyle(.plain)
                            .help(color.hexString)
                        }
                        Spacer(minLength: 0)
                        ColorPicker("", selection: Binding(get: {
                            settings.defaultAnnotationColor.swiftUIColor
                        }, set: { newColor in
                            let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? NSColor.systemRed
                            settings.annotationColorHex = RGBAColor.from(nsColor: ns).hexString
                        }), supportsOpacity: false)
                            .labelsHidden()
                            .frame(width: 36)
                    }
                }

                SettingSlider(title: "马赛克块大小",
                              valueText: "\(Int(settings.mosaicBlockSize.rounded())) pt",
                              value: $settings.mosaicBlockSize,
                              range: 4...48,
                              step: 1)
                SettingSlider(title: "放大镜倍率",
                              valueText: String(format: "%.1fx", settings.magnifierZoom),
                              value: $settings.magnifierZoom,
                              range: 1.5...4.0,
                              step: 0.1)
            }

            HStack {
                Button {
                    settings.arrowThickness = 4
                    settings.annotationColorHex = "#FF3B30"
                    settings.mosaicBlockSize = 16
                    settings.magnifierZoom = 2.0
                } label: {
                    Label("恢复默认样式", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }

            Text("以上为新建标注的默认值；在标注编辑器中仍可对单个标注实时调整颜色、粗细、字号、马赛克块大小和放大镜倍率，并支持撤销/重做。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 权限

    private var permissionsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("系统权限")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    permissions.refresh()
                } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            PermissionCard(title: "屏幕录制",
                           symbol: "rectangle.dashed.badge.record",
                           granted: permissions.screenRecordingGranted,
                           description: "捕获屏幕画面必需：区域截图、滚动长截图与录屏都依赖它。首次请求时系统会弹出授权窗口；授权后如截图/录屏仍失败，请退出并重新打开本应用。",
                           actions: {
                               HStack(spacing: 8) {
                                   if !permissions.screenRecordingGranted {
                                       Button("请求授权") { permissions.requestScreenRecording() }
                                           .buttonStyle(.borderedProminent)
                                           .controlSize(.small)
                                   }
                                   Button("打开系统设置") { permissions.openScreenRecordingSettings() }
                                       .buttonStyle(.bordered)
                                       .controlSize(.small)
                               }
                           })

            PermissionCard(title: "辅助功能",
                           symbol: "accessibility",
                           granted: permissions.accessibilityGranted,
                           description: "用于区域截图的界面元素自动识别（AXUIElement），以及录屏时全局监听键盘/鼠标事件生成按键与点击可视化效果。未授权时：元素识别自动降级为窗口识别；录屏仍可正常进行，但不显示键鼠效果。",
                           actions: {
                               HStack(spacing: 8) {
                                   if !permissions.accessibilityGranted {
                                       Button("请求授权") { permissions.requestAccessibility(prompt: true) }
                                           .buttonStyle(.borderedProminent)
                                           .controlSize(.small)
                                   }
                                   Button("打开系统设置") { permissions.openAccessibilitySettings() }
                                       .buttonStyle(.bordered)
                                       .controlSize(.small)
                               }
                           })

            SettingsSection("权限说明与已知限制") {
                VStack(alignment: .leading, spacing: 6) {
                    tipLine("元素识别依赖目标应用暴露 Accessibility 信息，自绘界面/游戏可能识别不到元素，此时会回退到窗口级识别。")
                    tipLine("屏幕录制与辅助功能都是系统 TCC 运行时授权，没有对应的 Info.plist 权限描述 key；Info.plist 只需设置 LSUIElement = true（状态栏 Agent 应用）。")
                    tipLine("DRM 受保护内容（流媒体等）受系统保护，无法被截图或取色捕获。")
                    tipLine("")
                    tipLine("多屏截图、取色依赖屏幕录制权限正常授权；跨不同缩放比屏幕的选区会统一按主屏比例尺合成。")
                    tipLine("全局快捷键基于 Carbon RegisterEventHotKey：已注册的系统/第三方快捷键可能无法注册，此时会弹窗提示冲突并保留旧快捷键。")
                }
            }
        }
    }

    // MARK: - 工具方法

    private func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.resolvedSaveDirectoryURL()
        panel.message = "选择截图默认保存目录"
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            settings.saveDirectory = url.path
        }
    }

    private func copyRecentColor(_ hex: String) {
        guard let color = RGBAColor(hex: hex) else { return }
        let format = settings.colorCopyFormat
        let value = format.value(for: color)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        ToastPresenter.shared.show("已复制 \(format.shortTitle)  \(value)")
    }

    private func tipLine(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•").font(.system(size: 11.5))
            Text(text)
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
    }
}

// MARK: - 通用小组件

private struct SettingsSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

private struct SettingRowLabel<Content: View>: View {
    let title: String
    let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5))
            Spacer()
            content
        }
    }
}

private struct SettingSlider: View {
    let title: String
    let valueText: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 12.5))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
        }
    }
}

private struct PermissionCard<Actions: View>: View {
    let title: String
    let symbol: String
    let granted: Bool
    let description: String
    let actions: Actions

    init(title: String, symbol: String, granted: Bool, description: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.symbol = symbol
        self.granted = granted
        self.description = description
        self.actions = actions()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                    Text(granted ? "已授权" : "未授权")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(granted ? Color.green : Color.orange)
            }
            Text(description)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            actions
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}
