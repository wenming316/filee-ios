import Foundation

/// DOCX 富文本解析器：在提取文字的同时保留关键版式（标题级别/字号/粗斜体/颜色/对齐/缩进/表格/图片/分页）。
/// 采用栈式 XMLParserDelegate；遇到不支持的结构自动降级为纯文字，保证不崩。
final class OOXMLRichParser: NSObject, XMLParserDelegate {

    private var doc = RichDocument()
    private let media: [String: Data]   // rId -> 图片数据

    init(media: [String: Data] = [:]) { self.media = media }

    static func parse(data: Data, media: [String: Data] = [:]) -> RichDocument {
        let p = OOXMLRichParser(media: media)
        let xml = XMLParser(data: data)
        xml.delegate = p
        xml.parse()
        return p.doc
    }

    /// 从解压后的 docx 根目录建立 rId -> 图片数据 映射。
    /// 解析 word/_rels/document.xml.rels 的 Relationship，Target 指向 word/media/*。
    static func loadMedia(root: URL) -> [String: Data] {
        var result: [String: Data] = [:]
        let relsURL = root.appendingPathComponent("word/_rels/document.xml.rels")
        guard let relsData = try? Data(contentsOf: relsURL) else { return result }

        final class RelsParser: NSObject, XMLParserDelegate {
            var pairs: [(String, String)] = []
            func parser(_ parser: XMLParser, didStartElement elementName: String,
                        namespaceURI: String?, qualifiedName qName: String?,
                        attributes attributeDict: [String: String] = [:]) {
                guard elementName.hasSuffix("Relationship") || elementName == "Relationship",
                      let id = attributeDict["Id"],
                      let target = attributeDict["Target"],
                      let type = attributeDict["Type"],
                      type.hasSuffix("/image") else { return }
                pairs.append((id, target))
            }
        }
        let rp = RelsParser()
        let xml = XMLParser(data: relsData)
        xml.delegate = rp
        xml.parse()

        for (rid, target) in rp.pairs {
            var path = target.replacingOccurrences(of: "\\", with: "/")
            if path.hasPrefix("/") {
                path = String(path.dropFirst())
            } else {
                path = "word/" + path   // 相对 word/document.xml
            }
            let file = root.appendingPathComponent(path)
            if let d = try? Data(contentsOf: file) { result[rid] = d }
        }
        return result
    }

    // 栈路径（localName）
    private var path: [String] = []
    private func isAt(_ names: String...) -> Bool {
        guard path.count >= names.count else { return false }
        let tail = Array(path.suffix(names.count))
        return zip(tail, names).allSatisfy { $0 == $1 }
    }
    private func has(_ name: String) -> Bool { path.contains(name) }

    // 文字收集
    private var textBuf = ""

    // run 状态
    private var run = StyledRun("")
    private var inRun = false
    private var runTouched = false

    // 段落状态
    private var para = RichParagraph("")
    private var inPPr = false
    private var pAlign: RichAlign = .left
    private var pHeading = 0
    private var pIndentLeft: Double = 0
    private var pFirstLine: Double = 0
    private var pSpaceBefore: Double = 0
    private var pSpaceAfter: Double = 0

    // 表格状态（单层）
    private var inTable = false
    private var curTable = RichTable()
    private var curRow: [RichCell] = []
    private var cellParas: [RichParagraph] = []

    // 图片 / 分页
    private var pendingImageIds: [String] = []
    private var pendingImgSize: (Double, Double)? = nil

    // MARK: - 属性工具（处理命名空间前缀）

    private func attr(_ dict: [String: String], localNamed name: String) -> String? {
        for (k, v) in dict {
            let ln = (k as NSString).components(separatedBy: ":").last ?? k
            if ln == name { return v }
        }
        return nil
    }

    private func localName(_ name: String) -> String {
        if let i = name.firstIndex(of: ":") { return String(name[name.index(after: i)...]) }
        return name
    }

    private func twipsToPt(_ s: String?) -> Double {
        guard let s = s, let v = Double(s) else { return 0 }
        return v / 20.0
    }

    /// pStyle 值 -> 标题级别（兼容 Heading1 / heading 1 / 标题 1 / 纯数字 1..9）
    private func headingLevel(from raw: String?) -> Int {
        guard let raw = raw else { return 0 }
        let s = raw.lowercased()
        if s.contains("heading") || s.contains("标题") {
            var digits = ""
            for ch in s { if ch.isNumber { digits.append(ch) } }
            if let n = Int(digits), n >= 1, n <= 9 { return n }
            return 1
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count == 1, let n = Int(trimmed), n >= 1, n <= 9 { return n }
        return 0
    }

    // MARK: - XMLParserDelegate

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let local = localName(elementName)
        path.append(local)

        switch local {
        case "p":
            // 新段落（表格内外的段落都走同一收集逻辑）
            para = RichParagraph("")
            inPPr = false
            pAlign = .left; pHeading = 0
            pIndentLeft = 0; pFirstLine = 0; pSpaceBefore = 0; pSpaceAfter = 0
            pendingImageIds.removeAll()
            pendingImgSize = nil

        case "pPr":
            if has("p") { inPPr = true }

        case "pStyle":
            if inPPr { pHeading = headingLevel(from: attr(attributeDict, localNamed: "val")) }

        case "jc":
            if inPPr {
                switch attr(attributeDict, localNamed: "val") ?? "" {
                case "center": pAlign = .center
                case "right", "end": pAlign = .right
                case "both", "justify", "distribute": pAlign = .justify
                default: pAlign = .left
                }
            }

        case "ind":
            if inPPr {
                pIndentLeft = twipsToPt(attr(attributeDict, localNamed: "left"))
                if let fl = attr(attributeDict, localNamed: "firstLine") {
                    pFirstLine = twipsToPt(fl)
                } else if let hang = attr(attributeDict, localNamed: "hanging") {
                    pFirstLine = -twipsToPt(hang)
                }
            }

        case "spacing":
            if inPPr {
                pSpaceBefore = twipsToPt(attr(attributeDict, localNamed: "before"))
                pSpaceAfter = twipsToPt(attr(attributeDict, localNamed: "after"))
            }

        case "r":
            inRun = true
            run = StyledRun("")
            runTouched = false

        case "b", "bCs":
            if inRun { run.bold = true }

        case "i", "iCs":
            if inRun { run.italic = true }

        case "u":
            if inRun { run.underline = true }

        case "color":
            if inRun, let hex = attr(attributeDict, localNamed: "val"), let c = RichColor(hex: hex) {
                run.color = c
            }

        case "sz":
            if inRun, let v = attr(attributeDict, localNamed: "val"), let half = Double(v) {
                run.fontSize = half / 2.0   // w:sz 单位是半点
            }

        case "t":
            textBuf = ""

        case "tab":
            if inRun { run.text += "\t"; runTouched = true }

        case "br":
            if attr(attributeDict, localNamed: "type") == "page" {
                doc.blocks.append(.pageBreak)
            } else if inRun {
                run.text += "\n"; runTouched = true
            }

        case "tbl":
            inTable = true
            curTable = RichTable()
            curRow = []
            cellParas = []

        case "tr":
            curRow = []
            cellParas = []

        case "tc":
            cellParas = []

        case "gridCol":
            if inTable, let w = attr(attributeDict, localNamed: "w"), let v = Double(w) {
                curTable.columnWidths.append(v / 20.0)
            }

        case "blip", "imagedata":
            if let rid = attr(attributeDict, localNamed: "embed") ?? attr(attributeDict, localNamed: "id") {
                pendingImageIds.append(rid)
            }

        case "extent":
            if let cx = attr(attributeDict, localNamed: "cx"), let cy = attr(attributeDict, localNamed: "cy"),
               let w = Double(cx), let h = Double(cy) {
                pendingImgSize = (w / 12700.0, h / 12700.0)   // EMU -> pt
            }

        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if path.last == "t" { textBuf += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(elementName)

        switch local {
        case "t":
            if inRun { run.text += textBuf; runTouched = !textBuf.isEmpty }
            textBuf = ""

        case "r":
            if inRun, runTouched || !run.text.isEmpty {
                para.runs.append(run)
            }
            inRun = false

        case "pPr":
            if inPPr { inPPr = false }

        case "p":
            // 应用段落级样式
            para.align = pAlign
            para.headingLevel = pHeading
            para.indentLeft = pIndentLeft
            para.firstLineIndent = pFirstLine
            para.spaceBefore = pSpaceBefore
            para.spaceAfter = pSpaceAfter

            if !para.isEmpty {
                if inTable {
                    cellParas.append(para)
                } else {
                    doc.blocks.append(.paragraph(para))
                }
            }
            // 图片紧跟其所在段落
            if !inTable {
                for rid in pendingImageIds {
                    if let d = media[rid] {
                        doc.blocks.append(.image(RichImage(data: d,
                                                           width: pendingImgSize?.0,
                                                           height: pendingImgSize?.1)))
                    }
                }
            }
            pendingImageIds.removeAll()
            pendingImgSize = nil

        case "tc":
            var cell = RichCell()
            cell.paragraphs = cellParas
            cell.isHeader = (cellParas.first?.headingLevel ?? 0) > 0
            curRow.append(cell)
            cellParas = []

        case "tr":
            if !curRow.isEmpty { curTable.rows.append(curRow) }
            curRow = []

        case "tbl":
            if !curTable.rows.isEmpty { doc.blocks.append(.table(curTable)) }
            inTable = false
            curTable = RichTable()

        default:
            break
        }

        if !path.isEmpty { path.removeLast() }
    }
}
