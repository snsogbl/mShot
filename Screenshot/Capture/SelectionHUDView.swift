//
//  SelectionHUDView.swift
//  职责：选区调整阶段悬浮控制条（SwiftUI）。
//  内容：像素坐标/宽高输入、固定比例预设与自定义比例、锁定/取消、操作提示。
//  输入任意数值后按回车会提交并锁定选区（符合"回车锁定选区"要求）。
//

import SwiftUI

struct SelectionHUDView: View {
    @ObservedObject var session: SelectionSession
    @ObservedObject private var recorder = RecordingController.shared
    @ObservedObject private var permissions = PermissionManager.shared
    @ObservedObject private var settings = AppSettings.shared
    @State private var showAudioVolume = false

    private var isRecordMode: Bool { session.mode == .record }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let px = session.pixelSelection() {
                    PixelField(label: "X", value: px.x,
                               onCommit: { session.setPixelX($0) },
                               onSubmit: { session.setPixelX($0); session.confirm() })
                    PixelField(label: "Y", value: px.y,
                               onCommit: { session.setPixelY($0) },
                               onSubmit: { session.setPixelY($0); session.confirm() })
                    PixelField(label: "宽", value: px.width,
                               onCommit: { session.setPixelWidth($0) },
                               onSubmit: { session.setPixelWidth($0); session.confirm() })
                    PixelField(label: "高", value: px.height,
                               onCommit: { session.setPixelHeight($0) },
                               onSubmit: { session.setPixelHeight($0); session.confirm() })
                }

                Divider().frame(height: 22)

                HStack(spacing: 6) {
                    Image(systemName: "aspectratio")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Picker("", selection: Binding(get: { session.aspectPreset }, set: { session.selectAspectPreset($0) })) {
                        ForEach(AspectPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 86)
                    .controlSize(.small)
                    if session.aspectPreset == .custom {
                        TextField("3:2", text: Binding(get: { session.customRatioText }, set: { session.updateCustomRatio(text: $0) }))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 54)
                            .controlSize(.small)
                            .onSubmit { session.confirm() }
                            .help("输入自定义比例，例如 16:9 或 21:9")
                    }
                }

                if isRecordMode {
                    Divider().frame(height: 22)
                    Image(systemName: audioSymbol)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Picker("", selection: Binding(get: { recorder.audioSource },
                                                  set: { recorder.audioSource = $0 })) {
                        ForEach(RecordingAudioSource.allCases) { source in
                            Text(source.title).tag(source)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 158)
                    .controlSize(.small)
                    .help("录制音频来源（默认不录音频；麦克风 + 系统声音可同时采集并混合）")
                    if recorder.audioSource.usesMicrophone || recorder.audioSource.usesSystemAudio {
                        Button {
                            showAudioVolume.toggle()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("调整麦克风 / 系统声音音量")
                        .popover(isPresented: $showAudioVolume, arrowEdge: .bottom) {
                            audioVolumePopover
                        }
                    }
                }

                Spacer(minLength: 6)

                Button {
                    session.confirm()
                } label: {
                    Label(isRecordMode ? "开始录制" : "确认",
                          systemImage: isRecordMode ? "record.circle" : "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(isRecordMode ? Color.red : Color.accentColor)
                .controlSize(.small)
                .help(isRecordMode ? "确认选区并开始录制（Enter）" : "确认选区并进入选区内标注（Enter）")

                if !isRecordMode {
                    Button {
                        session.confirmAsRecord()
                    } label: {
                        Label("录屏", systemImage: "record.circle")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("把当前选区作为录制区域")
                }

                Button {
                    session.cancel()
                } label: {
                    Text("取消").font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(isRecordMode ? "取消录制选择（Esc）" : "取消截图（Esc）")
            }

            HStack(spacing: 8) {
                Text(isRecordMode
                     ? "拖选区边缘/手柄调整范围 · 拖内部移动选区 · 方向键微调（Shift 调大小）· Enter 开始录制 · Esc 取消"
                     : "方向键移动 1px · Shift+方向键调整大小 · 按 C 拾取鼠标处颜色 · Enter 确认并开始标注 · 点「录屏」录制当前选区 · Esc 取消")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if isRecordMode && !permissions.accessibilityGranted {
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("未授权辅助功能，键鼠效果不可用")
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    .fixedSize()
                    Button("去授权") {
                        permissions.requestAccessibility(prompt: true)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                    .controlSize(.mini)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 880, alignment: .leading)
        .background(GlassBarBackground(cornerRadius: 14))
        .onExitCommand { session.cancel() }
    }

    private var audioSymbol: String {
        recorder.audioSource.symbolName
    }

    @ViewBuilder
    private var audioVolumePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("录制音量")
                .font(.system(size: 12, weight: .semibold))
            if recorder.audioSource.usesMicrophone {
                audioVolumeRow(title: "麦克风",
                               value: $settings.recordingMicrophoneVolume,
                               range: 0...4)
            }
            if recorder.audioSource.usesSystemAudio {
                audioVolumeRow(title: "系统声音",
                               value: $settings.recordingSystemAudioVolume,
                               range: 0...2)
            }
            Text("100% 为原始采集音量。系统声音是应用数字输出，通常比经过空气衰减的麦克风响很多；可降低系统声音或提高麦克风音量来平衡。")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 238, alignment: .leading)
        }
        .padding(12)
    }

    private func audioVolumeRow(title: String,
                                value: Binding<Double>,
                                range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .frame(width: 58, alignment: .leading)
            Slider(value: value, in: range, step: 0.05)
                .frame(width: 124)
            Text("\(Int((value.wrappedValue * 100).rounded()))%")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }

}

/// 像素数值输入框：失焦提交，回车提交并触发外层 onSubmit（锁定选区）
private struct PixelField: View {
    let label: String
    let value: Int
    let onCommit: (Int) -> Void
    let onSubmit: (Int) -> Void

    @State private var text: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 13, alignment: .trailing)
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 50)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .onSubmit {
                    if commit() {
                        onSubmit(Int(text.trimmingCharacters(in: .whitespaces)) ?? value)
                    } else {
                        text = "\(value)"
                        NSSound.beep()
                    }
                }
        }
        .onAppear { text = "\(value)" }
        .onChange(of: value) { _, newValue in
            if !focused { text = "\(newValue)" }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { _ = commit() }
        }
    }

    @discardableResult
    private func commit() -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let v = Int(trimmed) else { return false }
        onCommit(v)
        return true
    }
}
