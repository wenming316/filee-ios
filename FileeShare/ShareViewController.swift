import UIKit
import UniformTypeIdentifiers

/// Filee 分享扩展：让 Filee 出现在微信/浏览器等 App 的「用其他应用打开 / 分享」面板。
///
/// 关键修复（1.5.1）：
/// 旧版在异步回调里自动调用 extensionContext.open(filee://...) 后立即 completeRequest，
/// 自签环境下这个脱离用户交互的 open 极易静默失败，扩展随即被关闭，
/// 用户只看到「闪一下回微信」，主 App 从未被唤起，数据虽在剪贴板却无人读取。
/// 新版策略：
///   1) 先把数据落地到 App Group + 剪贴板（不依赖任何 entitlement，最可靠）；
///   2) 显示清晰界面与「打开 Filee」按钮，由用户点击（交互上下文）触发回跳，成功率最高；
///   3) 自动回跳仅作便利尝试，失败不关闭扩展，保留按钮与「回主屏幕手动打开」兜底说明。
final class ShareViewController: UIViewController {

    private static let appGroupID = "group.com.filee.ios.shared"

    /// 待回跳的深链（携带数据，App Group 不可用时仍能还原）
    private var pendingDeepLink: URL?
    /// 是否已成功回跳（避免重复 completeRequest）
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
        l.numberOfLines = 0
        l.textColor = .secondaryLabel
        l.font = .systemFont(ofSize: 14)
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

    private let hintLabel: UILabel = {
        let l = UILabel()
        l.text = "若点击后未跳转，请回主屏幕手动打开 Filee，内容已自动保存，会直接导入。"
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
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [iconView, titleLabel, detailLabel, openButton, hintLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        view.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 48),
            iconView.heightAnchor.constraint(equalToConstant: 48),

            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -20),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),

            openButton.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 8),
            openButton.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -8),
            openButton.heightAnchor.constraint(equalToConstant: 46),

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
        // 兜底：若某些 App 的 attachment 无法正常 load，1.2s 后仍给出可操作界面
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.pendingDeepLink == nil else { return }
            self.detailLabel.text = "未识别到链接或文件，可取消后重试"
            self.cancelButton.isHidden = false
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

    /// 数据先落地（App Group + 剪贴板），再准备回跳深链，最后展示可操作界面。
    private func handOff(webURL: URL) {
        let host = webURL.host ?? "链接"
        detailLabel.text = "已识别网页文章：" + host
        Self.writeToAppGroup(["kind": "url", "value": webURL.absoluteString])
        UIPasteboard.general.string = "FILEE_SHARE_URL:" + webURL.absoluteString
        var c = URLComponents(string: "filee://open")
        c?.queryItems = [URLQueryItem(name: "url", value: webURL.absoluteString)]
        prepareHandOff(deepLink: c?.url, label: "网页文章")
    }

    private func handOff(fileURL: URL) {
        detailLabel.text = "已识别文件：\(fileURL.lastPathComponent)"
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
        prepareHandOff(deepLink: c?.url, label: "文件")
    }

    private func prepareHandOff(deepLink: URL?, label: String) {
        pendingDeepLink = deepLink
        detailLabel.text = (detailLabel.text ?? "") + "（\(label)）"
        openButton.isHidden = false
        hintLabel.isHidden = false
        cancelButton.isHidden = true

        // 便利尝试：延迟一点做一次自动回跳（UI 已稳定）。失败不影响按钮继续可用。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.attemptOpen(auto: true)
        }
    }

    // MARK: - 回跳主 App
    @objc private func openButtonTapped() {
        attemptOpen(auto: false)
    }

    private func attemptOpen(auto: Bool) {
        guard let url = pendingDeepLink, !didHandOff else { return }
        let success = extensionContext?.open(url) { [weak self] ok in
            guard let self else { return }
            if ok {
                self.didHandOff = true
                self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            } else {
                DispatchQueue.main.async {
                    self.detailLabel.text = "自动跳转未成功，请再点一次「打开 Filee」"
                    self.hintLabel.text = "若仍无法跳转，请回主屏幕手动打开 Filee，内容已保存并会自动导入。"
                }
            }
        } ?? false

        // completion 在自签环境可能不回调：手动点击后 2s 仍未完成则给出兜底提示，但不关闭扩展
        if !auto {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, !self.didHandOff else { return }
                self.hintLabel.text = "如仍未跳转，请回主屏幕手动打开 Filee，内容会自动导入。"
            }
        }
        _ = success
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
