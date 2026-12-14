import Foundation

/// OOXML 文档解析结果：统一抽象成"段落 + 表格 + 幻灯片"三类内容
struct DocumentContent {
    var paragraphs: [String] = []
    var tables: [[[String]]] = []
    var slides: [[String]] = []

    var isEmpty: Bool {
        paragraphs.isEmpty && tables.isEmpty && slides.isEmpty
    }

    var plainText: String {
        var lines: [String] = []
        lines.append(contentsOf: paragraphs)
        for table in tables {
            for row in table {
                lines.append(row.joined(separator: "\t"))
            }
        }
        for slide in slides {
            lines.append(contentsOf: slide)
        }
        return lines.joined(separator: "\n")
    }
}

/// 基于 Foundation XMLParser 的轻量 OOXML 文本提取器。
/// 只抽取可见文字与表格结构，不还原复杂版式（这是 iOS 离线实现的能力边界）。
final class OOXMLParser: NSObject, XMLParserDelegate {

    private var content = DocumentContent()
    private var currentText = ""
    private var captureElements: Set<String> = []   // 需要收集文本的 localName 集合
    private var currentParagraph = ""

    private var inTable = false
    private var currentTable: [[String]] = []
    private var currentRow: [String] = []
    private var currentCell = ""
    private var cellType = ""

    private var sharedStrings: [String] = []

    enum Mode { case docx, xlsx, pptx, html }
    private let mode: Mode

    init(mode: Mode) { self.mode = mode }

    func setSharedStrings(_ strings: [String]) { self.sharedStrings = strings }

    /// 解析为完整 DocumentContent
    static func parse(data: Data, mode: Mode) -> DocumentContent {
        let parser = OOXMLParser(mode: mode)
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return parser.content
    }

    /// 解析 xlsx 的 sheet（注入共享字符串后）
    func parseSheet(data: Data) -> DocumentContent {
        let xml = XMLParser(data: data)
        xml.delegate = self
        xml.parse()
        return content
    }

    /// 解析 xlsx 的 sharedStrings.xml
    static func parseSharedStrings(data: Data) -> [String] {
        let parser = OOXMLParser(mode: .xlsx)
        parser.captureElements = ["t", "si"]
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        return parser.sharedStrings
    }

    // MARK: - 文本收集判定

    private func wantsText(_ local: String) -> Bool {
        switch mode {
        case .docx: return local == "t"
        case .pptx: return local == "t"
        case .xlsx: return local == "t" || local == "v"
        case .html: return local == "t" || local == "td" || local == "th"
        }
    }

    private func localName(_ name: String) -> String {
        if let idx = name.firstIndex(of: ":") {
            return String(name[name.index(after: idx)...])
        }
        return name
    }

    // MARK: - XMLParserDelegate

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String : String] = [:]) {
        let local = localName(elementName)

        // sharedStrings 解析专用
        if mode == .xlsx && captureElements.contains("si") {
            if local == "si" { currentText = "" }
            return
        }

        switch mode {
        case .docx:
            if local == "tbl" { inTable = true; currentTable = [] }
            if local == "tr" { currentRow = [] }
            if local == "tc" { currentCell = "" }
        case .xlsx:
            if local == "row" { currentRow = [] }
            if local == "c" { currentCell = ""; cellType = attributeDict["t"] ?? "" }
        case .html:
            if ["p", "br", "div", "li", "h1", "h2", "h3"].contains(local) { flushParagraph() }
            if local == "table" { currentTable = [] }
            if local == "tr" { currentRow = [] }
            if local == "td" || local == "th" { currentCell = "" }
        case .pptx:
            break
        }

        if wantsText(local) { currentText = ""; captureElements.insert(local) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if mode == .xlsx && captureElements.contains("si") {
            currentText += string
            return
        }
        if !captureElements.isEmpty { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(elementName)

        // sharedStrings 解析专用
        if mode == .xlsx && captureElements.contains("si") {
            if local == "si" { sharedStrings.append(currentText) }
            if local == "t" { captureElements.remove("t") }
            return
        }

        switch mode {
        case .docx:
            if local == "t" {
                if inTable { currentCell += currentText } else { currentParagraph += currentText }
                captureElements.remove("t")
            }
            if local == "p" { flushParagraph(force: true) }
            if local == "tc" { currentRow.append(currentCell); currentCell = "" }
            if local == "tr" { if !currentRow.isEmpty { currentTable.append(currentRow) }; currentRow = [] }
            if local == "tbl" { if !currentTable.isEmpty { content.tables.append(currentTable) }; inTable = false }

        case .xlsx:
            if local == "t" {
                currentCell += currentText
                captureElements.remove("t")
            }
            if local == "v" {
                if cellType == "s", let idx = Int(currentText.trimmingCharacters(in: .whitespaces)), idx < sharedStrings.count {
                    currentCell = sharedStrings[idx]
                } else {
                    currentCell = currentText
                }
                captureElements.remove("v")
            }
            if local == "c" { currentRow.append(currentCell); currentCell = ""; cellType = "" }
            if local == "row" { if !currentRow.isEmpty { currentTable.append(currentRow) }; currentRow = [] }
            if local == "sheetData" { if !currentTable.isEmpty { content.tables.append(currentTable) }; currentTable = [] }

        case .pptx:
            if local == "t" {
                currentParagraph += currentText
                captureElements.remove("t")
            }
            if local == "p" { flushParagraph(force: true) }
            if local == "sld" {
                if !content.paragraphs.isEmpty {
                    content.slides.append(content.paragraphs)
                    content.paragraphs = []
                }
            }

        case .html:
            if local == "t" { currentParagraph += currentText; captureElements.remove("t") }
            if local == "td" || local == "th" { currentCell += currentText; captureElements.remove(local) }
            if local == "tr" { currentRow.append(currentCell); currentCell = "" }
            if local == "table" { if !currentTable.isEmpty { content.tables.append(currentTable) }; currentTable = [] }
        }
    }

    private func flushParagraph(force: Bool = false) {
        let trimmed = currentParagraph.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { content.paragraphs.append(trimmed) }
        currentParagraph = ""
    }
}
