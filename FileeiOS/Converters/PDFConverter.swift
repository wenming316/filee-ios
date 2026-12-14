import Foundation
import UIKit
import PDFKit

/// PDF 转换：基于 PDFKit —— PDF->图片、图片->PDF、合并、压缩
enum PDFConverter {

    // MARK: - PDF 页面导出为图片

    static func exportPagesAsImages(
        source: URL,
        target: ConversionFormat,
        settings: AppSettings
    ) async throws -> [URL] {
        guard let document = PDFDocument(url: source) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        let baseName = source.deletingPathExtension().lastPathComponent
        let dir = AppSettings.outputDirectory()
        var results: [URL] = []

        for index in 0..<document.pageCount {
            autoreleasepool {
                guard let page = document.page(at: index) else { return }
                let bounds = page.bounds(for: .mediaBox)
                let scale = settings.pdfRenderScale
                let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)

                let renderer = UIGraphicsImageRenderer(size: size)
                let image = renderer.image { ctx in
                    UIColor.white.setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                    ctx.cgContext.scaleBy(x: scale, y: scale)
                    page.draw(with: .mediaBox, to: ctx.cgContext)
                }

                let suffix = "-page\(index + 1)"
                let url = uniqueURL(dir: dir, base: baseName, suffix: suffix, ext: target.ext)
                let data: Data?
                if target.ext.lowercased() == "png" {
                    data = image.pngData()
                } else {
                    data = image.jpegData(compressionQuality: CGFloat(settings.imageQuality))
                }
                if let data, (try? data.write(to: url)) != nil {
                    results.append(url)
                }
            }
        }

        guard !results.isEmpty else { throw ConvertError.encodeFailed(target.label) }
        return results
    }

    // MARK: - 多张图片合成 PDF

    static func imagesToPDF(
        sources: [URL],
        settings: AppSettings
    ) async throws -> [URL] {
        let document = PDFDocument()
        for (index, url) in sources.enumerated() {
            let image = try await ImageConverter.convertToPDFPage(
                source: url, maxDimension: settings.maxImageDimension
            )
            let page = PDFPage(image: image)
            document.insert(page!, at: index)
        }
        let dir = AppSettings.outputDirectory()
        let url = uniqueURL(dir: dir, base: "Filee-合并", suffix: "", ext: "pdf")
        guard document.write(to: url) else { throw ConvertError.encodeFailed("PDF") }
        return [url]
    }

    // MARK: - 合并多个 PDF

    static func mergePDFs(
        sources: [URL],
        settings: AppSettings
    ) async throws -> [URL] {
        let merged = PDFDocument()
        for url in sources {
            guard let doc = PDFDocument(url: url) else { continue }
            for i in 0..<doc.pageCount {
                if let page = doc.page(at: i) {
                    merged.insert(page, at: merged.pageCount)
                }
            }
        }
        guard merged.pageCount > 0 else { throw ConvertError.encodeFailed("PDF 合并") }
        let dir = AppSettings.outputDirectory()
        let url = uniqueURL(dir: dir, base: "Filee-合并", suffix: "", ext: "pdf")
        guard merged.write(to: url) else { throw ConvertError.encodeFailed("PDF") }
        return [url]
    }

    // MARK: - 压缩 PDF（重绘页面，降低内嵌图片质量）

    static func compressPDF(
        source: URL,
        settings: AppSettings
    ) async throws -> [URL] {
        guard let document = PDFDocument(url: source) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        let compressed = PDFDocument()
        for index in 0..<document.pageCount {
            autoreleasepool {
                guard let page = document.page(at: index) else { return }
                let bounds = page.bounds(for: .mediaBox)
                let size = CGSize(width: bounds.width * 1.5, height: bounds.height * 1.5)
                let renderer = UIGraphicsImageRenderer(size: size)
                let image = renderer.image { ctx in
                    UIColor.white.setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                    ctx.cgContext.scaleBy(x: 1.5, y: 1.5)
                    page.draw(with: .mediaBox, to: ctx.cgContext)
                }
                if let data = image.jpegData(compressionQuality: CGFloat(settings.imageQuality)),
                   let newImage = UIImage(data: data),
                   let newPage = PDFPage(image: newImage) {
                    compressed.insert(newPage, at: compressed.pageCount)
                }
            }
        }
        let dir = AppSettings.outputDirectory()
        let baseName = source.deletingPathExtension().lastPathComponent
        let url = uniqueURL(dir: dir, base: baseName, suffix: "-compressed", ext: "pdf")
        guard compressed.write(to: url) else { throw ConvertError.encodeFailed("PDF 压缩") }
        return [url]
    }

    // MARK: - 私有

    private static func uniqueURL(dir: URL, base: String, suffix: String, ext: String) -> URL {
        let url = dir.appendingPathComponent("\(base)\(suffix).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) {
            let ts = Int(Date().timeIntervalSince1970)
            return dir.appendingPathComponent("\(base)\(suffix)-\(ts).\(ext)")
        }
        return url
    }
}
