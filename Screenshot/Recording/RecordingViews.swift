//
//  RecordingViews.swift
//  职责：录制相关悬浮界面（SwiftUI），风格与现有 GlassBarBackground 保持一致。
//  - RecordingSetupBarView：录制前配置条（尺寸、可视化开关、音频、开始/取消）
//  - RecordingControlBarView：录制中控制条（计时、暂停/停止、效果快捷开关）
//  - RecordingBorderOverlay：录制区域红框（暂停变琥珀色）
//  - RecordingCountdownView：倒计时浮层
//

import AppKit
import SwiftUI

/// 可响应回车/Esc 的录制 HUD 面板（准备条使用）
final class RecordingHUDPanel: NSPanel {
    var onReturn: (() -> Void)?
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76:
            onReturn?()
        case 53:
            onEscape?()
        default:
            super.keyDown(with: event)
        }
    }
}

// MARK: - 准备条

struct RecordingSetupBarView: View {
    @ObservedObject var controller: RecordingController
    @ObservedObject private var permissions = PermissionManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "record.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.red)
                Text("录制选区")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(controller.pendingSizeText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Divider().opacity(0.6)

            HStack(spacing: 14) {
                Toggle("键盘按键", isOn: overlayBinding(\.showKeyboard))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Toggle("鼠标点击", isOn: overlayBinding(\.showClicks))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Toggle("移动轨迹", isOn: overlayBinding(\.showTrail))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Toggle("光标高亮", isOn: overlayBinding(\.showCursorHighlight))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            .font(.system(size: 12))
            .disabled(!permissions.accessibilityGranted)
            .opacity(permissions.accessibilityGranted ? 1 : 0.5)

            HStack(spacing: 8) {
                Image(systemName: audioSymbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Picker("", selection: Binding(get: { controller.audioSource }, set: { controller.audioSource = $0 })) {
                    ForEach(RecordingAudioSource.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                .labelsHidden()
                .frame(width: 170)
                .controlSize(.small)

                Spacer()

                if !permissions.accessibilityGranted {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text("未授权辅助功能，键鼠效果不可用")
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange)
                    Button("去授权") {
                        permissions.requestAccessibility(prompt: true)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                    .controlSize(.mini)
                }
            }

            HStack(spacing: 8) {
                Text(countdownHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    controller.cancelPreparation()
                } label: {
                    Text("取消").font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("取消录制（Esc）")

                Button {
                    controller.startFromSetup()
                } label: {
                    Label("开始录制", systemImage: "record.circle")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("开始录制（Enter）")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 560, alignment: .leading)
        .background(GlassBarBackground(cornerRadius: 14))
    }

    private var audioSymbol: String {
        switch controller.audioSource {
        case .none: return "speaker.slash"
        case .microphone: return "mic"
        case .systemAudio: return "speaker.wave.2"
        }
    }

    private var countdownHint: String {
        let seconds = AppSettings.shared.recordingCountdownSeconds
        let hotkey = AppSettings.shared.hotkey(for: .record).display
        let countdownText = seconds > 0 ? "倒计时 \(seconds) 秒后开始" : "立即开始"
        return "\(countdownText) · Enter 开始 · Esc 取消 · 录制中 \(hotkey) 停止"
    }

    private func overlayBinding(_ keyPath: WritableKeyPath<RecordingOverlaySettings, Bool>) -> Binding<Bool> {
        Binding(get: { controller.overlaySettings[keyPath: keyPath] },
                set: { controller.overlaySettings[keyPath: keyPath] = $0 })
    }
}

// MARK: - 录制控制条

struct RecordingControlBarView: View {
    @ObservedObject var controller: RecordingController

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(controller.isPaused ? Color.orange : Color.red)
                .frame(width: 8, height: 8)
            Text(controller.elapsedText)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 48, alignment: .leading)

            Divider().frame(height: 18)

            barButton(
                symbol: controller.isPaused ? "play.fill" : "pause.fill",
                title: controller.isPaused ? "继续" : "暂停",
                help: controller.isPaused ? "继续录制" : "暂停录制"
            ) {
                controller.togglePause()
            }

            barButton(
                symbol: "stop.fill",
                title: "停止",
                help: "停止录制并进入编辑（\(AppSettings.shared.hotkey(for: .record).display)）"
            ) {
                controller.stopRecording()
            }

            if controller.audioSource != .none {
                Divider().frame(height: 18)
                Image(systemName: controller.audioSource == .microphone ? "mic.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help(controller.audioSource.title)
            }

        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .fixedSize(horizontal: true, vertical: false)
        .background(GlassBarBackground(cornerRadius: 12))
    }

    private func barButton(symbol: String,
                           title: String,
                           tint: Color? = nil,
                           help: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .buttonStyle(.bordered)
        .tint(tint)
        .controlSize(.small)
        .fixedSize()
        .help(help)
    }


}

// MARK: - 录制边框

struct RecordingBorderOverlay: View {
    @ObservedObject var controller: RecordingController

    var body: some View {
        let paused = controller.isPaused
        let color = paused ? Color.orange : Color.red
        ZStack(alignment: .topLeading) {
            Rectangle()
                .strokeBorder(color, lineWidth: 2.5)
            if paused {
                HStack(spacing: 4) {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 9, weight: .bold))
                    Text("已暂停")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.orange.opacity(0.92))
                )
                .padding(8)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 倒计时

struct RecordingCountdownView: View {
    let remaining: Int

    var body: some View {
        VStack(spacing: 6) {
            Text(remaining > 0 ? "\(remaining)" : "开始")
                .font(.system(size: 68, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.55), radius: 10, y: 2)
                .contentTransition(.numericText())
            Text("即将开始录制 · \(AppSettings.shared.hotkey(for: .record).display) 取消")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .shadow(color: .black.opacity(0.55), radius: 6, y: 1)
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 18)
    }
}
