import Foundation
import UIKit
import ZIPFoundation

// MARK: - DOCX 保真直转中间模型
//
// 参照 tools/docx_to_pdf_direct.py（LibreOffice Writer + UNO 直转）的保真要点：
// 直接读取 DOCX 二进制 OOXML 包，不经 HTML 重排，保留纸张/页边距、样式继承、
// 表格、页眉页脚、绝对定位锚点图片、目录超链接与 TOC/PAGEREF 域。
// 全部为纯 Foundation 值类型，渲染层用 Core Graphics 直出 PDF。

/// 样式定义（styles.xml 中的 paragraph / character style，支持 basedOn 继承）
struct DStyle {
    var basedOn: String? = nil
    var fontName: String? = nil
    var fontSize: Double? = nil
    var bold: Bool? = nil
    var italic: Bool? = nil
    var underline: Bool? = nil
    var color: RichColor? = nil
    var align: RichAlign? = nil
    var indentLeft: Double? = nil
    var firstLineIndent: Double? = nil
    var spaceBefore: Double? = nil
    var spaceAfter: Double? = nil
    var lineSpacing: Double? = nil
    var lineRule: String? = nil
    var outlineLevel: Int? = nil
    var keepNext: Bool = false
    var pageBreakBefore: Bool = false
}

/// 页面设置（sectPr，twips -> pt）
struct DPageSetup {
    var width: Double = 595.28
    var height: Double = 841.89
    var marginTop: Double = 56.7
    var marginBottom: Double = 56.7
    var marginLeft: Double = 56.7
    var marginRight: Double = 56.7
    var headerDistance: Double = 28.35
    var footerDistance: Double = 28.35
    var titlePage: Bool = false
    var evenAndOddHeaders: Bool = false
}

/// 行内片段（含样式、超链接与目录页码域）
struct DRun {
    var text: String = ""
    var fontName: String? = nil
    var fontSize: Double? = nil
    var bold: Bool = false
    var italic: Bool = false
    var underline: Bool = false
    var color: RichColor? = nil
    var linkAnchor: String? = nil    // 内部书签跳转（TOC / w:hyperlink w:anchor）
    var linkURL: String? = nil       // 外部 URL
    var pageRefBookmark: String? = nil // PAGEREF 域：渲染时替换为真实页码
    var isSuperscript: Bool = false
    var isSubscript: Bool = false
}

/// 段落（含段落样式、大纲级别、书签、目录项标记）
struct DParagraph {
    var runs: [DRun] = []
    var styleID: String? = nil
    var align: RichAlign = .left
    var indentLeft: Double = 0
    var firstLineIndent: Double = 0
    var spaceBefore: Double = 0
    var spaceAfter: Double = 0
    var lineSpacing: Double = 0
    var lineRule: String = "auto"
    var fontName: String? = nil
    var fontSize: Double? = nil
    var bold: Bool = false
    var outlineLevel: Int = 0       // 1..9 标题大纲
    var keepWithNext: Bool = false
    var pageBreakBefore: Bool = false
    var background: RichColor? = nil
    var bottomBorder: Bool = false
    var bookmark: String? = nil      // w:bookmarkStart -> PDF 书签/锚点
    var listSymbol: String? = nil    // 简单项目符号

    var text: String { runs.map { $0.text }.joined() }
    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// 单条表格边框（对应 w:top / w:left / w:insideH 等）
struct DTableBorder {
    var on: Bool = false
    var width: Double = 0.5     // pt，Word sz 单位 1/8 pt
    var color: RichColor? = nil
}

/// 六向表格边框
struct DTableBorders {
    var top = DTableBorder()
    var left = DTableBorder()
    var bottom = DTableBorder()
    var right = DTableBorder()
    var insideH = DTableBorder()
    var insideV = DTableBorder()

    var anyOn: Bool {
        top.on || left.on || bottom.on || right.on || insideH.on || insideV.on
    }
}

/// 单元格内边距（twips -> pt）
struct DCellMargins {
    var top: Double = 0
    var left: Double = 5.4
    var bottom: Double = 0
    var right: Double = 5.4
}

/// 表格单元格
struct DTableCell {
    var paragraphs: [DParagraph] = []
    var width: Double? = nil          // tcW (pt)
    var gridSpan: Int = 1             // 横向合并网格列数
    var vMerge: String? = nil         // "restart" / "continue"（纵向合并）
    var background: RichColor? = nil
    var borders: DTableBorders? = nil // tcBorders 覆盖（仅四边）
    var margins: DCellMargins? = nil  // tcMar 覆盖
    var vAlign: String = "top"        // top / center / bottom
}

/// 表格行
struct DTableRow {
    var cells: [DTableCell] = []
    var gridBefore: Int = 0           // 行首跳过的网格列数
    var gridAfter: Int = 0            // 行尾跳过的网格列数
    var height: Double? = nil         // trHeight (pt)
    var heightRule: String = "atLeast" // atLeast / exact / auto
    var isHeader: Bool = false
}

/// 表格
struct DTable {
    var gridCols: [Double] = []       // tblGrid 各列宽 (pt)
    var rows: [DTableRow] = []
    var borders = DTableBorders()
    var cellMargins = DCellMargins()
    var indent: Double = 0            // tblInd (pt)
    var align: RichAlign = .left      // tblPr/jc
    var preferredWidth: Double? = nil // tblW (pt)
    var layoutFixed: Bool = true
}

/// 图片：inline 为流式，anchor 为绝对定位（相对页面/页边距）
struct DImage {
    var data: Data
    var width: Double? = nil
    var height: Double? = nil
    var anchored: Bool = false
    var x: Double? = nil
    var y: Double? = nil
    var relativeH: String = "column"
    var relativeV: String = "paragraph"
    var behindDoc: Bool = false
}

enum DBlock {
    case paragraph(DParagraph)
    case table(DTable)
    case image(DImage)
    case pageBreak
}

struct DHeaderFooterSet {
    var common: [DBlock] = []
    var even: [DBlock] = []
    var first: [DBlock] = []
}

/// 完整直转文档
struct DDirectDocument {
    var page = DPageSetup()
    var blocks: [DBlock] = []
    var styles: [String: DStyle] = [:]
    var hyperlinks: [String: String] = [:]  // rId -> 外部 URL
    var header = DHeaderFooterSet()
    var footer = DHeaderFooterSet()
    var docDefaults = DStyle()
}

// MARK: - 轻量 XML DOM（保留 localName 与属性，容忍命名空间前缀）

private final class XNode {
    let name: String
    var attrs: [String: String]
    var children: [XNode] = []
    var text: String = ""
    init(name: String, attrs: [String: String]) {
        self.name = name
        self.attrs = attrs
    }
    func first(_ path: String...) -> XNode? {
        var cur: XNode? = self
        for part in path {
            cur = cur?.children.first(where: { $0.name == part })
            if cur == nil { return nil }
        }
        return cur
    }
    func child(_ name: String) -> XNode? { children.first(where: { $0.name == name }) }
    func children(_ name: String) -> [XNode] { children.filter { $0.name == name } }
    func attr(_ name: String) -> String? { attrs[name] }
    func allText() -> String {
        if !children.isEmpty { return children.map { $0.allText() }.joined() }
        return text
    }
}

private final class XTreeBuilder: NSObject, XMLParserDelegate {
    let root = XNode(name: "#root", attrs: [:])
    private var stack: [XNode] = []

    override init() {
        stack = [root]
        super.init()
    }

    private func local(_ s: String) -> String {
        if let i = s.firstIndex(of: ":") { return String(s[s.index(after: i)...]) }
        return s
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        var clean: [String: String] = [:]
        for (k, v) in attributeDict { clean[local(k)] = v }
        let node = XNode(name: local(elementName), attrs: clean)
        stack.last?.children.append(node)
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        if !stack.isEmpty { stack.removeLast() }
    }
}

private func parseXML(_ data: Data) -> XNode? {
    let builder = XTreeBuilder()
    let parser = XMLParser(data: data)
    parser.delegate = builder
    _ = parser.parse()
    // 返回真实 XML 根元素（如 w:document / w:styles / Relationships），
    // 而非虚拟 #root 容器，调用方才能用 child("body") / children("style") 直接取子节点。
    return builder.root.children.first
}

// MARK: - DOCX 直转解析器

enum DOCXDirectParser {

    /// 从 DOCX 文件解析保真中间文档
    static func parse(file: URL) throws -> DDirectDocument {
        guard let archive = Archive(url: file, accessMode: .read) else {
            throw ConvertError.readFailed(file.lastPathComponent)
        }
        var entries: [String: Data] = [:]
        for entry in archive {
            var buf = Data()
            _ = try archive.extract(entry) { buf.append($0) }
            entries[entry.path] = buf
        }
        return parse(entries: entries)
    }

    /// 从解压后的路径字典解析（便于本地/单测复用）
    static func parse(entries: [String: Data]) -> DDirectDocument {
        var doc = DDirectDocument()

        // 1) 关系表：rId -> 目标路径 / URL
        var relPaths: [String: String] = [:]
        if let rels = entries["word/_rels/document.xml.rels"], let tree = parseXML(rels) {
            for r in tree.children("Relationship") {
                guard let id = r.attr("Id"), let target = r.attr("Target") else { continue }
                let type = r.attr("Type") ?? ""
                if type.hasSuffix("/hyperlink") {
                    doc.hyperlinks[id] = target
                } else {
                    relPaths[id] = resolveRelTarget(target)
                }
            }
        }

        // 2) 样式表 + 文档默认样式
        if let stylesData = entries["word/styles.xml"], let tree = parseXML(stylesData) {
            if let defaults = tree.child("docDefaults") {
                if let rpr = defaults.first("rPrDefault", "rPr") {
                    doc.docDefaults = parseRPr(rpr) ?? DStyle()
                }
                if let ppr = defaults.first("pPrDefault", "pPr") {
                    merge(into: &doc.docDefaults, ppr: ppr)
                }
            }
            for st in tree.children("style") {
                guard let sid = st.attr("styleId") else { continue }
                var style = DStyle()
                style.basedOn = st.first("basedOn")?.attr("val")
                if let rpr = st.child("rPr") { style = parseRPr(rpr) ?? style }
                if let ppr = st.child("pPr") { merge(into: &style, ppr: ppr) }
                doc.styles[sid] = style
            }
        }

        // 3) settings.xml：奇偶页不同
        if let settings = entries["word/settings.xml"], let tree = parseXML(settings) {
            doc.page.evenAndOddHeaders = tree.child("evenAndOddHeaders") != nil
        }

        // 4) 页眉页脚
        parseHeaderFooter(entries: entries, relPaths: relPaths, into: &doc.header, prefix: "header")
        parseHeaderFooter(entries: entries, relPaths: relPaths, into: &doc.footer, prefix: "footer")

        // 5) 主文档
        guard let docData = entries["word/document.xml"], let tree = parseXML(docData),
              let body = tree.child("body") else { return doc }

        // 读取 sectPr（页面设置）
        if let sect = body.child("sectPr") {
            doc.page = parsePageSetup(sect, base: doc.page)
        }

        var tableStyles: [String: XNode] = [:]
        if let stylesData = entries["word/styles.xml"], let tree = parseXML(stylesData) {
            for st in tree.children("style") where st.attr("type") == "table" {
                if let sid = st.attr("styleId") { tableStyles[sid] = st }
            }
        }
        let ctx = ParseContext(
            media: entries,
            relPaths: relPaths,
            styles: doc.styles,
            docDefaults: doc.docDefaults,
            hyperlinks: doc.hyperlinks,
            tableStyles: tableStyles
        )
        // 末尾的 sectPr 只是页面设置，不是分节符，避免多出空白页
        var bodyNodes = body.children
        if bodyNodes.last?.name == "sectPr" { bodyNodes.removeLast() }
        doc.blocks = parseBlocks(bodyNodes, ctx: ctx)
        return doc
    }

    // MARK: - 页面设置

    private static func parsePageSetup(_ sect: XNode, base: DPageSetup) -> DPageSetup {
        var p = base
        if let pgSz = sect.child("pgSz") {
            if let w = pgSz.attr("w").flatMap(Double.init), w > 0 { p.width = w / 20.0 }
            if let h = pgSz.attr("h").flatMap(Double.init), h > 0 { p.height = h / 20.0 }
            if pgSz.attr("orient") == "landscape" && p.width < p.height {
                swap(&p.width, &p.height)
            }
        }
        if let pgMar = sect.child("pgMar") {
            func tw(_ k: String, _ fallback: Double) -> Double {
                pgMar.attr(k).flatMap(Double.init).map { $0 / 20.0 } ?? fallback
            }
            p.marginTop = tw("top", p.marginTop)
            p.marginBottom = tw("bottom", p.marginBottom)
            p.marginLeft = tw("left", p.marginLeft)
            p.marginRight = tw("right", p.marginRight)
            p.headerDistance = tw("header", p.headerDistance)
            p.footerDistance = tw("footer", p.footerDistance)
        }
        if sect.child("titlePg") != nil { p.titlePage = true }
        // 合理性兜底
        if p.width < 200 || p.width > 2000 { p.width = 595.28 }
        if p.height < 200 || p.height > 2000 { p.height = 841.89 }
        return p
    }

    private static func resolveRelTarget(_ target: String) -> String {
        let t = target.replacingOccurrences(of: "\\", with: "/")
        if t.hasPrefix("/") { return String(t.dropFirst()) }
        return "word/" + t
    }

    // MARK: - 样式属性

    private static func parseRPr(_ rpr: XNode) -> DStyle? {
        var s = DStyle()
        var touched = false
        if let f = rpr.first("rFonts") {
            if let ascii = f.attr("ascii") ?? f.attr("hAnsi") ?? f.attr("eastAsia") {
                s.fontName = ascii; touched = true
            }
        }
        if let sz = rpr.child("sz")?.attr("val").flatMap(Double.init) {
            s.fontSize = sz / 2.0; touched = true
        }
        if let b = rpr.child("b") ?? rpr.child("bCs") {
            s.bold = b.attr("val").map { $0 != "0" && $0 != "false" } ?? true; touched = true
        }
        if let i = rpr.child("i") ?? rpr.child("iCs") {
            s.italic = i.attr("val").map { $0 != "0" && $0 != "false" } ?? true; touched = true
        }
        if let u = rpr.child("u") {
            s.underline = u.attr("val").map { $0 != "none" } ?? true; touched = true
        }
        if let hex = rpr.child("color")?.attr("val"), let c = RichColor(hex: hex) {
            s.color = c; touched = true
        }
        return touched ? s : nil
    }

    /// 把直接段落属性（pPr）覆盖到段落模型
    private static func applyPPr(to para: inout DParagraph, ppr: XNode) {
        var tmp = DStyle()
        merge(into: &tmp, ppr: ppr)
        if let v = tmp.align { para.align = v }
        if let v = tmp.indentLeft { para.indentLeft = v }
        if let v = tmp.firstLineIndent { para.firstLineIndent = v }
        if let v = tmp.spaceBefore { para.spaceBefore = v }
        if let v = tmp.spaceAfter { para.spaceAfter = v }
        if let v = tmp.lineSpacing { para.lineSpacing = v }
        if let v = tmp.lineRule { para.lineRule = v }
        if let v = tmp.outlineLevel { para.outlineLevel = v }
        if tmp.keepNext { para.keepWithNext = true }
        if tmp.pageBreakBefore { para.pageBreakBefore = true }
    }

    private static func merge(into s: inout DStyle, ppr: XNode) {
        if let jc = ppr.child("jc")?.attr("val") {
            switch jc {
            case "center": s.align = .center
            case "right", "end": s.align = .right
            case "both", "justify", "distribute": s.align = .justify
            default: s.align = .left
            }
        }
        if let ind = ppr.child("ind") {
            s.indentLeft = ind.attr("left").flatMap(Double.init).map { $0 / 20.0 }
            if let fl = ind.attr("firstLine") {
                s.firstLineIndent = Double(fl).map { $0 / 20.0 }
            } else if let hang = ind.attr("hanging") {
                s.firstLineIndent = Double(hang).map { -$0 / 20.0 }
            }
        }
        if let sp = ppr.child("spacing") {
            s.spaceBefore = sp.attr("before").flatMap(Double.init).map { $0 / 20.0 }
            s.spaceAfter = sp.attr("after").flatMap(Double.init).map { $0 / 20.0 }
            s.lineRule = sp.attr("lineRule")
            if let line = sp.attr("line").flatMap(Double.init) {
                s.lineSpacing = s.lineRule == "exact" || s.lineRule == "atLeast"
                    ? line / 20.0 : line / 240.0
            }
        }
        if let ol = ppr.child("outlineLvl")?.attr("val").flatMap(Int.init), ol >= 0, ol <= 8 {
            s.outlineLevel = ol + 1
        }
        if ppr.child("keepNext") != nil { s.keepNext = true }
        if ppr.child("pageBreakBefore") != nil { s.pageBreakBefore = true }
    }

    /// 解析样式链（basedOn 继承，防止循环）
    private static func resolveStyle(_ id: String?, styles: [String: DStyle], defaults: DStyle) -> DStyle {
        var result = defaults
        var chain: [DStyle] = []
        var seen = Set<String>()
        var cur = id
        while let sid = cur, !seen.contains(sid), let st = styles[sid] {
            seen.insert(sid)
            chain.append(st)
            cur = st.basedOn
        }
        for st in chain.reversed() {
            if let v = st.fontName { result.fontName = v }
            if let v = st.fontSize { result.fontSize = v }
            if let v = st.bold { result.bold = v }
            if let v = st.italic { result.italic = v }
            if let v = st.underline { result.underline = v }
            if let v = st.color { result.color = v }
            if let v = st.align { result.align = v }
            if let v = st.indentLeft { result.indentLeft = v }
            if let v = st.firstLineIndent { result.firstLineIndent = v }
            if let v = st.spaceBefore { result.spaceBefore = v }
            if let v = st.spaceAfter { result.spaceAfter = v }
            if let v = st.lineSpacing { result.lineSpacing = v }
            if let v = st.lineRule { result.lineRule = v }
            if let v = st.outlineLevel { result.outlineLevel = v }
            if st.keepNext { result.keepNext = true }
            if st.pageBreakBefore { result.pageBreakBefore = true }
        }
        return result
    }

    private static func headingLevel(from styleID: String?) -> Int {
        guard let raw = styleID?.lowercased() else { return 0 }
        if raw.contains("heading") || raw.contains("标题") {
            var digits = ""
            for ch in raw where ch.isNumber { digits.append(ch) }
            return Int(digits).flatMap { (1...9).contains($0) ? $0 : nil } ?? 1
        }
        return 0
    }

    // MARK: - 页眉页脚

    private static func parseHeaderFooter(entries: [String: Data], relPaths: [String: String],
                                          into target: inout DHeaderFooterSet, prefix: String) {
        // 从 document.xml.rels 中找出所有 header/footer 关系（含 type 判定 default/even/first）
        // 这里简单扫描所有 word/(header|footer)\d+\.xml
        let keys = entries.keys.filter {
            $0.hasPrefix("word/\(prefix)") && $0.hasSuffix(".xml")
                && !$0.contains("_rels")
        }.sorted()
        // 通过 sectPr 的 reference 决定哪些是 default / even / first；缺省时全部作为 common
        var defaultPath: String? = nil
        var evenPath: String? = nil
        var firstPath: String? = nil
        if let docData = entries["word/document.xml"], let tree = parseXML(docData),
           let sect = tree.first("body", "sectPr") {
            let tag = "\(prefix)Reference"
            for ref in sect.children(tag) {
                let type = ref.attr("type") ?? "default"
                if let rid = ref.attr("id").flatMap({ relPaths[$0] }) {
                    if type == "even" { evenPath = rid }
                    else if type == "first" { firstPath = rid }
                    else { defaultPath = rid }
                }
            }
        }
        let ctx = ParseContext(media: entries, relPaths: relPaths, styles: [:],
                               docDefaults: DStyle(), hyperlinks: [:], tableStyles: [:])
        for key in keys {
            guard let tree = entries[key].flatMap(parseXML) else { continue }
            // 页眉/页脚 XML 的文档根就是 w:hdr / w:ftr 本身
            let body = (tree.name == "hdr" || tree.name == "ftr")
                ? tree : (tree.child("hdr") ?? tree.child("ftr"))
            guard let body = body else { continue }
            let blocks = parseBlocks(body.children, ctx: ctx)
            if key == evenPath { target.even = blocks }
            else if key == firstPath { target.first = blocks }
            else if defaultPath == nil || key == defaultPath { target.common = blocks }
        }
    }

    // MARK: - 块解析

    private struct ParseContext {
        let media: [String: Data]
        let relPaths: [String: String]
        let styles: [String: DStyle]
        let docDefaults: DStyle
        let hyperlinks: [String: String]
        let tableStyles: [String: XNode]
    }

    private static func parseBlocks(_ nodes: [XNode], ctx: ParseContext) -> [DBlock] {
        var out: [DBlock] = []
        for node in nodes {
            switch node.name {
            case "p":
                parseParagraph(node, ctx: ctx, into: &out)
            case "tbl":
                if let table = parseTable(node, ctx: ctx) { out.append(.table(table)) }
            case "sectPr":
                // 分节符视作分页（页面尺寸变化在当前版本不细分多节）
                out.append(.pageBreak)
            default:
                break
            }
        }
        return out
    }

    private static func parseParagraph(_ p: XNode, ctx: ParseContext, into out: inout [DBlock]) {
        var para = DParagraph()
        let ppr = p.child("pPr")
        let styleID = ppr?.child("pStyle")?.attr("val")
        para.styleID = styleID
        let st = resolveStyle(styleID, styles: ctx.styles, defaults: ctx.docDefaults)
        para.align = st.align ?? .left
        para.indentLeft = st.indentLeft ?? 0
        para.firstLineIndent = st.firstLineIndent ?? 0
        para.spaceBefore = st.spaceBefore ?? 0
        para.spaceAfter = st.spaceAfter ?? 0
        para.lineSpacing = st.lineSpacing ?? 0
        para.lineRule = st.lineRule ?? "auto"
        para.fontName = st.fontName
        para.fontSize = st.fontSize
        para.bold = st.bold ?? false
        para.outlineLevel = st.outlineLevel ?? headingLevel(from: styleID)
        para.keepWithNext = st.keepNext
        para.pageBreakBefore = st.pageBreakBefore

        if let ppr = ppr {
            if let shd = ppr.child("shd")?.attr("fill"), let c = RichColor(hex: shd) {
                para.background = c
            }
            if ppr.child("pBdr")?.child("bottom") != nil { para.bottomBorder = true }
            if ppr.child("numPr") != nil && para.listSymbol == nil { para.listSymbol = "• " }
            if ppr.child("pageBreakBefore") != nil { para.pageBreakBefore = true }
            applyPPr(to: &para, ppr: ppr)
            if let ol = ppr.child("outlineLvl")?.attr("val").flatMap(Int.init) {
                para.outlineLevel = max(1, min(9, ol + 1))
            }
        }

        // 行内遍历（run / hyperlink / bookmark / fldSimple / fldChar 域）
        var fieldStack: [FieldState] = []
        for child in p.children {
            switch child.name {
            case "r":
                appendRun(child, para: &para, fieldStack: &fieldStack, ctx: ctx, into: &out)
            case "hyperlink":
                let anchor = child.attr("anchor")
                let rid = child.attr("id")
                let url = rid.flatMap { ctx.hyperlinks[$0] }
                for r in child.children("r") {
                    appendRun(r, para: &para, fieldStack: &fieldStack,
                              linkAnchor: anchor, linkURL: url, ctx: ctx, into: &out)
                }
            case "bookmarkStart":
                if let name = child.attr("name"), !name.isEmpty, para.bookmark == nil {
                    para.bookmark = name
                }
            case "fldSimple":
                let instr = child.attr("instr") ?? ""
                let value = child.allText()
                let field = interpretField(instr)
                if field == .pageRef {
                    para.runs.append(DRun(text: value.isEmpty ? "1" : value,
                                          pageRefBookmark: fieldTarget(instr)))
                } else if !value.isEmpty {
                    para.runs.append(DRun(text: value))
                }
            default:
                break
            }
        }

        if para.pageBreakBefore { out.append(.pageBreak) }
        if !para.isEmpty { out.append(.paragraph(para)) }
    }

    private struct FieldState {
        var instr: String = ""
        var inInstruction: Bool = false
        var separateSeen: Bool = false
    }

    private enum FieldKind { case pageRef, other }

    private static func interpretField(_ instr: String) -> FieldKind {
        let s = instr.uppercased()
        return s.contains("PAGEREF") ? .pageRef : .other
    }

    private static func fieldTarget(_ instr: String) -> String? {
        let parts = instr.components(separatedBy: .whitespaces)
        guard let idx = parts.firstIndex(where: { $0.uppercased().contains("PAGEREF") }),
              idx + 1 < parts.count else { return nil }
        return parts[idx + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func appendRun(_ r: XNode, para: inout DParagraph,
                                  fieldStack: inout [FieldState],
                                  linkAnchor: String? = nil, linkURL: String? = nil,
                                  ctx: ParseContext, into out: inout [DBlock]) {
        let rpr = r.child("rPr")
        let rStyle = rpr?.child("rStyle")?.attr("val")
        let st = resolveStyle(rStyle, styles: ctx.styles, defaults: ctx.docDefaults)
        var run = DRun()
        run.fontName = rpr?.first("rFonts")?.attr("ascii") ?? rpr?.first("rFonts")?.attr("hAnsi")
            ?? rpr?.first("rFonts")?.attr("eastAsia") ?? para.fontName ?? st.fontName
        run.fontSize = rpr?.child("sz")?.attr("val").flatMap(Double.init).map { $0 / 2.0 }
            ?? para.fontSize ?? st.fontSize
        let boldAttr = rpr?.child("b")?.attr("val")
        let boldOn = rpr?.child("b") != nil && boldAttr != "0" && boldAttr != "false"
        run.bold = boldOn || (st.bold ?? false) || para.bold
        let italicAttr = rpr?.child("i")?.attr("val")
        run.italic = (rpr?.child("i") != nil && italicAttr != "0" && italicAttr != "false")
            || (st.italic ?? false)
        if let u = rpr?.child("u") {
            run.underline = u.attr("val").map { $0 != "none" } ?? true
        } else {
            run.underline = st.underline ?? false
        }
        if let hex = rpr?.child("color")?.attr("val"), let c = RichColor(hex: hex) {
            run.color = c
        } else {
            run.color = st.color
        }
        if rpr?.child("vertAlign")?.attr("val") == "superscript" { run.isSuperscript = true }
        if rpr?.child("vertAlign")?.attr("val") == "subscript" { run.isSubscript = true }
        run.linkAnchor = linkAnchor
        run.linkURL = linkURL

        for node in r.children {
            switch node.name {
            case "t":
                let s = node.text
                if var top = fieldStack.last, top.inInstruction {
                    top.instr += s
                    fieldStack[fieldStack.count - 1] = top
                } else if var top = fieldStack.last, top.separateSeen, interpretField(top.instr) == .pageRef {
                    // PAGEREF 显示结果：用真实页码替换占位页码
                    para.runs.append(DRun(text: s, pageRefBookmark: fieldTarget(top.instr)))
                } else {
                    run.text += s
                }
            case "tab":
                run.text += "\t"
            case "br":
                if node.attr("type") == "page" {
                    if !run.text.isEmpty { para.runs.append(run); run = DRun() }
                    if !para.isEmpty { out.append(.paragraph(para)); para = DParagraph() }
                    out.append(.pageBreak)
                } else {
                    run.text += "\n"
                }
            case "fldChar":
                let type = node.attr("fldCharType") ?? ""
                if type == "begin" {
                    fieldStack.append(FieldState())
                } else if type == "separate" {
                    if !fieldStack.isEmpty {
                        fieldStack[fieldStack.count - 1].separateSeen = true
                        fieldStack[fieldStack.count - 1].inInstruction = false
                    }
                } else if type == "end" {
                    if !fieldStack.isEmpty { fieldStack.removeLast() }
                }
            case "instrText":
                if !fieldStack.isEmpty {
                    fieldStack[fieldStack.count - 1].inInstruction = true
                    fieldStack[fieldStack.count - 1].instr += node.text
                }
            case "drawing", "pict":
                for img in parseImages(node, ctx: ctx) { out.append(.image(img)) }
            default:
                break
            }
        }
        if !run.text.isEmpty { para.runs.append(run) }
    }

    // MARK: - 图片（inline + anchor 绝对定位）

    private static func parseImages(_ node: XNode, ctx: ParseContext) -> [DImage] {
        var result: [DImage] = []
        for blip in findNodes(node, named: "blip") {
            guard let rid = blip.attr("embed"), let path = ctx.relPaths[rid],
                  let data = ctx.media[path], let image = UIImage(data: data) else { continue }
            var img = DImage(data: data)
            let extent = findNodes(node, named: "extent").first
            if let cx = extent?.attr("cx").flatMap(Double.init),
               let cy = extent?.attr("cy").flatMap(Double.init), cx > 0, cy > 0 {
                img.width = cx / 12700.0
                img.height = cy / 12700.0
            } else {
                img.width = Double(image.size.width)
                img.height = Double(image.size.height)
            }
            if let anchor = findNodes(node, named: "anchor").first {
                img.anchored = true
                img.behindDoc = anchor.attr("behindDoc") == "1"
                if let posH = anchor.child("positionH") {
                    img.relativeH = posH.attr("relativeFrom") ?? "column"
                    if let offStr = posH.child("posOffset")?.text, let off = Double(offStr) {
                        img.x = off / 12700.0
                    }
                }
                if let posV = anchor.child("positionV") {
                    img.relativeV = posV.attr("relativeFrom") ?? "paragraph"
                    if let offStr = posV.child("posOffset")?.text, let off = Double(offStr) {
                        img.y = off / 12700.0
                    }
                }
            }
            result.append(img)
        }
        // VML 图片（w:pict / v:imagedata）
        if result.isEmpty {
            for imagedata in findNodes(node, named: "imagedata") {
                guard let rid = imagedata.attr("id") ?? imagedata.attr("relid"),
                      let path = ctx.relPaths[rid],
                      let data = ctx.media[path], UIImage(data: data) != nil else { continue }
                result.append(DImage(data: data))
            }
        }
        return result
    }

    private static func findNodes(_ node: XNode, named target: String) -> [XNode] {
        var out: [XNode] = []
        if node.name == target { out.append(node) }
        for c in node.children { out.append(contentsOf: findNodes(c, named: target)) }
        return out
    }

    // MARK: - 表格

    // MARK: - 表格（网格列宽 / gridSpan / vMerge / 边框 / 单元格边距）

    private static func twips(_ s: String?) -> Double? {
        s.flatMap(Double.init).map { $0 / 20.0 }
    }

    private static func parseBorder(_ node: XNode?) -> DTableBorder {
        guard let node = node else { return DTableBorder() }
        let val = node.attr("val") ?? "single"
        if val == "nil" || val == "none" { return DTableBorder() }
        let sz = node.attr("sz").flatMap(Double.init) ?? 4
        return DTableBorder(
            on: true,
            width: max(0.25, min(6, sz / 8.0)),
            color: node.attr("color").flatMap { RichColor(hex: $0) }
        )
    }

    private static func parseBorders(_ node: XNode?) -> DTableBorders {
        guard let node = node else { return DTableBorders() }
        var b = DTableBorders()
        b.top = parseBorder(node.child("top"))
        b.left = parseBorder(node.child("left"))
        b.bottom = parseBorder(node.child("bottom"))
        b.right = parseBorder(node.child("right"))
        b.insideH = parseBorder(node.child("insideH"))
        b.insideV = parseBorder(node.child("insideV"))
        return b
    }

    private static func parseCellMargins(_ node: XNode?) -> DCellMargins? {
        guard let node = node else { return nil }
        var m = DCellMargins()
        var touched = false
        if let v = twips(node.child("top")?.attr("w")) { m.top = v; touched = true }
        if let v = twips(node.child("left")?.attr("w")) { m.left = v; touched = true }
        if let v = twips(node.child("bottom")?.attr("w")) { m.bottom = v; touched = true }
        if let v = twips(node.child("right")?.attr("w")) { m.right = v; touched = true }
        return touched ? m : nil
    }

    private static func parseTable(_ tbl: XNode, ctx: ParseContext) -> DTable? {
        var table = DTable()
        let tblPr = tbl.child("tblPr")

        // 表格级属性
        if let pr = tblPr {
            if let w = twips(pr.child("tblW")?.attr("w")), w > 0 { table.preferredWidth = w }
            if let ind = twips(pr.child("tblInd")?.attr("w")) { table.indent = ind }
            if let jc = pr.child("jc")?.attr("val") {
                switch jc {
                case "center": table.align = .center
                case "right", "end": table.align = .right
                default: table.align = .left
                }
            }
            if pr.child("tblLayout")?.attr("type") == "autofit" { table.layoutFixed = false }
            table.borders = parseBorders(pr.child("tblBorders"))
            if let m = parseCellMargins(pr.child("tblCellMar")) { table.cellMargins = m }
            // 若表格未显式定义边框，尝试从 tblStyle 引用的样式表继承
            if !table.borders.anyOn, let styleID = pr.child("tblStyle")?.attr("val"),
               let styleNode = ctx.tableStyles[styleID],
               let stylePr = styleNode.child("tblPr") {
                let inherited = parseBorders(stylePr.child("tblBorders"))
                if inherited.anyOn { table.borders = inherited }
                if let m = parseCellMargins(stylePr.child("tblCellMar")) { table.cellMargins = m }
            }
        }

        // 网格列宽（tblGrid）
        for gc in tbl.first("tblGrid")?.children("gridCol") ?? [] {
            table.gridCols.append(twips(gc.attr("w")) ?? 0)
        }

        // 行
        for tr in tbl.children("tr") {
            var row = DTableRow()
            if let trPr = tr.child("trPr") {
                row.gridBefore = trPr.child("gridBefore")?.attr("val").flatMap(Int.init) ?? 0
                row.gridAfter = trPr.child("gridAfter")?.attr("val").flatMap(Int.init) ?? 0
                row.height = twips(trPr.child("trHeight")?.attr("val"))
                row.heightRule = trPr.child("trHeight")?.attr("hRule") ?? "atLeast"
                row.isHeader = trPr.child("tblHeader") != nil
            }
            for tc in tr.children("tc") {
                var cell = DTableCell()
                let tcPr = tc.child("tcPr")
                if let pr = tcPr {
                    if let shd = pr.child("shd")?.attr("fill"), let c = RichColor(hex: shd) {
                        // "auto" / 透明底色不绘制
                        if shd.lowercased() != "auto" { cell.background = c }
                    }
                    cell.width = twips(pr.child("tcW")?.attr("w"))
                    cell.gridSpan = max(1, pr.child("gridSpan")?.attr("val").flatMap(Int.init) ?? 1)
                    if let vm = pr.child("vMerge") {
                        cell.vMerge = vm.attr("val") ?? "continue"
                    }
                    cell.vAlign = pr.child("vAlign")?.attr("val") ?? "top"
                    let cellBorders = parseBorders(pr.child("tcBorders"))
                    if cellBorders.anyOn { cell.borders = cellBorders }
                    cell.margins = parseCellMargins(pr.child("tcMar"))
                }
                var cellBlocks: [DBlock] = []
                for child in tc.children where child.name == "p" {
                    parseParagraph(child, ctx: ctx, into: &cellBlocks)
                }
                cell.paragraphs = cellBlocks.compactMap {
                    if case .paragraph(let p) = $0 { return p }
                    return nil
                }
                row.cells.append(cell)
            }
            if !row.cells.isEmpty { table.rows.append(row) }
        }
        return table.rows.isEmpty ? nil : table
    }
}
