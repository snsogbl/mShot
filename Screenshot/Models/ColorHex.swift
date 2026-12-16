//
//  ColorHex.swift
//  职责：颜色模型与十六进制/字符串互转工具。
//  取色器、标注颜色预设、设置面板和历史色板共用。
//

import AppKit
import SwiftUI

/// 与设备无关的 RGBA 颜色（0...1），可 Codable，方便持久化与比较。
struct RGBAColor: Codable, Equatable, Hashable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double

    init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    init(red255: Int, green255: Int, blue255: Int, alpha: Double = 1) {
        self.r = Double(max(0, min(255, red255))) / 255.0
        self.g = Double(max(0, min(255, green255))) / 255.0
        self.b = Double(max(0, min(255, blue255))) / 255.0
        self.a = alpha
    }

    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let value = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            r = Double((value >> 16) & 0xFF) / 255.0
            g = Double((value >> 8) & 0xFF) / 255.0
            b = Double(value & 0xFF) / 255.0
            a = 1
        } else {
            r = Double((value >> 24) & 0xFF) / 255.0
            g = Double((value >> 16) & 0xFF) / 255.0
            b = Double((value >> 8) & 0xFF) / 255.0
            a = Double(value & 0xFF) / 255.0
        }
    }

    var red255: Int { Int((r * 255).rounded()) }
    var green255: Int { Int((g * 255).rounded()) }
    var blue255: Int { Int((b * 255).rounded()) }

    /// 不透明版本的 HEX（取色器输出标准 6 位 HEX）
    var hexString: String {
        String(format: "#%02X%02X%02X", red255, green255, blue255)
    }

    /// 带透明度的 8 位 HEX（内部持久化用，保留标注水印透明度）
    var hexStringWithAlpha: String {
        String(format: "#%02X%02X%02X%02X", red255, green255, blue255, Int((a * 255).rounded()))
    }

    var rgbString: String {
        "rgb(\(red255), \(green255), \(blue255))"
    }

    var rgbaString: String {
        let alpha = (a * 100).rounded() / 100
        return String(format: "rgba(%d, %d, %d, %.2f)", red255, green255, blue255, alpha)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    /// 相对亮度，用于决定标记内文字用黑还是白
    var luminance: Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    func withAlpha(_ alpha: Double) -> RGBAColor {
        RGBAColor(r: r, g: g, b: b, a: alpha)
    }

    static func from(nsColor: NSColor) -> RGBAColor {
        let c = nsColor.usingColorSpace(.sRGB) ?? nsColor
        return RGBAColor(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: Double(c.alphaComponent))
    }

    /// 标注调色板预设
    static let palette: [RGBAColor] = [
        RGBAColor(hex: "#FF3B30")!,
        RGBAColor(hex: "#FF9500")!,
        RGBAColor(hex: "#FFCC00")!,
        RGBAColor(hex: "#34C759")!,
        RGBAColor(hex: "#00C7BE")!,
        RGBAColor(hex: "#007AFF")!,
        RGBAColor(hex: "#AF52DE")!,
        RGBAColor(hex: "#FFFFFF")!,
        RGBAColor(hex: "#000000")!
    ]
}

/// 取色器的复制格式
enum ColorFormat: String, Codable, CaseIterable, Identifiable {
    case hex
    case rgb
    case rgba

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hex: return "HEX (#RRGGBB)"
        case .rgb: return "RGB"
        case .rgba: return "RGBA"
        }
    }

    var shortTitle: String {
        switch self {
        case .hex: return "HEX"
        case .rgb: return "RGB"
        case .rgba: return "RGBA"
        }
    }

    func value(for color: RGBAColor) -> String {
        switch self {
        case .hex: return color.hexString
        case .rgb: return color.rgbString
        case .rgba: return color.rgbaString
        }
    }
}
