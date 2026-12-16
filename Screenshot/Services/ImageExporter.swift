//
//  ImageExporter.swift
//  职责：标注结果合成导出、PNG/JPEG 编码、剪贴板写入、按设置目录保存文件。
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageExporter {

    // MARK: - 渲染带标注图像（原图像素分辨率）

    static func renderAnnotated(base: CGImage, imageScale: CGFloat, annotations: [Annotation]) -> CGImage {
        guard !annotations.isEmpty else { return base }
        let width = base.width
        let height = base.height
        guard let ctx = CGContext(data: nil,
                                  width: width,
                                  height: height,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return base
        }
        // 变换为"左上原点、y 向下、单位为像素"的坐标系
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        AnnotationRenderer.drawBase(base, in: ctx, rect: CGRect(x: 0, y: 0, width: width, height: height))
        AnnotationRenderer.draw(annotations: annotations,
                                editingTextID: nil,
                                in: ctx,
                                baseImage: base,
                                imageWidth: CGFloat(width),
                                imageHeight: CGFloat(height),
                                imageScale: imageScale)
        return ctx.makeImage() ?? base
    }

    // MARK: - 编码

    static func imageData(from image: CGImage, format: ExportFormat, jpegQuality: Double) -> Data? {
        let type: UTType = format == .png ? .png : .jpeg
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = max(0.1, min(1.0, jpegQuality))
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func nsImage(from image: CGImage, scale: CGFloat = 1.0) -> NSImage {
        let s = max(scale, 0.01)
        let size = NSSize(width: CGFloat(image.width) / s,
                          height: CGFloat(image.height) / s)
        return NSImage(cgImage: image, size: size)
    }

    // MARK: - 剪贴板

    static func copyToPasteboard(_ image: CGImage, scale: CGFloat = 1.0) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let ns = nsImage(from: image, scale: scale)
        pb.writeObjects([ns])
        // 同时写入 PNG 数据，方便部分应用读取无损格式
        if let png = imageData(from: image, format: .png, jpegQuality: 1.0) {
            pb.setData(png, forType: .png)
        }
    }

    // MARK: - 保存文件

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    /// 保存到设置目录，返回文件 URL。文件名：Screenshot_yyyyMMdd_HHmmss[_后缀].ext
    static func save(image: CGImage,
                     format: ExportFormat,
                     jpegQuality: Double,
                     directory: URL,
                     namePrefix: String = "Screenshot",
                     suffix: String = "") throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = imageData(from: image, format: format, jpegQuality: jpegQuality) else {
            throw NSError(domain: "Screenshot", code: 1, userInfo: [NSLocalizedDescriptionKey: "图片编码失败"])
        }
        let base = namePrefix + "_" + formatter.string(from: Date()) + suffix
        var url = directory.appendingPathComponent("\(base).\(format.fileExtension)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base)_\(counter).\(format.fileExtension)")
            counter += 1
        }
        try data.write(to: url, options: .atomic)
        return url
    }
}
