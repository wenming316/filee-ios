import UIKit
import UniformTypeIdentifiers

/// Filee 分享扩展：让 Filee 出现在微信/浏览器等 App 的「用其他应用打开 / 分享」面板。
///
/// 关键修复（1.5.2）：
/// 自签（sideload）环境下两条自动通道都不可靠——
///   - 自定义 URL Scheme（filee://）回跳主 App 常被系统拒绝；
///   - iOS 16+ 跨 App「静默」读剪贴板会被粘贴权限拦截，返回空内容。
/// 因此改为以用户显式交互为主的可靠交接：
///   1) 收到内容后把纯链接/文件写进剪贴板，并把链接直接显示出来；
///   2) 提供「复制文章链接」按钮（用户点击复制，必成功）；
///   3) 提供「打开 Filee」按钮尝试回跳（成功则最快，失败也不影响复制兜底）；
///   4) 引导用户：打开 Filee 后点首页「从剪贴板导入」即可（用户点击时读剪贴板被系统允许）。
final class ShareViewController: UIViewController {

    private static let appGroupID = "group.com.filee.ios.shared"

    /// 分享进来的纯 URL 字符串（用于「复制链接」）
    private var shareValue: String?
    /// 待回跳的深链
    private var pendingDeepLink: URL?
    private var didHandOff = false

    // MARK: - UI
    private let iconView: UIImageView = {
        let iv = UIImageView(image: UIImage(systemName: "arrow.up.doc.on.clipboard"))
        iv.tintColor = .systemBlue
        iv.contentMode = .scaleAspectFit
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    private let titleLabel: UILabel = {
        let l = UILabel()
        l.text = "已收到分享内容"
        l.textAlignment = .center
        l.font = .systemFont(ofSize: 18, weight: .semibold)
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let detailLabel: UILabel = {
        let l = UILabel()
        l.text = "正在识别…"
        l.textAlignment = .center
        l.numberOfLines = 3
        l.textColor = .secondaryLabel
        l.font = .systemFont(ofSize: 13)
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let openButton: UIButton = {
        let b = UIButton(type: .system)
        b.setTitle("打开 Filee 继续转换", for: .normal)
        b.setTitleColor(.white, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        b.backgroundColor = .systemBlue
        b.layer.cornerRadius = 12
        b.isHidden = true
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let copyButton: UIButton = {
        let b = UIButton(type: .system)
        b.setTitle("复制文章链接", for: .normal)
        b.setTitleColor(.systemBlue, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        b.backgroundColor = .systemBlue.withAlphaComponent(0.10)
        b.layer.cornerRadius = 12
        b.isHidden = true
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    private let guideLabel: UILabel = {
        let l = UILabel()
        l.text = "若跳转失败：点上方「复制文章链接」，再打开 Filee，点首页「从剪贴板导入」。"
        l.textAlignment = .center
        l.numberOfLines = 0
        l.textColor = .tertiaryLabel
        l.font = .systemFont(ofSize: 12)
        l.isHidden = true
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()

    private let cancelButton: UIButton = {
        let b = UIButton(type: .system)
        b.setTitle("取消", for: .normal)
        b.setTitleColor(.secondaryLabel, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 14)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupUI()
        handleInput()
    }

    private func setupUI() {
        openButton.addTarget(self, action: #selector(openButtonTapped), for: .touchUpInside)
        copyButton.addTarget(self, action: #selector(copyButtonTapped), for: .touchUpInside)
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [iconView, titleLabel, detailLabel, openButton, copyButton, guideLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        view.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 44),
            iconView.heightAnchor.constraint(equalToConstant: 44),

            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -20),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),

            openButton.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 8),
            openButton.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -8),
            openButton.heightAnchor.constraint(equalToConstant: 46),

            copyButton.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 8),
            copyButton.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -8),
            copyButton.heightAnchor.constraint(equalToConstant: 42),

            guideLabel.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 8),
            guideLabel.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -8),

            cancelButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cancelButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
        ])
    }

    // MARK: - 接收分享数据
    private func handleInput() {
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let group = DispatchGroup()
        var collectedURLs: [URL] = []
        var collectedText: String?
        let lock = NSLock()

        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier("public.url") {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: "public.url", options: nil) { obj, _ in
                        let url = obj as? URL ?? (obj as? String).flatMap(URL.init(string:))
                        if let u = url { lock.lock(); collectedURLs.append(u); lock.unlock() }
                        group.leave()
                    }
                } else if provider.hasItemConformingToTypeIdentifier("public.plain-text") {
                    group.enter()
                    provider.loadItem(forTypeIdentifier: "public.plain-text", options: nil) { obj, _ in
                        if let s = obj as? String { lock.lock(); collectedText = s; lock.unlock() }
                        group.leave()
                    }
                } else if provider.hasItemConformingToTypeIdentifier("public.html") {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.shareValue == nil else { return }
            self.detailLabel.text = "未识别到链接或文件，可取消后重试"
        }
    }

    private func dispatch(urls: [URL], text: String?) {
        if let web = urls.first(where: { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }) {
            handOff(webURL: web)
            return
        }
        if let text, let link = Self.firstURL(in: text) {
            handOff(webURL: link)
            return
        }
        if let fileURL = urls.first(where: { $0.isFileURL }) {
            handOff(fileURL: fileURL)
            return
        }
        detailLabel.text = "未识别到可转换的链接或文件"
    }

    /// 数据先落地（App Group + 剪贴板），再展示可操作界面。
    private func handOff(webURL: URL) {
        shareValue = webURL.absoluteString
        let host = webURL.host ?? "链接"
        detailLabel.text = "已识别网页文章：" + host
        Self.writeToAppGroup(["kind": "url", "value": webURL.absoluteString])
        UIPasteboard.general.string = "FILEE_SHARE_URL:" + webURL.absoluteString
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "url", value: webURL.absoluteString)]
        prepareUI(deepLink: c?.url)
    }

    private func handOff(fileURL: URL) {
        shareValue = fileURL.absoluteString
        detailLabel.text = "已识别文件：" + fileURL.lastPathComponent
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
        UIPasteboard.general.string = "FILEE_SHARE_FILE:" + (payload["value"] ?? fileURL.absoluteString)
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "file", value: payload["value"] ?? fileURL.absoluteString)]
        prepareUI(deepLink: c?.url)
    }

    private func prepareUI(deepLink: URL?) {
        pendingDeepLink = deepLink
        openButton.isHidden = false
        copyButton.isHidden = false
        guideLabel.isHidden = false
        cancelButton.isHidden = true

        // 便利尝试：延迟做一次自动回跳（成功则最快）；失败不影响复制兜底。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.attemptOpen(auto: true)
        }
    }

    // MARK: - 按钮动作
    @objc private func copyButtonTapped() {
        guard let value = shareValue else { return }
        // 用户点击触发的复制一定成功；复制纯 URL，便于粘贴到 Filee 首页输入框。
        UIPasteboard.general.string = value
        detailLabel.text = "链接已复制，请打开 Filee 点「从剪贴板导入」"
    }

    @objc private func openButtonTapped() {
        attemptOpen(auto: false)
    }

    private func attemptOpen(auto: Bool) {
        guard let url = pendingDeepLink, !didHandOff else { return }
        extensionContext?.open(url) { [weak self] ok in
            guard let self else { return }
            if ok {
                self.didHandOff = true
                self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            } else {
                DispatchQueue.main.async {
                    self.detailLabel.text = "直接跳转未成功，请用下方「复制文章链接」"
                }
            }
        }
    }

    @objc private func cancelTapped() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    // MARK: - 工具
    private static var appGroupContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    private static func writeToAppGroup(_ payload: [String: String]) {
        guard let defaults = UserDefaults(suiteName: appGroupID) else { return }
        var item = payload
        item["ts"] = String(Date().timeIntervalSince1970)
        defaults.set(item, forKey: "pendingHandoff")
        defaults.synchronize()
    }

    private static func firstURL(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let matches = detector.matches(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length))
        return matches.compactMap { $0.url }.first(where: { ["http", "https"].contains($0.scheme?.lowercased() ?? "") })
    }
}
