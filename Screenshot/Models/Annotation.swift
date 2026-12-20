//
//  Annotation.swift
//  职责：标注编辑器数据模型。
//  所有几何坐标均使用"原图像素坐标"（左上角为原点，y 向下），
//  这样缩放画布、撤销重做、原尺寸导出都不需要做坐标换算。
//  线宽 / 字号 / 马赛克块大小按"屏幕点（pt）"存储，渲染时乘以 imageScale 转为像素。
//

import AppKit
import CoreGraphics
import CoreText
import Foundation

/// 标注类型
enum AnnotationKind: String, CaseIterable, Identifiable, Hashable, Codable {
    case arrow
    case line
    case pen
    case rectangle
    case filledRectangle
    case ellipse
    case number
    case text
    case magnifier
    case spotlight
    case textWatermark
    case imageWatermark
    case mosaic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .arrow: return "箭头"
        case .rectangle: return "空心矩形"
        case .filledRectangle: return "实心矩形"
        case .ellipse: return "圆形"
        case .line: return "直线"
        case .number: return "序号标记"
        case .text: return "文字"
        case .pen: return "画笔"
        case .magnifier: return "放大镜"
        case .spotlight: return "聚光灯"
        case .textWatermark: return "文字水印"
        case .imageWatermark: return "图片水印"
        case .mosaic: return "马赛克"
        }
    }

    var symbolName: String {
        switch self {
        case .arrow: return "arrow.up.right"
        case .rectangle: return "rectangle"
        case .filledRectangle: return "square.fill"
        case .ellipse: return "circle"
        case .line: return "line.diagonal"
        case .number: return "1.circle.fill"
        case .text: return "t.square"
        case .pen: return "pencil.tip"
        case .magnifier: return "magnifyingglass"
        case .spotlight: return "sun.max.fill"
        case .textWatermark: return "character.textbox"
        case .imageWatermark: return "photo"
        case .mosaic: return "checkerboard.rectangle"
        }
    }

    var helpText: String {
        switch self {
        case .arrow: return "拖拽绘制箭头（Shift 约束 45°）"
        case .rectangle: return "拖拽绘制空心矩形（Shift 正方形）"
        case .filledRectangle: return "拖拽绘制实心矩形（Shift 正方形）"
        case .ellipse: return "拖拽绘制圆形/椭圆（Shift 正圆）"
        case .line: return "拖拽绘制直线（Shift 约束 45°）"
        case .number: return "点击放置自动递增序号，可拖动位置；选中后可填写编号图注"
        case .text: return "点击画布输入文字"
        case .pen: return "按住拖拽自由绘制"
        case .magnifier: return "拖拽绘制放大镜（显示局部放大）"
        case .spotlight: return "拖拽绘制聚光灯（暗化其余区域）"
        case .textWatermark: return "点击放置文字水印，可在右侧修改内容"
        case .imageWatermark: return "选择一张图片作为水印"
        case .mosaic: return "按住拖拽涂抹打码（块大小 / 涂抹粗细可调）"
        }
    }

    /// 基础工具 / 高级工具分组（工具栏分割线用）
    var isAdvanced: Bool {
        switch self {
        case .magnifier, .spotlight, .textWatermark, .imageWatermark, .mosaic: return true
        default: return false
        }
    }

    /// 拖拽式创建（rect / start-end / points）
    var isDragCreated: Bool {
        switch self {
        case .number, .text, .textWatermark, .imageWatermark: return false
        default: return true
        }
    }

    /// 是否使用颜色样式
    var usesColor: Bool {
        switch self {
        case .mosaic, .spotlight, .imageWatermark: return false
        default: return true
        }
    }

    /// 是否使用线宽（粗细）
    var usesLineWidth: Bool {
        switch self {
        case .arrow, .rectangle, .ellipse, .line, .pen, .magnifier: return true
        default: return false
        }
    }

    /// 是否使用字号
    var usesFontSize: Bool {
        switch self {
        case .text, .number, .textWatermark: return true
        default: return false
        }
    }

    /// 使用 rect 作为主几何体
    var usesRect: Bool {
        switch self {
        case .line, .arrow, .pen: return false
        default: return true
        }
    }
}

/// 工具栏中的一个槽位：单工具或合并的多形态工具（如 画笔/直线、空心矩形/实心矩形）
struct AnnotationToolItem: Identifiable, Hashable {
    let kinds: [AnnotationKind]
    var defaultKind: AnnotationKind { kinds[0] }
    var id: String { kinds.map(\.rawValue).joined(separator: "+") }
    var isMerged: Bool { kinds.count > 1 }
}

extension AnnotationKind {
    /// 标注工具栏基础工具（合并后顺序）
    static let toolbarItems: [AnnotationToolItem] = [
        AnnotationToolItem(kinds: [.arrow]),
        AnnotationToolItem(kinds: [.pen, .line]),
        AnnotationToolItem(kinds: [.rectangle, .filledRectangle]),
        AnnotationToolItem(kinds: [.ellipse]),
        AnnotationToolItem(kinds: [.number]),
        AnnotationToolItem(kinds: [.text])
    ]

    /// 所有合并工具组
    static let mergedToolItems: [AnnotationToolItem] = toolbarItems.filter { $0.isMerged }

    static func mergedGroup(containing kind: AnnotationKind) -> AnnotationToolItem? {
        mergedToolItems.first { $0.kinds.contains(kind) }
    }

    /// 合并工具切换器里的短标签
    var switcherTitle: String {
        switch self {
        case .pen: return "画笔"
        case .line: return "直线"
        case .rectangle: return "空心"
        case .filledRectangle: return "实心"
        default: return title
        }
    }
}

/// 编辑器当前工具：指针（选择/移动/缩放）或某种标注
enum EditorTool: Hashable {
    case pointer
    case annotation(AnnotationKind)
}

/// 单个标注项
struct Annotation: Identifiable, Equatable, Codable {
    var id = UUID()
    var kind: AnnotationKind
    /// 主矩形（图像像素坐标，左上原点）——矩形/椭圆/文字/水印/放大镜/聚光灯/马赛克/序号
    var rect: CGRect = .zero
    /// 直线/箭头起点与终点
    var start: CGPoint = .zero
    var end: CGPoint = .zero
    /// 画笔轨迹点
    var points: [CGPoint] = []
    /// 颜色（含水印透明度）
    var color: RGBAColor = RGBAColor.palette[0]
    /// 线宽（pt）
    var lineWidth: CGFloat = 4
    /// 字号（pt）
    var fontSize: CGFloat = 18
    /// 文字内容
    var text: String = ""
    /// 马赛克块大小（pt）
    var blockSize: CGFloat = 16
    /// 放大镜倍率
    var magnifierZoom: CGFloat = 2.0
    /// 图片水印 PNG 数据
    var imageData: Data? = nil
    /// 序号数字
    var number: Int? = nil
    /// 序号说明（导出时按序号汇总到截图右下角；仅 .number 使用）
    var numberNote: String? = nil
    /// 水印是否平铺（从左下向右上的斜向重复）
    var isTiled: Bool = false

    /// 几何包围盒（图像像素坐标）
    var bounds: CGRect {
        switch kind {
        case .line, .arrow:
            let minX = min(start.x, end.x)
            let minY = min(start.y, end.y)
            let w = max(abs(end.x - start.x), 1)
            let h = max(abs(end.y - start.y), 1)
            return CGRect(x: minX, y: minY, width: w, height: h)
        case .pen:
            guard let first = points.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points.dropFirst() {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
        default:
            return rect
        }
    }

    var isTextEditable: Bool {
        kind == .text || kind == .textWatermark
    }

    var usesLineWidth: Bool {
        switch kind {
        case .arrow, .rectangle, .ellipse, .line, .pen, .magnifier: return true
        default: return false
        }
    }

    var usesFontSize: Bool {
        switch kind {
        case .text, .number, .textWatermark: return true
        default: return false
        }
    }

    var usesColor: Bool {
        switch kind {
        case .mosaic, .spotlight, .imageWatermark: return false
        default: return true
        }
    }
}

/// 缩放手柄
enum ResizeHandle: Int, CaseIterable, Hashable {
    case topLeft = 0
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left

    var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomRight, .bottomLeft: return true
        default: return false
        }
    }
}

/// 文本尺寸测量与字体（渲染与布局共用，保证拖动/选中框与绘制一致）
enum TextMetrics {
    static func font(sizePx: CGFloat, weight: NSFont.Weight) -> NSFont {
        NSFont.systemFont(ofSize: max(sizePx, 4), weight: weight)
    }

    static func weight(for kind: AnnotationKind) -> NSFont.Weight {
        switch kind {
        case .textWatermark, .number: return .bold
        default: return .semibold
        }
    }

    static func attributedString(_ text: String, fontSizePx: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
        let f = font(sizePx: fontSizePx, weight: weight)
        return NSAttributedString(string: text.isEmpty ? " " : text, attributes: [
            .font: f,
            .foregroundColor: color
        ])
    }

    static func line(_ text: String, fontSizePx: CGFloat, weight: NSFont.Weight) -> CTLine {
        let attr = attributedString(text, fontSizePx: fontSizePx, weight: weight, color: .white)
        return CTLineCreateWithAttributedString(attr)
    }

    /// 返回单行文字的 (笔画宽度, 高度, ascent, descent)
    static func measure(_ text: String, fontSizePx: CGFloat, weight: NSFont.Weight) -> (size: CGSize, ascent: CGFloat, descent: CGFloat) {
        let line = self.line(text, fontSizePx: fontSizePx, weight: weight)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let fallback = fontSizePx
        let a = ascent > 0 ? ascent : fallback * 0.8
        let d = descent > 0 ? descent : fallback * 0.2
        let w = max(width, fontSizePx * 0.35)
        let h = ceil(a + d + leading)
        return (CGSize(width: ceil(w), height: h), a, d)
    }
}
