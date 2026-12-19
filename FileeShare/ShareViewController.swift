import UIKit
import UniformTypeIdentifiers

/// Filee 分享扩展：让 Filee 出现在微信/浏览器等 App 的「用其他应用打开 / 分享」面板。
///
/// 关键点：iOS 要让第三方 App 出现在系统分享面板的 App 图标区，主 App 仅注册 URL Scheme
/// 是不够的——必须提供 Share Extension。扩展接收分享的 URL / 文本 / 文件后：
///   - 网页链接（http/https，含 mp.weixin.qq.com 文章）：编码到 filee://open?url= 深链，
///     通过 extensionContext.open 回跳主 App，由主 App 抓取转换；
///   - 文件（html/doc/pdf 等）：写入 App Group 共享目录，回跳 filee://open?file= 让主 App 导入。
///
/// 分享面板里展示的图标来自 CFBundleDisplayName / NSExtension 配置，见 project.yml。
final class ShareViewController: UIViewController {

    // App Group 未启用时退化为 URL scheme 直传，保证自签也能用。
    private static let appGroupID: String? = nil

    private let statusLabel: UILabel = {
        let l = UILabel()
        l.text = "正在交给 Filee…"
        l.textAlignment = .center
        l.textColor = .secondaryLabel
        l.font = .systemFont(ofSize: 15, weight: .medium)
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
        ])
        handleInput()
    }

    private func handleInput() {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let group = DispatchGroup()
        var collectedURLs: [URL] = []
        var collectedText: String?
        let lock = NSLock()

        for item in items {
            for provider in item.attachments ?? [] {
                // 网页链接 / URL
                if provider.hasItemConformingToTypeIdentifier("public.url") {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: "public.url", options: nil) { obj, _ in
                        let url = obj as? URL ?? (obj as? String).flatMap(URL.init(string:))
                        if let u = url { lock.lock(); collectedURLs.append(u); lock.unlock() }
                        group.leave()
                    }
                }
                // 纯文本（部分 App 分享文章时传标题+链接文本）
                else if provider.hasItemConformingToTypeIdentifier("public.plain-text") {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: "public.plain-text", options: nil) { obj, _ in
                        if let s = obj as? String { lock.lock(); collectedText = s; lock.unlock() }
                        group.leave()
                    }
                }
                // 网页快照 / HTML
                else if provider.hasItemConformingToTypeIdentifier("public.html") {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: "public.html", options: nil) { obj, _ in
                        if let u = obj as? URL { lock.lock(); collectedURLs.append(u); lock.unlock() }
                        group.leave()
                    }
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.dispatch(urls: collectedURLs, text: collectedText)
        }
    }

    private func dispatch(urls: [URL], text: String?) {
        // 1) 优先处理网页链接
        if let web = urls.first(where: { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }) {
            openMainApp(deepLink: Self.webDeepLink(web))
            return
        }
        // 2) 文本里提取第一个链接
        if let text, let link = Self.firstURL(in: text) {
            openMainApp(deepLink: Self.webDeepLink(link))
            return
        }
        // 3) 文件 URL（html / doc / pdf 等）——直接以深链传给主 App 导入
        if let fileURL = urls.first(where: { $0.isFileURL }) {
            openMainApp(deepLink: Self.fileDeepLink(fileURL))
            return
        }
        statusLabel.text = "未识别到可转换的链接或文件"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    private func openMainApp(deepLink: URL?) {
        guard let url = deepLink else {
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            return
        }
        statusLabel.text = "已交给 Filee 处理"
        extensionContext?.open(url) { [weak self] success in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            _ = success
        }
    }

    // MARK: - 深链构造

    private static func webDeepLink(_ url: URL) -> URL? {
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        return c?.url
    }

    private static func fileDeepLink(_ url: URL) -> URL? {
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "file", value: url.absoluteString)]
        return c?.url
    }

    private static func firstURL(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length))
        return matches.compactMap { $0.url }.first(where: { ["http", "https"].contains($0.scheme?.lowercased() ?? "") })
    }
}
