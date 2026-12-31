import Foundation
import UIKit

/// 扫描全能王分享链接 -> 原始扫描页 -> 单个 PDF。
///
/// 当前分享页使用 Nuxt：`#__NUXT_DATA__` 是 JSON 数组，页面原图 URL 作为字符串元素保存。
/// 不执行页面脚本、不依赖登录 Cookie，也不会把分享按钮和广告带入 PDF。
enum CamScannerPDFConverter {

    enum ConvertError: LocalizedError {
        case invalidURL
        case fetchFailed(String)
        case noPages
        case pageDownloadFailed([Int])
        case invalidImage(Int)
        case emptyPDF

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return "链接无效，请粘贴完整的扫描全能王分享地址"
            case .fetchFailed(let message):
                return "抓取扫描全能王文档失败：\(message)"
            case .noPages:
                return "未找到文档扫描页。链接可能已失效、需要访问密码，或页面结构已变化"
            case .pageDownloadFailed(let pages):
                return "第 \(pages.map(String.init).joined(separator: "、")) 页下载失败，为避免生成缺页 PDF，本次未输出文件"
            case .invalidImage(let page):
                return "第 \(page) 页图片无法识别，为避免生成缺页 PDF，本次未输出文件"
            case .emptyPDF:
                return "PDF 生成失败：没有可写入的页面"
            }
        }
    }

    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    static func supports(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == "camscanner.com" || host.hasSuffix(".camscanner.com")
    }

    static func convert(
        urlString: String,
        onProgress: @escaping (Double) -> Void = { _ in }
    ) async throws -> URL {
        var text = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.hasPrefix("http://") && !text.hasPrefix("https://") {
            text = "https://" + text
        }
        guard let pageURL = URL(string: text), supports(pageURL) else {
            throw ConvertError.invalidURL
        }
        onProgress(0.05)

        var request = URLRequest(url: pageURL)
        request.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.camscanner.com/", forHTTPHeaderField: "Referer")
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
            throw ConvertError.fetchFailed("HTTP \(http.statusCode)")
        }
        let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let title = extractTitle(from: html) ?? "扫描全能王文档"
        let imageURLs = extractImageURLs(from: html)
        guard !imageURLs.isEmpty else { throw ConvertError.noPages }
        onProgress(0.2)

        let images = try await downloadImages(imageURLs) { completed, total in
            onProgress(0.2 + 0.65 * Double(completed) / Double(total))
        }
        onProgress(0.9)

        let output = uniquePDFURL(title: title)
        try renderPDF(images: images, to: output)
        onProgress(1)
        return output
    }

    // MARK: - 页面解析

    /// Nuxt 的 devalue 数据本身即合法 JSON；只按数组原顺序读取字符串，保持扫描页顺序。
    static func extractImageURLs(from html: String) -> [String] {
        var candidates: [String] = []
        if let json = nuxtJSON(from: html),
           let data = json.data(using: .utf8),
           let root = try? JSONSerialization.jsonObject(with: data) as? [Any] {
            candidates.append(contentsOf: root.compactMap { $0 as? String })
        }
        if candidates.isEmpty {
            // 兼容旧版或后续页面：直接从 HTML 字符串中提取同一原图接口。
            candidates = rawMatches(
                pattern: #"https://[^\s\"'<>]+download_device_resize_jpg_v2\?[^\s\"'<>]+"#,
                in: html
            )
        }

        var seen = Set<String>()
        var urls: [String] = []
        for candidate in candidates {
            guard candidate.contains("download_device_resize_jpg_v2") else { continue }
            let cleaned = cleanURL(candidate)
            guard cleaned.hasPrefix("https://"), URL(string: cleaned) != nil else { continue }
            if seen.insert(cleaned).inserted { urls.append(cleaned) }
        }
        return urls
    }

    private static func nuxtJSON(from html: String) -> String? {
        firstCapture(
            pattern: #"<script\b[^>]*\bid=[\"']__NUXT_DATA__[\"'][^>]*>([\s\S]*?)</script>"#,
            in: html
        )?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractTitle(from html: String) -> String? {
        // 分享页标题由 streaming head 脚本注入，可能尚未出现在 <title> 标签中。
        if let raw = firstCapture(pattern: #"[\"']title[\"']\s*:\s*([\"'](?:\\.|[^\"'\\])*[\"'])"#, in: html),
           let title = decodeJSONString(raw), !title.isEmpty {
            return title
        }
        if let raw = firstCapture(pattern: #"<title[^>]*>([\s\S]*?)</title>"#, in: html) {
            let title = raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
        }
        return nil
    }

    private static func decodeJSONString(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
              let text = try? JSONSerialization.jsonObject(with: data) as? String else { return nil }
        return text.removingPercentEncoding ?? text
    }

    private static func cleanURL(_ raw: String) -> String {
        var value = raw
            .replacingOccurrences(of: "\\u0026", with: "&", options: .caseInsensitive)
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = CharacterSet(charactersIn: "\\,}]\"'")
        while let last = value.last, let scalar = last.unicodeScalars.first, trailing.contains(scalar) {
            value.removeLast()
        }
        return value
    }

    // MARK: - 下载与 PDF 输出

    private static func downloadImages(
        _ urls: [String],
        onProgress: (Int, Int) -> Void
    ) async throws -> [(Int, Data)] {
        // 注意：子任务闭包用 try? 不抛错，因此 withTaskGroup 选择 non-throwing 重载，
        // body 内不能直接 throw——失败校验放到 group 外处理，否则编译器报 invalid conversion。
        var failed: [Int] = []
        let pages: [Int: Data] = try await withTaskGroup(of: (Int, Data?).self) { group in
            for (index, string) in urls.enumerated() {
                guard let url = URL(string: string) else { continue }
                group.addTask {
                    var request = URLRequest(url: url)
                    request.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
                    request.setValue("https://www.camscanner.com/", forHTTPHeaderField: "Referer")
                    request.setValue("image/avif,image/webp,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
                    request.timeoutInterval = 30
                    guard let (data, response) = try? await URLSession.shared.data(for: request),
                          !data.isEmpty else { return (index, nil) }
                    if let http = response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
                        return (index, nil)
                    }
                    return (index, data)
                }
            }
            var result: [Int: Data] = [:]
            var completed = 0
            for await (index, data) in group {
                completed += 1
                if let data { result[index] = data }
                onProgress(completed, urls.count)
            }
            return result
        }
        failed = urls.indices.filter { pages[$0] == nil }.map { $0 + 1 }
        guard failed.isEmpty else { throw ConvertError.pageDownloadFailed(failed) }
        return urls.indices.compactMap { index in
            guard let data = pages[index] else { return nil }
            return (index, data)
        }
    }

    /// 每次只把一张扫描图 decoded 到内存，避免 14+ 张 2000×3000 原图同时驻留。
    private static func renderPDF(images: [(Int, Data)], to output: URL) throws {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595.2, height: 841.8))
        let data = renderer.pdfData { context in
            for (index, imageData) in images {
                autoreleasepool {
                    guard let image = UIImage(data: imageData) else { return }
                    // 150dpi：2000×3000 像素对应约 960×1440pt，保留原始页面比例。
                    let bounds = CGRect(x: 0, y: 0, width: image.size.width * 0.48, height: image.size.height * 0.48)
                    context.beginPage(withBounds: bounds, pageInfo: [:])
                    image.draw(in: bounds)
                }
            }
        }
        guard data.count > 100 else { throw ConvertError.emptyPDF }
        // 如果某页无法解码，pdfData 会缺页；提前再次校验页数对应的图片可解码性。
        for (index, imageData) in images where UIImage(data: imageData) == nil {
            throw ConvertError.invalidImage(index + 1)
        }
        try data.write(to: output)
    }

    private static func uniquePDFURL(title: String) -> URL {
        let directory = AppSettings.outputDirectory()
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        var base = title.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.lowercased().hasSuffix(".pdf") { base = String(base.dropLast(4)) }
        if base.isEmpty { base = "扫描全能王文档" }
        base = String(base.prefix(80))
        let first = directory.appendingPathComponent(base + ".pdf")
        guard FileManager.default.fileExists(atPath: first.path) else { return first }
        return directory.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).pdf")
    }

    // MARK: - 正则工具

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        let range = match.range(at: 1)
        return range.location == NSNotFound ? nil : ns.substring(with: range)
    }

    private static func rawMatches(pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range)
        }
    }
}
