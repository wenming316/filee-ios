import Foundation

/// 富文本中间表示：在"提取文字"之外保留关键版式信息，供 PDF 高保真渲染。
/// 只用 Foundation 纯值类型（不依赖 UIKit/Color），便于解析层与渲染层解耦。

/// 段落对齐
enum RichAlign: Int {
    case left = 0
    case center = 1
    case right = 2
    case justify = 3
}

/// 32 位 RGBA 颜色（0xRRGGBBAA）
struct RichColor {
    var rgba: UInt32
    static let black = RichColor(rgba: 0x000000FF)
    static let red = RichColor(rgba: 0xC00000FF)

    var r: Double { Double((rgba >> 24) & 0xFF) / 255.0 }
    var g: Double { Double((rgba >> 16) & 0xFF) / 255.0 }
    var b: Double { Double((rgba >> 8) & 0xFF) / 255.0 }
    var a: Double { Double(rgba & 0xFF) / 255.0 }

    init(rgba: UInt32) { self.rgba = rgba }
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8 else { return nil }
        var value: UInt32 = 0
        guard Scanner(string: s).scanHexInt32(&value) else { return nil }
        self.rgba = s.count == 6 ? (value << 8) | 0xFF : value
    }
}

/// 一段带样式的文字
struct StyledRun {
    var text: String
    var bold: Bool = false
    var italic: Bool = false
    var underline: Bool = false
    var fontSize: Double? = nil        // 磅；nil 表示继承默认
    var color: RichColor? = nil

    init(_ text: String) { self.text = text }
}

/// 一个段落（含段落级样式 + 若干带样式文字片段）
struct RichParagraph {
    var runs: [StyledRun] = []
    var align: RichAlign = .left
    var headingLevel: Int = 0          // 0=正文，1..9=标题
    var indentLeft: Double = 0         // 磅
    var firstLineIndent: Double = 0    // 磅
    var spaceBefore: Double = 0
    var spaceAfter: Double = 0
    var lineSpacing: Double = 0        // 0=默认

    var text: String { runs.map { $0.text }.joined() }
    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    init(_ text: String) { self.runs = [StyledRun(text)] }
}

/// 表格单元格
struct RichCell {
    var paragraphs: [RichParagraph] = []
    var width: Double? = nil           // 磅
    var isHeader: Bool = false
}

/// 表格
struct RichTable {
    var rows: [[RichCell]] = []
    var columnWidths: [Double] = []
    var hasBorders: Bool = true
}

/// 图片块
struct RichImage {
    var data: Data
    var width: Double? = nil           // 磅
    var height: Double? = nil          // 磅
}

/// 顺序内容块（保真依赖顺序：段落/表格/图片交错）
enum RichBlock {
    case paragraph(RichParagraph)
    case table(RichTable)
    case image(RichImage)
    case pageBreak
}

/// 页面设置（磅）
struct RichPageSetup {
    var width: Double = 595            // A4
    var height: Double = 842
    var marginTop: Double = 56
    var marginBottom: Double = 56
    var marginLeft: Double = 56
    var marginRight: Double = 56
}

/// 完整富文本文档
struct RichDocument {
    var blocks: [RichBlock] = []
    var page = RichPageSetup()

    var isEmpty: Bool {
        if !blocks.isEmpty { return false }
        return true
    }

    /// 扁平文字（供 TXT/MD 等无版式目标复用）
    var plainText: String {
        var out: [String] = []
        for block in blocks {
            switch block {
            case .paragraph(let p):
                out.append(p.text)
            case .table(let t):
                for row in t.rows {
                    out.append(row.map { $0.paragraphs.map { $0.text }.joined(separator: " ") }.joined(separator: "\t"))
                }
            case .image, .pageBreak:
                break
            }
        }
        return out.joined(separator: "\n")
    }
}
