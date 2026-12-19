import Foundation
import CoreFoundation

/// HTML -> RichDocument 容错解析器。
/// 不依赖 XMLParser：真实 HTML 常有 <br>、&nbsp;、未闭合标签、属性无引号等，XMLParser 会直接失败。
/// 采用手写扫描器构建轻量 DOM，再遍历生成富文本中间表示。全程离线。
enum HTMLRichParser {

    // MARK: - 轻量 DOM（引用类型，便于栈式构建）

    private final class DomNode {
        enum Kind {
            case element(String, [String: String])
            case text(String)
        }
        var kind: Kind
        var children: [DomNode] = []
        init(_ kind: Kind) { self.kind = kind }
    }

    // MARK: - 行内样式

    private struct InlineStyle {
        var bold = false
        var italic = false
        var underline = false
        var fontSize: Double? = nil
        var color: RichColor? = nil
    }

    // MARK: - 对外入口

    /// 富文本解析（供转 PDF）
    static func parse(data: Data, baseURL: URL? = nil) -> RichDocument {
        let html = decodeToString(data)

        // 【数据驱动页面】正文由 JS 渲染（<main id=content></main> 为空、内容在 script 的 JSON）。
        // 先尝试 JS 数据解析：若脚本里存在含中文的大型数据数组，优先用它——静态 DOM 只会拿到导航壳。
        if let jsDoc = JSDataHTMLParser.parse(html: html), !jsDoc.isEmpty {
            return jsDoc
        }

        // 复用微信文章转换里验证过的清洗能力：中和隐藏样式/nowrap/绝对定位等，
        // 解决 HTML 转 PDF 的文字超界与显示不全。
        let sanitized = HTMLSanitizer.sanitize(html)
        let roots = tokenize(sanitized)
        var ctx = Context(baseURL: baseURL)
        render(nodes: roots, style: InlineStyle(), ctx: &ctx)
        ctx.flushParagraph()
        return ctx.doc
    }

    /// 扁平内容解析（供 TXT/MD/CSV/DOCX/XLSX/PPTX）
    static func parseContent(data: Data, baseURL: URL? = nil) -> DocumentContent {
        let rich = parse(data: data, baseURL: baseURL)
        var content = DocumentContent()
        for block in rich.blocks {
            switch block {
            case .paragraph(let p):
                content.paragraphs.append(p.text)
            case .table(let t):
                var table: [[String]] = []
                for row in t.rows {
                    table.append(row.map { $0.paragraphs.map { $0.text }.joined(separator: " ") })
                }
                content.tables.append(table)
            case .image, .pageBreak:
                break
            }
        }
        return content
    }

    // MARK: - 解码（UTF-8 / GBK-GB18030）

    private static func decodeToString(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8), !utf8.isEmpty {
            return utf8
        }
        // kCFStringEncodingGB_18030_2000 = 0x63；符号常量在 iOS SDK 不可用，用数值构造（同 DOCConverter）
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x63)))
        if let gbk = String(data: data, encoding: gbEncoding) {
            return gbk
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - 字符实体

    private static func decodeOne(_ ent: String) -> String? {
        switch ent {
        case "nbsp": return "\u{00A0}"
        case "amp":  return "&"
        case "lt":   return "<"
        case "gt":   return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "mdash": return "—"
        case "ndash": return "–"
        case "hellip": return "…"
        case "middot": return "·"
        default: break
        }
        if ent.hasPrefix("#x") || ent.hasPrefix("#X") {
            let hex = String(ent.dropFirst(2))
            if let v = UInt32(hex, radix: 16), let sc = Unicode.Scalar(v) {
                return String(Character(sc))
            }
        } else if ent.hasPrefix("#"), let v = UInt32(String(ent.dropFirst())) {
            if let sc = Unicode.Scalar(v) { return String(Character(sc)) }
        }
        return nil
    }

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].firstIndex(of: ";") {
                let ent = String(s[s.index(after: i)..<semi])
                if let decoded = decodeOne(ent) {
                    out.append(decoded)
                    i = s.index(after: semi)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

    // MARK: - 词法扫描 -> DOM

    private static let voidTags: Set<String> = [
        "br", "hr", "img", "meta", "link", "input", "area", "base", "col", "embed", "source", "track", "wbr"
    ]
    private static let skipContentTags: Set<String> = ["script", "style", "noscript"]

    private static func tokenize(_ html: String) -> [DomNode] {
        var roots: [DomNode] = []
        var stack: [DomNode] = []
        var skipTags: [String] = []
        var pos = html.startIndex

        func attach(_ node: DomNode) {
            if let parent = stack.last { parent.children.append(node) }
            else { roots.append(node) }
        }

        while pos < html.endIndex {
            let textEnd = html[pos...].firstIndex(of: "<") ?? html.endIndex
            if textEnd > pos {
                let raw = String(html[pos..<textEnd])
                if skipTags.isEmpty {
                    let decoded = decodeEntities(raw)
                    if !decoded.isEmpty { attach(DomNode(.text(decoded))) }
                }
                pos = textEnd
            }
            guard pos < html.endIndex else { break }

            if html[pos...].hasPrefix("<!--") {
                if let e = html[pos...].range(of: "-->") { pos = e.upperBound }
                else { pos = html.endIndex }
                continue
            }
            if html[pos...].hasPrefix("<!") || html[pos...].hasPrefix("<?") {
                if let gt = html[pos...].firstIndex(of: ">") { pos = html.index(after: gt) }
                else { pos = html.endIndex }
                continue
            }

            let gt = html[pos...].firstIndex(of: ">") ?? html.endIndex
            let inner = String(html[html.index(after: pos)..<gt])
            pos = gt < html.endIndex ? html.index(after: gt) : html.endIndex

            let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("/") {
                let name = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: .whitespaces).first?.lowercased() ?? ""
                if let sk = skipTags.last, sk == name { skipTags.removeLast() }
                if let matchIdx = stack.lastIndex(where: { node in
                    if case .element(let t, _) = node.kind { return t == name }
                    return false
                }) {
                    stack.removeSubrange(matchIdx..<stack.count)
                }
                continue
            }

            let name = (trimmed.components(separatedBy: .whitespaces).first ?? "").lowercased()
            if name.isEmpty { continue }
            if skipContentTags.contains(name) {
                if !voidTags.contains(name) { skipTags.append(name) }
                continue
            }
            // 关闭标签时若栈顶未闭合，自动弹出到可容纳的位置（容错未闭合标签）
            let attrs = parseAttrs(inner)
            let node = DomNode(.element(name, attrs))
            attach(node)
            if !voidTags.contains(name) { stack.append(node) }
        }
        return roots
    }

    private static func parseAttrs(_ s: String) -> [String: String] {
        var attrs: [String: String] = [:]
        var i = s.startIndex
        while i < s.endIndex {
            while i < s.endIndex && s[i].isWhitespace { i = s.index(after: i) }
            guard i < s.endIndex else { break }
            let keyStart = i
            while i < s.endIndex && (s[i].isLetter || s[i].isNumber || s[i] == "-" || s[i] == "_" || s[i] == ":") {
                i = s.index(after: i)
            }
            if i == keyStart { i = s.index(after: i); continue }
            let key = String(s[keyStart..<i]).lowercased()
            while i < s.endIndex && s[i].isWhitespace { i = s.index(after: i) }
            var val = ""
            if i < s.endIndex && s[i] == "=" {
                i = s.index(after: i)
                while i < s.endIndex && s[i].isWhitespace { i = s.index(after: i) }
                if i < s.endIndex && (s[i] == "\"" || s[i] == "'") {
                    let q = s[i]
                    i = s.index(after: i)
                    let vstart = i
                    while i < s.endIndex && s[i] != q { i = s.index(after: i) }
                    val = String(s[vstart..<i])
                    if i < s.endIndex { i = s.index(after: i) }
                } else {
                    let vstart = i
                    while i < s.endIndex && !s[i].isWhitespace { i = s.index(after: i) }
                    val = String(s[vstart..<i])
                }
            }
            attrs[key] = val
        }
        return attrs
    }

    // MARK: - 渲染上下文

    private struct Context {
        var doc = RichDocument()
        var current = RichParagraph("")
        var listDepth = 0
        var baseURL: URL?

        mutating func flushParagraph() {
            if !current.isEmpty { doc.blocks.append(.paragraph(current)) }
            current = RichParagraph("")
        }

        mutating func addRun(_ text: String, style: InlineStyle) {
            guard !text.isEmpty else { return }
            var run = StyledRun(text)
            run.bold = style.bold
            run.italic = style.italic
            run.underline = style.underline
            run.fontSize = style.fontSize
            run.color = style.color
            current.runs.append(run)
        }
    }

    // MARK: - 样式合并

    private static func applyStyle(_ base: InlineStyle, tag: String, attrs: [String: String], css: [String: String]) -> InlineStyle {
        var s = base
        switch tag {
        case "b", "strong": s.bold = true
        case "i", "em", "cite", "var": s.italic = true
        case "u", "ins": s.underline = true
        case "small", "sub", "sup", "code", "kbd", "samp":
            if s.fontSize == nil { s.fontSize = 10 }
        default: break
        }
        if tag == "font" {
            if let c = attrs["color"], let color = colorFrom(c) { s.color = color }
            if let sz = attrs["size"], let v = Double(sz), v > 0 {
                s.fontSize = min(24, max(8, 8 + (v - 1) * 2.5))
            }
        }
        if let c = css["color"], let color = colorFrom(c) { s.color = color }
        if let fs = css["font-size"], let v = fontSizeFrom(fs) { s.fontSize = v }
        if let fw = css["font-weight"], fw == "bold" || fw == "bolder" || (Int(fw) ?? 0) >= 600 { s.bold = true }
        if let fst = css["font-style"], fst == "italic" || fst == "oblique" { s.italic = true }
        if let td = css["text-decoration"], td.contains("underline") { s.underline = true }
        return s
    }

    private static func colorFrom(_ raw: String) -> RichColor? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let c = RichColor(hex: v) { return c }
        switch v {
        case "red": return .red
        case "black": return .black
        case "blue": return RichColor(rgba: 0x0000FFFF)
        case "green": return RichColor(rgba: 0x008000FF)
        case "gray", "grey": return RichColor(rgba: 0x808080FF)
        case "white": return RichColor(rgba: 0xFFFFFFFF)
        default: return nil
        }
    }

    /// 从 "16px" / "12pt" / "16" 提取磅值
    private static func fontSizeFrom(_ raw: String) -> Double? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let num = v.components(separatedBy: CharacterSet.letters).first ?? ""
        guard var value = Double(num), value > 0 else { return nil }
        if v.hasSuffix("px") { value = value * 0.75 }
        return min(72, max(5, value))
    }

    private static func parseCSS(_ raw: String?) -> [String: String] {
        guard let raw = raw else { return [:] }
        var out: [String: String] = [:]
        for decl in raw.components(separatedBy: ";") {
            let kv = decl.components(separatedBy: ":")
            if kv.count >= 2 {
                let k = kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let v = kv.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !k.isEmpty { out[k] = v }
            }
        }
        return out
    }

    // MARK: - 块级标签判定

    private static let headingTags: [String: Int] = ["h1": 1, "h2": 2, "h3": 3, "h4": 4, "h5": 5, "h6": 6]
    private static let blockTags: Set<String> = [
        "p", "div", "section", "article", "header", "footer", "main", "nav", "aside",
        "blockquote", "pre", "address", "figure", "figcaption", "form", "fieldset", "center"
    ]

    private static func isBlock(_ tag: String) -> Bool {
        headingTags[tag] != nil || blockTags.contains(tag)
    }

    private static func alignFrom(_ raw: String?) -> RichAlign? {
        guard let v = raw?.lowercased() else { return nil }
        switch v {
        case "center": return .center
        case "right", "end": return .right
        case "justify": return .justify
        case "left", "start": return .left
        default: return nil
        }
    }

    private static func indentFrom(_ css: [String: String]) -> Double? {
        for key in ["margin-left", "padding-left"] {
            if let v = css[key], let pt = fontSizeFrom(v) { return pt }
        }
        return nil
    }

    // MARK: - DOM 遍历渲染

    private static func render(nodes: [DomNode], style: InlineStyle, ctx: inout Context) {
        for node in nodes {
            switch node.kind {
            case .text(let t):
                ctx.addRun(t, style: style)

            case .element(let tag, let attrs):
                let css = parseCSS(attrs["style"])

                if isBlock(tag) {
                    ctx.flushParagraph()
                    if let level = headingTags[tag] { ctx.current.headingLevel = level }
                    if let align = alignFrom(css["text-align"] ?? attrs["align"]) { ctx.current.align = align }
                    // 缩进钳制：网页里常见的超大 padding/margin-left 会把正文推出页面造成"文字超界"。
                    // 限制在合理磅值内（正文宽约 480pt），保证折行有足够可用宽度。
                    if let ind = indentFrom(css) { ctx.current.indentLeft = min(max(0, ind), 72) }
                    if let ti = fontSizeFrom(css["text-indent"] ?? "") { ctx.current.firstLineIndent = min(max(-72, ti), 72) }
                    // 关键修复：把块级标签自身的行内样式（font-size/color/粗斜体）向下传给 children。
                    // 原先只传父 style，导致 <p style="font-size:28px;color:red"> 的样式丢失、字号异常。
                    let childStyle = applyStyle(style, tag: tag, attrs: attrs, css: css)
                    render(nodes: node.children, style: childStyle, ctx: &ctx)
                    ctx.flushParagraph()
                    continue
                }

                switch tag {
                case "br":
                    ctx.addRun("\n", style: style)

                case "hr":
                    ctx.flushParagraph()
                    var line = RichParagraph("─")
                    line.align = .center
                    ctx.doc.blocks.append(.paragraph(line))

                case "ul", "ol":
                    ctx.listDepth += 1
                    render(nodes: node.children, style: style, ctx: &ctx)
                    ctx.listDepth = max(0, ctx.listDepth - 1)

                case "li":
                    ctx.flushParagraph()
                    ctx.current.indentLeft = Double(max(1, ctx.listDepth)) * 18
                    ctx.current.firstLineIndent = -12
                    ctx.addRun("• ", style: style)
                    render(nodes: node.children, style: style, ctx: &ctx)
                    ctx.flushParagraph()

                case "table":
                    ctx.flushParagraph()
                    let table = renderTable(node, style: style, ctx: &ctx)
                    if !table.rows.isEmpty { ctx.doc.blocks.append(.table(table)) }

                case "img":
                    if let image = loadImage(attrs: attrs, css: css, baseURL: ctx.baseURL) {
                        ctx.flushParagraph()
                        var richImg = RichImage(data: image.data)
                        richImg.width = image.width
                        richImg.height = image.height
                        ctx.doc.blocks.append(.image(richImg))
                    }

                case "title", "head", "script", "style", "meta", "link":
                    break

                default:
                    let next = applyStyle(style, tag: tag, attrs: attrs, css: css)
                    render(nodes: node.children, style: next, ctx: &ctx)
                }
            }
        }
    }

    // MARK: - 表格

    private static func renderTable(_ node: DomNode, style: InlineStyle, ctx: inout Context) -> RichTable {
        var table = RichTable()
        guard case .element(_, let attrs) = node.kind else { return table }
        let css = parseCSS(attrs["style"])
        table.hasBorders = !(css["border"] == "none")
        for rowNode in node.children {
            guard case .element(let t, _) = rowNode.kind, t == "tr" else { continue }
            var row: [RichCell] = []
            for cellNode in rowNode.children {
                guard case .element(let ct, _) = cellNode.kind else { continue }
                guard ct == "td" || ct == "th" else { continue }
                var cellCtx = Context(baseURL: ctx.baseURL)
                render(nodes: cellNode.children, style: style, ctx: &cellCtx)
                cellCtx.flushParagraph()
                var cell = RichCell()
                cell.paragraphs = cellCtx.doc.blocks.compactMap {
                    if case .paragraph(let p) = $0 { return p }
                    return nil
                }
                if cell.paragraphs.isEmpty { cell.paragraphs = [RichParagraph("")] }
                cell.isHeader = (ct == "th")
                row.append(cell)
            }
            if !row.isEmpty { table.rows.append(row) }
        }
        return table
    }

    // MARK: - 图片加载

    private static func loadImage(attrs: [String: String], css: [String: String], baseURL: URL?) -> (data: Data, width: Double?, height: Double?)? {
        // src 兜底 data-src：即使没经过预清洗（如直接调用）也能读到懒加载图片。
        guard var src = (attrs["src"].flatMap { $0.isEmpty ? nil : $0 })
                ?? attrs["data-src"] else { return nil }
        src = src.trimmingCharacters(in: .whitespacesAndNewlines)
        var data: Data? = nil
        if src.hasPrefix("data:") {
            if let comma = src.firstIndex(of: ",") {
                let payload = String(src[src.index(after: comma)...])
                data = Data(base64Encoded: payload)
            }
        } else if !src.hasPrefix("http://") && !src.hasPrefix("https://") && !src.hasPrefix("//"),
                  let base = baseURL {
            let url = base.appendingPathComponent(src)
            data = try? Data(contentsOf: url)
        }
        guard let imageData = data, !imageData.isEmpty else { return nil }
        var width = Double(attrs["width"] ?? "").flatMap { Double($0) } ?? fontSizeFrom(css["width"] ?? "")
        var height = Double(attrs["height"] ?? "").flatMap { Double($0) } ?? fontSizeFrom(css["height"] ?? "")
        // 钳制到合理范围（pt）：过大尺寸交给渲染器按页宽等比缩放，避免单次越界。
        if let w = width { width = min(max(1, w), 600) }
        if let h = height { height = min(max(1, h), 900) }
        return (imageData, width, height)
    }
}
