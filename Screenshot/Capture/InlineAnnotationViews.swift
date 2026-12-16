//
//  InlineAnnotationViews.swift
//  职责：选区框内直接标注（Inline Annotation）的悬浮工具栏与属性/动作控制条（SwiftUI）。
//  - InlineToolbarView：水平悬浮工具栏（指针 + 13 种标注工具），与下方属性条方向一致
//  - InlineControlBarView：水平悬浮的"颜色/属性 + 动作"控制条；属性区域会根据
//    当前选中的标注或当前激活的标注工具动态显示对应内容：
//      · 箭头/矩形/椭圆/直线/画笔：颜色 + 粗细
//      · 实心矩形：颜色
//      · 序号：颜色 + 字号
//      · 文字：颜色 + 字号（选中时含文字内容输入）
//      · 文字水印：颜色 + 字号 + 文字内容（选中时）
//      · 放大镜：颜色 + 粗细 + 倍率
//      · 马赛克：块大小（无颜色）
//      · 聚光灯 / 图片水印：无颜色样式（提示操作方式）
//      · 指针且未选中任何标注：仅提示与动作按钮
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 全局统一的系统材质玻璃背景（跟随浅色/深色外观，带高光、描边与柔和阴影）
struct GlassBarBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 14

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(colorScheme == .dark ? 0.10 : 0.26),
                                Color.white.opacity(0.015)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                        lineWidth: 0.8
                    )
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.18), radius: 14, y: 5)
    }
}

struct InlineToolbarView: View {
    @ObservedObject var store: AnnotationStore
    let onOpenImageWatermark: () -> Void
    let onStartScroll: () -> Void
    let onExtractText: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            pointerButton
            divider
            ForEach(AnnotationKind.allCases.filter { !$0.isAdvanced }) { kind in
                toolButton(kind)
            }
            divider
            ForEach(AnnotationKind.allCases.filter { $0.isAdvanced }) { kind in
                toolButton(kind)
            }
            divider
            Button {
                onStartScroll()
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 32, height: 28)
                    .foregroundStyle(Color.primary.opacity(0.85))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.clear))
            }
            .buttonStyle(.plain)
            .inlineHelp("滚动长截图：以当前选区为滚动视口，自动/手动滚动并拼接长图")

            Button {
                onExtractText()
            } label: {
                Image(systemName: "text.viewfinder")
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 32, height: 28)
                    .foregroundStyle(Color.primary.opacity(0.85))
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.clear))
            }
            .buttonStyle(.plain)
            .inlineHelp("提取文字：识别当前截图中的文字（中英文），可选中或一键复制")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .background(GlassBarBackground(cornerRadius: 14))
    }

    private var divider: some View {
        Divider()
            .frame(height: 22)
            .overlay(Color.primary.opacity(0.14))
            .padding(.horizontal, 2)
    }

    private var pointerButton: some View {
        let active = store.activeTool == .pointer
        return Button {
            store.setTool(.pointer)
        } label: {
            Image(systemName: "cursorarrow")
                .font(.system(size: 13.5, weight: .semibold))
                .frame(width: 32, height: 28)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.82))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .inlineHelp("选择 / 移动 / 缩放（双击文字可编辑）")
    }

    private func toolButton(_ kind: AnnotationKind) -> some View {
        let isWatermark = kind == .textWatermark || kind == .imageWatermark
        let active = store.activeTool == .annotation(kind) || (isWatermark && store.selectedAnnotation?.kind == kind)
        return Button {
            if kind == .textWatermark {
                if let existing = store.annotations.last(where: { $0.kind == .textWatermark }) {
                    // 已有文字水印：切回水印按钮只选中它进行编辑，不再重复添加
                    store.select(existing.id)
                    store.setTool(.pointer)
                } else {
                    let center = CGPoint(x: CGFloat(store.pixelWidth) / 2, y: CGFloat(store.pixelHeight) / 2)
                    store.createClickAnnotation(kind: .textWatermark, at: center)
                    store.setTool(.pointer)
                }
            } else if kind == .imageWatermark {
                if let existing = store.annotations.last(where: { $0.kind == .imageWatermark }) {
                    store.select(existing.id)
                    store.setTool(.pointer)
                } else {
                    onOpenImageWatermark()
                }
            } else {
                store.setTool(.annotation(kind))
            }
        } label: {
            Image(systemName: kind.symbolName)
                .font(.system(size: 13.5, weight: .medium))
                .frame(width: 32, height: 28)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.82))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .inlineHelp("\(kind.title)：\(kind.helpText)")
    }

}

struct InlineControlBarView: View {
    @ObservedObject var store: AnnotationStore
    let onPin: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onCancel: () -> Void

    /// 样式面板对应的标注类型：优先当前选中的标注，其次当前激活的标注工具
    private var contextKind: AnnotationKind? {
        if let selected = store.selectedAnnotation {
            return selected.kind
        }
        if case .annotation(let kind) = store.activeTool {
            return kind
        }
        return nil
    }

    private var selected: Annotation? { store.selectedAnnotation }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if let kind = contextKind {
                    Text(kind.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.85))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.08)))

                    styleControls(for: kind)

                    if let sel = selected, sel.isTextEditable {
                        InlineTextEditor(text: sel.text, onTextSubmit: { newText in
                            store.applyText(newText)
                        }, autoFocus: sel.kind == .textWatermark)
                        .frame(width: 128)
                    }
                    if kind == .textWatermark || kind == .imageWatermark {
                        sliderControl(title: "透明度",
                                      valueText: "\(Int((store.currentWatermarkOpacity * 100).rounded()))%",
                                      value: Binding(get: { CGFloat(store.currentWatermarkOpacity) },
                                                     set: { store.applyWatermarkOpacity(Double($0)) }),
                                      range: 0.05...1.0)
                        Button {
                            store.deleteSelected()
                        } label: {
                            Label("删除水印", systemImage: "trash")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .inlineHelp("删除当前水印")
                    }

                    Spacer(minLength: 0)
                } else {
                    Image(systemName: "cursorarrow")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text("未选中标注：点击画布上的标注，或选择上方工具后在此调整对应样式")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 22)

            HStack(spacing: 5) {
                iconButton("arrow.uturn.backward", help: "撤销（⌘Z）", disabled: !store.canUndo) { store.undo() }
                iconButton("arrow.uturn.forward", help: "重做（⇧⌘Z）", disabled: !store.canRedo) { store.redo() }

                Divider().frame(height: 16).overlay(Color.primary.opacity(0.14))

                iconButton("arrow.down.to.line", help: "置底", disabled: selected == nil) { store.moveLayer(.back) }
                iconButton("arrow.down.square", help: "下移一层", disabled: selected == nil) { store.moveLayer(.down) }
                iconButton("arrow.up.square", help: "上移一层", disabled: selected == nil) { store.moveLayer(.up) }
                iconButton("arrow.up.to.line", help: "置顶", disabled: selected == nil) { store.moveLayer(.front) }
                iconButton("trash", help: "删除选中标注（Delete）", disabled: selected == nil, tint: .red) { store.deleteSelected() }


                if let sel = selected {
                    Text(sel.kind.title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("拖选区边缘/手柄调整范围 · 拖空白移动选区 · Enter/双击复制 · Esc 取消")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }

                Spacer(minLength: 6)

                Button {
                    onPin()
                } label: {
                    Label("钉住", systemImage: "pin.fill")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .inlineHelp("钉在屏幕上")

                Button {
                    onCopy()
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .inlineHelp("复制带标注图片到剪贴板（⌘C）")

                Button {
                    onSave()
                } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .inlineHelp("按设置目录与格式保存带标注图片（⌘S）")


                Button(role: .destructive) {
                    onCancel()
                } label: {
                    Text("取消")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .inlineHelp("放弃本次截图（Esc）")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(width: 900, alignment: .leading)
        .background(GlassBarBackground(cornerRadius: 14))
    }

    // MARK: - 不同标注类型对应不同的样式控件

    @ViewBuilder
    private func styleControls(for kind: AnnotationKind) -> some View {
        // 颜色（仅对使用颜色的标注类型显示）
        if kind.usesColor {
            HStack(spacing: 5) {
                ForEach(Array(RGBAColor.palette.enumerated()), id: \.offset) { _, color in
                    let isCurrent = abs(color.r - store.currentColor.r) < 0.02 && abs(color.g - store.currentColor.g) < 0.02 && abs(color.b - store.currentColor.b) < 0.02
                    Button {
                        store.applyColor(color)
                    } label: {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(color.swiftUIColor)
                            .frame(width: 19, height: 19)
                            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(isCurrent ? Color.accentColor : Color.primary.opacity(0.22), lineWidth: isCurrent ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                    .inlineHelp(color.hexString)
                }
                ColorPicker("", selection: colorBinding, supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 32)
            }

            Divider().frame(height: 20)
        }

        // 线宽（箭头/空心矩形/圆形/直线/画笔/放大镜）
        if kind.usesLineWidth {
            sliderControl(title: "粗细",
                          valueText: String(format: "%.1fpt", store.currentLineWidth),
                          value: Binding(get: { store.currentLineWidth }, set: { store.applyLineWidth($0) }),
                          range: 1...24)
        }

        // 字号（文字/序号/文字水印）
        if kind.usesFontSize {
            sliderControl(title: "字号",
                          valueText: "\(Int(store.currentFontSize.rounded()))pt",
                          value: Binding(get: { store.currentFontSize }, set: { store.applyFontSize($0) }),
                          range: 10...120)
        }

        // 马赛克：涂抹粗细 + 块大小（不显示颜色）
        if kind == .mosaic {
            sliderControl(title: "涂抹粗细",
                          valueText: "\(Int(store.currentMosaicBrush.rounded()))pt",
                          value: Binding(get: { store.currentMosaicBrush }, set: { store.applyMosaicBrushWidth($0) }),
                          range: 4...80)
            sliderControl(title: "块大小",
                          valueText: "\(Int(store.currentBlockSize.rounded()))pt",
                          value: Binding(get: { store.currentBlockSize }, set: { store.applyBlockSize($0) }),
                          range: 4...48)
        }

        // 放大镜倍率
        if kind == .magnifier {
            sliderControl(title: "倍率",
                          valueText: String(format: "%.1fx", store.currentMagnifierZoom),
                          value: Binding(get: { store.currentMagnifierZoom }, set: { store.applyMagnifierZoom($0) }),
                          range: 1.5...4.0)
        }

        // 无颜色/无数值样式的类型：给出简短操作提示
        if kind == .spotlight {
            Text("拖动位置 / 拖动手柄调整高亮范围")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
    }


    private var colorBinding: Binding<Color> {
        Binding(get: {
            Color(.sRGB, red: store.currentColor.r, green: store.currentColor.g, blue: store.currentColor.b, opacity: 1)
        }, set: { newColor in
            let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? NSColor.systemRed
            store.applyColor(RGBAColor.from(nsColor: ns))
        })
    }

    private func sliderControl(title: String, valueText: String, value: Binding<CGFloat>, range: ClosedRange<CGFloat>) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Slider(value: Binding(get: { Double(value.wrappedValue) },
                                  set: { value.wrappedValue = CGFloat($0) }),
                   in: Double(range.lowerBound)...Double(range.upperBound),
                   onEditingChanged: { editing in
                       if editing { store.beginMutation() } else { store.endMutation() }
                   })
                .frame(width: 86)
                .controlSize(.small)
            Text(valueText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 38, alignment: .trailing)
        }
    }

    private func iconButton(_ symbol: String, help: String, disabled: Bool = false, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 24)
                .foregroundStyle(disabled ? Color.primary.opacity(0.25) : (tint ?? Color.primary.opacity(0.9)))
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .inlineHelp(help)
    }
}

private struct InlineTextEditor: View {
    let text: String
    let onTextSubmit: (String) -> Void
    var autoFocus: Bool = false

    @State private var draft: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("文字…", text: $draft)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12))
            .focused($focused)
            .onSubmit {
                submit()
                focused = false
            }
            .onAppear {
                draft = text
                if autoFocus {
                    DispatchQueue.main.async {
                        focused = true
                        NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                    }
                }
            }
            .onChange(of: text) { _, newValue in
                if !focused { draft = newValue }
            }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { submit() }
            }
    }

    private func submit() {
        if draft != text { onTextSubmit(draft) }
    }
}


// MARK: - 悬浮面板专用工具提示（系统 .help 的 tooltip 窗口层级较低，会被选区遮罩挡住）

@MainActor
final class InlineTooltipPresenter {
    static let shared = InlineTooltipPresenter()

    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    private init() {}

    func show(_ text: String) {
        guard !text.isEmpty else { return }
        hideWorkItem?.cancel()

        let hosting = NSHostingView(rootView: InlineTooltipView(text: text))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize

        let p: NSPanel
        if let existing = panel {
            p = existing
            p.contentView = hosting
        } else {
            p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered,
                        defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.becomesKeyOnlyIfNeeded = true
            p.isFloatingPanel = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            // 必须高于选区遮罩 (screenSaverWindow + 1 是标注工具栏面板)，否则提示会被遮罩挡住
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
            panel = p
        }
        p.contentView = hosting
        p.setContentSize(size)

        let mouse = NSEvent.mouseLocation
        let screen = ScreenGeometry.screen(containing: mouse) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? ScreenGeometry.screensUnion
        var x = mouse.x + 16
        if x + size.width > visible.maxX - 8 { x = mouse.x - size.width - 12 }
        x = max(visible.minX + 6, x)
        var y = mouse.y - size.height - 16
        if y < visible.minY + 8 { y = mouse.y + 18 }
        y = min(max(y, visible.minY + 6), visible.maxY - size.height - 6)
        p.setFrameOrigin(NSPoint(x: x, y: y))
        p.orderFrontRegardless()

        let item = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: item)
    }

    func hide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        panel?.orderOut(nil)
    }
}

private struct InlineTooltipView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.primary)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 300, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(GlassBarBackground(cornerRadius: 9))
    }
}

private struct InlineHelpModifier: ViewModifier {
    let text: String
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .onHover { isHovering in
                hovering = isHovering
                if isHovering {
                    InlineTooltipPresenter.shared.show(text)
                } else {
                    InlineTooltipPresenter.shared.hide()
                }
            }
            .onDisappear {
                if hovering {
                    InlineTooltipPresenter.shared.hide()
                }
            }
    }
}

extension View {
    func inlineHelp(_ text: String) -> some View {
        modifier(InlineHelpModifier(text: text))
    }
}
