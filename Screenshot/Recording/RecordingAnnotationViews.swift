//
//  RecordingAnnotationViews.swift
//  职责：录制中的主控制条（录制控制 + 实时标注工具）与按需出现的标注样式条。
//  风格与选区标注工具栏保持一致：主工具栏在上，选中标注工具时在其外侧显示样式条。
//

import AppKit
import SwiftUI

final class RecordingBarLayoutModel: ObservableObject {
    @Published var styleBarOnTop = false
}

struct RecordingTopBarView: View {
    @ObservedObject var controller: RecordingController
    @ObservedObject var annotation: RecordingAnnotationSession
    @ObservedObject var layout: RecordingBarLayoutModel

    private let toolSize = CGSize(width: 31, height: 28)

    var body: some View {
        VStack(spacing: 6) {
            if layout.styleBarOnTop {
                styleBarIfNeeded
                toolbarRow
            } else {
                toolbarRow
                styleBarIfNeeded
            }
        }
    }

    @ViewBuilder
    private var styleBarIfNeeded: some View {
        if let kind = annotation.styleContextKind {
            RecordingAnnotationStyleBar(annotation: annotation, kind: kind)
        }
    }

    private var toolbarRow: some View {
        HStack(spacing: 8) {
                // 录制状态与控制
                Circle()
                    .fill(controller.isPaused ? Color.orange : Color.red)
                    .frame(width: 8, height: 8)
                Text(controller.elapsedText)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 44, alignment: .leading)

                Divider().frame(height: 18)

                barButton(symbol: controller.isPaused ? "play.fill" : "pause.fill",
                          title: controller.isPaused ? "继续" : "暂停",
                          help: controller.isPaused ? "继续录制" : "暂停录制") {
                    controller.togglePause()
                }
                barButton(symbol: "stop.fill", title: "停止",
                          help: "停止录制并进入编辑（\(AppSettings.shared.hotkey(for: .record).display)）") {
                    controller.stopRecording()
                }

                if controller.audioSource != .none {
                    Divider().frame(height: 18)
                    Image(systemName: controller.audioSource == .microphone ? "mic.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .inlineHelp(controller.audioSource.title)
                }

                Divider().frame(height: 18)

                // 实时标注：操作（穿透）/ 选择 / 绘制工具
                operateButton
                selectionButton
                ForEach(RecordingAnnotationSession.toolbarItems) { item in
                    toolbarItemButton(item)
                }

                Divider().frame(height: 18)

                compactIconButton("arrow.uturn.backward", help: "撤销上一个标注",
                                  disabled: !annotation.canUndo) {
                    annotation.undoLast()
                }
                compactIconButton("trash", help: "清空当前所有标注",
                                  disabled: !annotation.canClear) {
                    annotation.clearAll()
                }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .fixedSize(horizontal: true, vertical: false)
        .background(GlassBarBackground(cornerRadius: 12))
    }

    private func barButton(symbol: String, title: String, help: String, action: @escaping () -> Void) -> some View {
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
        .controlSize(.small)
        .fixedSize()
        .inlineHelp(help)
    }

    private var operateButton: some View {
        let active = annotation.isPassThroughMode
        return Button {
            annotation.enterPassThroughMode()
        } label: {
            annotationIcon("hand.raised", active: active)
        }
        .buttonStyle(.plain)
        .inlineHelp("操作（鼠标穿透）：不拦截点击，正常操作被录制的应用")
    }

    private var selectionButton: some View {
        let active = !annotation.isPassThroughMode && annotation.activeTool == .pointer
        return Button {
            annotation.enterSelectionMode()
        } label: {
            annotationIcon("cursorarrow", active: active)
        }
        .buttonStyle(.plain)
        .inlineHelp("选择：点击已有标注选中，可拖动移动；选中后样式条可改样式或删除")
    }

    @ViewBuilder
    private func toolbarItemButton(_ item: AnnotationToolItem) -> some View {
        if item.isMerged {
            mergedToolButton(item)
        } else {
            annotationToolButton(item.kinds[0])
        }
    }

    private func mergedToolButton(_ item: AnnotationToolItem) -> some View {
        let activeKind = annotation.activeKind(in: item)
        let active = activeKind != nil
        let displayKind = activeKind ?? annotation.preferredKind(for: item)
        return Button {
            annotation.selectGroupedTool(item)
        } label: {
            annotationIcon(displayKind.symbolName, active: active)
        }
        .buttonStyle(.plain)
        .inlineHelp("\(item.kinds.map(\.title).joined(separator: " / "))：点击使用，激活后可在样式条切换（绘制后点「操作」恢复鼠标穿透）")
    }

    private func annotationToolButton(_ kind: AnnotationKind) -> some View {
        let active = !annotation.isPassThroughMode && annotation.activeTool == .annotation(kind)
        return Button {
            annotation.selectTool(kind)
        } label: {
            annotationIcon(kind.symbolName, active: active)
        }
        .buttonStyle(.plain)
        .inlineHelp("\(kind.title)：\(kind.helpText)（绘制后保持当前工具，点「操作」恢复鼠标穿透）")
    }

    private func annotationIcon(_ symbol: String, active: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .medium))
            .frame(width: toolSize.width, height: toolSize.height)
            .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
            .contentShape(Rectangle())
    }

    private func compactIconButton(_ symbol: String, help: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 28, height: toolSize.height)
                .foregroundStyle(disabled ? Color.primary.opacity(0.25) : Color.primary.opacity(0.85))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .inlineHelp(help)
    }
}

private struct RecordingAnnotationStyleBar: View {
    @ObservedObject var annotation: RecordingAnnotationSession
    let kind: AnnotationKind

    var body: some View {
        HStack(spacing: 8) {
            if let group = AnnotationKind.mergedGroup(containing: kind) {
                MergedToolSwitcher(variants: group.kinds, selected: kind) { newKind in
                    annotation.selectToolVariant(newKind)
                }
            } else {
                Label(kind.title, systemImage: kind.symbolName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            Divider().frame(height: 18).overlay(Color.primary.opacity(0.14))

            if kind.usesColor {
                HStack(spacing: 5) {
                    ForEach(Array(RGBAColor.palette.enumerated()), id: \.offset) { _, color in
                        let isCurrent = abs(color.r - annotation.currentColor.r) < 0.02
                            && abs(color.g - annotation.currentColor.g) < 0.02
                            && abs(color.b - annotation.currentColor.b) < 0.02
                        Button {
                            annotation.applyColor(color)
                        } label: {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(color.swiftUIColor)
                                .frame(width: 19, height: 19)
                                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(isCurrent ? Color.accentColor : Color.primary.opacity(0.22),
                                                  lineWidth: isCurrent ? 2 : 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .inlineHelp(color.hexString)
                    }
                    Divider()
                        .frame(height: 18)
                        .overlay(Color.primary.opacity(0.14))
                    ColorPicker("", selection: colorBinding, supportsOpacity: false)
                        .labelsHidden()
                        .frame(width: 30)
                }
            }

            if kind.usesLineWidth {
                if kind.usesColor { Divider().frame(height: 18).overlay(Color.primary.opacity(0.14)) }
                sliderControl(title: "粗细",
                              valueText: String(format: "%.0fpt", annotation.currentLineWidth),
                              value: Binding(get: { Double(annotation.currentLineWidth) },
                                             set: { annotation.applyLineWidth(CGFloat($0)) }),
                              range: 1...24, step: 1)
            }

            if kind.usesFontSize {
                if kind.usesColor || kind.usesLineWidth {
                    Divider().frame(height: 18).overlay(Color.primary.opacity(0.14))
                }
                sliderControl(title: "字号",
                              valueText: "\(Int(annotation.currentFontSize.rounded()))pt",
                              value: Binding(get: { Double(annotation.currentFontSize) },
                                             set: { annotation.applyFontSize(CGFloat($0)) }),
                              range: 10...72, step: 1)
            }

            if kind == .spotlight {
                Text("拖动框选要突出的区域，其余画面变暗")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if annotation.selectedAnnotation != nil {
                Divider().frame(height: 18).overlay(Color.primary.opacity(0.14))
                Button {
                    annotation.deleteSelectedAnnotation()
                } label: {
                    Label("删除", systemImage: "trash")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .inlineHelp("删除选中的标注")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .fixedSize(horizontal: true, vertical: false)
        .background(GlassBarBackground(cornerRadius: 12))
    }

    private var colorBinding: Binding<Color> {
        Binding(get: {
            Color(.sRGB, red: annotation.currentColor.r, green: annotation.currentColor.g,
                  blue: annotation.currentColor.b, opacity: 1)
        }, set: { newColor in
            let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? NSColor.systemRed
            annotation.applyColor(RGBAColor.from(nsColor: ns))
        })
    }

    private func sliderControl(title: String, valueText: String, value: Binding<Double>,
                               range: ClosedRange<Double>, step: Double) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Slider(value: value, in: range, step: step)
                .frame(width: 76)
                .controlSize(.small)
            Text(valueText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 32, alignment: .trailing)
        }
    }
}
