//
//  ColorSampler.swift
//  职责：把屏幕快照 CGImage 转为可随机访问的 RGBA8 像素缓冲区，并按 AppKit 坐标采样。
//  实现说明：
//  - CGBitmapContext 内存行 0 对应图像顶部（已通过小实验验证），因此像素索引 y 直接从顶部算起；
//  - 屏幕坐标 → 像素坐标按 (图像像素尺寸 / 屏幕点尺寸) 换算，自动适配 Retina 2x 与混合缩放；
//  - 颜色统一转换到 sRGB，输出 HEX / RGB / RGBA。
//

import AppKit
import CoreGraphics
import Foundation

struct ScreenPixelBuffer {
    /// 该屏幕 AppKit 全局 frame（左下原点）
    let screenFrame: NSRect
    let width: Int
    let height: Int
    /// RGBA8，行优先，row 0 = 顶部
    let pixels: [UInt8]

    init?(image: CGImage, screenFrame: NSRect) {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base,
                                      width: w,
                                      height: h,
                                      bitsPerComponent: 8,
                                      bytesPerRow: w * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.screenFrame = screenFrame
        self.width = w
        self.height = h
        self.pixels = data
    }

    /// AppKit 全局点 → 像素坐标（左上原点）
    func pixelCoordinate(forAppKit point: CGPoint) -> (x: Int, y: Int)? {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return nil }
        let nx = (point.x - screenFrame.minX) / screenFrame.width
        let ny = (screenFrame.maxY - point.y) / screenFrame.height
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        let x = min(width - 1, max(0, Int(nx * CGFloat(width))))
        let y = min(height - 1, max(0, Int(ny * CGFloat(height))))
        return (x, y)
    }

    func color(atPixelX x: Int, pixelY y: Int) -> RGBAColor? {
        guard x >= 0, x < width, y >= 0, y < height else { return nil }
        let offset = (y * width + x) * 4
        guard offset + 3 < pixels.count else { return nil }
        return RGBAColor(red255: Int(pixels[offset]),
                         green255: Int(pixels[offset + 1]),
                         blue255: Int(pixels[offset + 2]),
                         alpha: Double(pixels[offset + 3]) / 255.0)
    }

    func color(atAppKit point: CGPoint) -> RGBAColor? {
        guard let p = pixelCoordinate(forAppKit: point) else { return nil }
        return color(atPixelX: p.x, pixelY: p.y)
    }
}
