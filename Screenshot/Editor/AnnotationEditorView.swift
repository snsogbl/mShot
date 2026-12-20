//
//  AnnotationEditorView.swift
//  职责：标注编辑器整体界面（SwiftUI 外壳 + AppKit 画布桥接）。
//  布局：
//  - 画布铺满窗口（AnnotationCanvasRepresentable 包裹 NSScrollView + AnnotationCanvasView）
//  - 左侧悬浮工具栏（指针 + 基础标注 + 高级标注）
//  - 右侧悬浮属性面板（颜色 / 粗细 / 字号 / 马赛克块大小 / 放大镜倍率 / 文字 / 图层 / 删除）
//  - 左下角悬浮缩放与撤销重做条；右下角悬浮 复制 / 保存 / 导出原图
//

import AppKit
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers

struct AnnotationEditorView: View {
    @ObservedObject var store: AnnotationStore
    var onPin: (() -> Void)? = nil

    var body: some View {
        ZStack {
            AnnotationCanvasRepresentable(store: store)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(red: 0.13, green: 0.13, blue: 0.14))
        .overlay(alignment: .leading) {
            toolbar
                .padding(.leading, 14)
                .padding(.vertical, 14)
                .frame(maxHeight: .infinity, alignment: .center)
        }
        .overlay(alignment: .trailing) {
            inspector
                .padding(.trailing, 14)
                .padding(.vertical, 14)
                .frame(maxHeight: .infinity, alignment: .center)
        }
        .overlay(alignment: .bottomLeading) {
            zoomBar.padding(14)
        }
        .overlay(alignment: .bottomTrailing) {
            actionBar.padding(14)
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 左侧工具栏

    private var toolbar: some View {
        VStack(spacing: 4) {
            pointerButton
            Divider().frame(width: 26).overlay(Color.white.opacity(0.15))
            ForEach(AnnotationKind.toolbarItems) { item in
                toolbarItemButton(item)
            }
            Divider().frame(width: 26).overlay(Color.white.opacity(0.15))
            ForEach(AnnotationKind.allCases.filter { $0.isAdvanced }) { kind in
                toolButton(kind)
            }
        }
        .padding(6)
        .background(panelBackground)
    }

    private var pointerButton: some View {
        let active = store.activeTool == .pointer
        return Button {
            store.setTool(.pointer)
        } label: {
            Image(systemName: "cursorarrow")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 30)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .help("选择/移动/缩放（点击标注后拖动或拖动手柄；双击文字可编辑）")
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
            Image(systemName: displayKind.symbolName)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 34, height: 30)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .help("\(item.kinds.map(\.title).joined(separator: " / "))：点击使用，激活后可在右侧面板切换")
    }

    private func toolButton(_ kind: AnnotationKind) -> some View {
        let active = store.activeTool == .annotation(kind)
        return Button {
            if kind == .imageWatermark {
                chooseImageWatermark()
            } else {
                store.setTool(.annotation(kind))
            }
        } label: {
            Image(systemName: kind.symbolName)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 34, height: 30)
                .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.85))
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(active ? Color.accentColor.opacity(0.16) : Color.clear))
        }
        .buttonStyle(.plain)
        .help("\(kind.title)：\(kind.helpText)")
    }

    // MARK: - 右侧属性面板

    private var selected: Annotation? { store.selectedAnnotation }

    private var contextKind: AnnotationKind? {
        if let sel = selected { return sel.kind }
        if case .annotation(let kind) = store.activeTool { return kind }
        return nil
    }

    private var showLineWidth: Bool {
        if let sel = selected { return sel.usesLineWidth }
        if case .annotation(let kind) = store.activeTool {
            switch kind {
            case .arrow, .rectangle, .filledRectangle, .ellipse, .line, .pen, .magnifier: return true
            default: return false
            }
        }
        return true
    }

    private var showFontSize: Bool {
        if let sel = selected { return sel.usesFontSize }
        if case .annotation(let kind) = store.activeTool {
            return kind == .text || kind == .number || kind == .textWatermark
        }
        return true
    }

    private var showBlockSize: Bool {
        if let sel = selected { return sel.kind == .mosaic }
        if case .annotation(let kind) = store.activeTool { return kind == .mosaic }
        return false
    }

    private var showMosaicBrush: Bool { showBlockSize }

    private var showWatermarkOpacity: Bool {
        if let sel = selected { return sel.kind == .textWatermark || sel.kind == .imageWatermark }
        if case .annotation(let kind) = store.activeTool { return kind == .textWatermark || kind == .imageWatermark }
        return false
    }

    private var showMagnifierZoom: Bool {
        if let sel = selected { return sel.kind == .magnifier }
        if case .annotation(let kind) = store.activeTool { return kind == .magnifier }
        return false
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                if let kind = contextKind, let group = AnnotationKind.mergedGroup(containing: kind) {
                    MergedToolSwitcher(variants: group.kinds, selected: kind) { newKind in
                        store.selectToolVariant(newKind)
                    }
                    .help("切换\(group.kinds.map(\.title).joined(separator: " / "))")
                } else {
                    Text(selected?.kind.title ?? "样式默认")
                        .font(.system(size: 12, weight: .semibold))
                }
                Spacer()
                if selected != nil {
                    Text("已选中")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            // 颜色
            VStack(alignment: .leading, spacing: 6) {
                Text("颜色")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(22), spacing: 6), count: 5), spacing: 6) {
                    ForEach(Array(RGBAColor.palette.enumerated()), id: \.offset) { _, color in
                        let isCurrent = abs(color.r - store.currentColor.r) < 0.02 && abs(color.g - store.currentColor.g) < 0.02 && abs(color.b - store.currentColor.b) < 0.02
                        Button {
                            store.applyColor(color)
                        } label: {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(color.swiftUIColor)
                                .frame(width: 22, height: 22)
                                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(isCurrent ? Color.white : Color.white.opacity(0.18), lineWidth: isCurrent ? 2 : 1))
                        }
                        .buttonStyle(.plain)
                        .help(color.hexString)
                    }
                }
                HStack(spacing: 6) {
                    Text("自定义")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ColorPicker("", selection: colorBinding, supportsOpacity: false)
                        .labelsHidden()
                        .frame(width: 40)
                }
            }

            Divider().overlay(Color.white.opacity(0.12))

            if showLineWidth {
                StyleSlider(title: "粗细",
                            valueText: String(format: "%.1f pt", store.currentLineWidth),
                            value: Binding(get: { store.currentLineWidth }, set: { store.applyLineWidth($0) }),
                            range: 1...24,
                            onEditingChanged: { editing in
                                if editing { store.beginMutation() } else { store.endMutation() }
                            })
            }

            if showMosaicBrush {
                StyleSlider(title: "涂抹粗细",
                            valueText: "\(Int(store.currentMosaicBrush.rounded())) pt",
                            value: Binding(get: { store.currentMosaicBrush }, set: { store.applyMosaicBrushWidth($0) }),
                            range: 4...80,
                            onEditingChanged: { editing in
                                if editing { store.beginMutation() } else { store.endMutation() }
                            })
            }

            if showBlockSize {
                StyleSlider(title: "马赛克块大小",
                            valueText: String(format: "%.0f pt", store.currentBlockSize),
                            value: Binding(get: { store.currentBlockSize }, set: { store.applyBlockSize($0) }),
                            range: 4...48,
                            onEditingChanged: { editing in
                                if editing { store.beginMutation() } else { store.endMutation() }
                            })
            }

            if showMagnifierZoom {
                StyleSlider(title: "放大镜倍率",
                            valueText: String(format: "%.1fx", store.currentMagnifierZoom),
                            value: Binding(get: { store.currentMagnifierZoom }, set: { store.applyMagnifierZoom($0) }),
                            range: 1.5...4.0,
                            onEditingChanged: { editing in
                                if editing { store.beginMutation() } else { store.endMutation() }
                            })
            }

            if showFontSize {
                StyleSlider(title: "字号",
                            valueText: String(format: "%.0f pt", store.currentFontSize),
                            value: Binding(get: { store.currentFontSize }, set: { store.applyFontSize($0) }),
                            range: 10...120,
                            onEditingChanged: { editing in
                                if editing { store.beginMutation() } else { store.endMutation() }
                            })
            }

            if let sel = selected, sel.isTextEditable {
                Divider().overlay(Color.white.opacity(0.12))
                VStack(alignment: .leading, spacing: 5) {
                    Text("文字内容")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    InspectorTextEditor(text: sel.text) { newText in
                        store.applyText(newText)
                    }
                    if sel.kind == .text {
                        Text("提示：也可双击画布上的文字直接编辑")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let sel = selected, sel.kind == .number {
                Divider().overlay(Color.white.opacity(0.12))
                VStack(alignment: .leading, spacing: 5) {
                    Text("编号图注")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    InspectorTextEditor(text: sel.numberNote ?? "",
                                        placeholder: "输入编号图注（最多 120 字）") { newNote in
                        store.applyNumberNote(newNote)
                    }
                    .id(sel.id)
                    Text("导出时按序号从小到大，显示在截图右下角，每个序号一行")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if showWatermarkOpacity {
                StyleSlider(title: "水印透明度",
                            valueText: "\(Int((store.currentWatermarkOpacity * 100).rounded()))%",
                            value: Binding(get: { CGFloat(store.currentWatermarkOpacity) },
                                           set: { store.applyWatermarkOpacity(Double($0)) }),
                            range: 0.05...1.0,
                            onEditingChanged: { editing in
                                if editing { store.beginMutation() } else { store.endMutation() }
                            })
            }

            Divider().overlay(Color.white.opacity(0.12))

            if selected != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("图层与删除")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        smallIconButton("arrow.down.to.line", help: "置底") { store.moveLayer(.back) }
                        smallIconButton("arrow.down.square", help: "下移一层") { store.moveLayer(.down) }
                        smallIconButton("arrow.up.square", help: "上移一层") { store.moveLayer(.up) }
                        smallIconButton("arrow.up.to.line", help: "置顶") { store.moveLayer(.front) }
                        Spacer(minLength: 2)
                        Button {
                            store.deleteSelected()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13))
                                .frame(width: 28, height: 26)
                                .foregroundStyle(Color.red)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                        }
                        .buttonStyle(.plain)
                        .help("删除选中标注（Delete）")
                    }
                }
            } else {
                Text("选择画布上的标注可调整图层或删除")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 208)
        .background(panelBackground)
    }

    private var colorBinding: Binding<Color> {
        Binding(get: {
            Color(.sRGB, red: store.currentColor.r, green: store.currentColor.g, blue: store.currentColor.b, opacity: 1)
        }, set: { newColor in
            let ns = NSColor(newColor).usingColorSpace(.sRGB) ?? NSColor.systemRed
            store.applyColor(RGBAColor.from(nsColor: ns))
        })
    }

    private func smallIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 28, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - 左下角：撤销/重做 + 缩放

    private var zoomBar: some View {
        HStack(spacing: 4) {
            iconButton("arrow.uturn.backward", help: "撤销（⌘Z）", disabled: !store.canUndo) {
                store.undo()
            }
            iconButton("arrow.uturn.forward", help: "重做（⇧⌘Z）", disabled: !store.canRedo) {
                store.redo()
            }
            Divider().frame(height: 18).overlay(Color.white.opacity(0.15))
            iconButton("arrow.up.left.and.arrow.down.right", help: "适应窗口") {
                store.fitRequestToken = UUID()
            }
            iconButton("minus", help: "缩小（⌘+滚轮 / 双指捏合）") {
                store.zoom = min(max(store.zoom / 1.25, 0.05), 6)
            }
            Button {
                store.zoom = 1.0
            } label: {
                Text("\(Int((store.zoom * 100).rounded()))%")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .frame(minWidth: 46)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击恢复 100%")
            iconButton("plus", help: "放大") {
                store.zoom = min(max(store.zoom * 1.25, 0.05), 6)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(panelBackground)
    }

    private func iconButton(_ symbol: String, help: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .frame(width: 28, height: 26)
                .foregroundStyle(disabled ? Color.primary.opacity(0.25) : Color.primary.opacity(0.9))
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    // MARK: - 右下角：复制 / 保存 / 导出原图

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button {
                pinAnnotated()
            } label: {
                Label("钉住", systemImage: "pin.fill")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("把当前成品钉在屏幕上")

            Button {
                copyAnnotated()
            } label: {
                Label("复制", systemImage: "doc.on.doc")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .keyboardShortcut("c", modifiers: .command)
            .help("复制带标注图片到剪贴板（⌘C）")

            Button {
                saveAnnotated()
            } label: {
                Label("保存", systemImage: "square.and.arrow.down")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut("s", modifiers: .command)
            .help("按设置目录与格式保存带标注图片（⌘S）")

            Button {
                exportOriginal()
            } label: {
                Label("导出原图", systemImage: "photo")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("单独导出干净原图（不含任何标注）")

            Button {
                store.cancelAutoRedactDetection()
                OCRResultPanelController.shared.extractText(from: store.baseImage)
            } label: {
                Label("提取文字", systemImage: "text.viewfinder")
                    .font(.system(size: 12))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("提取画面中的文字（OCR，本地离线识别）")

            Button {
                store.toggleAutoRedact()
            } label: {
                if store.isAutoRedacting {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("打码中…").font(.system(size: 12))
                    }
                } else {
                    Label(store.autoRedactedCount > 0 ? "取消打码" : "自动打码",
                          systemImage: "wand.and.stars")
                        .font(.system(size: 12, weight: store.autoRedactedCount > 0 ? .semibold : .regular))
                }
            }
            .buttonStyle(.bordered)
            .tint(store.autoRedactedCount > 0 ? Color.accentColor : nil)
            .controlSize(.small)
            .disabled(store.isAutoRedacting)
            .help(store.autoRedactedCount > 0
                  ? "取消自动打码（已打码 \(store.autoRedactedCount) 处，保留手动标注）"
                  : "自动识别并打码手机号、邮箱、身份证号、银行卡号、Token/密码及自定义关键词")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(panelBackground)
    }

    private var panelBackground: some View {
        GlassBarBackground(cornerRadius: 12)
    }

    // MARK: - 动作

    private func pinAnnotated() {
        let image = store.renderAnnotatedImage()
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        PinController.shared.pin(image: image, imageScale: store.imageScale, screen: screen)
        ToastPresenter.shared.show("已钉在屏幕上")
        onPin?()
    }

    private func copyAnnotated() {
        let withAnnotations = store.copyToPasteboard()
        ToastPresenter.shared.show(withAnnotations ? "已复制带标注图片到剪贴板" : "已复制原图到剪贴板")
    }

    private func saveAnnotated() {
        do {
            let url = try store.saveAnnotated()
            ToastPresenter.shared.show("已保存：\(url.lastPathComponent)")
        } catch {
            ToastPresenter.shared.show("保存失败：\(error.localizedDescription)", duration: 3.0)
        }
    }

    private func exportOriginal() {
        do {
            let url = try store.saveOriginal()
            ToastPresenter.shared.show("已导出干净原图：\(url.lastPathComponent)")
        } catch {
            ToastPresenter.shared.show("导出失败：\(error.localizedDescription)", duration: 3.0)
        }
    }

    private func chooseImageWatermark() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "选择一张图片作为图片水印（可拖动/缩放手柄调整位置大小）"
        panel.prompt = "添加水印"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let data = try Data(contentsOf: url)
                if !store.addImageWatermark(data: data) {
                    ToastPresenter.shared.show("无法读取所选图片", duration: 2.6)
                }
            } catch {
                ToastPresenter.shared.show("读取图片失败：\(error.localizedDescription)", duration: 2.6)
            }
        }
    }
}

// MARK: - 样式滑块

private struct StyleSlider: View {
    let title: String
    let valueText: String
    let value: Binding<CGFloat>
    let range: ClosedRange<CGFloat>
    let onEditingChanged: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(value.wrappedValue) },
                                  set: { value.wrappedValue = CGFloat($0) }),
                   in: Double(range.lowerBound)...Double(range.upperBound),
                   onEditingChanged: onEditingChanged)
                .controlSize(.small)
        }
    }
}

// MARK: - 属性面板文字输入（失焦/回车提交）

private struct InspectorTextEditor: View {
    let text: String
    var placeholder: String = "输入文字…"
    let onSubmit: (String) -> Void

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
            .onAppear { draft = text }
            .onChange(of: text) { _, newValue in
                if !focused { draft = newValue }
            }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { submit() }
            }
    }

    private func submit() {
        if draft != text { onSubmit(draft) }
    }
}

// MARK: - 画布桥接（NSScrollView + AnnotationCanvasView）

final class EditorScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    private var inLayout = false

    override func layout() {
        super.layout()
        guard !inLayout else { return }
        inLayout = true
        onLayout?()
        inLayout = false
    }
}


struct AnnotationCanvasRepresentable: NSViewRepresentable {
    @ObservedObject var store: AnnotationStore

    final class Coordinator {
        let store: AnnotationStore
        weak var scrollView: NSScrollView?
        weak var canvas: AnnotationCanvasView?
        var lastZoom: CGFloat?
        var lastFitToken: UUID?
        var didInitialFit = false

        init(store: AnnotationStore) {
            self.store = store
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = EditorScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 1)
        scrollView.allowsMagnification = false
        scrollView.wantsLayer = true

        let canvas = AnnotationCanvasView(store: store)
        scrollView.documentView = canvas
        context.coordinator.scrollView = scrollView
        context.coordinator.canvas = canvas
        scrollView.onLayout = { [weak canvas, weak scrollView] in
            guard let canvas, let scrollView else { return }
            let visible = scrollView.contentView.bounds.size
            guard visible.width > 10, visible.height > 10 else { return }
            let oldFrame = canvas.frame.size
            canvas.layoutDocument(visibleSize: visible)
            if canvas.frame.size != oldFrame {
                canvas.needsDisplay = true
            }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard let canvas = coordinator.canvas else { return }
        let zoom = max(store.zoom, 0.0001)
        let clip = scrollView.contentView
        let visible = clip.bounds.size

        if visible.width > 10, visible.height > 10 {
            let oldZoom = coordinator.lastZoom ?? zoom
            let oldOrigin = clip.bounds.origin
            let oldImageOrigin = canvas.imageOrigin
            if abs(oldZoom - zoom) > 0.0001, canvas.frame.width > 1 {
                // 工具栏按钮/手势触发缩放：保持视口中心对应的图像位置不变
                let centerDocOld = CGPoint(x: oldOrigin.x + visible.width / 2, y: oldOrigin.y + visible.height / 2)
                let imgCenter = CGPoint(x: (centerDocOld.x - oldImageOrigin.x) / oldZoom,
                                        y: (centerDocOld.y - oldImageOrigin.y) / oldZoom)
                canvas.layoutDocument(visibleSize: visible)
                var newOrigin = CGPoint(x: canvas.imageOrigin.x + imgCenter.x * zoom - visible.width / 2,
                                        y: canvas.imageOrigin.y + imgCenter.y * zoom - visible.height / 2)
                newOrigin.x = min(max(newOrigin.x, 0), max(0, canvas.frame.width - visible.width))
                newOrigin.y = min(max(newOrigin.y, 0), max(0, canvas.frame.height - visible.height))
                clip.scroll(to: newOrigin)
                scrollView.reflectScrolledClipView(clip)
            } else {
                // 首次布局 / 窗口尺寸变化：确保 documentView 至少与可视区等大并让图片居中
                canvas.layoutDocument(visibleSize: visible)
            }
        }
        coordinator.lastZoom = zoom

        // 适应窗口（首次打开时窗口/scrollView 布局可能尚未完成，带重试）
        if !coordinator.didInitialFit {
            Self.scheduleInitialFit(scrollView: scrollView, canvas: canvas, coordinator: coordinator, store: store, attempt: 0)
        } else if coordinator.lastFitToken != store.fitRequestToken {
            coordinator.lastFitToken = store.fitRequestToken
            DispatchQueue.main.async { [weak scrollView, weak canvas] in
                guard let scrollView, let canvas else { return }
                let fit = Self.fitZoom(scrollView: scrollView, store: store)
                canvas.applyZoom(fit, anchorImagePoint: nil)
                Self.scrollToTopLeftIfPossible(scrollView: scrollView, store: store)
            }
        }

        canvas.syncTextEditor()
        canvas.needsDisplay = true
    }

    private static func scheduleInitialFit(scrollView: NSScrollView,
                                           canvas: AnnotationCanvasView,
                                           coordinator: Coordinator,
                                           store: AnnotationStore,
                                           attempt: Int) {
        guard !coordinator.didInitialFit else { return }
        let visible = scrollView.contentView.bounds.size
        if visible.width < 100 || visible.height < 100 {
            if attempt < 40 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak scrollView, weak canvas, weak coordinator] in
                    guard let scrollView, let canvas, let coordinator else { return }
                    scheduleInitialFit(scrollView: scrollView, canvas: canvas, coordinator: coordinator, store: store, attempt: attempt + 1)
                }
            }
            return
        }
        coordinator.didInitialFit = true
        coordinator.lastFitToken = store.fitRequestToken
        let fit = fitZoom(scrollView: scrollView, store: store)
        canvas.applyZoom(fit, anchorImagePoint: nil)
        canvas.layoutDocument(visibleSize: scrollView.contentView.bounds.size)
        scrollToTopLeftIfPossible(scrollView: scrollView, store: store)
    }

    private static func fitZoom(scrollView: NSScrollView, store: AnnotationStore) -> CGFloat {
        let visible = scrollView.contentView.bounds.size
        guard visible.width > 10, visible.height > 10 else { return min(1, store.zoom) }
        let inset = AnnotationCanvasView.contentInset
        // 预留左右悬浮面板与底部操作条的空间
        let availW = max(80, visible.width - 2 * inset - 240)
        let availH = max(80, visible.height - 2 * inset - 70)
        let fit = min(availW / CGFloat(max(store.pixelWidth, 1)),
                      availH / CGFloat(max(store.pixelHeight, 1)),
                      1.0)
        return max(0.05, fit)
    }

    /// 适应窗口后回到左上角起点
    private static func scrollToTopLeftIfPossible(scrollView: NSScrollView, store: AnnotationStore) {
        let clip = scrollView.contentView
        clip.scroll(to: .zero)
        scrollView.reflectScrolledClipView(clip)
    }
}
