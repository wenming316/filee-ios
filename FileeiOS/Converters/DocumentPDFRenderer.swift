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

    // MARK: - 富文本版式渲染（关键版式还原）

    /// 标题级别 -> 字号（磅）
    private static func headingSize(_ level: Int, base: Double) -> Double {
        switch level {
        case 1: return base * 1.8
        case 2: return base * 1.5
        case 3: return base * 1.3
        case 4: return base * 1.15
        default: return base
        }
    }

    private static func uiColor(_ c: RichColor) -> UIColor {
        UIColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
    }

    /// 按富文本文档渲染 PDF：保留标题层级、字号、粗斜体、颜色、对齐、缩进、表格框线、图片、页面设置。
    static func render(rich: RichDocument, to url: URL) throws {
        let page = rich.page
        let pageRect = CGRect(x: 0, y: 0, width: CGFloat(page.width), height: CGFloat(page.height))
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let baseFont: Double = 12

        let data = renderer.pdfData { ctx in
            ctx.beginPage()
            var y = CGFloat(page.marginTop)
            let left = CGFloat(page.marginLeft)
            let right = CGFloat(page.marginRight)
            let maxWidth = CGFloat(page.width - page.marginLeft - page.marginRight)
            let bottom = CGFloat(page.height - page.marginBottom)

            func newPageIfNeeded(_ needed: CGFloat) {
                if y + needed > bottom {
                    ctx.beginPage()
                    y = CGFloat(page.marginTop)
                }
            }

            for block in rich.blocks {
                switch block {
                case .pageBreak:
                    ctx.beginPage()
                    y = CGFloat(page.marginTop)

                case .paragraph(let p):
                    // 段前距
                    if p.spaceBefore > 0 { y += CGFloat(p.spaceBefore) }
                    let fontSize = p.runs.first?.fontSize.map { CGFloat($0) }
                        ?? CGFloat(headingSize(p.headingLevel, base: baseFont))
                    let bold = p.headingLevel > 0 || (p.runs.first?.bold ?? false)
                    var font = UIFont.systemFont(ofSize: fontSize)
                    if bold {
                        font = UIFont.boldSystemFont(ofSize: fontSize)
                    }
                    if p.runs.first?.italic ?? false {
                        font = UIFont.italicSystemFont(ofSize: fontSize)
                    }
                    let color = p.runs.first?.color.map(uiColor) ?? UIColor.black
                    let indent = CGFloat(p.indentLeft + p.firstLineIndent)
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: font, .foregroundColor: color
                    ]
                    let lines = wrapRichText(p.text, font: font, maxWidth: maxWidth - indent)
                    let lineH = font.lineHeight + 2

                    if lines.isEmpty {
                        y += lineH
                    } else {
                        for (idx, line) in lines.enumerated() {
                            newPageIfNeeded(lineH)
                            let x = left + (idx == 0 ? indent : CGFloat(p.indentLeft))
                            drawAligned(line, in: CGRect(x: x, y: y, width: maxWidth - (idx == 0 ? indent : CGFloat(p.indentLeft)), height: lineH),
                                        align: p.align, attributes: attributes)
                            y += lineH
                        }
                    }
                    if p.spaceAfter > 0 { y += CGFloat(p.spaceAfter) }

                case .table(let table):
                    y = drawTable(table, at: y, left: left, maxWidth: maxWidth,
                                  bottom: bottom, ctx: ctx, baseFont: CGFloat(baseFont))

                case .image(let img):
                    guard let uimage = UIImage(data: img.data) else { continue }
                    var w = CGFloat(img.width ?? Double(uimage.size.width))
                    var h = CGFloat(img.height ?? Double(uimage.size.height))
                    if w <= 0 || h <= 0 { w = uimage.size.width; h = uimage.size.height }
                    if w > maxWidth {
                        let scale = maxWidth / w
                        w *= scale; h *= scale
                    }
                    newPageIfNeeded(h)
                    uimage.draw(in: CGRect(x: left, y: y, width: w, height: h))
                    y += h + 8
                }
            }
        }
        try data.write(to: url)
    }

    /// 绘制表格（含框线），返回表格底部 y
    private static func drawTable(_ table: RichTable, at startY: CGFloat, left: CGFloat,
                                  maxWidth: CGFloat, bottom: CGFloat,
                                  ctx: UIGraphicsPDFRendererContext, baseFont: CGFloat) -> CGFloat {
        guard !table.rows.isEmpty else { return startY }
        let colCount = table.rows.map { $0.count }.max() ?? 1
        let colW: CGFloat
        let widths = table.columnWidths
        if widths.count == colCount, widths.allSatisfy({ $0 > 0 }) {
            let total = widths.reduce(0, +)
            colW = maxWidth * CGFloat(widths[0] / total)
        } else {
            colW = maxWidth / CGFloat(max(1, colCount))
        }

        var y = startY
        let font = UIFont.systemFont(ofSize: baseFont - 1)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.black]
        let pad: CGFloat = 4
        let lineH = font.lineHeight + 3

        for row in table.rows {
            let textHeights = row.map { cell -> CGFloat in
                let t = cell.paragraphs.map { $0.text }.joined(separator: " ")
                return CGFloat(max(1, wrapRichText(t, font: font, maxWidth: colW - pad * 2).count)) * lineH
            }
            let rowH = (textHeights.max() ?? lineH) + pad * 2
            if y + rowH > bottom {
                ctx.beginPage()
                y = CGFloat(RichPageSetup().marginTop)
            }

            if table.hasBorders {
                UIColor.gray.setStroke()
                let path = UIBezierPath()
                path.lineWidth = 0.6
                for c in 0...colCount {
                    let x = left + colW * CGFloat(c)
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x, y: y + rowH))
                }
                path.move(to: CGPoint(x: left, y: y))
                path.addLine(to: CGPoint(x: left + colW * CGFloat(colCount), y: y))
                path.move(to: CGPoint(x: left, y: y + rowH))
                path.addLine(to: CGPoint(x: left + colW * CGFloat(colCount), y: y + rowH))
                path.stroke()
            }

            for (c, cell) in row.enumerated() where c < colCount {
                let cellX = left + colW * CGFloat(c)
                let text = cell.paragraphs.map { $0.text }.joined(separator: " ")
                let lines = wrapRichText(text, font: font, maxWidth: colW - pad * 2)
                for (i, line) in lines.enumerated() {
                    (line as NSString).draw(
                        at: CGPoint(x: cellX + pad, y: y + pad + CGFloat(i) * lineH),
                        withAttributes: attrs)
                }
            }
            y += rowH
        }
        y += 6
        return y
    }

    /// 按对齐方式在给定矩形内绘制单行
    private static func drawAligned(_ line: String, in rect: CGRect,
                                    align: RichAlign,
                                    attributes: [NSAttributedString.Key: Any]) {
        let w = (line as NSString).size(withAttributes: attributes).width
        var x = rect.origin.x
        switch align {
        case .center: x = rect.origin.x + (rect.width - w) / 2
        case .right:  x = rect.origin.x + rect.width - w
        case .left, .justify: x = rect.origin.x
        }
        (line as NSString).draw(at: CGPoint(x: x, y: rect.origin.y), withAttributes: attributes)
    }

    /// 富文本折行（复用已有的按字符折行策略）
    private static func wrapRichText(_ text: String, font: UIFont, maxWidth: CGFloat) -> [String] {
        wrapText(text, font: font, maxWidth: max(1, maxWidth))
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
