//
//  PinLayoutCoordinator.swift
//  职责：统一管理「盯图」静态贴图与「盯窗口」实时小窗的布局。
//  - 两类窗口共用同一个整理模式/锚点/排序与拖拽吸附
//  - 默认纵向自动整理，新窗口自动排入同一列
//

import AppKit
import QuartzCore

@MainActor
final class PinLayoutEntry {
    weak var panel: NSPanel?
    let aspect: CGFloat
    private let applyFrameClosure: (NSRect, Bool) -> Void
    private let refreshClosure: () -> Void

    init(panel: NSPanel,
         aspect: CGFloat,
         applyFrame: @escaping (NSRect, Bool) -> Void,
         refresh: @escaping () -> Void) {
        self.panel = panel
        self.aspect = max(0.01, aspect)
        self.applyFrameClosure = applyFrame
        self.refreshClosure = refresh
    }

    var isAlive: Bool { panel != nil }
    var frame: NSRect { panel?.frame ?? .zero }

    func applyLayoutFrame(_ frame: NSRect, animate: Bool) {
        applyFrameClosure(frame, animate)
    }

    func refreshContent() {
        refreshClosure()
    }
}

@MainActor
final class PinLayoutCoordinator {
    static let shared = PinLayoutCoordinator()

    private(set) var entries: [PinLayoutEntry] = []
    private(set) var layoutMode: PinLayoutMode
    private(set) var layoutAnchor: PinCorner
    private var layoutScreen: NSScreen?
    private var screenObserver: NSObjectProtocol?

    private init() {
        let settings = AppSettings.shared
        self.layoutMode = settings.pinLayoutMode
        self.layoutAnchor = settings.pinLayoutAnchor
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                               object: nil,
                                                               queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.layoutMode != .free, !self.entries.isEmpty else { return }
                if let screen = self.layoutScreen, !NSScreen.screens.contains(where: { $0 == screen }) {
                    self.layoutScreen = NSScreen.main ?? NSScreen.screens.first
                }
                self.applyLayout(animated: true)
            }
        }
    }

    // MARK: - 注册 / 移除

    func register(_ entry: PinLayoutEntry, initialSize: CGSize, on screen: NSScreen?) {
        guard entry.isAlive else { return }
        entries.append(entry)
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first

        if layoutMode == .free {
            entry.applyLayoutFrame(NSRect(origin: initialFreeOrigin(size: initialSize, on: targetScreen),
                                          size: initialSize), animate: false)
        } else {
            entry.applyLayoutFrame(NSRect(origin: .zero, size: initialSize), animate: false)
            if layoutScreen == nil { layoutScreen = targetScreen }
            applyLayout(animated: true, newlyAdded: entry)
        }
        entry.refreshContent()
    }

    func unregister(_ entry: PinLayoutEntry?, reflow: Bool = true) {
        guard let entry else { return }
        entries.removeAll { $0 === entry }
        if entries.isEmpty {
            layoutScreen = nil
        } else if reflow, layoutMode != .free {
            applyLayout(animated: true)
        }
    }

    // MARK: - 整理模式 / 锚点

    func setLayoutMode(_ mode: PinLayoutMode, referenceScreen: NSScreen?, toast: Bool = true) {
        let changed = layoutMode != mode
        layoutMode = mode
        AppSettings.shared.pinLayoutMode = mode
        if mode != .free {
            layoutScreen = referenceScreen ?? NSScreen.main ?? NSScreen.screens.first
            applyLayout(animated: true)
            if toast, changed, !entries.isEmpty {
                let dir = mode == .horizontal ? "横向" : "纵向"
                ToastPresenter.shared.show("已按\(layoutAnchor.title)\(dir)整理 \(entries.count) 个悬浮窗")
            }
        } else if toast, changed, !entries.isEmpty {
            ToastPresenter.shared.show("已切换为自由摆放，可拖动/缩放悬浮窗")
        }
        refreshAll()
    }

    func setLayoutAnchor(_ corner: PinCorner, referenceScreen: NSScreen?, toast: Bool = true) {
        layoutAnchor = corner
        AppSettings.shared.pinLayoutAnchor = corner
        if layoutMode != .free {
            if let referenceScreen { layoutScreen = referenceScreen }
            applyLayout(animated: true)
            if toast, !entries.isEmpty {
                let dir = layoutMode == .horizontal ? "横向" : "纵向"
                ToastPresenter.shared.show("已按\(corner.title)\(dir)整理 \(entries.count) 个悬浮窗")
            }
        } else if toast {
            ToastPresenter.shared.show("整理锚点：\(corner.title)")
        }
        refreshAll()
    }

    func refreshAll() {
        for entry in entries { entry.refreshContent() }
    }

    // MARK: - 初始自由摆放

    private func initialFreeOrigin(size: CGSize, on screen: NSScreen?) -> NSPoint {
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else { return .zero }
        let vis = screen.visibleFrame
        let baseX = vis.midX - size.width / 2
        let baseY = vis.midY - size.height / 2
        let margin: CGFloat = 8
        func clampOrigin(_ p: NSPoint) -> NSPoint {
            NSPoint(x: min(max(p.x, vis.minX + margin), max(vis.minX + margin, vis.maxX - size.width - margin)),
                    y: min(max(p.y, vis.minY + margin), max(vis.minY + margin, vis.maxY - size.height - margin)))
        }
        var chosen = clampOrigin(NSPoint(x: baseX, y: baseY))
        for i in 0..<12 {
            let offset = CGFloat(i) * 24
            let p = clampOrigin(NSPoint(x: baseX + offset, y: baseY - offset))
            let candidate = NSRect(origin: p, size: size)
            let overlaps = entries.contains { entry in
                entry.isAlive && entry.frame.insetBy(dx: -6, dy: -6).intersects(candidate)
            }
            chosen = p
            if !overlaps { break }
        }
        return chosen
    }
    // MARK: - 自动整理

    private enum FlowDirection {
        case horizontal
        case vertical
    }

    func applyLayout(animated: Bool = true, newlyAdded: PinLayoutEntry? = nil) {
        let alive = entries.filter { $0.isAlive }
        guard layoutMode != .free, !alive.isEmpty else { return }
        guard let screen = layoutScreen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        layoutScreen = screen

        // 固定使用每个悬浮窗当前大小，不缩放、不统一尺寸
        let sizes = alive.map { entry -> CGSize in
            let f = entry.frame.size
            return CGSize(width: max(1, f.width), height: max(1, f.height))
        }

        let usable = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let gap: CGFloat = 12
        let anchor = layoutAnchor
        let frames: [NSRect]
        switch layoutMode {
        case .horizontal:
            frames = flowHorizontal(sizes: sizes, usable: usable, gap: gap, anchor: anchor)
        case .vertical:
            frames = flowVertical(sizes: sizes, usable: usable, gap: gap, anchor: anchor)
        case .free:
            return
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                ctx.allowsImplicitAnimation = true
                for (entry, frame) in zip(alive, frames) {
                    entry.applyLayoutFrame(frame, animate: entry !== newlyAdded)
                }
            }
        } else {
            for (entry, frame) in zip(alive, frames) {
                entry.applyLayoutFrame(frame, animate: false)
            }
        }
    }

    /// 横向：从锚点角落开始向屏幕内侧排；保持每个悬浮窗当前尺寸；放不下时自动换行
    private func flowHorizontal(sizes: [CGSize], usable: NSRect, gap: CGFloat, anchor: PinCorner) -> [NSRect] {
        guard !sizes.isEmpty else { return [] }
        let maxWidth = max(1, usable.width)
        let leftAnchored = anchor.isLeft
        let topAnchored = anchor.isTop

        var result: [NSRect] = []
        result.reserveCapacity(sizes.count)

        var rowEdgeY: CGFloat = topAnchored ? usable.maxY : usable.minY
        var rowEdgeX: CGFloat = leftAnchored ? usable.minX : usable.maxX
        var rowUsedWidth: CGFloat = 0
        var rowMaxHeight: CGFloat = 0
        var rowHasItems = false

        func finishRow() {
            if !rowHasItems { return }
            if topAnchored {
                rowEdgeY -= rowMaxHeight + gap
            } else {
                rowEdgeY += rowMaxHeight + gap
            }
            rowEdgeX = leftAnchored ? usable.minX : usable.maxX
            rowUsedWidth = 0
            rowMaxHeight = 0
            rowHasItems = false
        }

        for size in sizes {
            let w = size.width
            let h = size.height
            let needed = (rowHasItems ? gap : 0) + w
            if rowHasItems && rowUsedWidth + needed > maxWidth + 0.5 {
                finishRow()
            }
            let x: CGFloat
            if leftAnchored {
                x = rowEdgeX + (rowHasItems ? gap : 0)
            } else {
                x = rowEdgeX - (rowHasItems ? gap : 0) - w
            }
            let y: CGFloat = topAnchored ? (rowEdgeY - h) : rowEdgeY
            result.append(NSRect(x: x, y: y, width: w, height: h))

            if leftAnchored {
                rowEdgeX = x + w
            } else {
                rowEdgeX = x
            }
            rowUsedWidth += needed
            rowMaxHeight = max(rowMaxHeight, h)
            rowHasItems = true
        }
        return result
    }

    /// 纵向：从锚点角落开始向屏幕内侧排；保持每个悬浮窗当前尺寸；放不下时自动换列
    private func flowVertical(sizes: [CGSize], usable: NSRect, gap: CGFloat, anchor: PinCorner) -> [NSRect] {
        guard !sizes.isEmpty else { return [] }
        let maxHeight = max(1, usable.height)
        let leftAnchored = anchor.isLeft
        let topAnchored = anchor.isTop

        var result: [NSRect] = []
        result.reserveCapacity(sizes.count)

        var colEdgeX: CGFloat = leftAnchored ? usable.minX : usable.maxX
        var colEdgeY: CGFloat = topAnchored ? usable.maxY : usable.minY
        var colUsedHeight: CGFloat = 0
        var colMaxWidth: CGFloat = 0
        var colHasItems = false

        func finishColumn() {
            if !colHasItems { return }
            if leftAnchored {
                colEdgeX += colMaxWidth + gap
            } else {
                colEdgeX -= colMaxWidth + gap
            }
            colEdgeY = topAnchored ? usable.maxY : usable.minY
            colUsedHeight = 0
            colMaxWidth = 0
            colHasItems = false
        }

        for size in sizes {
            let w = size.width
            let h = size.height
            let needed = (colHasItems ? gap : 0) + h
            if colHasItems && colUsedHeight + needed > maxHeight + 0.5 {
                finishColumn()
            }
            let y: CGFloat
            if topAnchored {
                y = colEdgeY - (colHasItems ? gap : 0) - h
            } else {
                y = colEdgeY + (colHasItems ? gap : 0)
            }
            let x: CGFloat = leftAnchored ? colEdgeX : (colEdgeX - w)
            result.append(NSRect(x: x, y: y, width: w, height: h))

            if topAnchored {
                colEdgeY = y
            } else {
                colEdgeY = y + h
            }
            colUsedHeight += needed
            colMaxWidth = max(colMaxWidth, w)
            colHasItems = true
        }
        return result
    }

    // MARK: - 拖动吸附

    func snappedOrigin(proposed: NSPoint, size: CGSize, excluding panel: NSPanel?) -> NSPoint {
        let threshold: CGFloat = 6
        var origin = proposed
        let frame = NSRect(origin: origin, size: size)
        let center = NSPoint(x: frame.midX, y: frame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main {
            let vis = screen.visibleFrame
            if abs(origin.x - vis.minX) < threshold { origin.x = vis.minX }
            if abs(origin.x + size.width - vis.maxX) < threshold { origin.x = vis.maxX - size.width }
            if abs(origin.y - vis.minY) < threshold { origin.y = vis.minY }
            if abs(origin.y + size.height - vis.maxY) < threshold { origin.y = vis.maxY - size.height }
        }
        for entry in entries where entry.isAlive && entry.panel !== panel {
            let f = entry.frame
            if abs(origin.x - f.minX) < threshold { origin.x = f.minX }
            if abs(origin.x + size.width - f.maxX) < threshold { origin.x = f.maxX - size.width }
            if abs(origin.y - f.minY) < threshold { origin.y = f.minY }
            if abs(origin.y + size.height - f.maxY) < threshold { origin.y = f.maxY - size.height }
        }
        return origin
    }
}

// MARK: - 四周缩放（静态盯图与实时盯窗口共用）

enum PinResizeMath {
    static func handle(at p: NSPoint, in bounds: NSRect,
                       edge: CGFloat = 8, corner: CGFloat = 15) -> ResizeHandle? {
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let nearLeft = p.x <= bounds.minX + corner
        let nearRight = p.x >= bounds.maxX - corner
        let nearBottom = p.y <= bounds.minY + corner
        let nearTop = p.y >= bounds.maxY - corner
        if nearLeft && nearTop { return .topLeft }
        if nearRight && nearTop { return .topRight }
        if nearLeft && nearBottom { return .bottomLeft }
        if nearRight && nearBottom { return .bottomRight }
        if p.x <= bounds.minX + edge { return .left }
        if p.x >= bounds.maxX - edge { return .right }
        if p.y <= bounds.minY + edge { return .bottom }
        if p.y >= bounds.maxY - edge { return .top }
        return nil
    }

    static func cursor(for handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        case .topLeft, .topRight, .bottomLeft, .bottomRight: return .crosshair
        }
    }

    /// 以固定对角/对边为锚点、保持宽高比缩放
    static func resizedFrame(startFrame f: NSRect,
                             startMouse: NSPoint,
                             currentMouse: NSPoint,
                             handle: ResizeHandle,
                             aspect: CGFloat,
                             minWidth: CGFloat,
                             minHeight: CGFloat) -> NSRect {
        let ratio = max(0.01, aspect)
        let dx = currentMouse.x - startMouse.x
        let dy = currentMouse.y - startMouse.y
        let minW = max(1, minWidth)
        let minH = max(1, minHeight)

        func clampSize(width: CGFloat) -> (CGFloat, CGFloat) {
            var w = max(minW, width)
            var h = w / ratio
            if h < minH {
                h = minH
                w = h * ratio
            }
            return (w, h)
        }

        var newW = f.width
        var newH = f.height

        switch handle {
        case .topLeft, .topRight, .bottomLeft, .bottomRight:
            let horizontal: Bool
            if abs(dx) >= abs(dy) {
                horizontal = true
            } else {
                horizontal = false
            }
            if horizontal {
                let widthDelta: CGFloat
                switch handle {
                case .topLeft, .bottomLeft: widthDelta = -dx
                default: widthDelta = dx
                }
                (newW, newH) = clampSize(width: f.width + widthDelta)
            } else {
                let heightDelta: CGFloat
                switch handle {
                case .topLeft, .topRight: heightDelta = dy
                default: heightDelta = -dy
                }
                let proposedH = max(minH, f.height + heightDelta)
                (newW, newH) = clampSize(width: proposedH * ratio)
            }
            let x: CGFloat
            switch handle {
            case .topLeft, .bottomLeft: x = f.maxX - newW
            default: x = f.minX
            }
            let y: CGFloat
            switch handle {
            case .bottomLeft, .bottomRight: y = f.maxY - newH
            default: y = f.minY
            }
            return NSRect(x: x, y: y, width: newW, height: newH)

        case .left, .right:
            let widthDelta = handle == .right ? dx : -dx
            (newW, newH) = clampSize(width: f.width + widthDelta)
            let x = handle == .right ? f.minX : f.maxX - newW
            let y = f.midY - newH / 2
            return NSRect(x: x, y: y, width: newW, height: newH)

        case .top, .bottom:
            let heightDelta = handle == .top ? dy : -dy
            let proposedH = max(minH, f.height + heightDelta)
            (newW, newH) = clampSize(width: proposedH * ratio)
            let x = f.midX - newW / 2
            let y = handle == .top ? f.minY : f.maxY - newH
            return NSRect(x: x, y: y, width: newW, height: newH)
        }
    }

    static func drawHoverIndicator(handle: ResizeHandle, in bounds: NSRect) {
        let inset: CGFloat = 3
        let len: CGFloat = 14
        let path = NSBezierPath()
        path.lineWidth = 2.4
        path.lineCapStyle = .round
        switch handle {
        case .topLeft:
            path.move(to: NSPoint(x: bounds.minX + inset, y: bounds.maxY - inset - len))
            path.line(to: NSPoint(x: bounds.minX + inset, y: bounds.maxY - inset))
            path.line(to: NSPoint(x: bounds.minX + inset + len, y: bounds.maxY - inset))
        case .topRight:
            path.move(to: NSPoint(x: bounds.maxX - inset - len, y: bounds.maxY - inset))
            path.line(to: NSPoint(x: bounds.maxX - inset, y: bounds.maxY - inset))
            path.line(to: NSPoint(x: bounds.maxX - inset, y: bounds.maxY - inset - len))
        case .bottomLeft:
            path.move(to: NSPoint(x: bounds.minX + inset, y: bounds.minY + inset + len))
            path.line(to: NSPoint(x: bounds.minX + inset, y: bounds.minY + inset))
            path.line(to: NSPoint(x: bounds.minX + inset + len, y: bounds.minY + inset))
        case .bottomRight:
            path.move(to: NSPoint(x: bounds.maxX - inset - len, y: bounds.minY + inset))
            path.line(to: NSPoint(x: bounds.maxX - inset, y: bounds.minY + inset))
            path.line(to: NSPoint(x: bounds.maxX - inset, y: bounds.minY + inset + len))
        case .top:
            path.move(to: NSPoint(x: bounds.midX - len / 2, y: bounds.maxY - inset))
            path.line(to: NSPoint(x: bounds.midX + len / 2, y: bounds.maxY - inset))
        case .bottom:
            path.move(to: NSPoint(x: bounds.midX - len / 2, y: bounds.minY + inset))
            path.line(to: NSPoint(x: bounds.midX + len / 2, y: bounds.minY + inset))
        case .left:
            path.move(to: NSPoint(x: bounds.minX + inset, y: bounds.midY - len / 2))
            path.line(to: NSPoint(x: bounds.minX + inset, y: bounds.midY + len / 2))
        case .right:
            path.move(to: NSPoint(x: bounds.maxX - inset, y: bounds.midY - len / 2))
            path.line(to: NSPoint(x: bounds.maxX - inset, y: bounds.midY + len / 2))
        }
        NSColor.black.withAlphaComponent(0.5).setStroke()
        path.lineWidth = 4
        path.stroke()
        NSColor.white.withAlphaComponent(0.95).setStroke()
        path.lineWidth = 2
        path.stroke()
    }
}
