import Foundation
import UIKit
import ZIPFoundation

/// Office 文档与 PDF 互转（基于 ZIPFoundation + XMLParser + Core Graphics，全程离线）
/// 支持：docx / xlsx / pptx / txt / md / csv / html  <->  pdf / docx / pptx / xlsx / txt / md / csv
enum DocumentConverter {

    // MARK: - 主入口

    static func convert(
        source: URL,
        target: ConversionFormat,
        settings: AppSettings
    ) async throws -> [URL] {
        let ext = source.pathExtension.lowercased()
        let targetExt = target.ext.lowercased()
        let dir = AppSettings.outputDirectory()
        let base = settings.keepOriginalName
            ? source.deletingPathExtension().lastPathComponent
            : source.deletingPathExtension().lastPathComponent + "-filee"

        // 目标为 PDF：按源格式解析（含版式）-> 高保真渲染
        if targetExt == "pdf" {
            let url = uniqueURL(dir: dir, base: base, suffix: "", ext: "pdf")
            // v1.8.1：HTML（含微信文章落盘的自包含 HTML）改用 WKWebView 原生渲染。
            // 手写 HTMLRichParser + Core Graphics 逐字绘制对 Flex/Grid/现代 CSS 支持有限，
            // 长文本反复超界/丢样式；WebKit 原生排版 + 注入打印 CSS 与网页/微信文章一致。
            if ext == "html" || ext == "htm" {
                try await WebViewPDFRenderer.render(source: source, to: url)
                return [url]
            }
            // v1.8.2：Markdown → PDF 用原生解析器转成精排版 HTML，再交给 WKWebView 打印。
            // 旧链路（parseRich 扁平化纯文本 + Core Graphics 逐字绘制）不渲染任何 MD 语法。
            if ext == "md" || ext == "markdown" {
                let raw = try Data(contentsOf: source)
                let md = String(data: raw, encoding: .utf8) ?? String(decoding: raw, as: UTF8.self)
                let html = MarkdownToHTML.convert(md, title: source.deletingPathExtension().lastPathComponent)
                try await WebViewPDFRenderer.renderHTML(
                    html,
                    baseURL: source.deletingLastPathComponent(),
                    to: url
                )
                return [url]
            }
            // v1.8.5：DOCX → PDF 改为保真直转（参照 tools/docx_to_pdf_direct.py 的
            // LibreOffice Writer 直转策略）：直接解析 OOXML，保留样式/页边距/表格/页眉页脚/
            // 绝对定位锚点图片，两遍排版重算 TOC/PAGEREF 页码并输出书签与内部跳转链接。
            // 旧链路（parseRich + DocumentPDFRenderer）作为异常兜底保留。
            if ext == "docx" {
                do {
                    try DOCXDirectPDFConverter.convert(source: source, to: url)
                    return [url]
                } catch {
                    // 直转失败时回退到既有富文本渲染，避免转换中断
                }
            }
            // v1.8.9：PPTX → PDF 改为保真直转（参照 LibreOffice Impress 直转策略）：
            // 直接解析 PresentationML，按绝对坐标绘制形状/组合/渐变/表格/SmartArt/图片/富文本。
            // 旧链路（parseRich 扁平化文本 + DocumentPDFRenderer）作为异常兜底保留。
            if ext == "pptx" {
                do {
                    try PPTXDirectPDFConverter.convert(source: source, to: url)
                    return [url]
                } catch {
                    // 直转失败时回退旧链路
                }
            }
            var rich = try parseRich(source: source, ext: ext)
            if rich.isEmpty {
                try DocumentPDFRenderer.render(text: "（未能从文档中读取到文字内容）", to: url)
            } else {
                // 标题丢失时，用文件名作为大标题（仅当无标题段落且内容较多）
                var hasLevel1 = false
                for block in rich.blocks {
                    if case .paragraph(let p) = block, p.headingLevel == 1 {
                        hasLevel1 = true
                        break
                    }
                }
                if !hasLevel1 && rich.blocks.count > 1 {
                    var title = RichParagraph(source.deletingPathExtension().lastPathComponent)
                    title.headingLevel = 1
                    rich.blocks.insert(.paragraph(title), at: 0)
                }
                try DocumentPDFRenderer.render(rich: rich, to: url)
            }
            return [url]
        }

        // 目标为纯文本 / Markdown / CSV：扁平化输出
        if ["txt", "md", "csv"].contains(targetExt) {
            let content = try parse(source: source, ext: ext)
            var text = content.plainText
            if targetExt == "csv" {
                text = content.tables.flatMap { $0 }
                    .map { row in row.map(csvEscape).joined(separator: ",") }
                    .joined(separator: "\n")
                if text.isEmpty { text = content.plainText }
            }
            let url = uniqueURL(dir: dir, base: base, suffix: "", ext: targetExt)
            try text.data(using: .utf8)?.write(to: url)
            return [url]
        }

        // 目标为 DOCX：从源提取文本生成 Word
        if targetExt == "docx" {
            let text = try extractText(source: source, ext: ext)
            let url = uniqueURL(dir: dir, base: base, suffix: "", ext: "docx")
            try OOXMLWriter.writeDOCX(text: text, to: url)
            return [url]
        }

        // 目标为 XLSX：从源提取表格生成表格
        if targetExt == "xlsx" {
            let content = try parse(source: source, ext: ext)
            let rows = content.tables.first ?? content.plainText
                .components(separatedBy: .newlines).map { [$0] }
            let url = uniqueURL(dir: dir, base: base, suffix: "", ext: "xlsx")
            try OOXMLWriter.writeXLSX(rows: rows, to: url)
            return [url]
        }

        // 目标为 PPTX：每页/每段转一张幻灯片的图片版
        if targetExt == "pptx" {
            let images = try renderSlides(source: source, ext: ext)
            let url = uniqueURL(dir: dir, base: base, suffix: "", ext: "pptx")
            try OOXMLWriter.writePPTX(images: images, to: url)
            return [url]
        }

        throw ConvertError.unsupported("暂不支持转换为 \(target.label)")
    }

    // MARK: - 解析源文档为富文本（保真）

    private static func parseRich(source: URL, ext: String) throws -> RichDocument {
        switch ext {
        case "docx":
            return try withUnzipped(source) { root in
                let xmlURL = root.appendingPathComponent("word/document.xml")
                let data = try Data(contentsOf: xmlURL)
                let media = OOXMLRichParser.loadMedia(root: root)
                let rich = OOXMLRichParser.parse(data: data, media: media)
                // 读取页面设置（页边距/纸张）
                if let page = parseDocxPageSetup(root: root) { var r = rich; r.page = page; return r }
                return rich
            }
        case "html", "htm":
            // HTML：专用容错解析器，保留标题/粗斜体/颜色/对齐/列表/表格/内嵌图片
            let data = try Data(contentsOf: source)
            return HTMLRichParser.parse(data: data, baseURL: source.deletingLastPathComponent())
        case "xlsx", "pptx", "txt", "md", "csv":
            // 这些格式先走既有结构化解析，再映射为富文本（表格保留框线）
            let content = try parse(source: source, ext: ext)
            return richFrom(content: content)
        default:
            return richFrom(content: try parse(source: source, ext: ext))
        }
    }

    /// 解析 docx 的 sectPr：pgSz（纸张）与 pgMar（页边距），单位 twips -> pt
    private static func parseDocxPageSetup(root: URL) -> RichPageSetup? {
        let url = root.appendingPathComponent("word/document.xml")
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        var page = RichPageSetup()
        func attr(_ tag: String, _ name: String) -> Double? {
            guard let range = text.range(of: "<w:\(tag)") else { return nil }
            let tail = String(text[range.lowerBound...]).prefix(300)
            guard let a = tail.range(of: "w:\(name)=\""),
                  let v = tail[a.upperBound...].range(of: "\"") else { return nil }
            return Double(String(tail[a.upperBound..<v.lowerBound]))
        }
        if let w = attr("pgSz", "w"), let h = attr("pgSz", "h"), w > 0, h > 0 {
            page.width = w / 20.0
            page.height = h / 20.0
        }
        if let t = attr("pgMar", "top") { page.marginTop = t / 20.0 }
        if let b = attr("pgMar", "bottom") { page.marginBottom = b / 20.0 }
        if let l = attr("pgMar", "left") { page.marginLeft = l / 20.0 }
        if let r = attr("pgMar", "right") { page.marginRight = r / 20.0 }
        // 合理性兜底
        if page.width < 200 || page.width > 2000 { page.width = 595 }
        if page.height < 200 || page.height > 2000 { page.height = 842 }
        return page
    }

    /// 从既有 DocumentContent 映射为 RichDocument（段落 + 表格框线）
    private static func richFrom(content: DocumentContent) -> RichDocument {
        var rich = RichDocument()
        for p in content.paragraphs {
            if !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rich.blocks.append(.paragraph(RichParagraph(p)))
            }
        }
        for table in content.tables {
            var rt = RichTable()
            for row in table {
                var cells: [RichCell] = []
                for value in row {
                    var cell = RichCell()
                    cell.paragraphs = value.components(separatedBy: "\n").map { RichParagraph($0) }
                    cells.append(cell)
                }
                rt.rows.append(cells)
            }
            if !rt.rows.isEmpty { rich.blocks.append(.table(rt)) }
        }
        for slide in content.slides {
            for p in slide {
                if !p.isEmpty { rich.blocks.append(.paragraph(RichParagraph(p))) }
            }
        }
        return rich
    }

    // MARK: - 解析源文档（扁平，供 TXT/MD/CSV/DOCX 写入复用）

    private static func parse(source: URL, ext: String) throws -> DocumentContent {
        switch ext {
        case "docx":
            return try withUnzipped(source) { root in
                let xml = root.appendingPathComponent("word/document.xml")
                let data = try Data(contentsOf: xml)
                return OOXMLParser.parse(data: data, mode: .docx)
            }
        case "xlsx":
            return try withUnzipped(source) { root in
                // 共享字符串
                var shared: [String] = []
                let sharedURL = root.appendingPathComponent("xl/sharedStrings.xml")
                if FileManager.default.fileExists(atPath: sharedURL.path) {
                    shared = OOXMLParser.parseSharedStrings(data: try Data(contentsOf: sharedURL))
                }
                let parser = OOXMLParser(mode: .xlsx)
                parser.setSharedStrings(shared)
                // 解析所有 sheet
                let sheetsDir = root.appendingPathComponent("xl/worksheets")
                let files = (try? FileManager.default.contentsOfDirectory(at: sheetsDir, includingPropertiesForKeys: nil))?
                    .filter { $0.pathExtension == "xml" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
                var combined = DocumentContent()
                for f in files {
                    let c = parser.parseSheet(data: try Data(contentsOf: f))
                    combined.tables.append(contentsOf: c.tables)
                }
                return combined
            }
        case "pptx":
            return try withUnzipped(source) { root in
                let slidesDir = root.appendingPathComponent("ppt/slides")
                let files = (try? FileManager.default.contentsOfDirectory(at: slidesDir, includingPropertiesForKeys: nil))?
                    .filter { $0.lastPathComponent.hasPrefix("slide") && $0.pathExtension == "xml" }
                    .sorted { slideNumber($0.lastPathComponent) < slideNumber($1.lastPathComponent) } ?? []
                var combined = DocumentContent()
                for f in files {
                    let c = OOXMLParser.parse(data: try Data(contentsOf: f), mode: .pptx)
                    // 单个 slide XML 内的段落即为该页文本
                    combined.slides.append(c.paragraphs.isEmpty ? (c.slides.first ?? []) : c.paragraphs)
                }
                return combined
            }
        case "html", "htm":
            let data = try Data(contentsOf: source)
            return HTMLRichParser.parseContent(data: data, baseURL: source.deletingLastPathComponent())
        case "txt", "md", "csv":
            let rawData = try Data(contentsOf: source)
            let text = String(data: rawData, encoding: .utf8)
                ?? String(decoding: rawData, as: UTF8.self)
            var content = DocumentContent()
            content.paragraphs = text.components(separatedBy: .newlines)
            return content
        default:
            throw ConvertError.unsupported("不支持的源格式：\(ext)")
        }
    }

    /// 提取源文档纯文本
    private static func extractText(source: URL, ext: String) throws -> String {
        if ext == "pdf" { return try DocumentPDFRenderer.extractText(from: source) }
        return try parse(source: source, ext: ext).plainText
    }

    /// 生成幻灯片图片：PDF 逐页渲染；其它文档按文本页渲染
    private static func renderSlides(source: URL, ext: String) throws -> [UIImage] {
        if ext == "pdf" {
            return try DocumentPDFRenderer.pdfPageImages(source: source)
        }
        let content = try parse(source: source, ext: ext)
        let pages: [[String]] = content.slides.isEmpty
            ? [content.paragraphs]
            : content.slides
        return pages.map { renderTextSlide(lines: $0) }
    }

    private static func renderTextSlide(lines: [String]) -> UIImage {
        let size = CGSize(width: 1280, height: 720)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28), .foregroundColor: UIColor.black
            ]
            var y: CGFloat = 60
            for line in lines {
                (line as NSString).draw(at: CGPoint(x: 60, y: y), withAttributes: attr)
                y += 44
                if y > size.height - 60 { break }
            }
        }
    }

    // MARK: - ZIP 解包辅助

    private static func withUnzipped<T>(_ source: URL, _ body: (URL) throws -> T) throws -> T {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let archive = Archive(url: source, accessMode: .read) else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        for entry in archive {
            _ = try archive.extract(entry, to: temp.appendingPathComponent(entry.path))
        }
        return try body(temp)
    }

    // MARK: - 工具

    private static func csvEscape(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    private static func slideNumber(_ name: String) -> Int {
        let digits = name.filter { $0.isNumber }
        return Int(digits) ?? 0
    }

    private static func uniqueURL(dir: URL, base: String, suffix: String, ext: String) -> URL {
        let url = dir.appendingPathComponent("\(base)\(suffix).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) {
            let ts = Int(Date().timeIntervalSince1970)
            return dir.appendingPathComponent("\(base)\(suffix)-\(ts).\(ext)")
        }
        return url
    }
}
