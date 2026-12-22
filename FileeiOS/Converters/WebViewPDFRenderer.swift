import Foundation
import UIKit
import WebKit

/// 用 iOS 原生 WebKit 把 HTML 渲染成高保真 A4 PDF。
///
/// 为什么替换旧的 HTMLRichParser + Core Graphics 逐字绘制：
/// - 手写解析器只认识有限标签，遇到 Flex/Grid/绝对定位/现代 CSS 就丢失或错位；
/// - 逐字折行即使加了跨 run 累积宽度，也难与浏览器真实排版一致，长文本反复超界。
/// WKWebView 是真正的浏览器内核，原生支持 CSS/Flex/Grid/字体/图片/分页，
/// 配合注入的"打印友好 CSS"与 UIPrintPageRenderer，输出与网页/微信文章排版一致。
///
/// 全程在主线程异步执行（WKWebView 必须在主线程），由调用方 `await`。
@MainActor
enum WebViewPDFRenderer {

    enum RenderError: LocalizedError {
        case loadFailed(String)
        case emptyPDF
        var errorDescription: String? {
            switch self {
            case .loadFailed(let m): return "网页加载失败：\(m)"
            case .emptyPDF:          return "未能从网页生成 PDF（内容为空）"
            }
        }
    }

    // A4 尺寸（point）
    private static let paperWidth: CGFloat = 595.2
    private static let paperHeight: CGFloat = 841.8
    private static let marginPt: CGFloat = 34 // 约 12mm

    /// 把本地 HTML 文件渲染为 A4 PDF。
    /// - source: 本地 HTML（微信文章是自包含、图片已 base64 内联的版本）
    /// - dest:   输出 PDF 路径
    static func render(source: URL, to dest: URL) async throws {
        let fm = FileManager.default
        let raw = try Data(contentsOf: source)
        let decoded = String(data: raw, encoding: .utf8) ?? String(decoding: raw, as: UTF8.self)
        let html = injectPrintStyles(decoded)

        try await renderHTML(html, baseURL: source.deletingLastPathComponent(), to: dest, fm: fm)
    }

    /// v1.8.2：把已组装好的完整 HTML（如 MarkdownToHTML 输出的精排版文档）渲染为 A4 PDF。
    /// 与 render(source:) 的区别：调用方已提供完整 HTML（含自己的 <style>），
    /// 这里只追加"防超界兜底"样式（温和版），不覆盖正文排版。
    /// - html:    完整 HTML 文档字符串
    /// - baseURL: 解析相对路径图片的基准目录
    /// - dest:    输出 PDF 路径
    static func renderHTML(_ html: String, baseURL: URL, to dest: URL) async throws {
        try await renderHTML(injectGuardedStyles(html), baseURL: baseURL, to: dest, fm: FileManager.default)
    }

    /// 温和版兜底样式：只防超界/裁切，不碰字体、字号、颜色、背景（保留 Markdown 自带排版）。
    private static func injectGuardedStyles(_ html: String) -> String {
        let css = """
        <style id="filee-guard-css">
        html, body { max-width: none !important; width: auto !important; }
        body * { max-width: 100% !important; box-sizing: border-box !important; }
        img { max-width: 100% !important; height: auto !important; }
        pre, code { white-space: pre-wrap !important; word-break: break-word !important; }
        p, div, li, td, th, span { overflow-wrap: break-word !important; }
        table { max-width: 100% !important; }
        h1, h2, h3, h4, h5, h6 { break-after: avoid; page-break-after: avoid; }
        figure, table, pre, blockquote { break-inside: avoid; page-break-inside: avoid; }
        </style>
        """
        if let range = html.range(of: "</head>", options: .caseInsensitive) {
            var s = html
            s.insert(contentsOf: css, at: range.lowerBound)
            return s
        }
        if let range = html.range(of: "<body", options: .caseInsensitive) {
            var s = html
            s.insert(contentsOf: css, at: range.lowerBound)
            return s
        }
        return css + html
    }

    /// 内部统一渲染流程：写临时 HTML → WKWebView 加载 → 等图片 → 分页输出 PDF。
    private static func renderHTML(_ html: String, baseURL: URL, to dest: URL, fm: FileManager) async throws {
        let sourceDir = baseURL
        // 写到源目录同级临时文件：相对路径图片 / 本地资源仍可加载（微信文章图片是 data URI，不受影响）。
        let tempURL = sourceDir.appendingPathComponent(".filee-print-\(UUID().uuidString).html")
        var useFile = false
        if (try? html.write(to: tempURL, atomically: true, encoding: .utf8)) != nil {
            useFile = true
        }
        defer { if useFile { try? fm.removeItem(at: tempURL) } }

        // 离屏 WebView，宽度取可打印区宽度，使 CSS 像素与打印 pt 接近 1:1。
        let webView = WKWebView(frame: CGRect(
            x: 0, y: 0,
            width: paperWidth - marginPt * 2,
            height: paperHeight - marginPt * 2
        ))
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false

        // 关键：navigationDelegate 是 weak，delegate 必须由本作用域强引用同时到加载结束，
        // 否则会在 continuation 等待期间被释放，导致回调丢失、永久挂起。
        let delegate = NavigationDelegate()
        webView.navigationDelegate = delegate

        if useFile {
            try await loadFile(webView, url: tempURL, accessDir: sourceDir, delegate: delegate)
        } else {
            try await loadString(webView, html: html, baseURL: sourceDir, delegate: delegate)
        }

        await waitForImages(webView)
        // 等一帧 reflow，避免分页时内容尚未布局完成。
        try? await Task.sleep(nanoseconds: 250_000_000)

        let pdf = renderPDF(webView: webView)
        guard pdf.count > 100 else { throw RenderError.emptyPDF }
        try pdf.write(to: dest)
    }

    // MARK: - 加载（异步桥接）

    private static func loadFile(_ webView: WKWebView, url: URL, accessDir: URL,
                                 delegate: NavigationDelegate) async throws {
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.continuation = cont
                webView.loadFileURL(url, allowingReadAccessTo: accessDir)
            }
        } catch {
            throw RenderError.loadFailed(error.localizedDescription)
        }
    }

    private static func loadString(_ webView: WKWebView, html: String, baseURL: URL,
                                   delegate: NavigationDelegate) async throws {
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.continuation = cont
                webView.loadHTMLString(html, baseURL: baseURL)
            }
        } catch {
            throw RenderError.loadFailed(error.localizedDescription)
        }
    }

    /// 等所有图片 decode 完成（微信文章图片为内联 data URI，通常很快）。
    private static func waitForImages(_ webView: WKWebView) async {
        let js = "Array.from(document.images).every(function(i){return i.complete;})"
        for _ in 0..<30 {
            let result = try? await webView.evaluateJavaScript(js)
            if let done = result as? Bool, done { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: - 分页输出 PDF

    private static func renderPDF(webView: WKWebView) -> Data {
        let pageRenderer = UIPrintPageRenderer()
        pageRenderer.addPrintFormatter(webView.viewPrintFormatter(), startingAtPageAt: 0)

        let paperRect = CGRect(x: 0, y: 0, width: paperWidth, height: paperHeight)
        let printableRect = paperRect.insetBy(dx: marginPt, dy: marginPt)
        // paperRect / printableRect 是 UIPrintPageRenderer 的私有属性，社区通行 KVC 设置法。
        pageRenderer.setValue(paperRect, forKey: "paperRect")
        pageRenderer.setValue(printableRect, forKey: "printableRect")

        let pdfRenderer = UIGraphicsPDFRenderer(bounds: paperRect)
        return pdfRenderer.pdfData { ctx in
            for i in 0..<pageRenderer.numberOfPages {
                ctx.beginPage()
                pageRenderer.drawPage(at: i, in: ctx.pdfContextBounds)
            }
        }
    }

    // MARK: - 打印友好 CSS（消除超界 / 隐藏 / 字体问题）

    private static func injectPrintStyles(_ html: String) -> String {
        let css = """
        <style id="filee-print-css">
        @page { size: A4; margin: 12mm; }
        html, body {
          font-family: -apple-system, "PingFang SC", "Hiragino Sans GB", "Heiti SC", "Songti SC", sans-serif !important;
          font-size: 12pt !important;
          line-height: 1.65 !important;
          color: #1a1a1a !important;
          background: #ffffff !important;
          max-width: none !important;
          width: auto !important;
          margin: 0 !important;
          padding: 0 !important;
        }
        body * { max-width: 100% !important; box-sizing: border-box !important; }
        img { max-width: 100% !important; height: auto !important; }
        pre, code { white-space: pre-wrap !important; word-break: break-word !important; }
        p, div, li, td, th, span { overflow-wrap: break-word !important; word-break: break-word !important; }
        table { max-width: 100% !important; border-collapse: collapse !important; }
        .wrap, .container { max-width: none !important; }
        h1, h2, h3, h4, h5, h6 { break-after: avoid; page-break-after: avoid; }
        figure, .fig, table, pre, blockquote { break-inside: avoid; page-break-inside: avoid; }
        </style>
        """
        if let range = html.range(of: "</head>", options: .caseInsensitive) {
            var s = html
            s.insert(contentsOf: css, at: range.lowerBound)
            return s
        }
        if let range = html.range(of: "<body", options: .caseInsensitive) {
            var s = html
            s.insert(contentsOf: css, at: range.lowerBound)
            return s
        }
        return css + html
    }
}

// MARK: - WKWebView 加载回调桥接

private final class NavigationDelegate: NSObject, WKNavigationDelegate {
    var continuation: CheckedContinuation<Void, Error>?
    private var settled = false

    private func finish() {
        guard !settled else { return }
        settled = true
        continuation?.resume()
        continuation = nil
    }

    private func fail(_ error: Error) {
        guard !settled else { return }
        settled = true
        continuation?.resume(throwing: error)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(error)
    }
}
