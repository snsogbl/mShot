//
//  ScrollControlPanelView.swift
//  职责：滚动长截图界面：单行紧凑工具栏 + 固定位置的独立预览卡片。
//

import Combine
import SwiftUI

/// 预览切片在逻辑长图中的位置信息（用于绘制当前视口绿框与溢出提示）
struct ScrollPreviewMeta: Equatable {
    let sliceStart: Int
    let sliceLength: Int
    let totalExtent: Int
    let viewportStart: Int
    let viewportLength: Int
    let direction: ScrollDirection
}

/// 预览窗上下文长度倍数：预览显示约 1.6 倍视口长度的拼接切片
let scrollPreviewContextFactor: CGFloat = 1.6

/// 固定预览卡片的尺寸：按选区视口在屏幕上的大小计算一次，纵向为竖卡、横向为横卡；
/// 横向宽约 1.6 倍选区宽度，预览更接近实际内容大小，之后不再随图片增长变化。
func scrollPreviewDisplaySize(selectionSize: CGSize, direction: ScrollDirection) -> CGSize {
    let sw = max(selectionSize.width, 1)
    let sh = max(selectionSize.height, 1)
    if direction == .vertical {
        let w = sw
        let h = sh * scrollPreviewContextFactor
        let scale = min(1, 440 / w, 640 / h)
        return CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
    } else {
        let w = sw * scrollPreviewContextFactor
        let h = sh
        let scale = min(1, 900 / w, 540 / h)
        return CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
    }
}

/// 固定位置的悬浮预览卡片：显示当前视口附近的拼接切片 + 细绿色视口定位框 + 溢出渐变箭头
struct ScrollPreviewView: View {
    @ObservedObject var session: ScrollCaptureSession

    private func fitRect(aspect: CGFloat, in size: CGSize) -> CGRect {
        guard aspect > 0, size.width > 0, size.height > 0 else { return .zero }
        let panelAspect = size.width / size.height
        if aspect > panelAspect {
            let w = size.width
            let h = w / aspect
            return CGRect(x: 0, y: (size.height - h) / 2, width: w, height: h)
        } else {
            let h = size.height
            let w = h * aspect
            return CGRect(x: (size.width - w) / 2, y: 0, width: w, height: h)
        }
    }

    private var displayedSliceImageSize: CGSize {
        guard let meta = session.previewMeta else { return .zero }
        if meta.direction == .vertical {
            return CGSize(width: session.viewportPixelWidth, height: meta.sliceLength)
        } else {
            return CGSize(width: meta.sliceLength, height: session.viewportPixelHeight)
        }
    }

    var body: some View {
        let cardSize = scrollPreviewDisplaySize(selectionSize: session.region.size,
                                                direction: session.direction)
        let sliceSize = displayedSliceImageSize
        let aspect = sliceSize.height > 0 ? sliceSize.width / sliceSize.height : 1
        let imageRect = fitRect(aspect: aspect, in: cardSize)
        let meta = session.previewMeta
        let hasLeading = (meta?.sliceStart ?? 0) > 1
        let hasTrailing = {
            guard let meta else { return false }
            return meta.sliceStart + meta.sliceLength < meta.totalExtent - 1
        }()

        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.regularMaterial)

            if let preview = session.previewImage, meta != nil {
                Image(nsImage: preview)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: imageRect.width, height: imageRect.height)
                    .offset(x: imageRect.minX, y: imageRect.minY)

                // 当前视口在长图中的位置：细绿色定位框
                viewportMarker(meta: meta!, imageRect: imageRect)

                // 溢出提示：前面/后面还有已拼接内容
                overflowOverlay(meta: meta!, imageRect: imageRect,
                                hasLeading: hasLeading, hasTrailing: hasTrailing)
            }
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.72), lineWidth: 1.2)
        )
    }

    @ViewBuilder
    private func viewportMarker(meta: ScrollPreviewMeta, imageRect: CGRect) -> some View {
        let sliceLen = max(CGFloat(meta.sliceLength), 1)
        let startFrac = min(max(CGFloat(meta.viewportStart - meta.sliceStart) / sliceLen, 0), 1)
        let lenFrac = min(max(CGFloat(meta.viewportLength) / sliceLen, 0), 1 - startFrac)
        let markerRect: CGRect = {
            if meta.direction == .vertical {
                return CGRect(x: imageRect.minX,
                              y: imageRect.minY + startFrac * imageRect.height,
                              width: imageRect.width,
                              height: max(8, lenFrac * imageRect.height))
            } else {
                return CGRect(x: imageRect.minX + startFrac * imageRect.width,
                              y: imageRect.minY,
                              width: max(8, lenFrac * imageRect.width),
                              height: imageRect.height)
            }
        }()
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color(red: 0.13, green: 0.66, blue: 0.40).opacity(0.05))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color(red: 0.13, green: 0.66, blue: 0.40), lineWidth: 1.5)
            )
            .frame(width: markerRect.width, height: markerRect.height)
            .offset(x: markerRect.minX, y: markerRect.minY)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func overflowOverlay(meta: ScrollPreviewMeta,
                                 imageRect: CGRect,
                                 hasLeading: Bool,
                                 hasTrailing: Bool) -> some View {
        let fadeLength: CGFloat = meta.direction == .vertical ? 26 : 34
        if meta.direction == .vertical {
            if hasLeading {
                LinearGradient(colors: [Color.white, Color.white.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(width: imageRect.width, height: fadeLength)
                    .offset(x: imageRect.minX, y: imageRect.minY)
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(red: 0.42, green: 0.51, blue: 0.62))
                    .frame(width: imageRect.width)
                    .offset(x: imageRect.minX, y: imageRect.minY + 5)
            }
            if hasTrailing {
                LinearGradient(colors: [Color.white.opacity(0), Color.white], startPoint: .top, endPoint: .bottom)
                    .frame(width: imageRect.width, height: fadeLength)
                    .offset(x: imageRect.minX, y: imageRect.maxY - fadeLength)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(red: 0.42, green: 0.51, blue: 0.62))
                    .frame(width: imageRect.width)
                    .offset(x: imageRect.minX, y: imageRect.maxY - 18)
            }
        } else {
            if hasLeading {
                LinearGradient(colors: [Color.white, Color.white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                    .frame(width: fadeLength, height: imageRect.height)
                    .offset(x: imageRect.minX, y: imageRect.minY)
                Image(systemName: "chevron.left")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(red: 0.42, green: 0.51, blue: 0.62))
                    .frame(height: imageRect.height)
                    .offset(x: imageRect.minX + 5, y: imageRect.minY)
            }
            if hasTrailing {
                LinearGradient(colors: [Color.white.opacity(0), Color.white], startPoint: .leading, endPoint: .trailing)
                    .frame(width: fadeLength, height: imageRect.height)
                    .offset(x: imageRect.maxX - fadeLength, y: imageRect.minY)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color(red: 0.42, green: 0.51, blue: 0.62))
                    .frame(height: imageRect.height)
                    .offset(x: imageRect.maxX - 15, y: imageRect.minY)
            }
        }
    }
}

/// 单行紧凑工具栏
struct ScrollControlPanelView: View {
    @ObservedObject var session: ScrollCaptureSession

    private let accessTimer = Timer.publish(every: 1.2, on: .main, in: .common).autoconnect()

    private var displayText: String {
        if let notice = session.notice, !notice.isEmpty {
            return notice
        }
        return "第 \(session.frameCount) 帧 · \(session.canvasWidth)×\(session.canvasHeight) px"
    }

    private var displayColor: Color {
        session.hasWarning ? Color.orange : Color.primary.opacity(0.86)
    }

    var body: some View {
        HStack(spacing: 9) {
            dragHandle
            statusText
            divider
            directionControl
            divider
            pinButton
            finishButton
            cancelButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(GlassBarBackground(cornerRadius: 14))
        .fixedSize()
        .onReceive(accessTimer) { _ in
            session.refreshAccess()
        }
    }

    private var dragHandle: some View {
        HStack(spacing: 3) {
            dotColumn
            dotColumn
        }
        .frame(width: 12, height: 22)
    }

    private var dotColumn: some View {
        VStack(spacing: 3) {
            Circle().fill(Color.black.opacity(0.35)).frame(width: 3, height: 3)
            Circle().fill(Color.black.opacity(0.35)).frame(width: 3, height: 3)
            Circle().fill(Color.black.opacity(0.35)).frame(width: 3, height: 3)
        }
    }

    private var statusText: some View {
        Text(displayText)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .foregroundStyle(displayColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(minWidth: 150, maxWidth: 250, alignment: .leading)
            .help(session.status)
    }

    private var directionControl: some View {
        HStack(spacing: 2) {
            ForEach(ScrollDirection.allCases) { dir in
                directionButton(dir)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
        .disabled(session.frameCount > 1)
        .opacity(session.frameCount > 1 ? 0.55 : 1)
    }

    private func directionButton(_ dir: ScrollDirection) -> some View {
        let selected = session.direction == dir
        return Button {
            session.setDirection(dir)
        } label: {
            Text(dir.title)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(width: 42, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(selected ? Color.accentColor.opacity(0.16) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private var pinButton: some View {
        Button {
            session.pinToScreen()
        } label: {
            Label("钉住", systemImage: "pin.fill")
                .font(.system(size: 12, weight: .medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help("把当前长截图钉在屏幕上")
    }

    private var finishButton: some View {
        Button {
            session.finish()
        } label: {
            Label("完成", systemImage: "checkmark")
                .font(.system(size: 12, weight: .semibold))
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .help("结束滚动截图并在编辑器中预览拼接结果")
    }

    private var cancelButton: some View {
        Button {
            session.cancel()
        } label: {
            Text("取消")
                .font(.system(size: 12))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.14))
            .frame(width: 1, height: 24)
    }
}
