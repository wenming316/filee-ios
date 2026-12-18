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
                    drawRichParagraph(p, at: &y, left: left, maxWidth: maxWidth,
                                      bottom: bottom, pageTop: CGFloat(page.marginTop),
                                      ctx: ctx, baseFont: baseFont)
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

    /// 绘制带行内混排样式的段落：按 run 分别折行、累积坐标，支持对齐/缩进/分页。
    private static func drawRichParagraph(_ p: RichParagraph, at y: inout CGFloat,
                                          left: CGFloat, maxWidth: CGFloat, bottom: CGFloat,
                                          pageTop: CGFloat,
                                          ctx: UIGraphicsPDFRendererContext, baseFont: Double) {
        let baseSize = p.runs.first?.fontSize.map { CGFloat($0) }
            ?? CGFloat(headingSize(p.headingLevel, base: baseFont))
        func font(for run: StyledRun) -> UIFont {
            let size = run.fontSize.map { CGFloat($0) } ?? baseSize
            if p.headingLevel > 0 || run.bold {
                return UIFont.boldSystemFont(ofSize: size)
            }
            if run.italic {
                return UIFont.italicSystemFont(ofSize: size)
            }
            return UIFont.systemFont(ofSize: size)
        }

        // 构建视觉行：每行是若干 (文本, run) 片段
        typealias Piece = (text: String, run: StyledRun)
        var lines: [[Piece]] = [[]]
        var lineWidth: [CGFloat] = [0]
        let firstIndent = CGFloat(p.indentLeft + p.firstLineIndent)
        let restIndent = CGFloat(p.indentLeft)

        func availableWidth(forLine idx: Int) -> CGFloat {
            maxWidth - (idx == 0 ? firstIndent : restIndent)
        }

        for run in p.runs {
            let f = font(for: run)
            let attr: [NSAttributedString.Key: Any] = [.font: f]
            // 逐字符折行（支持中文），把片段落到当前行
            var buf = ""
            for ch in run.text {
                if ch == "\n" {
                    if !buf.isEmpty {
                        lines[lines.count - 1].append((buf, run))
                        lineWidth[lineWidth.count - 1] += (buf as NSString).size(withAttributes: attr).width
                        buf = ""
                    }
                    lines.append([]); lineWidth.append(0)
                    continue
                }
                let candidate = buf + String(ch)
                let w = (candidate as NSString).size(withAttributes: attr).width
                let currentIdx = lines.count - 1
                if w > availableWidth(forLine: currentIdx) && !buf.isEmpty {
                    lines[currentIdx].append((buf, run))
                    lineWidth[currentIdx] += (buf as NSString).size(withAttributes: attr).width
                    lines.append([]); lineWidth.append(0)
                    buf = String(ch)
                } else {
                    buf = candidate
                }
            }
            if !buf.isEmpty {
                let currentIdx = lines.count - 1
                lines[currentIdx].append((buf, run))
                lineWidth[currentIdx] += (buf as NSString).size(withAttributes: attr).width
            }
        }

        var maxLineH: CGFloat = baseSize * 1.4
        for line in lines {
            for piece in line { maxLineH = max(maxLineH, font(for: piece.run).lineHeight + 2) }
        }

        for (idx, line) in lines.enumerated() {
            if line.isEmpty {
                if idx == lines.count - 1 { break }
                y += maxLineH
                continue
            }
            if y + maxLineH > bottom {
                ctx.beginPage()
                y = pageTop
            }
            let indent = idx == 0 ? firstIndent : restIndent
            let totalW = lineWidth[idx]
            var x = left + indent
            if p.align == .center {
                x = left + indent + max(0, (maxWidth - indent - totalW) / 2)
            } else if p.align == .right {
                x = left + indent + max(0, maxWidth - indent - totalW)
            } else if p.align == .justify, idx < lines.count - 1, line.count > 1 {
                // 简易两端对齐：把富余宽度摊到片段间隙
                let extra = max(0, maxWidth - indent - totalW) / CGFloat(line.count - 1)
                for piece in line {
                    let f = font(for: piece.run)
                    let color = piece.run.color.map(uiColor) ?? UIColor.black
                    (piece.text as NSString).draw(at: CGPoint(x: x, y: y),
                        withAttributes: [.font: f, .foregroundColor: color])
                    x += (piece.text as NSString).size(withAttributes: [.font: f]).width + extra
                }
                y += maxLineH
                continue
            }
            for piece in line {
                let f = font(for: piece.run)
                let color = piece.run.color.map(uiColor) ?? UIColor.black
                var attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color]
                if piece.run.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                (piece.text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
                x += (piece.text as NSString).size(withAttributes: [.font: f]).width
            }
            y += maxLineH
        }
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
