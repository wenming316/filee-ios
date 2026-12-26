import Foundation
import UIKit
import PDFKit

/// DOCX -> PDF 保真直转引擎（App 内原生实现）。
///
/// 对应可执行脚本 tools/docx_to_pdf_direct.py（LibreOffice Writer + UNO 直转）的保真策略：
/// 1. 不经 HTML 重排，直接加载 DOCX OOXML 二进制，按 sectPr 纸张/页边距分页；
/// 2. 保留样式继承、字体/字号/粗斜体/颜色、段落对齐/缩进/行距、表格、页眉页脚、绝对定位锚点图片；
/// 3. 两遍排版：先记录标题书签页码，重算 TOC/PAGEREF 域占位页码（修复全为 1 的问题）；
/// 4. 输出书签（PDF 大纲）与内部跳转/外部超链接注释。
/// iOS 沙箱内无法运行 Python / LibreOffice UNO，故把脚本的解析与保真规则移植为原生 Swift。
enum DOCXDirectPDFConverter {

    private struct BookmarkTarget {
        let page: Int
        let y: CGFloat
    }

    private struct LinkSpec {
        let page: Int
        let rect: CGRect
        let anchor: String?
        let url: String?
    }

    private struct OutlineSpec {
        let title: String
        let level: Int
        let page: Int
        let y: CGFloat
    }

    private struct RenderResult {
        let data: Data
        let bookmarks: [String: BookmarkTarget]
        let links: [LinkSpec]
        let outlines: [OutlineSpec]
        let pageCount: Int
    }

    static func convert(source: URL, to dest: URL) throws {
        let doc = try DOCXDirectParser.parse(file: source)
        // 解析不到任何有效内容时不要输出空白 PDF，交给上层回退旧链路
        guard !doc.blocks.isEmpty else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        // 第一遍：只收集书签/标题位置与总页数（用于重算 TOC/PAGEREF）
        let pass1 = render(doc: doc, knownBookmarks: [:], knownPageCount: nil)
        // 第二遍：用真实页码替换目录占位、写入书签与内部链接
        let pass2 = render(doc: doc, knownBookmarks: pass1.bookmarks, knownPageCount: pass1.pageCount)
        let finalized = decorate(pdfData: pass2.data,
                                 bookmarks: pass2.bookmarks,
                                 links: pass2.links,
                                 outlines: pass2.outlines)
        try finalized.write(to: dest)
    }

    // MARK: - 核心排版

    private static func render(doc: DDirectDocument,
                               knownBookmarks: [String: BookmarkTarget],
                               knownPageCount: Int?) -> RenderResult {
        let page = doc.page
        let pageRect = CGRect(x: 0, y: 0, width: CGFloat(page.width), height: CGFloat(page.height))
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let contentLeft = CGFloat(page.marginLeft)
        let contentRight = CGFloat(page.width - page.marginRight)
        let contentTop = CGFloat(page.marginTop)
        let contentBottom = CGFloat(page.height - page.marginBottom)
        let contentWidth = max(24, contentRight - contentLeft)

        var bookmarks: [String: BookmarkTarget] = [:]
        var links: [LinkSpec] = []
        var outlines: [OutlineSpec] = []
        let state = LayoutState(y: contentTop)

        func beginPage(_ context: UIGraphicsPDFRendererContext) {
            context.beginPage()
            state.pageIndex += 1
            state.pageStarted = true
            state.pageHasContent = false
            state.y = contentTop
            drawHeaderFooter(doc: doc, page: state.pageIndex, total: knownPageCount ?? 0,
                             pageSetup: page, ctx: context)
        }
        func ensurePage(_ context: UIGraphicsPDFRendererContext) {
            if !state.pageStarted { beginPage(context) }
        }
        func newPageIfNeeded(_ needed: CGFloat, _ context: UIGraphicsPDFRendererContext) {
            ensurePage(context)
            if state.y + needed > contentBottom && state.y > contentTop {
                beginPage(context)
            }
        }

        let data = renderer.pdfData { context in
            for block in doc.blocks {
                switch block {
                case .pageBreak:
                    ensurePage(context)
                    beginPage(context)

                case .image(let img):
                    guard let uiImage = UIImage(data: img.data) else { continue }
                    var w = CGFloat(img.width ?? uiImage.size.width)
                    var h = CGFloat(img.height ?? uiImage.size.height)
                    if w <= 0 || h <= 0 { w = uiImage.size.width; h = uiImage.size.height }
                    if w <= 0 || h <= 0 { continue }

                    if img.anchored && img.relativeV == "page" {
                        // 绝对定位满页图片（PDF 逐页转 DOCX 的典型结构）：
                        // 若当前页已有内容则另起一页，然后按页面绝对坐标绘制。
                        ensurePage(context)
                        if state.pageHasContent { beginPage(context) }
                        let x = img.x.map { CGFloat($0) } ?? 0
                        let py = img.y.map { CGFloat($0) } ?? 0
                        uiImage.draw(in: CGRect(x: x, y: py, width: w, height: h))
                        state.pageHasContent = true
                    } else {
                        if w > contentWidth {
                            let s = contentWidth / w
                            w *= s; h *= s
                        }
                        newPageIfNeeded(h, context)
                        uiImage.draw(in: CGRect(x: contentLeft, y: state.y, width: w, height: h))
                        state.y += h + 6
                        state.pageHasContent = true
                    }

                case .table(let table):
                    drawTable(table, state: state, left: contentLeft, width: contentWidth,
                              top: contentTop, bottom: contentBottom,
                              ensurePage: { ensurePage(context) },
                              beginPage: { beginPage(context) },
                              ctx: context)
                    state.pageHasContent = true

                case .paragraph(let para):
                    // 段前距
                    if para.spaceBefore > 0 {
                        newPageIfNeeded(CGFloat(para.spaceBefore), context)
                        state.y += CGFloat(para.spaceBefore)
                    }
                    let lineH = estimatedLineHeight(para)
                    // keepWithNext：标题与后续内容尽量同页
                    if para.keepWithNext && para.outlineLevel > 0 {
                        newPageIfNeeded(lineH * 2, context)
                    }
                    drawParagraph(para, state: state, left: contentLeft, width: contentWidth,
                                  top: contentTop, bottom: contentBottom,
                                  knownBookmarks: knownBookmarks,
                                  bookmarks: &bookmarks, links: &links, outlines: &outlines,
                                  ensurePage: { ensurePage(context) },
                                  beginPage: { beginPage(context) },
                                  ctx: context)
                    if para.spaceAfter > 0 { state.y += CGFloat(para.spaceAfter) }
                    state.pageHasContent = true
                }
            }
        }
        return RenderResult(data: data, bookmarks: bookmarks, links: links,
                            outlines: outlines, pageCount: state.pageIndex)
    }

    /// 排版状态（引用类型，避免 pdfData 闭包与 inout 参数之间的独占访问冲突）
    private final class LayoutState {
        var pageIndex = 0
        var pageStarted = false
        var pageHasContent = false
        var y: CGFloat
        init(y: CGFloat) { self.y = y }
    }

    // MARK: - 页眉页脚

    private static func drawHeaderFooter(doc: DDirectDocument, page: Int, total: Int,
                                         pageSetup: DPageSetup,
                                         ctx: UIGraphicsPDFRendererContext) {
        let isFirst = page == 1 && pageSetup.titlePage
        let isEven = page % 2 == 0 && pageSetup.evenAndOddHeaders
        let headerBlocks = isFirst ? doc.header.first : (isEven ? doc.header.even : doc.header.common)
        let footerBlocks = isFirst ? doc.footer.first : (isEven ? doc.footer.even : doc.footer.common)
        if !headerBlocks.isEmpty {
            var hy = CGFloat(pageSetup.headerDistance)
            let maxY = CGFloat(pageSetup.marginTop) - 4
            drawSimpleBlocks(headerBlocks, at: &hy, limit: maxY,
                             left: CGFloat(pageSetup.marginLeft),
                             width: CGFloat(pageSetup.width - pageSetup.marginLeft - pageSetup.marginRight),
                             ctx: ctx)
        }
        if !footerBlocks.isEmpty {
            var fy = CGFloat(pageSetup.height) - CGFloat(pageSetup.footerDistance) - 14
            let minY = CGFloat(pageSetup.height) - CGFloat(pageSetup.marginBottom) + 4
            drawSimpleBlocks(footerBlocks, at: &fy, limit: minY,
                             left: CGFloat(pageSetup.marginLeft),
                             width: CGFloat(pageSetup.width - pageSetup.marginLeft - pageSetup.marginRight),
                             ctx: ctx)
        }
    }

    /// 页眉页脚简化绘制（不参与分页/书签）
    private static func drawSimpleBlocks(_ blocks: [DBlock], at y: inout CGFloat, limit: CGFloat,
                                         left: CGFloat, width: CGFloat,
                                         ctx: UIGraphicsPDFRendererContext) {
        for block in blocks {
            guard case .paragraph(let p) = block else { continue }
            let font = uiFont(name: p.fontName, size: p.fontSize ?? 9, bold: p.bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: p.runs.first?.color.map(uiColor) ?? UIColor.darkGray
            ]
            let text = p.text
            let size = (text as NSString).size(withAttributes: attrs)
            var x = left
            if p.align == .center { x = left + max(0, (width - size.width) / 2) }
            else if p.align == .right { x = left + max(0, width - size.width) }
            (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
            y += font.lineHeight + 2
            if (limit > 0 && y > limit) { break }
        }
    }

    // MARK: - 段落绘制

    private static func estimatedLineHeight(_ para: DParagraph) -> CGFloat {
        let size = para.runs.first?.fontSize ?? para.fontSize ?? 12
        let font = uiFont(name: para.fontName, size: size, bold: para.bold)
        if para.lineRule == "exact" && para.lineSpacing > 0 { return CGFloat(para.lineSpacing) }
        return font.lineHeight + 2
    }

    private static func drawParagraph(_ para: DParagraph, state: LayoutState,
                                      left: CGFloat, width: CGFloat, top: CGFloat, bottom: CGFloat,
                                      knownBookmarks: [String: BookmarkTarget],
                                      bookmarks: inout [String: BookmarkTarget],
                                      links: inout [LinkSpec],
                                      outlines: inout [OutlineSpec],
                                      ensurePage: () -> Void, beginPage: () -> Void,
                                      ctx: UIGraphicsPDFRendererContext) {
        ensurePage()
        let baseSize = para.runs.first?.fontSize ?? para.fontSize ?? 12
        let firstIndent = CGFloat(para.indentLeft + para.firstLineIndent)
        let restIndent = CGFloat(para.indentLeft)
        let safety: CGFloat = max(2, CGFloat(baseSize) * 0.12)

        func font(for run: DRun) -> UIFont {
            let size = run.fontSize ?? baseSize
            let bold = run.bold || para.outlineLevel > 0
            let italic = run.italic
            let name = run.fontName ?? para.fontName
            if let name = name, let f = UIFont(name: name, size: CGFloat(size)) {
                var result = f
                if bold { result = UIFont(descriptor: f.fontDescriptor.withSymbolicTraits(.traitBold) ?? f.fontDescriptor, size: CGFloat(size)) }
                if italic { result = UIFont(descriptor: result.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]) ?? result.fontDescriptor, size: CGFloat(size)) }
                return result
            }
            let base = UIFont.systemFont(ofSize: CGFloat(size))
            if bold && italic {
                let desc = base.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]) ?? base.fontDescriptor
                return UIFont(descriptor: desc, size: CGFloat(size))
            }
            if bold { return UIFont.boldSystemFont(ofSize: CGFloat(size)) }
            if italic { return UIFont.italicSystemFont(ofSize: CGFloat(size)) }
            return base
        }

        func runText(_ run: DRun) -> String {
            if let bm = run.pageRefBookmark, let target = knownBookmarks[bm] {
                return "\(target.page)"
            }
            return run.text
        }

        // 记录书签与大纲（标题段落）
        if let bm = para.bookmark, !bm.isEmpty {
            bookmarks[bm] = BookmarkTarget(page: state.pageIndex, y: state.y)
        }
        if para.outlineLevel > 0 && !para.isEmpty {
            outlines.append(OutlineSpec(title: para.text, level: para.outlineLevel,
                                        page: state.pageIndex, y: state.y))
        }

        // 按字符累积折行，跨 run 累积行宽（沿用已验证的防超界算法）
        typealias Piece = (text: String, run: DRun)
        var lines: [[Piece]] = [[]]
        var lineWidth: [CGFloat] = [0]
        let listPrefix = para.listSymbol ?? ""

        func availableWidth(_ idx: Int) -> CGFloat {
            max(12, width - (idx == 0 ? firstIndent : restIndent) - safety)
        }

        func appendPiece(_ text: String, _ run: DRun) {
            let f = font(for: run)
            let attr: [NSAttributedString.Key: Any] = [.font: f]
            var buf = ""
            var bufW: CGFloat = 0
            func flush() {
                guard !buf.isEmpty else { return }
                let idx = lines.count - 1
                lines[idx].append((buf, run))
                lineWidth[idx] += bufW
                buf = ""; bufW = 0
            }
            for ch in text {
                if ch == "\n" {
                    flush()
                    lines.append([]); lineWidth.append(0)
                    continue
                }
                let chStr = String(ch)
                let chW = (chStr as NSString).size(withAttributes: attr).width
                if chW <= 0 { continue }
                let idx = lines.count - 1
                let avail = availableWidth(idx)
                let used = lineWidth[idx]
                let projected = used + bufW + chW
                if projected > avail && !buf.isEmpty {
                    flush()
                    lines.append([]); lineWidth.append(0)
                    if chW > availableWidth(lines.count - 1) {
                        buf = chStr; bufW = chW; flush()
                        lines.append([]); lineWidth.append(0)
                    } else {
                        buf = chStr; bufW = chW
                    }
                } else if used + chW > avail && buf.isEmpty {
                    lines.append([]); lineWidth.append(0)
                    buf = chStr; bufW = chW
                } else {
                    buf += chStr; bufW += chW
                }
            }
            flush()
        }

        if !listPrefix.isEmpty {
            let marker = DRun(text: listPrefix, fontSize: para.fontSize, bold: para.bold)
            appendPiece(listPrefix, marker)
        }
        for run in para.runs {
            let text = runText(run)
            if !text.isEmpty { appendPiece(text, run) }
        }

        var maxLineH: CGFloat = CGFloat(baseSize) * 1.4
        for line in lines {
            for piece in line { maxLineH = max(maxLineH, font(for: piece.run).lineHeight + 2) }
        }
        if para.lineRule == "exact" && para.lineSpacing > 0 {
            maxLineH = max(4, CGFloat(para.lineSpacing))
        } else if para.lineRule == "atLeast" && para.lineSpacing > 0 {
            maxLineH = max(maxLineH, CGFloat(para.lineSpacing))
        } else if para.lineSpacing > 0 {
            maxLineH = max(maxLineH, CGFloat(baseSize) * para.lineSpacing)
        }

        for (idx, line) in lines.enumerated() {
            if line.isEmpty {
                if idx == lines.count - 1 { break }
                state.y += maxLineH
                continue
            }
            if state.y + maxLineH > bottom {
                beginPage()
                // 换页后书签/大纲应指向新页
                if let bm = para.bookmark, !bm.isEmpty { bookmarks[bm] = BookmarkTarget(page: state.pageIndex, y: state.y) }
            }
            let indent = idx == 0 ? firstIndent : restIndent
            let totalW = lineWidth[idx]
            let drawAvail = max(12, width - indent)
            let fitScale: CGFloat = totalW > drawAvail ? drawAvail / totalW : 1
            func fitted(_ f: UIFont) -> UIFont { fitScale < 1 ? f.withSize(f.pointSize * fitScale) : f }
            func widthOf(_ t: String, _ f: UIFont) -> CGFloat {
                (t as NSString).size(withAttributes: [.font: f]).width
            }

            var x = left + indent
            if para.align == .center {
                x = left + indent + max(0, (drawAvail - totalW * fitScale) / 2)
            } else if para.align == .right {
                x = left + indent + max(0, drawAvail - totalW * fitScale)
            } else if para.align == .justify, idx < lines.count - 1, line.count > 1 {
                let extra = max(0, drawAvail - totalW * fitScale) / CGFloat(line.count - 1)
                for piece in line {
                    let f = fitted(font(for: piece.run))
                    let rect = drawPiece(piece.text, piece.run, at: CGPoint(x: x, y: state.y), font: f)
                    if let rect = rect { links.append(LinkSpec(page: state.pageIndex, rect: rect, anchor: piece.run.linkAnchor, url: piece.run.linkURL)) }
                    x += widthOf(piece.text, f) + extra
                }
                state.y += maxLineH
                continue
            }
            for piece in line {
                let f = fitted(font(for: piece.run))
                let rect = drawPiece(piece.text, piece.run, at: CGPoint(x: x, y: state.y), font: f)
                if let rect = rect { links.append(LinkSpec(page: state.pageIndex, rect: rect, anchor: piece.run.linkAnchor, url: piece.run.linkURL)) }
                x += widthOf(piece.text, f)
            }
            state.y += maxLineH
        }

        if para.background != nil || para.bottomBorder {
            let rect = CGRect(x: left, y: state.y - maxLineH, width: width, height: maxLineH)
            if let bg = para.background {
                ctx.cgContext.setFillColor(uiColor(bg).cgColor)
                ctx.cgContext.fill(rect)
            }
            if para.bottomBorder {
                UIColor.gray.setStroke()
                let path = UIBezierPath()
                path.lineWidth = 0.5
                path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                path.stroke()
            }
        }
    }

    @discardableResult
    private static func drawPiece(_ text: String, _ run: DRun, at point: CGPoint, font f: UIFont) -> CGRect? {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: f,
            .foregroundColor: (run.linkAnchor != nil || run.linkURL != nil)
                ? UIColor(red: 0.05, green: 0.30, blue: 0.72, alpha: 1)
                : (run.color.map(uiColor) ?? UIColor.black)
        ]
        if run.underline || run.linkAnchor != nil || run.linkURL != nil {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        let size = (text as NSString).size(withAttributes: attrs)
        var rect: CGRect? = nil
        if run.linkAnchor != nil || run.linkURL != nil {
            rect = CGRect(x: point.x, y: point.y, width: size.width, height: max(size.height, f.lineHeight))
        }
        (text as NSString).draw(at: point, withAttributes: attrs)
        return rect
    }

    // MARK: - 表格绘制

    private static func drawTable(_ table: DTable, state: LayoutState, left: CGFloat, width: CGFloat,
                                  top: CGFloat, bottom: CGFloat,
                                  ensurePage: () -> Void, beginPage: () -> Void,
                                  ctx: UIGraphicsPDFRendererContext) {
        guard !table.rows.isEmpty else { return }
        let colCount = table.rows.map { $0.count }.max() ?? 1
        var colWidths = Array(repeating: width / CGFloat(max(1, colCount)), count: colCount)
        if table.columnWidths.count == colCount, table.columnWidths.allSatisfy({ $0 > 0 }) {
            let total = table.columnWidths.reduce(0, +)
            colWidths = table.columnWidths.map { width * CGFloat($0 / total) }
        }
        var colX: [CGFloat] = [left]
        for w in colWidths { colX.append(colX.last! + w) }
        colX[colCount] = left + width

        let pad = CGFloat(max(2, table.cellMargin))
        let cellFont = UIFont.systemFont(ofSize: 10.5)
        let lineH = cellFont.lineHeight + 2

        for row in table.rows {
            let heights = row.indices.map { c -> CGFloat in
                let text = c < row.count ? row[c].paragraphs.map { $0.text }.joined(separator: " ") : ""
                let w = max(8, colWidths[c] - pad * 2)
                return CGFloat(max(1, wrapSimple(text, font: cellFont, maxWidth: w).count)) * lineH
            }
            let rowH = (heights.max() ?? lineH) + pad * 2
            if state.y + rowH > bottom && state.y > top { beginPage() }
            ensurePage()

            for c in 0..<colCount {
                guard c < row.count else { continue }
                let cell = row[c]
                let rect = CGRect(x: colX[c], y: state.y, width: colWidths[c], height: rowH)
                if let bg = cell.background {
                    ctx.cgContext.setFillColor(uiColor(bg).cgColor)
                    ctx.cgContext.fill(rect)
                }
                if table.hasBorders {
                    UIColor.gray.setStroke()
                    let path = UIBezierPath(rect: rect)
                    path.lineWidth = 0.6
                    path.stroke()
                }
                let text = cell.paragraphs.map { $0.text }.joined(separator: " ")
                let lines = wrapSimple(text, font: cellFont, maxWidth: max(8, colWidths[c] - pad * 2))
                for (i, line) in lines.enumerated() {
                    (line as NSString).draw(at: CGPoint(x: rect.minX + pad, y: rect.minY + pad + CGFloat(i) * lineH),
                                            withAttributes: [.font: cellFont, .foregroundColor: UIColor.black])
                }
            }
            state.y += rowH
        }
        state.y += 6
    }

    private static func wrapSimple(_ text: String, font: UIFont, maxWidth: CGFloat) -> [String] {
        var lines: [String] = []
        var cur = ""
        for ch in text {
            if ch == "\n" { lines.append(cur); cur = ""; continue }
            let candidate = cur + String(ch)
            let w = (candidate as NSString).size(withAttributes: [.font: font]).width
            if w > maxWidth && !cur.isEmpty { lines.append(cur); cur = String(ch) }
            else { cur = candidate }
        }
        if !cur.isEmpty { lines.append(cur) }
        return lines.isEmpty ? [""] : lines
    }

    // MARK: - 工具

    private static func uiColor(_ c: RichColor) -> UIColor {
        UIColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
    }

    private static func uiFont(name: String?, size: Double, bold: Bool) -> UIFont {
        let s = CGFloat(max(4, size))
        if let name = name, let f = UIFont(name: name, size: s) { return f }
        return bold ? UIFont.boldSystemFont(ofSize: s) : UIFont.systemFont(ofSize: s)
    }

    // MARK: - PDFKit 后处理：书签与内部跳转链接

    private static func decorate(pdfData: Data,
                                 bookmarks: [String: BookmarkTarget],
                                 links: [LinkSpec],
                                 outlines: [OutlineSpec]) -> Data {
        guard let pdf = PDFDocument(data: pdfData) else { return pdfData }

        // PDF 大纲书签（层级结构）：iOS 上通过 outlineRoot 挂接并随 dataRepresentation 写回
        if !outlines.isEmpty {
            let root = PDFOutline()
            pdf.outlineRoot = root
            var stack: [(level: Int, node: PDFOutline)] = [(0, root)]
            for item in outlines {
                let node = PDFOutline()
                node.label = item.title
                if let targetPage = pdf.page(at: item.page) {
                    let h = targetPage.bounds(for: .mediaBox).height
                    node.destination = PDFDestination(page: targetPage,
                                                      at: CGPoint(x: 0, y: h - item.y))
                }
                while stack.count > 1 && stack.last!.level >= item.level { stack.removeLast() }
                let parent = stack.last!.node
                parent.insertChild(node, at: parent.numberOfChildren)
                stack.append((item.level, node))
            }
        }

        // 目录内部跳转 / 外部链接
        for spec in links {
            guard let page = pdf.page(at: spec.page) else { continue }
            let ann = PDFAnnotation(bounds: spec.rect, forType: .link, withProperties: nil)
            if let anchor = spec.anchor, let target = bookmarks[anchor],
               let targetPage = pdf.page(at: target.page) {
                let h = targetPage.bounds(for: .mediaBox).height
                ann.action = PDFActionGoTo(destination: PDFDestination(page: targetPage,
                                                                      at: CGPoint(x: 0, y: h - target.y)))
            } else if let urlStr = spec.url, let url = URL(string: urlStr) {
                ann.action = PDFActionURL(url: url)
            }
            page.addAnnotation(ann)
        }
        return pdf.dataRepresentation() ?? pdfData
    }
}
