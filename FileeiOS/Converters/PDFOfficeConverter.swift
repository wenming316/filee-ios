import Foundation
import UIKit
import PDFKit
import CoreGraphics

/// PDF → Microsoft Office 高保真转换器。
///
/// 设计参考（GitHub 高星项目）：
/// - ArtifexSoftware/pdf2docx（3554★）：逐页版面感知，保留文字/表格/图片的位置关系。
/// - kevinmcguinness/pdf2pptx（87★）：每页渲染 PNG，再生成 PPTX。
/// - pymupdf/PyMuPDF（11355★）：以页面为单位的版面分析与高分辨率渲染。
///
/// iOS 离线 / ad-hoc 自签环境下无法嵌入 Python/C++ 转换器，因此用原生
/// PDFKit + CoreGraphics 实现同一思路：**逐页高分辨率渲染，原样嵌入 Office**。
/// 优点是版式 100% 还原（文字、公式、表格、图片、印章均保持原貌）；
/// 代价是 Office 内为页面图片，文字不可直接编辑。
enum PDFOfficeConverter {

    static func convert(
        source: URL,
        target: ConversionFormat,
        settings: AppSettings
    ) async throws -> [URL] {
        guard let document = PDFDocument(url: source) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        guard document.pageCount > 0 else {
            throw ConvertError.readFailed("PDF 没有可转换的页面")
        }
        guard let cgDocument = CGPDFDocument(source as CFURL) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }

        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        // 2x = 144 DPI，兼顾清晰度与文件体积；A4 每页约 1190×1684 px。
        let scale: CGFloat = 2.0
        var pages: [OOXMLWriter.PageImage] = []
        pages.reserveCapacity(document.pageCount)

        for index in 0..<document.pageCount {
            // v1.7.2：CGPDFPage + getDrawingTransform 正确应用 /Rotate，输出正向页面。
            guard let cgPage = cgDocument.page(at: index + 1),
                  let rendered = PDFPageRenderer.render(page: cgPage, scale: scale) else { continue }
            guard let data = rendered.image.pngData() else { continue }
            let imageURL = temp.appendingPathComponent(String(format: "page-%04d.png", index + 1))
            try data.write(to: imageURL)
            // 用旋转后的显示尺寸匹配 Office 页面方向，避免横竖颠倒。
            pages.append(OOXMLWriter.PageImage(imageURL: imageURL, pointSize: rendered.displaySize))
        }

        guard !pages.isEmpty else {
            throw ConvertError.encodeFailed("PDF 页面渲染失败")
        }

        let dir = AppSettings.outputDirectory()
        let base = settings.keepOriginalName
            ? source.deletingPathExtension().lastPathComponent
            : source.deletingPathExtension().lastPathComponent + "-filee"
        let ext = target.ext.lowercased()
        let output = uniqueURL(dir: dir, base: base, ext: ext)

        switch ext {
        case "docx":
            try OOXMLWriter.writeDOCX(pages: pages, to: output)
        case "pptx":
            try OOXMLWriter.writePPTX(pages: pages, to: output)
        case "xlsx":
            try OOXMLWriter.writeXLSX(pages: pages, to: output)
        default:
            throw ConvertError.unsupported("PDF 暂不支持转换为 \(target.label)")
        }
        return [output]
    }

    private static func uniqueURL(dir: URL, base: String, ext: String) -> URL {
        let url = dir.appendingPathComponent("\(base).\(ext)")
        guard fm_fileExists(url.path) else { return url }
        let stamp = Int(Date().timeIntervalSince1970)
        return dir.appendingPathComponent("\(base)-\(stamp).\(ext)")
    }

    private static func fm_fileExists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }
}
