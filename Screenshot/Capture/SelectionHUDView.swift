//
//  SelectionHUDView.swift
//  职责：选区调整阶段悬浮控制条（SwiftUI）。
//  内容：像素坐标/宽高输入、固定比例预设与自定义比例、锁定/取消、操作提示。
//  输入任意数值后按回车会提交并锁定选区（符合"回车锁定选区"要求）。
//

import SwiftUI

struct SelectionHUDView: View {
    @ObservedObject var session: SelectionSession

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

                Spacer(minLength: 6)

                Button {
                    session.confirm()
                } label: {
                    Label("确认", systemImage: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("确认选区并进入选区内标注（Enter）")

                Button {
                    session.cancel()
                } label: {
                    Text("取消").font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("取消截图（Esc）")
            }

            Text("方向键移动 1px · Shift+方向键调整大小 · 按 C 拾取鼠标处颜色 · Enter 确认并开始标注 · Esc 取消")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 700, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        .onExitCommand { session.cancel() }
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
