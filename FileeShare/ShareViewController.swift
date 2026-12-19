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

    // App Group 共享容器：扩展把分享内容写进去，主 App 启动/回前台时读取。
    // 这是比 URL scheme 回跳更可靠的数据通道——深链只用来唤起 App，
    // 数据本身落在共享容器里，不受冷启动 / Scene URL 丢失影响。
    private static let appGroupID = "group.com.filee.ios.shared"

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
            handOff(webURL: web)
            return
        }
        // 2) 文本里提取第一个链接
        if let text, let link = Self.firstURL(in: text) {
            handOff(webURL: link)
            return
        }
        // 3) 文件 URL（html / doc / pdf 等）
        if let fileURL = urls.first(where: { $0.isFileURL }) {
            handOff(fileURL: fileURL)
            return
        }
        statusLabel.text = "未识别到可转换的链接或文件"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    /// 可靠交接：双通道并行——
    /// 1) 写入 App Group 共享容器（主 App 启动/回前台读取，最可靠）；
    /// 2) 深链携带数据直接唤起（App Group 不可用时的兜底，如免费账号自签）。
    /// 两条路主 App 都能处理，且 VM 侧按 URL 去重/按状态覆盖，不会重复。
    private func handOff(webURL: URL) {
        Self.writeToAppGroup(["kind": "url", "value": webURL.absoluteString])
        // 兜底2：共享剪贴板（ad-hoc 自签下最可靠，不依赖任何 entitlement）
        UIPasteboard.general.string = "FILEE_SHARE_URL:" + webURL.absoluteString
        // 兜底3：URL 编码进深链 query
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "url", value: webURL.absoluteString)]
        openMainApp(deepLink: c?.url)
    }

    private func handOff(fileURL: URL) {
        // 文件先复制到 App Group 容器，主 App 直接从共享目录读取（跨进程 file:// 权限不可靠）
        var payload: [String: String] = ["kind": "file", "value": fileURL.absoluteString]
        if let container = Self.appGroupContainerURL {
            let inbox = container.appendingPathComponent("Inbox", isDirectory: true)
            try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let name = fileURL.lastPathComponent.isEmpty ? "shared-\(Int(Date().timeIntervalSince1970))" : fileURL.lastPathComponent
            let dest = inbox.appendingPathComponent(name)
            let didStart = fileURL.startAccessingSecurityScopedResource()
            let ok = (try? FileManager.default.copyItem(at: fileURL, to: dest)) != nil
                || ((try? Data(contentsOf: fileURL)).flatMap { try? $0.write(to: dest) } != nil)
            if didStart { fileURL.stopAccessingSecurityScopedResource() }
            if ok { payload["value"] = dest.path }
        }
        Self.writeToAppGroup(payload)
        // 兜底2：共享剪贴板写文件路径
        UIPasteboard.general.string = "FILEE_SHARE_FILE:" + (payload["value"] ?? fileURL.absoluteString)
        // 兜底3：文件路径编码进深链 query
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "file", value: payload["value"] ?? fileURL.absoluteString)]
        openMainApp(deepLink: c?.url)
    }

    private static var appGroupContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// 把交接数据写入 App Group 的 UserDefaults（带时间戳，主 App 据此判新旧）
    private static func writeToAppGroup(_ payload: [String: String]) {
        guard let defaults = UserDefaults(suiteName: appGroupID) else { return }
        var item = payload
        item["ts"] = String(Date().timeIntervalSince1970)
        defaults.set(item, forKey: "pendingHandoff")
        defaults.synchronize()
    }

    /// 唤起主 App：优先用带数据的深链（App Group 不可用时的兜底），否则用纯信号。
    private func openMainApp(deepLink: URL?) {
        statusLabel.text = "已交给 Filee 处理"
        let signal = deepLink ?? URL(string: "filee://open")!
        extensionContext?.open(signal) { [weak self] _ in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
        // 兜底：无论 open 回调是否触发，1.5s 后都关闭扩展，避免卡在扩展界面
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    private static func firstURL(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length))
        return matches.compactMap { $0.url }.first(where: { ["http", "https"].contains($0.scheme?.lowercased() ?? "") })
    }
}
