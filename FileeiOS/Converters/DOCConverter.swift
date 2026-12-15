import Foundation
import CoreFoundation

/// 老版 Word .doc（Word 97-2003 二进制 / OLE2）转 PDF —— 纯离线实现。
///
/// 流程：
///   1. OLE2Reader 从复合文档中取出 WordDocument 与 0Table/1Table 流
///   2. 从 WordDocument 流偏移 0 的 FIB 读 fWhichTblStm、fcClx/lcbClx
///   3. 解析 Table 流里的 Clx -> Pcdt -> PlcPcd（piece table）
///   4. 逐 piece 取文本：UTF-16LE（Unicode）或单字节（压缩，GB18030/CP1252）
///   5. 用 DocumentPDFRenderer 渲染为 PDF
/// 注：只还原正文文字，不保留老 DOC 的复杂版式/图片（iOS 离线的合理上限）。
enum DOCConverter {

    static func convert(source: URL, target: ConversionFormat, settings: AppSettings) async throws -> [URL] {
        let data = try Data(contentsOf: source)
        let text = try extractText([UInt8](data))

        let dir = AppSettings.outputDirectory()
        let base = settings.keepOriginalName
            ? source.deletingPathExtension().lastPathComponent
            : source.deletingPathExtension().lastPathComponent + "-filee"
        let url = uniqueURL(dir: dir, base: base, ext: target.ext.lowercased())

        if target.ext.lowercased() == "pdf" {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try DocumentPDFRenderer.render(text: "（未能从 DOC 文档中读取到文字内容）", to: url)
            } else {
                try DocumentPDFRenderer.render(text: text, to: url)
            }
        } else if ["txt", "md"].contains(target.ext.lowercased()) {
            try text.data(using: .utf8)?.write(to: url)
        } else {
            // 其它目标（docx 等）：走文档转换器的写入逻辑
            throw DOCError.format("DOC 暂不支持直接转换为 \(target.label)")
        }
        return [url]
    }

    /// 供自测：从 DOC 字节提取正文
    static func extractText(_ data: [UInt8]) throws -> String {
        let streams = try OLE2Reader.read(data: data)
        guard let word = streams["WordDocument"] else {
            throw DOCError.format("缺少 WordDocument 流")
        }
        guard word.count >= 32 else { throw DOCError.format("WordDocument 流过小") }

        // fWhichTblStm: FIB 字节 0x0A 的 bit 1（0x02）决定用 1Table 还是 0Table
        let flags = word[0x0A]
        let tableName = (flags & 0x02) != 0 ? "1Table" : "0Table"
        let table = streams[tableName] ?? streams["0Table"] ?? streams["1Table"]

        let fcClx = Int(u32(word, 0x01A2))
        let lcbClx = Int(u32(word, 0x01A6))

        var paragraphs: [String] = []

        if lcbClx > 0, let table = table, fcClx + lcbClx <= table.count {
            let clx = Array(table[fcClx..<(fcClx + lcbClx)])
            paragraphs = try parsePieces(clx: clx, word: word)
        }

        if paragraphs.isEmpty {
            // 回退：老文件无 piece table，用 fcMin..fcMac 单段 UTF-16LE
            let fcMin = Int(u32(word, 24))
            let fcMac = Int(u32(word, 28))
            if fcMac > fcMin, fcMac <= word.count {
                let raw = Array(word[fcMin..<fcMac])
                if let s = decodeUTF16LE(raw), !s.isEmpty {
                    paragraphs = splitParagraphs(s)
                }
            }
        }

        if paragraphs.isEmpty {
            throw DOCError.format("未能提取到正文文本")
        }
        return paragraphs.joined(separator: "\n")
    }

    /// 解析 Clx -> PlcPcd -> pieces
    private static func parsePieces(clx: [UInt8], word: [UInt8]) throws -> [String] {
        // Clx 由若干 Prc(0x01) 后跟一个 Pcdt(0x02) 组成
        var pos = 0
        while pos < clx.count, clx[pos] == 0x01 {
            guard pos + 3 <= clx.count else { break }
            let cb = Int(u16(clx, pos + 1))
            pos += 3 + cb
        }
        guard pos < clx.count, clx[pos] == 0x02 else {
            throw DOCError.format("Clx 中缺少 Pcdt")
        }
        guard pos + 5 <= clx.count else { throw DOCError.format("Pcdt 头不完整") }
        let lcbPlcPcd = Int(u32(clx, pos + 1))
        let plcStart = pos + 5
        guard plcStart + lcbPlcPcd <= clx.count else { throw DOCError.format("PlcPcd 越界") }
        let plc = Array(clx[plcStart..<(plcStart + lcbPlcPcd)])

        // PlcPcd: n+1 个 CP(4字节) + n 个 Pcd(8字节)
        // n = (lcb - 4) / 12
        guard lcbPlcPcd >= 16 else { return [] }
        let n = (lcbPlcPcd - 4) / 12
        var cps: [Int] = []
        for i in 0...n {
            cps.append(Int(u32(plc, i * 4)))
        }
        var result: [String] = []
        for i in 0..<n {
            let pcdOffset = (n + 1) * 4 + i * 8
            // Pcd: 2字节标志 + 4字节 fc(带压缩位) + 2字节prm
            let fcRaw = u32(plc, pcdOffset + 2)
            let compressed = (fcRaw & 0x40000000) != 0
            let fc = Int(fcRaw & 0x3FFFFFFF)
            let charCount = cps[i + 1] - cps[i]
            guard charCount > 0 else { continue }

            var pieceText: String?
            if compressed {
                let byteOffset = fc / 2
                let byteCount = charCount
                guard byteOffset + byteCount <= word.count else { continue }
                let raw = Array(word[byteOffset..<(byteOffset + byteCount)])
                pieceText = decodeANSI(raw)   // GB18030 兼容 GBK/CP936 与 Latin-1
            } else {
                let byteOffset = fc
                let byteCount = charCount * 2
                guard byteOffset + byteCount <= word.count else { continue }
                let raw = Array(word[byteOffset..<(byteOffset + byteCount)])
                pieceText = decodeUTF16LE(raw)
            }
            if let t = pieceText, !t.isEmpty { result.append(t) }
        }
        return result.isEmpty ? [] : splitParagraphs(result.joined())
    }

    private static func decodeUTF16LE(_ bytes: [UInt8]) -> String? {
        String(bytes: bytes, encoding: .utf16LittleEndian)
    }

    /// 单字节文本：优先 GB18030（中文 DOC 常见 CP936/GBK），失败退 Latin-1
    /// 注意：iOS 的 String.Encoding 没有 .gb18030 成员，需用 CoreFoundation 枚举值构造。
    private static func decodeANSI(_ bytes: [UInt8]) -> String? {
        // kCFStringEncodingGB_18030_2000 = 0x63 (99)
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x63)))
        if let s = String(bytes: bytes, encoding: gbEncoding) { return s }
        return String(bytes: bytes, encoding: .isoLatin1)
    }

    /// 把 Word 的特殊段落/换行符规范化为换行
    private static func splitParagraphs(_ text: String) -> [String] {
        var s = text
        s = s.replacingOccurrences(of: "\r", with: "\n")
        s = s.replacingOccurrences(of: "\u{0007}", with: "\n")   // 单元格结束符 -> 换行
        s = s.replacingOccurrences(of: "\u{000B}", with: "\n")   // 软换行
        s = s.replacingOccurrences(of: "\u{000C}", with: "\n")   // 分页符
        // 去掉控制字符，保留 \n \t
        s = String(s.unicodeScalars.filter { sc in
            sc.value == 0x0A || sc.value == 0x09 || sc.value >= 0x20
        })
        let lines = s.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.filter { !$0.isEmpty }
    }

    private static func u16(_ d: [UInt8], _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: [UInt8], _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
    private static func uniqueURL(dir: URL, base: String, ext: String) -> URL {
        let url = dir.appendingPathComponent("\(base).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) {
            return dir.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).\(ext)")
        }
        return url
    }
}
