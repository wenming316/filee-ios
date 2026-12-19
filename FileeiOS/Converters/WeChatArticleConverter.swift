import Foundation

/// 微信公众号文章 -> 自包含 HTML（图片 Base64 内联，离线保真）。
///
/// 移植自 GitHub 上成熟的公众号文章转 PDF 方案（如 Xi0ng8/WeChat2PDF、Bowen-0x00/wechat-article-to-pdf），
/// 核心流程与业界一致：
///   1) URLSession 抓页面 HTML（设置桌面 UA + Referer）；
///   2) 定位标题（rich_media_title / og:title / <title>）与正文容器（div#js_content）；
///   3) 微信图片懒加载：真实地址在 data-src，src 多为 1x1 占位图 —— 必须下载 data-src；
///   4) 图片下载带 Referer: https://mp.weixin.qq.com/ 绕过图床防盗链；
///   5) 清除隐藏样式（opacity:0 / visibility:hidden / display:none —— 微信懒加载常把正文设为不可见，JS 注入后才显示）；
///   6) 图片转 Base64 data URI 内联回 HTML，彻底摆脱图床防盗链与离线丢图；
///   7) 落盘为 .html，交由既有 HTMLRichParser + DocumentPDFRenderer 完成高保真排版。
///
/// 全程在 App 内完成，不依赖任何服务端、浏览器内核或第三方账号/Cookie。
enum WeChatArticleConverter {

    // MARK: - 错误

    enum ConvertError: LocalizedError {
        case invalidURL
        case fetchFailed(String)
        case noContent(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL:            return "链接无效，请粘贴完整的微信公众号文章地址"
            case .fetchFailed(let msg):  return "抓取文章失败：\(msg)"
            case .noContent(let msg):    return msg
            }
        }
    }

    // MARK: - 常量

    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    private static let referer = "https://mp.weixin.qq.com/"

    // MARK: - 对外入口

    /// 抓取公众号文章并落盘为自包含 HTML 文件，返回本地 URL（交给 addSources 进入转换队列）。
    /// 目标格式由调用方决定（默认 PDF，也支持 TXT/MD/DOCX 等文档目标）。
    static func convert(urlString: String, onProgress: @escaping (Double) -> Void) async throws -> URL {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let check = URL(string: trimmed), check.scheme != nil else {
            throw ConvertError.invalidURL
        }
        // 允许省略协议
        if !trimmed.hasPrefix("http://") && !trimmed.hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        guard let pageURL = URL(string: trimmed) else { throw ConvertError.invalidURL }

        onProgress(0.05)
        // 1) 抓页面
        var request = URLRequest(url: pageURL)
        request.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 30
        let (pageData, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
            throw ConvertError.fetchFailed("HTTP \(http.statusCode)")
        }
        onProgress(0.2)

        let html = decodeToString(pageData)
        // 2) 标题 + 正文片段
        let title = extractTitle(from: html) ?? "微信文章"
        guard let contentHTML = extractContent(from: html) else {
            throw ConvertError.noContent("未识别到公众号正文（#js_content），该链接可能需要微信内打开或已失效")
        }
        onProgress(0.35)

        // 3) 收集图片 URL（data-src 优先），并发下载
        var imageURLs = collectImageURLs(from: contentHTML, baseURL: pageURL)
        // 去重保序
        var seen = Set<String>()
        imageURLs = imageURLs.filter { seen.insert($0).inserted }
        onProgress(0.4)

        let replacements = await downloadImages(imageURLs)
        onProgress(0.85)

        // 4) 清洗隐藏样式 -> 内联图片 -> 组装完整 HTML
        var clean = stripHiddenStyles(contentHTML)
        clean = applyImageReplacements(clean, replacements: replacements, baseURL: pageURL)
        let finalHTML = wrapDocument(title: title, bodyFragment: clean)
        onProgress(0.95)

        // 5) 落盘到 App 文档目录（稳定可读，供转换队列使用）
        let dir = AppSettings.outputDirectory().appendingPathComponent(".WeChatCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let baseName = sanitizeFileName(title)
        var dest = dir.appendingPathComponent(baseName + ".html")
        if FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(baseName)-\(Int(Date().timeIntervalSince1970)).html")
        }
        guard let outData = finalHTML.data(using: .utf8) else {
            throw ConvertError.noContent("HTML 编码失败")
        }
        try outData.write(to: dest)
        onProgress(1.0)
        return dest
    }

    // MARK: - 编码

    private static func decodeToString(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8), utf8.contains("<") { return utf8 }
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x63)))
        if let gbk = String(data: data, encoding: gbEncoding) { return gbk }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - 标题 / 正文提取

    private static func extractTitle(from html: String) -> String? {
        // 顺序：微信专用 class -> og:title -> <title>
        let patterns = [
            "<h[12][^>]*class=\"[^\"]*rich_media_title[^\"]*\"[^>]*>(.*?)</h[12]>",
            "property=[\"']og:title[\"'][^>]*content=[\"']([^\"']+)[\"']",
            "content=[\"']([^\"']+)[\"'][^>]*property=[\"']og:title[\"']",
            "<title[^>]*>(.*?)</title>"
        ]
        for p in patterns {
            if let m = firstCapture(p, in: html, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                let text = tidy(m)
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    /// 定位 div#js_content，按标签深度截取到匹配的 </div>；找不到则退回 <body>。
    private static func extractContent(from html: String) -> String? {
        guard let idRange = html.range(of: "id=\"js_content\"", options: .caseInsensitive)
                ?? html.range(of: "id='js_content'", options: .caseInsensitive) else {
            return extractTagBody(html, tag: "body")
        }
        // 向前找到该元素起始 '<'
        var start = idRange.lowerBound
        while start > html.startIndex, html[start] != "<" {
            start = html.index(before: start)
        }
        guard let openGT = html[start...].firstIndex(of: ">") else { return nil }
        let contentStart = html.index(after: openGT)

        var depth = 1
        var pos = contentStart
        while pos < html.endIndex {
            guard let lt = html[pos...].firstIndex(of: "<") else { break }
            // 跳过注释
            if html[lt...].hasPrefix("<!--") {
                if let end = html[lt...].range(of: "-->") { pos = end.upperBound } else { break }
                continue
            }
            guard let gt = html[lt...].firstIndex(of: ">") else { break }
            let inner = String(html[html.index(after: lt)..<gt])
            let t = inner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t.hasPrefix("/div") {
                depth -= 1
                if depth <= 0 { return String(html[contentStart..<lt]) }
            } else if t == "div" || t.hasPrefix("div ") {
                depth += 1
            }
            pos = html.index(after: gt)
        }
        return String(html[contentStart...])
    }

    private static func extractTagBody(_ html: String, tag: String) -> String? {
        let open = "<\(tag)"
        guard let r = html.range(of: open, options: .caseInsensitive),
              let gt = html[r.lowerBound...].firstIndex(of: ">") else { return nil }
        let start = html.index(after: gt)
        let close = "</\(tag)>"
        if let end = html[start...].range(of: close, options: .caseInsensitive) {
            return String(html[start..<end.lowerBound])
        }
        return String(html[start...])
    }

    // MARK: - 图片收集 / 下载 / 内联

    /// 返回去重保序的图片绝对地址（微信走 data-src；相对路径基于文章 URL 解析）。
    private static func collectImageURLs(from fragment: String, baseURL: URL) -> [String] {
        var urls: [String] = []
        let pattern = "<img\\b[^>]*>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return urls }
        let ns = fragment as NSString
        let full = NSRange(location: 0, length: ns.length)
        for match in re.matches(in: fragment, options: [], range: full) {
            let tag = ns.substring(with: match.range)
            // 先取 data-src（真实图），再取 src
            var raw = attribute("data-src", in: tag) ?? attribute("src", in: tag)
            guard let r = raw else { continue }
            raw = decodeEntities(r)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\/", with: "/")
            guard !raw.isEmpty, !raw.hasPrefix("data:") else { continue }
            if let abs = absoluteURL(raw, base: baseURL) { urls.append(abs) }
        }
        return urls
    }

    private static func absoluteURL(_ raw: String, base: URL) -> String? {
        if raw.hasPrefix("//") { return "https:" + raw }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") { return raw }
        return base.deletingLastPathComponent().appendingPathComponent(raw).absoluteString
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = tag as NSString
        guard let m = re.firstMatch(in: tag, options: [], range: NSRange(location: 0, length: ns.length)) else { return nil }
        for i in 1..<m.numberOfRanges {
            let r = m.range(at: i)
            if r.location != NSNotFound { return ns.substring(with: r) }
        }
        return nil
    }

    /// 并发下载图片 -> [(原URL, data URI)]。失败的图片保留原 URL（离线时显示不出，但不影响正文）。
    private static func downloadImages(_ urls: [String]) async -> [(String, String)] {
        guard !urls.isEmpty else { return [] }
        return await withTaskGroup(of: (String, String?).self) { group in
            for urlString in urls {
                group.addTask {
                    guard let url = URL(string: urlString) else { return (urlString, nil) }
                    var req = URLRequest(url: url)
                    req.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
                    req.setValue(referer, forHTTPHeaderField: "Referer") // 关键：绕过微信图床防盗链
                    req.setValue("image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
                    req.timeoutInterval = 20
                    guard let (data, resp) = try? await URLSession.shared.data(for: req), !data.isEmpty else {
                        return (urlString, nil)
                    }
                    var mime = "image/jpeg"
                    if let http = resp as? HTTPURLResponse,
                       let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                       ct.contains("image/") {
                        mime = ct.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? mime
                    } else {
                        mime = mimeFromData(data) ?? mime
                    }
                    let b64 = data.base64EncodedString()
                    return (urlString, "data:\(mime);base64,\(b64)")
                }
            }
            var result: [(String, String)] = []
            for await (url, uri) in group {
                if let uri { result.append((url, uri)) }
            }
            return result
        }
    }

    private static func mimeFromData(_ d: Data) -> String? {
        let b = [UInt8](d.prefix(12))
        if b.count >= 3, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E { return "image/png" }
        if b.count >= 3, b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return "image/jpeg" }
        if b.count >= 6, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46 { return "image/gif" }
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return "image/webp" }
        return nil
    }

    /// 把下载到的 Base64 内联回 HTML：给每个 img 补 src=data URI，并清掉 data-src。
    private static func applyImageReplacements(_ fragment: String, replacements: [(String, String)], baseURL: URL) -> String {
        guard !replacements.isEmpty else { return fragment }
        var out = fragment
        // key 与 collectImageURLs 完全一致：先解实体、去转义，再转绝对地址
        var byURL: [String: String] = [:]
        for (url, uri) in replacements {
            byURL[url] = uri
            if let abs = absoluteURL(url.replacingOccurrences(of: "\\/", with: "/"), base: baseURL) {
                byURL[abs] = uri
            }
        }
        let pattern = "<img\\b[^>]*>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return fragment }
        let ns = out as NSString
        let matches = re.matches(in: out, options: [], range: NSRange(location: 0, length: ns.length))
        // 从后往前替换，避免下标失效
        for match in matches.reversed() {
            let tag = ns.substring(with: match.range)
            let rawAttr = decodeEntities(attribute("data-src", in: tag) ?? attribute("src", in: tag) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\/", with: "/")
            let key = absoluteURL(rawAttr, base: baseURL) ?? rawAttr
            guard let uri = byURL[key] ?? byURL[rawAttr] else { continue }
            var newTag = tag
            // 移除 data-src（避免解析器误用占位）
            newTag = removeAttribute("data-src", in: newTag)
            // 设置 src
            newTag = setAttribute("src", value: uri, in: newTag)
            // 去掉隐藏/透明样式，确保图片可见
            newTag = stripHiddenStyles(newTag)
            out = (out as NSString).replacingCharacters(in: match.range, with: newTag)
        }
        return out
    }

    private static func removeAttribute(_ name: String, in tag: String) -> String {
        let pattern = "\\s+\(name)\\s*=\\s*(?:\"[^\"]*\"|'[^']*'|[^\\s>]+)"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return tag }
        return re.stringByReplacingMatches(in: tag, options: [], range: NSRange(location: 0, length: (tag as NSString).length), withTemplate: "")
    }

    private static func setAttribute(_ name: String, value: String, in tag: String) -> String {
        // 已存在 src -> 替换其值；否则插入
        let pattern = "(\\b\(name)\\s*=\\s*)(?:\"[^\"]*\"|'[^']*'|[^\\s>]+)"
        let repl = "$1\"\(value)\""
        if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           re.firstMatch(in: tag, options: [], range: NSRange(location: 0, length: (tag as NSString).length)) != nil {
            return re.stringByReplacingMatches(in: tag, options: [], range: NSRange(location: 0, length: (tag as NSString).length), withTemplate: repl)
        }
        // 插到标签名之后
        if let gt = tag.firstIndex(of: ">") {
            var t = tag
            t.insert(contentsOf: " \(name)=\"\(value)\"", at: gt)
            return t
        }
        return tag
    }

    // MARK: - 样式清洗

    /// 微信懒加载常把正文/图片设为 opacity:0 / visibility:hidden / display:none，JS 注入后才显示。
    /// 离线静态 HTML 没有 JS，必须清除这些样式，否则渲染为空白。
    private static func stripHiddenStyles(_ s: String) -> String {
        var out = s
        let patterns = [
            "opacity\\s*:\\s*0(?:\\.0+)?\\s*;?",
            "visibility\\s*:\\s*hidden\\s*;?",
            "display\\s*:\\s*none\\s*;?",
            "-webkit-opacity\\s*:\\s*0(?:\\.0+)?\\s*;?"
        ]
        for p in patterns {
            if let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "")
            }
        }
        return out
    }

    // MARK: - 组装 / 工具

    private static func wrapDocument(title: String, bodyFragment: String) -> String {
        let safeTitle = escapeHTML(title)
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <title>\(safeTitle)</title>
        </head>
        <body>
        <h1>\(safeTitle)</h1>
        \(bodyFragment)
        </body>
        </html>
        """
    }

    private static func firstCapture(_ pattern: String, in text: String, options: NSRegularExpression.Options) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges > 1 else { return nil }
        let r = m.range(at: 1)
        return r.location != NSNotFound ? ns.substring(with: r) : nil
    }

    private static func tidy(_ s: String) -> String {
        var out = stripTags(s)
        out = decodeEntities(out)
        out = out.replacingOccurrences(of: "\u{00A0}", with: " ")
        out = out.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripTags(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "<[^>]+>", options: []) else { return s }
        return re.stringByReplacingMatches(in: s, options: [], range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
    }

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].firstIndex(of: ";") {
                let ent = String(s[s.index(after: i)..<semi])
                if let d = decodeOne(ent) {
                    out.append(d)
                    i = s.index(after: semi)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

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
        if ent.hasPrefix("#x") || ent.hasPrefix("#X"),
           let v = UInt32(String(ent.dropFirst(2)), radix: 16), let sc = Unicode.Scalar(v) {
            return String(Character(sc))
        } else if ent.hasPrefix("#"), let v = UInt32(String(ent.dropFirst())), let sc = Unicode.Scalar(v) {
            return String(Character(sc))
        }
        return nil
    }

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func sanitizeFileName(_ s: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = s.components(separatedBy: invalid).joined(separator: "_")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        return trimmed.isEmpty ? "微信文章" : String(trimmed.prefix(80))
    }
}
