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

    // MARK: - 表格绘制（网格列宽 / gridSpan / vMerge / 富文本 / 跨页续排）

    private struct TLine {
        let text: String
        let font: UIFont
        let color: UIColor
        let underline: Bool
        let x: CGFloat          // 相对单元格左
        let y: CGFloat          // 相对单元格顶
        let width: CGFloat
        let height: CGFloat
        let align: RichAlign
        let lineAvail: CGFloat  // 本行可用宽（用于居中/右对齐）
    }

    private struct TCellBox {
        let row: Int
        let colStart: Int
        let colSpan: Int
        let rowSpan: Int
        let cell: DTableCell
        let x: CGFloat          // 相对表格左
        let y: CGFloat          // 相对表格顶
        let w: CGFloat
        let h: CGFloat
        let lines: [TLine]
    }

    private static func drawTable(_ table: DTable, state: LayoutState, left: CGFloat, width: CGFloat,
                                  top: CGFloat, bottom: CGFloat,
                                  ensurePage: () -> Void, beginPage: () -> Void,
                                  ctx: UIGraphicsPDFRendererContext) {
        guard !table.rows.isEmpty else { return }
        ensurePage()
        let rowCount = table.rows.count
        let colCount = max(1, table.gridCols.count)

        // 1) 网格列宽：按 tblGrid 精确比例，必要时按 tblW / 内容区缩放
        var colWidths = table.gridCols.map { CGFloat(max(0, $0)) }
        if colWidths.count != colCount || colWidths.reduce(0, +) <= 0 {
            colWidths = Array(repeating: width / CGFloat(colCount), count: colCount)
        }
        var gridTotal = colWidths.reduce(0, +)
        var scale: CGFloat = 1
        if let pref = table.preferredWidth, pref > 0, pref < gridTotal {
            scale = CGFloat(pref) / gridTotal
        }
        if gridTotal * scale > width && gridTotal > 0 {
            scale = width / gridTotal
        }
        colWidths = colWidths.map { $0 * scale }
        let tableW = colWidths.reduce(0, +)
        guard tableW > 1 else { return }
        var colX: [CGFloat] = [0]
        for w in colWidths { colX.append(colX.last! + w) }

        // 表格水平定位（tblInd / jc）
        var tableX = left + CGFloat(table.indent)
        if table.align == .center { tableX = left + max(0, (width - tableW) / 2) }
        else if table.align == .right { tableX = left + max(0, width - tableW) }
        else if tableX + tableW > left + width { tableX = left }
        tableX = max(left, tableX)

        // 2) 行网格映射（用于 vMerge 跨行判定）
        func gridMap(_ row: DTableRow) -> [Int: String] {
            var m: [Int: String] = [:]
            var c = max(0, row.gridBefore)
            for cell in row.cells {
                let span = max(1, cell.gridSpan)
                for k in 0..<span where c + k < colCount { m[c + k] = cell.vMerge ?? "" }
                c += span
            }
            return m
        }
        let rowMaps = table.rows.map { gridMap($0) }

        // 3) 单元格放置（gridBefore / gridSpan / vMerge）
        struct Placement {
            let row: Int
            let colStart: Int
            let colSpan: Int
            let rowSpan: Int
            let cell: DTableCell
        }
        var placements: [Placement] = []
        for (r, row) in table.rows.enumerated() {
            var c = max(0, row.gridBefore)
            for cell in row.cells {
                let span = max(1, min(cell.gridSpan, max(1, colCount - c)))
                var rowSpan = 1
                if cell.vMerge == "restart" {
                    var k = r + 1
                    while k < rowCount && rowMaps[k][c] == "continue" { k += 1 }
                    rowSpan = max(1, k - r)
                }
                if c < colCount {
                    placements.append(Placement(row: r, colStart: c, colSpan: span,
                                                rowSpan: rowSpan, cell: cell))
                }
                c += span
            }
        }

        // 4) 单元格文本折行与高度测量
        func layoutCell(_ cell: DTableCell, cellW: CGFloat) -> (lines: [TLine], neededH: CGFloat) {
            let m = cell.margins ?? table.cellMargins
            let availW = max(8, cellW - CGFloat(m.left + m.right))
            var lines: [TLine] = []
            var y: CGFloat = 0

            func cellFont(_ r: DRun, _ base: CGFloat) -> UIFont {
                let size = CGFloat(r.fontSize ?? base)
                let bold = r.bold
                let italic = r.italic
                if let name = r.fontName, let f = UIFont(name: name, size: size) {
                    if bold && italic,
                       let d = f.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]) {
                        return UIFont(descriptor: d, size: size)
                    }
                    if bold, let d = f.fontDescriptor.withSymbolicTraits(.traitBold) {
                        return UIFont(descriptor: d, size: size)
                    }
                    return f
                }
                if bold && italic {
                    let baseDesc = UIFont.systemFont(ofSize: size).fontDescriptor
                    let d = baseDesc.withSymbolicTraits([.traitBold, .traitItalic]) ?? baseDesc
                    return UIFont(descriptor: d, size: size)
                }
                if bold { return UIFont.boldSystemFont(ofSize: size) }
                if italic { return UIFont.italicSystemFont(ofSize: size) }
                return UIFont.systemFont(ofSize: size)
            }

            for para in cell.paragraphs {
                let base = CGFloat(para.runs.first?.fontSize ?? para.fontSize ?? 10.5)
                if para.spaceBefore > 0 { y += CGFloat(para.spaceBefore) }
                let indent = CGFloat(para.indentLeft + para.firstLineIndent)
                let lineAvail = max(8, availW - indent)
                let safety: CGFloat = max(1.5, base * 0.1)
                let skipIndent = max(0, para.indentLeft + para.firstLineIndent)

                var curText = ""
                var curRun = DRun()
                var curW: CGFloat = 0
                var maxLineH: CGFloat = base * 1.35
                var isFirstLine = true

                func flushLine() {
                    guard !curText.isEmpty else { return }
                    let f = cellFont(curRun, base)
                    var lh = f.lineHeight + 1.5
                    if para.lineRule == "exact" && para.lineSpacing > 0 {
                        lh = max(4, CGFloat(para.lineSpacing))
                    } else if para.lineRule == "atLeast" && para.lineSpacing > 0 {
                        lh = max(lh, CGFloat(para.lineSpacing))
                    } else if para.lineSpacing > 0 {
                        lh = max(lh, CGFloat(base) * para.lineSpacing)
                    }
                    maxLineH = max(maxLineH, lh)
                    lines.append(TLine(
                        text: curText, font: f,
                        color: curRun.color.map(uiColor) ?? UIColor.black,
                        underline: curRun.underline || curRun.linkAnchor != nil || curRun.linkURL != nil,
                        x: CGFloat(isFirstLine ? skipIndent : para.indentLeft),
                        y: y, width: curW, height: lh,
                        align: para.align, lineAvail: lineAvail
                    ))
                    y += lh
                    curText = ""; curW = 0
                    isFirstLine = false
                }

                for run in para.runs {
                    for ch in run.text {
                        if ch == "\n" { flushLine(); y += 2; continue }
                        let chStr = String(ch)
                        let f = cellFont(run, base)
                        let chW = (chStr as NSString).size(withAttributes: [.font: f]).width
                        if chW <= 0 { continue }
                        if curW + chW > lineAvail - safety && !curText.isEmpty {
                            flushLine()
                        }
                        if curText.isEmpty { curRun = run }
                        curText += chStr
                        curW += chW
                    }
                }
                flushLine()
                if para.spaceAfter > 0 { y += CGFloat(para.spaceAfter) }
            }
            return (lines, y + CGFloat(m.top + m.bottom))
        }

        // 5) 行高：trHeight + 单元格测量高度（跨行单元格均摊到所跨各行）
        var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
        for (r, row) in table.rows.enumerated() {
            if let h = row.height {
                rowHeights[r] = row.heightRule == "exact" ? CGFloat(h) : max(rowHeights[r], CGFloat(h))
            }
        }
        for p in placements {
            if p.cell.vMerge == "continue" { continue }
            let x0 = colX[p.colStart]
            let w = colX[p.colStart + p.colSpan] - x0
            let measured = layoutCell(p.cell, cellW: w).neededH
            let perRow = measured / CGFloat(p.rowSpan)
            for k in p.row..<min(rowCount, p.row + p.rowSpan) {
                rowHeights[k] = max(rowHeights[k], perRow)
            }
        }
        var rowTops: [CGFloat] = [0]
        for h in rowHeights { rowTops.append(rowTops.last! + h) }
        let totalH = rowTops.last!

        // 6) 构建单元格盒（含 vAlign 偏移）
        var boxes: [TCellBox] = []
        for p in placements {
            if p.cell.vMerge == "continue" { continue }
            let x = colX[p.colStart]
            let w = colX[p.colStart + p.colSpan] - x
            let y = rowTops[p.row]
            let h = rowTops[min(rowCount, p.row + p.rowSpan)] - y
            let m = p.cell.margins ?? table.cellMargins
            let (rawLines, _) = layoutCell(p.cell, cellW: w)
            let contentH = (rawLines.last.map { $0.y + $0.height } ?? 0)
            var vOffset: CGFloat = 0
            let innerH = max(0, h - CGFloat(m.top + m.bottom))
            if p.cell.vAlign == "center" { vOffset = max(0, (innerH - contentH) / 2) }
            else if p.cell.vAlign == "bottom" { vOffset = max(0, innerH - contentH) }
            let baseY = CGFloat(m.top) + vOffset
            let shifted = rawLines.map { ln in
                TLine(text: ln.text, font: ln.font, color: ln.color, underline: ln.underline,
                      x: ln.x + CGFloat(m.left), y: ln.y + baseY, width: ln.width,
                      height: ln.height, align: ln.align, lineAvail: ln.lineAvail)
            }
            boxes.append(TCellBox(row: p.row, colStart: p.colStart, colSpan: p.colSpan,
                                  rowSpan: p.rowSpan, cell: p.cell,
                                  x: x, y: y, w: w, h: h, lines: shifted))
        }

        // 7) 切片：行边界 + 文本行边界，每片高度不超过单页可用高度
        let pageAvail = max(40, bottom - top)
        var cuts: [CGFloat] = rowTops
        cuts.append(totalH)
        for box in boxes {
            for ln in box.lines {
                cuts.append(box.y + ln.y + ln.height)
            }
        }
        let sortedCuts = Array(Set(cuts.map { round($0 * 100) / 100 })).sorted()
        var slices: [(y: CGFloat, h: CGFloat)] = []
        var cur = sortedCuts.first ?? 0
        while cur < totalH - 0.01 {
            var next = cur
            for c in sortedCuts where c > cur + 0.5 && c - cur <= pageAvail { next = c }
            if next <= cur + 0.5 { next = min(cur + pageAvail, totalH) }
            slices.append((cur, next - cur))
            cur = next
        }
        if slices.isEmpty { slices.append((0, totalH)) }

        // 8) 边框查询（单元格 tcBorders 优先，其次表格边框 + 内外边判定）
        func borderFor(_ box: TCellBox, side: String) -> DTableBorder {
            if let cb = box.cell.borders {
                switch side {
                case "top": if cb.top.on { return cb.top }
                case "left": if cb.left.on { return cb.left }
                case "bottom": if cb.bottom.on { return cb.bottom }
                case "right": if cb.right.on { return cb.right }
                default: break
                }
            }
            let isTop = box.y <= 0.1
            let isBottom = abs(box.y + box.h - totalH) <= 0.1
            let isLeft = box.x <= 0.1
            let isRight = abs(box.x + box.w - tableW) <= 0.1
            switch side {
            case "top": return isTop ? table.borders.top : table.borders.insideH
            case "bottom": return isBottom ? table.borders.bottom : table.borders.insideH
            case "left": return isLeft ? table.borders.left : table.borders.insideV
            case "right": return isRight ? table.borders.right : table.borders.insideV
            default: return DTableBorder()
            }
        }

        func strokeBorder(_ b: DTableBorder, x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat) {
            guard b.on else { return }
            let path = UIBezierPath()
            path.lineWidth = b.width
            path.move(to: CGPoint(x: x1, y: y1))
            path.addLine(to: CGPoint(x: x2, y: y2))
            (b.color.map(uiColor) ?? UIColor.black).setStroke()
            path.stroke()
        }

        // 9) 逐片绘制并跨页：从 state.y 续排，绝不覆盖页顶已有内容
        var currentY = state.y
        var sliceStartY = slices[0].y
        for slice in slices {
            if currentY + slice.h > bottom && currentY > top + 0.5 {
                beginPage()
                currentY = top
                sliceStartY = slice.y
            }
            let py = currentY
            let sTop = slice.y
            let sBottom = slice.y + slice.h

            for box in boxes {
                // 与当前切片相交的部分
                let interTop = max(box.y, sTop)
                let interBottom = min(box.y + box.h, sBottom)
                guard interBottom > interTop + 0.01 else { continue }
                let bx = tableX + box.x
                let by = py + (interTop - sTop)
                let bh = interBottom - interTop

                // 底纹
                if let bg = box.cell.background {
                    ctx.cgContext.setFillColor(uiColor(bg).cgColor)
                    ctx.cgContext.fill(CGRect(x: bx, y: by, width: box.w, height: bh))
                }
                // 边框（按切片裁剪）
                let bTop = borderFor(box, side: "top")
                let bBottom = borderFor(box, side: "bottom")
                let bLeft = borderFor(box, side: "left")
                let bRight = borderFor(box, side: "right")
                if abs(box.y - sTop) <= 0.5 || (box.y >= sTop && box.y <= sBottom) {
                    strokeBorder(bTop, x1: bx, y1: py + (box.y - sTop), x2: bx + box.w, y2: py + (box.y - sTop))
                }
                if abs(box.y + box.h - sBottom) <= 0.5 || (box.y + box.h >= sTop && box.y + box.h <= sBottom) {
                    strokeBorder(bBottom, x1: bx, y1: py + (box.y + box.h - sTop),
                                 x2: bx + box.w, y2: py + (box.y + box.h - sTop))
                }
                strokeBorder(bLeft, x1: bx, y1: by, x2: bx, y2: by + bh)
                strokeBorder(bRight, x1: bx + box.w, y1: by, x2: bx + box.w, y2: by + bh)

                // 文本行
                for ln in box.lines {
                    let ly = box.y + ln.y
                    guard ly >= sTop - 0.01, ly + ln.height <= sBottom + 0.5 else { continue }
                    var lx = bx + ln.x
                    let avail = max(8, ln.lineAvail - ln.x)
                    if ln.align == .center { lx = bx + ln.x + max(0, (avail - ln.width) / 2) }
                    else if ln.align == .right { lx = bx + ln.x + max(0, avail - ln.width) }
                    var attrs: [NSAttributedString.Key: Any] = [.font: ln.font, .foregroundColor: ln.color]
                    if ln.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                    (ln.text as NSString).draw(at: CGPoint(x: lx, y: py + (ly - sTop)),
                                               withAttributes: attrs)
                }
            }
            currentY += slice.h
        }
        state.y = currentY + 6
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
