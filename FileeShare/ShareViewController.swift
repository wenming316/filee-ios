import UIKit
import UniformTypeIdentifiers

/// Filee 分享扩展：让 Filee 出现在微信/文件 App 等「分享 / 用其他应用打开」面板。
///
/// 关键修复（1.6.1）：
/// 自签（ad-hoc）环境下，分享扩展与主 App 是两个独立沙盒，三条自动通道全部失效：
///   - App Group 容器：entitlement 未随 ad-hoc profile 签入，containerURL 访问失败；
///   - 自定义 URL Scheme 回跳：系统拒绝打开；
///   - 剪贴板传"文件路径"：路径指向扩展沙盒，主 App 读不到文件本体。
/// 因此文件分享改为：**在扩展内把文件内容读出来 -> Base64 编码进剪贴板**，
/// 主 App 的「从剪贴板导入」解码还原成真实文件，完全不依赖跨进程路径。
/// 网页链接仍走「复制文章链接」（纯文本，剪贴板可靠）。
final class ShareViewController: UIViewController {

    private static let appGroupID = "group.com.filee.ios.shared"
    /// 文件 Base64 剪贴板标记
    static let b64Marker = "FILEE_SHARE_B64:"
    /// 单文件上限（原始字节）：Base64 膨胀 33%，过大不宜放剪贴板
    private static let maxFileBytes = 20 * 1024 * 1024

    /// 采集状态（引用类型，便于异步回调内修改）
    private final class CollectState {
        let group = DispatchGroup()
        let lock = NSLock()
        var webURL: URL?
        var fileData: Data?
        var fileName: String?
        var text: String?

        func setWeb(_ u: URL) {
            lock.lock(); if webURL == nil { webURL = u }; lock.unlock()
        }
        func setFile(data: Data?, name: String?) {
            lock.lock()
            if fileData == nil, let d = data { fileData = d; fileName = name }
            lock.unlock()
        }
        func setText(_ s: String) {
            lock.lock(); if text == nil { text = s }; lock.unlock()
        }
    }

    private var shareValue: String?
    private var isFileShare = false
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
        b.setTitle("复制内容", for: .normal)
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
        l.text = "文章：点「复制文章链接」→ 打开 Filee → 首页「检查外部文件」。文件请在「文件」App 里选 Filee 用「用其他应用打开」，会自动导入。"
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
        let state = CollectState()

        for item in items {
            for provider in item.attachments ?? [] {
                // 1) 文件（带 URL）：读出文件内容本体，而不是只留路径
                if provider.hasItemConformingToTypeIdentifier("public.file-url") {
                    state.group.enter()
                    provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { obj, _ in
                        let url = obj as? URL ?? (obj as? String).flatMap(URL.init(string:))
                        if let url, url.isFileURL {
                            let scoped = url.startAccessingSecurityScopedResource()
                            let data = try? Data(contentsOf: url)
                            if scoped { url.stopAccessingSecurityScopedResource() }
                            state.setFile(data: data, name: url.lastPathComponent)
                        }
                        state.group.leave()
                    }
                }
                // 2) 网页链接（http/https）
                else if provider.hasItemConformingToTypeIdentifier("public.url") {
                    state.group.enter()
                    provider.loadItem(forTypeIdentifier: "public.url", options: nil) { obj, _ in
                        var u: URL?
                        if let url = obj as? URL, !url.isFileURL { u = url }
                        else if let s = obj as? String { u = URL(string: s) }
                        if let u, ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
                            state.setWeb(u)
                        }
                        state.group.leave()
                    }
                }
                // 3) 纯文本（从中探测链接）
                else if provider.hasItemConformingToTypeIdentifier("public.plain-text") {
                    state.group.enter()
                    provider.loadItem(forTypeIdentifier: "public.plain-text", options: nil) { obj, _ in
                        if let s = obj as? String { state.setText(s) }
                        state.group.leave()
                    }
                }
                // 4) 原始数据（文件 App 某些分享只给 Data）
                else if provider.hasItemConformingToTypeIdentifier("public.data") {
                    state.group.enter()
                    provider.loadItem(forTypeIdentifier: "public.data", options: nil) { obj, _ in
                        state.setFile(data: obj as? Data, name: provider.suggestedName)
                        state.group.leave()
                    }
                }
            }
        }

        state.group.notify(queue: .main) { [weak self] in
            self?.dispatch(state: state)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.shareValue == nil else { return }
            self.detailLabel.text = "未识别到链接或文件，可取消后重试"
        }
    }

    private func dispatch(state: CollectState) {
        if let web = state.webURL {
            handOff(webURL: web)
            return
        }
        if let text = state.text, let link = Self.firstURL(in: text) {
            handOff(webURL: link)
            return
        }
        if let data = state.fileData {
            handOff(fileData: data, name: state.fileName)
            return
        }
        detailLabel.text = "未识别到可转换的链接或文件"
    }

    /// 网页链接：纯文本可可靠放剪贴板
    private func handOff(webURL: URL) {
        isFileShare = false
        shareValue = webURL.absoluteString
        let host = webURL.host ?? "链接"
        detailLabel.text = "已识别网页文章：" + host
        copyButton.setTitle("复制文章链接", for: .normal)
        UIPasteboard.general.string = "FILEE_SHARE_URL:" + webURL.absoluteString
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "url", value: webURL.absoluteString)]
        prepareUI(deepLink: c?.url)
    }

    /// 文件：内容本体 Base64 进剪贴板（自签环境下唯一可靠的跨进程通道）
    private func handOff(fileData: Data, name: String?) {
        isFileShare = true
        guard fileData.count <= Self.maxFileBytes else {
            titleLabel.text = "文件过大"
            detailLabel.text = "文件超过 \(Self.maxFileBytes / 1024 / 1024)MB，无法经剪贴板传递；请保存到「文件」App 后用 Filee 打开。"
            copyButton.setTitle("复制内容", for: .normal)
            prepareUI(deepLink: nil)
            return
        }
        let fileName = (name?.isEmpty == false) ? name! : "shared-\(Int(Date().timeIntervalSince1970))"
        let b64 = fileData.base64EncodedString()
        var json = ""
        if let jd = try? JSONSerialization.data(withJSONObject: ["name": fileName, "data": b64], options: []),
           let s = String(data: jd, encoding: .utf8) {
            json = s
        }
        let payload = Self.b64Marker + json
        shareValue = payload
        detailLabel.text = "已收到文件：\(fileName)（\(fileData.count / 1024) KB），点下方复制后导入。"
        copyButton.setTitle("复制文件内容", for: .normal)
        UIPasteboard.general.string = payload
        // 纯唤醒信号，数据走剪贴板；不敢把 Base64 塞进深链/UserDefaults（体积过大）
        prepareUI(deepLink: URL(string: "filee://open"))
    }

    private func prepareUI(deepLink: URL?) {
        pendingDeepLink = deepLink
        openButton.isHidden = false
        copyButton.isHidden = false
        guideLabel.isHidden = false
        cancelButton.isHidden = true

        // 便利尝试：延迟做一次自动回跳（成功则最快）；失败不影响复制兜底。
        if deepLink != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.attemptOpen(auto: true)
            }
        }
    }

    // MARK: - 按钮动作
    @objc private func copyButtonTapped() {
        guard let value = shareValue else { return }
        // 用户点击触发的复制一定成功
        UIPasteboard.general.string = value
        detailLabel.text = isFileShare
            ? "文件内容已复制，打开 Filee 点首页「从剪贴板导入」。"
            : "链接已复制，打开 Filee 点首页「从剪贴板导入」。"
    }

    @objc private func openButtonTapped() {
        attemptOpen(auto: false)
    }

    private func attemptOpen(auto: Bool) {
        guard let url = pendingDeepLink, !didHandOff else { return }
        extensionContext?.open(url) { [weak self] ok in
            guard let self = self else { return }
            if ok {
                self.didHandOff = true
                self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            } else {
                DispatchQueue.main.async {
                    self.detailLabel.text = self.isFileShare
                        ? "跳转未成功，请点「复制文件内容」，打开 Filee 后点「从剪贴板导入」。"
                        : "跳转未成功，请点「复制文章链接」，打开 Filee 后点「从剪贴板导入」。"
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
