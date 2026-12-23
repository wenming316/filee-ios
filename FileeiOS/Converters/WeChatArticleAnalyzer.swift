import Foundation

/// 微信公众号文章链路自动判别器（v1.8.4 新增）。
///
/// 解决的问题：原有 WeChatArticleConverter（正文 -> 自包含 HTML -> 排版 PDF）与
/// v1.8.3 新增的 WeChatImagesToPDFConverter（多图 -> 逐页合成 PDF）若只靠用户手动选择，
/// 从微信「分享 / 打开方式」进入的链接会一律走旧链路，纯图片教程因此被错误排版或抓不到正文。
///
/// 判别依据（来自 weixin-article-pdf 技能对多篇真实公众号文章的实测）：
///   1) 是否含 div#js_content 正文容器；
///   2) 正文纯文本字数（剔除 script/style/注释与标签；只看正文区，不把 og:description 当正文）；
///   3) 全 HTML mmbiz 图片地址数与 <img> 标签数的对比（图片藏在 JS/JSON 中时前者远大于后者）。
///
/// 三层保障中的第一层：自动判别；第二层：失败自动回退；第三层：用户显式按钮始终优先。
enum WeChatArticleAnalyzer {

    // MARK: - 数据结构

    struct Page {
        let html: String
        let url: URL
        let title: String?
    }

    enum Route: String {
        /// 图文混排：走 WeChatArticleConverter（自包含 HTML -> 排版 PDF）
        case article = "图文排版"
        /// 纯图片 / 长截图：走 WeChatImagesToPDFConverter（原图逐页合成 PDF）
        case imagePages = "多图逐页"
    }

    struct Decision {
        let route: Route
        let score: Int          // 0...100，越高越倾向图片型
        let reason: String      // 可展示给用户的判定理由
        let textLength: Int
        let imageCount: Int
        let domImageCount: Int
        let hasJsContent: Bool
        /// 灰区命中：默认保守走图文排版，但提示用户可改用多图模式
        let grayZoneHint: Bool
    }

    enum FetchError: LocalizedError {
        case invalidURL
        case fetchFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "链接无效，请粘贴完整的微信公众号文章地址"
            case .fetchFailed(let msg): return "抓取文章失败：\(msg)"
            }
        }
    }

    // MARK: - 常量

    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    private static let referer = "https://mp.weixin.qq.com/"

    // MARK: - 抓取（一次抓取，两条链路共享，避免重复请求）

    static func fetchPage(urlString: String, onProgress: @escaping (Double) -> Void = { _ in }) async throws -> Page {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FetchError.invalidURL }
        if !trimmed.hasPrefix("http://") && !trimmed.hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        guard let pageURL = URL(string: trimmed), pageURL.host != nil else {
            throw FetchError.invalidURL
        }
        onProgress(0.05)
        var request = URLRequest(url: pageURL)
        request.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 30
        let (pageData, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
            throw FetchError.fetchFailed("HTTP \(http.statusCode)")
        }
        onProgress(0.2)
        let html = decodeToString(pageData)
        return Page(html: html, url: pageURL, title: extractTitle(from: html))
    }

    // MARK: - 判别

    /// 根据 HTML 特征判断应走哪条链路。
    static func analyze(html: String) -> Decision {
        let hasJsContent = html.range(of: "id=\"js_content\"", options: .caseInsensitive) != nil
            || html.range(of: "id='js_content'", options: .caseInsensitive) != nil
        let bodyFragment = contentRegion(from: html, hasJsContent: hasJsContent)
        let textLength = plainTextLength(bodyFragment)
        let imageCount = collectMmbizURLs(from: html).count
        let domImageCount = countImageTags(in: bodyFragment)

        var score = 0
        var reasons: [String] = []

        // 强特征：正文几乎没有文字，却有成张图片 —— 典型纯图片教程
        if textLength < 150 && imageCount >= 4 {
            score += 45
            reasons.append("正文文字极少")
        }
        // 无 #js_content 容器但含多张图 —— 正文由 JS 渲染 / 图片直出
        if !hasJsContent && imageCount >= 3 {
            score += 25
            reasons.append("无标准正文容器")
        }
        // 图片地址远多于 <img> 标签 —— 图片藏在脚本或 JSON 数据中
        if imageCount >= max(5, domImageCount * 2) {
            score += 20
            reasons.append("图片内嵌于脚本")
        }
        if imageCount >= 8 && domImageCount <= 2 {
            score += 15
            reasons.append("多图长截图")
        }
        // 反向证据：存在大量正文文字，说明是图文混排文章
        if textLength >= 400 {
            score -= 40
            reasons.append("正文文字丰富")
        }
        if hasJsContent && textLength >= 150 {
            score -= 20
            reasons.append("有图文正文")
        }

        score = max(0, min(100, score))
        let grayZone = score > 40 && score < 60
        let route: Route = (score >= 60) ? .imagePages : .article
        let reasonText = reasons.isEmpty ? "按图文文章处理" : reasons.joined(separator: "、")
        return Decision(
            route: route,
            score: score,
            reason: reasonText,
            textLength: textLength,
            imageCount: imageCount,
            domImageCount: domImageCount,
            hasJsContent: hasJsContent,
            grayZoneHint: grayZone
        )
    }

    // MARK: - 特征统计

    /// 优先取 div#js_content 内容；不存在时返回空串（避免把 og:description / 导航文案算作正文）。
    private static func contentRegion(from html: String, hasJsContent: Bool) -> String {
        guard hasJsContent,
              let idRange = html.range(of: "id=\"js_content\"", options: .caseInsensitive)
                  ?? html.range(of: "id='js_content'", options: .caseInsensitive) else {
            return ""
        }
        var start = idRange.lowerBound
        while start > html.startIndex, html[start] != "<" {
            start = html.index(before: start)
        }
        guard let openGT = html[start...].firstIndex(of: ">") else { return "" }
        let contentStart = html.index(after: openGT)

        var depth = 1
        var pos = contentStart
        while pos < html.endIndex {
            guard let lt = html[pos...].firstIndex(of: "<") else { break }
            if html[lt...].hasPrefix("<!--") {
                if let end = html[lt...].range(of: "-->") { pos = end.upperBound } else { break }
                continue
            }
            guard let gt = html[lt...].firstIndex(of: ">") else { break }
            let inner = String(html[html.index(after: lt)..<gt])
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if inner.hasPrefix("/div") {
                depth -= 1
                if depth <= 0 { return String(html[contentStart..<lt]) }
            } else if inner == "div" || inner.hasPrefix("div ") {
                depth += 1
            }
            pos = html.index(after: gt)
        }
        return String(html[contentStart...])
    }

    /// 剔除 script/style/注释与 HTML 标签后的可见文字长度。
    private static func plainTextLength(_ fragment: String) -> Int {
        guard !fragment.isEmpty else { return 0 }
        var s = fragment
        for pattern in [
            "<script\\b[^>]*>[\\s\\S]*?</script>",
            "<style\\b[^>]*>[\\s\\S]*?</style>",
            "<!--[\\s\\S]*?-->"
        ] {
            if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                s = re.stringByReplacingMatches(in: s, options: [],
                    range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
            }
        }
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
        return s.components(separatedBy: .whitespacesAndNewlines)
            .joined().count
    }

    private static func countImageTags(in fragment: String) -> Int {
        guard let re = try? NSRegularExpression(pattern: "<img\\b[^>]*>", options: [.caseInsensitive]) else { return 0 }
        return re.matches(in: fragment, options: [],
                          range: NSRange(location: 0, length: (fragment as NSString).length)).count
    }

    private static func collectMmbizURLs(from html: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "https://mmbiz\\.qpic\\.cn/[^\\s'<>]+", options: [.caseInsensitive]) else {
            return []
        }
        let ns = html as NSString
        var seen = Set<String>()
        var result: [String] = []
        for m in re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) {
            var s = ns.substring(with: m.range).replacingOccurrences(of: "\\/", with: "/")
            let cut = CharacterSet(charactersIn: "\\,}]")
                .union(CharacterSet(charactersIn: String(UnicodeScalar(34))))
            while let last = s.last, cut.contains(last.unicodeScalars.first!) { s.removeLast() }
            if !s.isEmpty, seen.insert(s).inserted { result.append(s) }
        }
        return result
    }

    // MARK: - 工具

    private static func decodeToString(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8), utf8.contains("<") { return utf8 }
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(0x63)))
        if let gbk = String(data: data, encoding: gbEncoding) { return gbk }
        return String(decoding: data, as: UTF8.self)
    }

    private static func extractTitle(from html: String) -> String? {
        let patterns = [
            "<h[12][^>]*class=\"[^\"]*rich_media_title[^\"]*\"[^>]*>(.*?)</h[12]>",
            "property=[\"']og:title[\"'][^>]*content=[\"']([^\"']+)[\"']",
            "content=[\"']([^\"']+)[\"'][^>]*property=[\"']og:title[\"']",
            "<title[^>]*>(.*?)</title>"
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { continue }
            let ns = html as NSString
            guard let m = re.firstMatch(in: html, options: [], range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges > 1 else { continue }
            let r = m.range(at: 1)
            guard r.location != NSNotFound else { continue }
            var text = ns.substring(with: r)
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
            text = text.components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }.joined(separator: " ")
            if !text.isEmpty { return text }
        }
        return nil
    }
}
