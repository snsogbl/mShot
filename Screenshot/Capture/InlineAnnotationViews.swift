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
//      · 指针且未选中任何标注：不显示样式行，仅显示动作按钮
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
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                        lineWidth: 0.8
                    )
            )
    }
}

/// 合并工具形态切换器（画笔/直线、空心矩形/实心矩形）
struct MergedToolSwitcher: View {
    let variants: [AnnotationKind]
    let selected: AnnotationKind
    let onSelect: (AnnotationKind) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(variants, id: \.self) { kind in
                let active = kind == selected
                Button {
                    onSelect(kind)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: kind.symbolName)
                            .font(.system(size: 11, weight: .medium))
                        Text(kind.switcherTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(active ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .inlineHelp(kind.title)
            }
        }
    }
}

struct InlineToolbarView: View {
    @ObservedObject var store: AnnotationStore
    let onOpenImageWatermark: () -> Void
    let onStartScroll: () -> Void
    let onExtractText: () -> Void
    let onRecord: () -> Void
    let onPin: () -> Void
    let onLiveWindow: () -> Void
    let onCopy: () -> Void
    let onSave: () -> Void
    let onCancel: () -> Void

    private let buttonSize = CGSize(width: 34, height: 30)

    var body: some View {
        HStack(spacing: 1) {
            pointerButton
            separator
            ForEach(AnnotationKind.toolbarItems) { item in
                toolbarItemButton(item)
            }
            separator
            ForEach(AnnotationKind.allCases.filter { $0.isAdvanced }) { kind in
                toolButton(kind)
            }
            separator
            plainIconButton("arrow.up.arrow.down", help: "滚动长截图：以当前选区为滚动视口，自动/手动滚动并拼接长图") {
                onStartScroll()
            }
            plainIconButton("text.viewfinder", help: "提取文字：识别当前截图中的文字（中英文），可选中或一键复制") {
                onExtractText()
            }
            autoRedactButton
            recordButton
            separator
            iconButton("arrow.uturn.backward", help: "撤销（⌘Z）", disabled: !store.canUndo) { store.undo() }
            iconButton("arrow.uturn.forward", help: "重做（⇧⌘Z）", disabled: !store.canRedo) { store.redo() }
            separator
            iconButton("pin.fill", help: "钉在屏幕上") { onPin() }
            iconButton("pip", help: "盯窗口：把当前选区绑定到所在窗口，生成实时更新的悬浮小窗") { onLiveWindow() }
            copyButton
            iconButton("square.and.arrow.down", help: "按设置目录与格式保存带标注图片（⌘S）") { onSave() }
            iconButton("xmark", help: "放弃本次截图（Esc）", tint: Color.primary.opacity(0.65)) { onCancel() }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(GlassBarBackground(cornerRadius: 14))
    }

    private var separator: some View {
        Divider()
            .frame(height: 20)
            .overlay(Color.primary.opacity(0.14))
            .padding(.horizontal, 2)
    }

    private func baseIcon(_ systemName: String, size: CGFloat = 13.5) -> some View {
        Image(systemName: systemName)
            .font(.system(size: size, weight: .medium))
            .frame(width: buttonSize.width, height: buttonSize.height)
            .contentShape(Rectangle())
    }

    private func iconButton(_ symbol: String, help: String, disabled: Bool = false, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            baseIcon(symbol)
                .foregroundStyle(disabled ? Color.primary.opacity(0.25) : (tint ?? Color.primary.opacity(0.85)))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .inlineHelp(help)
    }

    private func plainIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            baseIcon(symbol)
                .foregroundStyle(Color.primary.opacity(0.85))
        }
        .buttonStyle(.plain)
        .inlineHelp(help)
    }

    private var copyButton: some View {
        Button {
            onCopy()
        } label: {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.85))
                .frame(width: buttonSize.width, height: buttonSize.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .inlineHelp("复制带标注图片到剪贴板（⌘C）")
    }

    private var autoRedactButton: some View {
        let active = store.autoRedactedCount > 0
        let busy = store.isAutoRedacting
        return Button {
            store.toggleAutoRedact()
        } label: {
            ZStack {
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                } else {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 13.5, weight: .medium))
                }
            }
            .frame(width: buttonSize.width, height: buttonSize.height)
            .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .inlineHelp(active
                    ? "取消自动打码（已打码 \(store.autoRedactedCount) 处）"
                    : "自动打码：本地识别并打码手机号、邮箱、身份证号、银行卡号、Token/密码及自定义关键词")
    }

    private var recordButton: some View {
        Button {
            onRecord()
        } label: {
            baseIcon("record.circle", size: 14)
                .foregroundStyle(Color.primary.opacity(0.85))
        }
        .buttonStyle(.plain)
        .inlineHelp("录制：以当前选区作为录制区域（可先拖动选区边缘/手柄调整范围）")
    }

    private var pointerButton: some View {
        let active = store.activeTool == .pointer
        return Button {
            store.setTool(.pointer)
        } label: {
            baseIcon("cursorarrow", size: 13.5)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.82))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .inlineHelp("选择 / 移动 / 缩放（双击文字可编辑）")
    }

    @ViewBuilder
    private func toolbarItemButton(_ item: AnnotationToolItem) -> some View {
        if item.isMerged {
            mergedToolButton(item)
        } else {
            toolButton(item.kinds[0])
        }
    }

    private func mergedToolButton(_ item: AnnotationToolItem) -> some View {
        let activeKind = store.activeKind(in: item)
        let active = activeKind != nil
        let displayKind = activeKind ?? store.preferredKind(for: item)
        return Button {
            store.selectGroupedTool(item)
        } label: {
            baseIcon(displayKind.symbolName, size: 13.5)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.82))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .inlineHelp("\(item.kinds.map(\.title).joined(separator: " / "))：点击使用，激活后可在下方样式栏切换")
    }

    private func toolButton(_ kind: AnnotationKind) -> some View {
        let isWatermark = kind == .textWatermark || kind == .imageWatermark
        let active = store.activeTool == .annotation(kind) || (isWatermark && store.selectedAnnotation?.kind == kind)
        return Button {
            if kind == .textWatermark {
                if let existing = store.annotations.last(where: { $0.kind == .textWatermark }) {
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
            baseIcon(kind.symbolName, size: 13.5)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.82))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .inlineHelp("\(kind.title)：\(kind.helpText)")
    }
}

struct InlineControlBarView: View {
    @ObservedObject var store: AnnotationStore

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
        if let kind = contextKind {
            HStack(spacing: 8) {
                if let group = AnnotationKind.mergedGroup(containing: kind) {
                    MergedToolSwitcher(variants: group.kinds, selected: kind) { newKind in
                        store.selectToolVariant(newKind)
                    }
                } else {
                    Label(kind.title, systemImage: kind.symbolName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }

                Divider().frame(height: 18).overlay(Color.primary.opacity(0.14))

                styleControls(for: kind)

                if let sel = selected, sel.kind == .number {
                    InlineTextEditor(text: sel.numberNote ?? "",
                                     placeholder: "编号图注…",
                                     onTextSubmit: { newNote in
                                         store.applyNumberNote(newNote)
                                     },
                                     autoFocus: store.numberNoteFocusID == sel.id)
                    .id(sel.id)
                    .frame(width: 156)
                    .inlineHelp("编号图注：为这个序号填写说明，导出时按序号从小到大汇总到截图右下角（最多 120 字）")
                }

                if let sel = selected, sel.isTextEditable {
                    InlineTextEditor(text: sel.text, onTextSubmit: { newText in
                        store.applyText(newText)
                    }, autoFocus: sel.kind == .textWatermark)
                    .frame(width: 140)
                }

                if kind == .textWatermark || kind == .imageWatermark {
                    sliderControl(title: "透明度",
                                  valueText: "\(Int((store.currentWatermarkOpacity * 100).rounded()))%",
                                  value: Binding(get: { CGFloat(store.currentWatermarkOpacity) },
                                                 set: { store.applyWatermarkOpacity(Double($0)) }),
                                  range: 0.05...1.0)
                }

                if let sel = selected {
                    Divider().frame(height: 18).overlay(Color.primary.opacity(0.14))
                    if sel.kind != .textWatermark && sel.kind != .imageWatermark {
                        iconButton("arrow.down.to.line", help: "置底") { store.moveLayer(.back) }
                        iconButton("arrow.down.square", help: "下移一层") { store.moveLayer(.down) }
                        iconButton("arrow.up.square", help: "上移一层") { store.moveLayer(.up) }
                        iconButton("arrow.up.to.line", help: "置顶") { store.moveLayer(.front) }
                    }
                    iconButton("trash", help: "删除选中标注（Delete）", tint: .red) { store.deleteSelected() }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(GlassBarBackground(cornerRadius: 12))
        }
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
                Divider()
                    .frame(height: 18)
                    .overlay(Color.primary.opacity(0.14))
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
                .foregroundStyle(disabled ? Color.primary.opacity(0.25) : (tint ?? Color.primary.opacity(0.85)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .inlineHelp(help)
    }
}

private struct InlineTextEditor: View {
    let text: String
    var placeholder: String = "文字…"
    let onTextSubmit: (String) -> Void
    var autoFocus: Bool = false

    @State private var draft: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(placeholder, text: $draft)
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
