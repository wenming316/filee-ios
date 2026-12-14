import Foundation
import UIKit
import PDFKit

/// 把 DocumentContent / 纯文本 排版渲染成 PDF（Core Graphics，支持中文、自动分页）
enum DocumentPDFRenderer {

    private static let pageSize = CGSize(width: 595, height: 842) // A4
    private static let margin: CGFloat = 48
    private static let bodyFont = UIFont.systemFont(ofSize: 12)
    private static let titleFont = UIFont.boldSystemFont(ofSize: 20)

    /// 渲染结构化文档内容
    static func render(content: DocumentContent, title: String? = nil, to url: URL) throws {
        var lines: [(String, Bool)] = [] // (文本, 是否标题)
        if let title { lines.append((title, true)) }
        for p in content.paragraphs { lines.append((p, false)) }
        for table in content.tables {
            for row in table { lines.append((row.joined(separator: "   |   "), false)) }
            lines.append(("", false))
        }
        for slide in content.slides {
            lines.append(("— 幻灯片 —", true))
            for p in slide { lines.append((p, false)) }
        }
        try render(lines: lines, to: url)
    }

    /// 渲染纯文本行
    static func render(text: String, title: String? = nil, to url: URL) throws {
        var lines: [(String, Bool)] = []
        if let title { lines.append((title, true)) }
        for raw in text.components(separatedBy: .newlines) {
            lines.append((raw, false))
        }
        try render(lines: lines, to: url)
    }

    /// 把 PDF 每页渲染成图片（供 PPTX 图片版导出）
    static func pdfPageImages(source: URL, scale: CGFloat = 2.0) throws -> [UIImage] {
        guard let doc = PDFDocument(url: source) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        var images: [UIImage] = []
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            let renderer = UIGraphicsImageRenderer(size: size)
            let image = renderer.image { ctx in
                UIColor.white.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                ctx.cgContext.scaleBy(x: scale, y: scale)
                page.draw(with: .mediaBox, to: ctx.cgContext)
            }
            images.append(image)
        }
        return images
    }

    /// 从 PDF 提取文字
    static func extractText(from url: URL) throws -> String {
        guard let doc = PDFDocument(url: url) else {
            throw ConvertError.readFailed(url.lastPathComponent)
        }
        var pages: [String] = []
        for i in 0..<doc.pageCount {
            if let text = doc.page(at: i)?.string, !text.isEmpty {
                pages.append(text)
            }
        }
        return pages.joined(separator: "\n\n")
    }

    // MARK: - 底层绘制

    private static func render(lines: [(String, Bool)], to url: URL) throws {
        let pageRect = CGRect(origin: .zero, size: pageSize)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let data = renderer.pdfData { ctx in
            ctx.beginPage()
            var y = margin
            let maxWidth = pageSize.width - margin * 2

            for (text, isTitle) in lines {
                let font = isTitle ? titleFont : bodyFont
                let attr: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
                let wrapped = wrapText(text, font: font, maxWidth: maxWidth)
                let lineHeight = font.lineHeight + 4

                for line in wrapped {
                    if y + lineHeight > pageSize.height - margin {
                        ctx.beginPage()
                        y = margin
                    }
                    (line as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: attr)
                    y += lineHeight
                }
                if isTitle { y += 6 }
            }
        }
        try data.write(to: url)
    }

    /// 按宽度折行（支持中文逐字断行）
    private static func wrapText(_ text: String, font: UIFont, maxWidth: CGFloat) -> [String] {
        if text.isEmpty { return [""] }
        let attr: [NSAttributedString.Key: Any] = [.font: font]
        var lines: [String] = []
        var current = ""

        for ch in text {
            if ch == "\n" {
                lines.append(current)
                current = ""
                continue
            }
            let candidate = current + String(ch)
            let width = (candidate as NSString).size(withAttributes: attr).width
            if width > maxWidth && !current.isEmpty {
                lines.append(current)
                current = String(ch)
            } else {
                current = candidate
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines.isEmpty ? [""] : lines
    }
}
