import Foundation
import UIKit
import ZIPFoundation

/// EPUB → PDF 转换器（离线，纯原生框架）
///
/// 实现思路参考 GitHub 高星 EPUB 工具（readium/swift-toolkit、wisupai/e2m）：
/// EPUB 本质是 ZIP 包，核心是 OPF 的 manifest（资源表）与 spine（阅读顺序），
/// 正文是若干 XHTML/HTML 章节，图片为包内相对路径资源。
///
/// 本转换器复用 App 已有的富文本→PDF 高保真管线：
///   ZIPFoundation 解包 → 解析 container.xml 定位 OPF → 解析 manifest/spine →
///   按阅读顺序逐章用 HTMLRichParser（内含清洗 + 相对路径图片/base64）解析为 RichDocument →
///   合并（章节间插入分页符，可选封面）→ DocumentPDFRenderer 渲染为 PDF。
/// 全程本地，不联网。
enum EPUBConverter {

    static func convert(
        source: URL,
        target: ConversionFormat,
        settings: AppSettings
    ) async throws -> [URL] {
        let targetExt = target.ext.lowercased()
        let dir = AppSettings.outputDirectory()
        let base = settings.keepOriginalName
            ? source.deletingPathExtension().lastPathComponent
            : source.deletingPathExtension().lastPathComponent + "-filee"

        // 解包 + 解析（一次解析出合并后的富文本）
        let rich = try parseEPUB(source: source)
        var document = rich.document

        guard !document.blocks.isEmpty else {
            if targetExt == "pdf" {
                let url = uniqueURL(dir: dir, base: base, ext: "pdf")
                try DocumentPDFRenderer.render(text: "（未能从 EPUB 中读取到正文内容）", to: url)
                return [url]
            }
            let url = uniqueURL(dir: dir, base: base, ext: targetExt)
            try "".write(to: url, atomically: true, encoding: .utf8)
            return [url]
        }

        if targetExt == "pdf" {
            // 书籍标题作为一级标题（章节自身无 h1 时）
            if let title = rich.title, !title.isEmpty, !hasLevel1(document) {
                var p = RichParagraph(title)
                p.headingLevel = 1
                p.align = .center
                document.blocks.insert(.paragraph(p), at: 0)
                document.blocks.insert(.pageBreak, at: 1)
            }
            let url = uniqueURL(dir: dir, base: base, ext: "pdf")
            try DocumentPDFRenderer.render(rich: document, to: url)
            return [url]
        }

        // EPUB → 纯文本 / Markdown：扁平化输出
        if ["txt", "md"].contains(targetExt) {
            let url = uniqueURL(dir: dir, base: base, ext: targetExt)
            var text = document.plainText
            if let title = rich.title, !title.isEmpty {
                text = "# \(title)\n\n" + text
            }
            try text.write(to: url, atomically: true, encoding: .utf8)
            return [url]
        }

        // 其它目标不支持，回退 PDF
        let url = uniqueURL(dir: dir, base: base, ext: "pdf")
        try DocumentPDFRenderer.render(rich: document, to: url)
        return [url]
    }

    // MARK: - 解析结果

    private struct ParsedBook {
        var document: RichDocument
        var title: String?
    }

    /// 解包 EPUB 并按 spine 顺序解析为单一 RichDocument
    private static func parseEPUB(source: URL) throws -> ParsedBook {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        guard let archive = Archive(url: source, accessMode: .read) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        for entry in archive {
            let dest = temp.appendingPathComponent(entry.path)
            _ = try? archive.extract(entry, to: dest)
        }

        // 1) container.xml → OPF 路径
        var opfPath = "OEBPS/content.opf"
        let containerURL = temp.appendingPathComponent("META-INF/container.xml")
        if let cdata = try? Data(contentsOf: containerURL),
           let cxml = decode(cdata),
           let root = tagContent(cxml, name: "rootfile"),
           let full = parseAttributes(root)["full-path"], !full.isEmpty {
            opfPath = full
        }
        let opfURL = temp.appendingPathComponent(opfPath)
        let opfDir = opfURL.deletingLastPathComponent()
        guard let opfData = try? Data(contentsOf: opfURL),
              let opfXML = decode(opfData) else {
            throw ConvertError.readFailed("content.opf")
        }

        // 2) OPF → title / manifest / spine
        let bookTitle = firstTagText(opfXML, names: ["dc:title", "title"])
        var manifest: [String: String] = [:]   // id -> href（相对 opfDir）
        var mediaTypes: [String: String] = [:] // id -> media-type
        var coverID: String?
        for tag in tags(in: opfXML, name: "item") {
            let a = parseAttributes(tag)
            guard let id = a["id"], let href = a["href"] else { continue }
            manifest[id] = href
            if let mt = a["media-type"] { mediaTypes[id] = mt }
            let props = a["properties"] ?? ""
            if (props.contains("cover-image") || id.lowercased().contains("cover")),
               (mtIsImage(mediaTypes[id]) || href.hasSuffixImage) {
                coverID = id
            }
        }
        var spine: [String] = []
        for tag in tags(in: opfXML, name: "itemref") {
            let a = parseAttributes(tag)
            guard let idref = a["idref"] else { continue }
            if let linear = a["linear"], linear.lowercased() == "no" { continue }
            if manifest[idref] != nil { spine.append(idref) }
        }
        // spine 为空时兜底：按文件名顺序取所有 xhtml/html
        if spine.isEmpty {
            spine = manifest.keys
                .filter { (mediaTypes[$0]?.contains("html") == true) || (manifest[$0]?.hasSuffixImage == false && isHTML(manifest[$0] ?? "")) }
                .sorted { (manifest[$0] ?? "") < (manifest[$1] ?? "") }
        }

        var document = RichDocument()

        // 3) 可选封面：置于首页
        if let coverID, let href = manifest[coverID] {
            let coverURL = opfDir.appendingPathComponent(href)
            if let data = try? Data(contentsOf: coverURL), !data.isEmpty {
                document.blocks.append(.image(RichImage(data: data)))
                document.blocks.append(.pageBreak)
            }
        }

        // 4) 逐章解析（按 spine 顺序）
        var parsedAny = false
        for idref in spine {
            guard let href = manifest[idref], isHTML(href) else { continue }
            let chapterURL = opfDir.appendingPathComponent(href)
            guard let data = try? Data(contentsOf: chapterURL) else { continue }
            let chapter = HTMLRichParser.parse(data: data, baseURL: chapterURL.deletingLastPathComponent())
            if chapter.blocks.isEmpty { continue }
            if parsedAny { document.blocks.append(.pageBreak) }
            document.blocks.append(contentsOf: chapter.blocks)
            parsedAny = true
        }

        // 5) 仍无内容：兜底扫描所有 html 文件
        if !parsedAny {
            let htmlFiles = (try? FileManager.default.contentsOfDirectory(
                at: temp, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?
                .filter { isHTML($0.pathExtension) } ?? []
            for f in htmlFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let data = try? Data(contentsOf: f) else { continue }
                let chapter = HTMLRichParser.parse(data: data, baseURL: f.deletingLastPathComponent())
                if chapter.blocks.isEmpty { continue }
                if parsedAny { document.blocks.append(.pageBreak) }
                document.blocks.append(contentsOf: chapter.blocks)
                parsedAny = true
            }
        }

        return ParsedBook(document: document, title: bookTitle)
    }

    // MARK: - 轻量 XML/OPF 解析（避免依赖 delegate，容错优先）

    /// 取所有名为 name 的标签原文（含属性，支持 `<x .../>` 与 `<x ...>`），做名称边界检查
    private static func tags(in xml: String, name: String) -> [String] {
        var result: [String] = []
        var searchStart = xml.startIndex
        let needle = "<\(name)"
        while let range = xml.range(of: needle, range: searchStart..<xml.endIndex) {
            let afterName = range.upperBound
            // 名称边界：下一个字符必须是空白、/ 或 >
            if afterName < xml.endIndex {
                let c = xml[afterName]
                guard c == " " || c == "\n" || c == "\r" || c == "\t" || c == "/" || c == ">" else {
                    searchStart = afterName
                    continue
                }
            }
            guard let close = xml.range(of: ">", range: afterName..<xml.endIndex) else { break }
            result.append(String(xml[range.lowerBound..<close.upperBound]))
            searchStart = close.upperBound
        }
        return result
    }

    /// 取成对标签的正文（如 `<dc:title>xxx</dc:title>`），兼容命名空间前缀
    private static func firstTagText(_ xml: String, names: [String]) -> String? {
        for name in names {
            if let open = xml.range(of: "<\(name)"),
               let gt = xml.range(of: ">", range: open.upperBound..<xml.endIndex),
               let close = xml.range(of: "</\(name)>", range: gt.upperBound..<xml.endIndex) {
                let raw = String(xml[gt.upperBound..<close.lowerBound])
                let text = decodeEntities(raw)
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    /// 取单个自闭合标签原文（container.xml 的 rootfile）
    private static func tagContent(_ xml: String, name: String) -> String? {
        tags(in: xml, name: name).first
    }

    /// 从标签字符串提取属性（支持 `media-type`、`xlink:href` 等带符号名称）
    private static func parseAttributes(_ s: String) -> [String: String] {
        var result: [String: String] = [:]
        var i = s.startIndex
        let isName: (Character) -> Bool = { c in
            c.isLetter || c.isNumber || c == ":" || c == "-" || c == "_" || c == "."
        }
        while i < s.endIndex {
            while i < s.endIndex && !isName(s[i]) { i = s.index(after: i) }
            guard i < s.endIndex else { break }
            let nStart = i
            while i < s.endIndex && isName(s[i]) { i = s.index(after: i) }
            let name = String(s[nStart..<i])
            while i < s.endIndex && (s[i] == " " || s[i] == "\n" || s[i] == "\t" || s[i] == "\r") { i = s.index(after: i) }
            guard i < s.endIndex, s[i] == "=" else { continue }
            i = s.index(after: i)
            while i < s.endIndex && (s[i] == " " || s[i] == "\n" || s[i] == "\t") { i = s.index(after: i) }
            guard i < s.endIndex, s[i] == "\"" || s[i] == "'" else { continue }
            let quote = s[i]
            i = s.index(after: i)
            let vStart = i
            while i < s.endIndex && s[i] != quote { i = s.index(after: i) }
            let value = decodeEntities(String(s[vStart..<i]))
            if i < s.endIndex { i = s.index(after: i) }
            result[name] = value
        }
        return result
    }

    private static func decodeEntities(_ s: String) -> String {
        var out = s
        out = out.replacingOccurrences(of: "&amp;", with: "&")
        out = out.replacingOccurrences(of: "&lt;", with: "<")
        out = out.replacingOccurrences(of: "&gt;", with: ">")
        out = out.replacingOccurrences(of: "&quot;", with: "\"")
        out = out.replacingOccurrences(of: "&apos;", with: "'")
        out = out.replacingOccurrences(of: "&#39;", with: "'")
        return out
    }

    private static func decode(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8), !utf8.isEmpty { return utf8 }
        return String(data: data, encoding: .unicode)
    }

    private static func isHTML(_ name: String) -> Bool {
        let e = (name as NSString).pathExtension.lowercased()
        return e == "html" || e == "htm" || e == "xhtml"
    }

    private static func hasLevel1(_ doc: RichDocument) -> Bool {
        for block in doc.blocks {
            if case .paragraph(let p) = block, p.headingLevel == 1 { return true }
        }
        return false
    }

    private static func mtIsImage(_ mt: String?) -> Bool {
        guard let mt else { return false }
        return mt.hasPrefix("image/")
    }

    private static func uniqueURL(dir: URL, base: String, ext: String) -> URL {
        let url = dir.appendingPathComponent("\(base).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) {
            return dir.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).\(ext)")
        }
        return url
    }
}

private extension String {
    var hasSuffixImage: Bool {
        let e = (self as NSString).pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "svg"].contains(e)
    }
}
