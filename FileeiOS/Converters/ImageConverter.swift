import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// 图片转换：基于 ImageIO / CoreGraphics，全程离线
enum ImageConverter {

    static func convert(
        source: URL,
        target: ConversionFormat,
        settings: AppSettings
    ) async throws -> [URL] {
        guard let data = try? Data(contentsOf: source),
              let sourceRef = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }

        let baseName = outputBaseName(for: source, settings: settings)

        // 支持多帧（GIF/APNG）逐帧导出；单帧走同一路径
        let frameCount = CGImageSourceGetCount(sourceRef)
        var results: [URL] = []

        for index in 0..<frameCount {
            autoreleasepool {
                guard var cgImage = CGImageSourceCreateImageAtIndex(sourceRef, index, nil) else { return }

                // 缩放（保持比例，限制最大边）
                if settings.maxImageDimension > 0 {
                    cgImage = scaled(cgImage, maxDimension: settings.maxImageDimension) ?? cgImage
                }

                // 灰度
                if settings.convertGrayscale {
                    cgImage = grayscale(cgImage) ?? cgImage
                }

                let suffix = frameCount > 1 ? "-\(index + 1)" : ""
                let outURL = makeOutputURL(baseName: baseName, suffix: suffix, ext: target.ext)
                do {
                    try write(cgImage: cgImage, to: outURL, format: target, settings: settings)
                    results.append(outURL)
                } catch {
                    // 单帧失败不影响其它帧
                    NSLog("[ImageConverter] frame \(index) failed: \(error)")
                }
            }
        }

        guard !results.isEmpty else { throw ConvertError.encodeFailed(target.label) }
        return results
    }

    /// 图片 -> 单页 PDF（供"图片合成 PDF"使用）
    static func convertToPDFPage(source: URL, maxDimension: Int = 0) async throws -> UIImage {
        guard let data = try? Data(contentsOf: source),
              let sourceRef = CGImageSourceCreateWithData(data as CFData, nil),
              var cgImage = CGImageSourceCreateImageAtIndex(sourceRef, 0, nil) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        if maxDimension > 0 {
            cgImage = scaled(cgImage, maxDimension: maxDimension) ?? cgImage
        }
        return UIImage(cgImage: cgImage)
    }

    // MARK: - 私有

    private static func write(cgImage: CGImage, to url: URL, format: ConversionFormat, settings: AppSettings) throws {
        let uti: String
        switch format.ext.lowercased() {
        case "jpg", "jpeg": uti = UTType.jpeg.identifier
        case "png":  uti = UTType.png.identifier
        case "tiff": uti = UTType.tiff.identifier
        case "bmp":  uti = UTType.bmp.identifier
        case "heic":
            guard #available(iOS 17.0, *) else {
                throw ConvertError.unsupported("HEIC 编码需要 iOS 17 或更高版本")
            }
            uti = UTType.heic.identifier
        default:
            uti = UTType.jpeg.identifier
        }

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, uti as CFString, 1, nil) else {
            throw ConvertError.encodeFailed(format.label)
        }

        var props: [CFString: Any] = [:]
        if format.ext.lowercased() == "jpg" || format.ext.lowercased() == "jpeg" {
            props[kCGImageDestinationLossyCompressionQuality] = settings.imageQuality
        }
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ConvertError.encodeFailed(format.label)
        }
    }

    private static func scaled(_ image: CGImage, maxDimension: Int) -> CGImage? {
        let w = image.width, h = image.height
        let longest = max(w, h)
        guard longest > maxDimension else { return image }
        let scale = CGFloat(maxDimension) / CGFloat(longest)
        let newW = Int(CGFloat(w) * scale)
        let newH = Int(CGFloat(h) * scale)

        guard let ctx = CGContext(
            data: nil, width: newW, height: newH,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage()
    }

    private static func grayscale(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    private static func outputBaseName(for source: URL, settings: AppSettings) -> String {
        let name = source.deletingPathExtension().lastPathComponent
        return settings.keepOriginalName ? name : "\(name)-filee"
    }

    private static func makeOutputURL(baseName: String, suffix: String, ext: String) -> URL {
        let dir = AppSettings.outputDirectory()
        let url = dir.appendingPathComponent("\(baseName)\(suffix).\(ext)")
        // 避免覆盖：若已存在则加时间戳
        if FileManager.default.fileExists(atPath: url.path) {
            let ts = Int(Date().timeIntervalSince1970)
            return dir.appendingPathComponent("\(baseName)\(suffix)-\(ts).\(ext)")
        }
        return url
    }
}
