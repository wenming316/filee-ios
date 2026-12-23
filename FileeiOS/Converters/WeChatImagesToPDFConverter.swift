import Foundation
import UIKit
import PDFKit

/// 微信公众号文章「多图片 -> 单个 PDF」转换器（v1.8.3 新增）。
///
/// 与 WeChatArticleConverter 的区别：
///   - WeChatArticleConverter：抓正文 -> 自包含 HTML -> 浏览器内核排版 PDF（适合图文混排文章）。
///   - 本转换器：从整篇 HTML 提取全部 mmbiz 图片 -> 自动筛图 -> 每张图一页合成 PDF
///     （适合纯图片教程 / 步骤长截图，保留原图清晰度与顺序，不被 HTML 版式缩放拆页）。
///
/// 核心流程（与 weixin-article-pdf 技能全自动模式对齐）：
///   1) 桌面 UA + Referer 抓文章 HTML；
///   2) 全 HTML 正则提取 https://mmbiz.qpic.cn/... 图片地址并去重保序，
///      排除 og:image 封面；不依赖 div#js_content / <img data-src>，
///      因此正文由 JS 动态渲染、图片内嵌在脚本数据里的文章同样可用；
///   3) 带 Referer 并发下载图片（微信图床防盗链）；
///   4) 自动筛图：短边 < 600px 视为 logo/推广小图剔除；
///      64×64 灰度缩略图 MSE < 120 视为重复图剔除（解决封面/总览多张重复）；
///   5) 用 PDFKit 逐页合成单个 PDF，落盘到 AppSettings.outputDirectory()。
///
/// 全程在 App 内完成，不依赖服务端、浏览器内核或第三方账号/Cookie。
enum WeChatImagesToPDFConverter {

    // MARK: - 错误

    enum ConvertError: LocalizedError {
        case invalidURL
        case fetchFailed(String)
        case noImages(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL:            return "链接无效，请粘贴完整的微信公众号文章地址"
            case .fetchFailed(let msg):  return "抓取文章失败：\(msg)"
            case .noImages(let msg):     return msg
            }
        }
    }

    // MARK: - 常量

    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    private static let referer = "https://mp.weixin.qq.com/"
    /// 短边小于该值视为 logo / 推广小图
    static let minImageShortSide: CGFloat = 600
    /// 64×64 灰度缩略图均方误差小于该值视为重复图
    static let duplicateMSEThreshold: Double = 120.0
    private static let signatureSide = 64

    // MARK: - 对外入口

    /// 抓取公众号文章 -> 提取全部正文图片 -> 自动筛图 -> 合成单个 PDF，返回 PDF 本地 URL。
    static func convert(
        urlString: String,
        settings: AppSettings,
        onProgress: @escaping (Double) -> Void
    ) async throws -> URL {
        let page = try await WeChatArticleAnalyzer.fetchPage(urlString: urlString, onProgress: onProgress)
        return try await convert(page: page, settings: settings, onProgress: onProgress)
    }

    /// 复用已抓取的页面（自动判别器只需抓一次 HTML，两条链路共享，避免重复请求）。
    static func convert(
        page: WeChatArticleAnalyzer.Page,
        settings: AppSettings,
        onProgress: @escaping (Double) -> Void
    ) async throws -> URL {
        let html = page.html
        let title = page.title ?? "微信文章"

        // 2) 全 HTML 提取全部 mmbiz 图片地址（去重保序，排除 og:image 封面）
        let coverURL = coverImageURL(from: html)
        let allURLs = collectMmbizURLs(from: html)
        let imageURLs = allURLs.filter { $0 != coverURL }
        guard !imageURLs.isEmpty else {
            throw ConvertError.noImages("未在文章中找到可提取的图片（该链接可能需要微信内打开或已失效）")
        }
        onProgress(0.3)

        // 3) 并发下载（按原始下标保序）
        let downloaded = await downloadImages(imageURLs)
        onProgress(0.75)

        // 4) 解码 + 自动筛图（小图 + 重复图）
        let selected = selectImages(downloaded, settings: settings)
        guard !selected.isEmpty else {
            throw ConvertError.noImages("图片筛选后为空，请检查文章是否包含有效正文截图")
        }
        onProgress(0.85)

        // 5) 逐页合成 PDF
        let document = PDFDocument()
        for (index, image) in selected.enumerated() {
            autoreleasepool {
                let pageImage: UIImage
                if settings.maxImageDimension > 0 {
                    pageImage = scaled(image, maxDimension: settings.maxImageDimension) ?? image
                } else {
                    pageImage = image
                }
                if let page = PDFPage(image: pageImage) {
                    document.insert(page, at: index)
                }
            }
        }
        guard document.pageCount > 0 else {
            throw ConvertError.noImages("PDF 合成失败，没有可写入的页面")
        }

        // 6) 落盘（同名加时间戳，避免覆盖）
        let dir = AppSettings.outputDirectory()
        let base = sanitizeFileName(title)
        let url = uniquePDFURL(dir: dir, base: "微信多图-\(base)")
        guard document.write(to: url) else {
            throw ConvertError.fetchFailed("PDF 写入失败")
        }
        onProgress(1.0)
        return url
    }

    // MARK: - 图片收集

    /// 从整篇 HTML 提取全部 mmbiz 图片 URL，去重保序。
    /// 不依赖 <img> 标签或 #js_content，兼容 JS/JSON 数据型文章。
    private static func collectMmbizURLs(from html: String) -> [String] {
        let pattern = "https://mmbiz\\.qpic\\.cn/[^\\s'<>]+"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        let matches = re.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var result: [String] = []
        for m in matches {
            let raw = ns.substring(with: m.range)
            let cleaned = cleanURL(raw)
            if cleaned.isEmpty { continue }
            if seen.insert(cleaned).inserted { result.append(cleaned) }
        }
        return result
    }

    /// og:image 指向文章封面，通常不是教程正文图，需排除。
    private static func coverImageURL(from html: String) -> String? {
        guard let range = html.range(of: "og:image", options: .caseInsensitive) else { return nil }
        let tail = String(html[range.lowerBound...].prefix(400))
        return collectMmbizURLs(from: tail).first
    }

    /// 去掉 URL 尾部可能粘连的引号、反斜杠、JSON 分隔符等。
    private static func cleanURL(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\/", with: "/")
        // 34 = ASCII 双引号（用标量构造，避免字符串字面量里的直引号）
        let cut = CharacterSet(charactersIn: "\\,}]")
            .union(CharacterSet(charactersIn: String(UnicodeScalar(34))))
        while let last = s.last, cut.contains(last.unicodeScalars.first!) {
            s.removeLast()
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 下载 / 筛图

    private static func downloadImages(_ urls: [String]) async -> [(String, Data)] {
        guard !urls.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, Data?).self) { group in
            for (index, urlString) in urls.enumerated() {
                group.addTask {
                    guard let url = URL(string: urlString) else { return (index, nil) }
                    var req = URLRequest(url: url)
                    req.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
                    req.setValue(referer, forHTTPHeaderField: "Referer")
                    req.setValue("image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
                    req.timeoutInterval = 20
                    guard let (data, resp) = try? await URLSession.shared.data(for: req),
                          !data.isEmpty else { return (index, nil) }
                    if let http = resp as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
                        return (index, nil)
                    }
                    return (index, data)
                }
            }
            var byIndex: [Int: Data] = [:]
            for await (index, data) in group {
                if let data { byIndex[index] = data }
            }
            return byIndex.keys.sorted().compactMap { index in
                guard let data = byIndex[index] else { return nil }
                return (urls[index], data)
            }
        }
    }

    /// 筛图：剔除小尺寸 logo/推广图 + 64×64 灰度 MSE 重复图。
    private static func selectImages(
        _ downloaded: [(String, Data)],
        settings: AppSettings
    ) -> [UIImage] {
        var kept: [UIImage] = []
        var signatures: [[UInt8]] = []
        for (_, data) in downloaded {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            let image = UIImage(cgImage: cg)
            // 小图过滤
            if image.size.width < minImageShortSide || image.size.height < minImageShortSide {
                continue
            }
            guard let sig = grayscaleSignature(cg) else { continue }
            // 重复图过滤
            let isDuplicate = signatures.contains { mse(sig, $0) < duplicateMSEThreshold }
            if isDuplicate { continue }
            kept.append(image)
            signatures.append(sig)
        }
        return kept
    }

    /// 64×64 灰度缩略签名（与 Python 侧 Image.convert('L').resize((64,64)) 等价）
    private static func grayscaleSignature(_ cgImage: CGImage) -> [UInt8]? {
        let side = signatureSide
        var bytes = [UInt8](repeating: 0, count: side * side)
        let space = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side,
            space: space,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        return bytes
    }

    private static func mse(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var sum: Double = 0
        for i in 0..<a.count {
            let d = Double(a[i]) - Double(b[i])
            sum += d * d
        }
        return sum / Double(a.count)
    }

    /// 按最大边等比缩放（仅当 settings.maxImageDimension > 0 时调用）
    private static func scaled(_ image: UIImage, maxDimension: Int) -> UIImage? {
        let w = image.size.width
        let h = image.size.height
        let maxSide = max(w, h)
        guard maxSide > CGFloat(maxDimension), maxSide > 0 else { return image }
        let scale = CGFloat(maxDimension) / maxSide
        let size = CGSize(width: round(w * scale), height: round(h * scale))
        return UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - 标题与工具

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
            guard let re = try? NSRegularExpression(
                pattern: p, options: [.caseInsensitive, .dotMatchesLineSeparators]
            ) else { continue }
            let ns = html as NSString
            guard let m = re.firstMatch(in: html, options: [], range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges > 1 else { continue }
            let r = m.range(at: 1)
            guard r.location != NSNotFound else { continue }
            var text = ns.substring(with: r)
            text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&quot;", with: "\"")
            text = text.components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }.joined(separator: " ")
            if !text.isEmpty { return text }
        }
        return nil
    }

    private static func sanitizeFileName(_ s: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = s.components(separatedBy: invalid).joined(separator: "_")
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        return trimmed.isEmpty ? "微信文章" : String(trimmed.prefix(60))
    }

    private static func uniquePDFURL(dir: URL, base: String) -> URL {
        let url = dir.appendingPathComponent("\(base).pdf")
        if FileManager.default.fileExists(atPath: url.path) {
            return dir.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).pdf")
        }
        return url
    }
}
