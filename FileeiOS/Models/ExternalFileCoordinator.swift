import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 外部 App 通过「打开方式 / 分享」传入的文件 URL 中转站。
///
/// 背景：SwiftUI 的 `.onOpenURL` 挂在 View 上时，冷启动（App 尚未运行，
/// 从微信/文件 App 点"用 Filee 打开"）阶段视图还没建立，回调会丢失。
/// 因此用 AppDelegate（`application(_:open:options:)`）在更早的生命周期
/// 捕获 URL，暂存到这里；ContentView 出现后再统一取走处理。
///
/// 同时承载「分享状态提示」：外部内容一经到达立刻设置可见状态，
/// 让用户明确知道"Filee 收到了内容、正在处理、结果如何"，而不是静默无反馈。
final class ExternalFileCoordinator: ObservableObject {
    static let shared = ExternalFileCoordinator()

    @Published var pendingURLs: [URL] = []
    /// 分享/外部打开的可视状态，供首页横幅展示
    @Published var shareNotice: ShareNotice?

    /// 分享处理阶段
    enum NoticePhase {
        case received                       // 刚收到外部内容，准备处理
        case fetching                       // 正在抓取网页/文章
        case imported(title: String, count: Int) // 已加入转换队列（可直接转换）
        case failed(String)                 // 处理失败
    }

    struct ShareNotice: Identifiable {
        let id = UUID()
        var phase: NoticePhase
        var source: String = "外部应用"
    }

    /// AppDelegate / onOpenURL 调用：把外部 URL 入队（去重）
    func enqueue(_ urls: [URL]) {
        let valid = urls.filter { !pendingURLs.contains($0) }
        pendingURLs.append(contentsOf: valid)
        // 一收到外部内容就给出可见状态（即使视图尚未建立，状态也在单例中）
        if !valid.isEmpty, shareNotice == nil {
            shareNotice = ShareNotice(phase: .received)
        }
    }

    /// ContentView 调用：取走全部待处理 URL 并清空
    @discardableResult
    func drain() -> [URL] {
        let urls = pendingURLs
        pendingURLs.removeAll()
        return urls
    }

    /// 更新分享处理进度/结果（VM 在处理链路上调用）
    func updateNotice(_ phase: NoticePhase) {
        var notice = shareNotice ?? ShareNotice(phase: .received)
        notice.phase = phase
        shareNotice = notice
    }

    /// 关闭提示横幅
    func dismissNotice() {
        shareNotice = nil
    }

    // MARK: - App Group 共享容器交接（分享扩展 -> 主 App 的可靠通道）

    private static let appGroupID = "group.com.filee.ios.shared"
    private static let handoffKey = "pendingHandoff"

    /// 从 App Group 读取分享扩展写入的交接数据，转成 URL 入队。
    /// 在 App 启动、回到前台、onOpenURL 三处调用，确保不漏。
    @discardableResult
    func drainAppGroupHandoff() -> Bool {
        guard let defaults = UserDefaults(suiteName: Self.appGroupID),
              let item = defaults.dictionary(forKey: Self.handoffKey) as? [String: String],
              let kind = item["kind"], let value = item["value"] else {
            return false
        }
        // 先清除，避免重复处理
        defaults.removeObject(forKey: Self.handoffKey)
        defaults.synchronize()

        var url: URL?
        if kind == "url", value.hasPrefix("http") {
            url = URL(string: value)
        } else if kind == "file" {
            // 共享容器里的文件路径 / 或 file:// URL
            if value.hasPrefix("file://") {
                url = URL(string: value)
            } else {
                url = URL(fileURLWithPath: value)
            }
        }
        guard let url else { return false }
        enqueue([url])
        return true
    }

    /// 兜底通道：从共享剪贴板读取带标记的内容（ad-hoc 自签下 App Group 可能失效，
    /// 剪贴板是唯一不依赖签名权限的跨进程通道）。读取后立即清除标记避免重复。
    /// 静默调用（App 启动/回前台）可能被 iOS 16+ 粘贴权限拦截，此时不清除标记，
    /// 留给「从剪贴板导入」按钮（用户交互上下文）再读。
    @discardableResult
    func drainClipboardHandoff() -> Bool {
        guard let text = UIPasteboard.general.string,
              text.hasPrefix("FILEE_SHARE_URL:") || text.hasPrefix("FILEE_SHARE_FILE:") else {
            return false
        }
        let isFile = text.hasPrefix("FILEE_SHARE_FILE:")
        let marker = isFile ? "FILEE_SHARE_FILE:" : "FILEE_SHARE_URL:"
        let value = String(text.dropFirst(marker.count))
        UIPasteboard.general.string = ""

        let url: URL?
        if isFile {
            url = value.hasPrefix("file://") ? URL(string: value) : URL(fileURLWithPath: value)
        } else {
            url = URL(string: value)
        }
        guard let url else { return false }
        enqueue([url])
        return true
    }

    /// 用户点击「从剪贴板导入」时调用（交互上下文，读取被系统允许）。
    /// 兼容三种内容：带 FILEE_SHARE_URL: / FILEE_SHARE_FILE: 标记，或纯 http/https 链接。
    /// 返回导入的 URL 数量，供 UI 判断给出成功/失败反馈。
    @discardableResult
    func importFromClipboard() -> Int {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return 0 }
        var url: URL?
        if text.hasPrefix("FILEE_SHARE_URL:") {
            url = URL(string: String(text.dropFirst("FILEE_SHARE_URL:".count)))
        } else if text.hasPrefix("FILEE_SHARE_FILE:") {
            let value = String(text.dropFirst("FILEE_SHARE_FILE:".count))
            url = value.hasPrefix("file://") ? URL(string: value) : URL(fileURLWithPath: value)
        } else if text.hasPrefix("http://") || text.hasPrefix("https://") {
            url = URL(string: text)
        }
        guard let url else { return 0 }
        UIPasteboard.general.string = ""
        enqueue([url])
        return 1
    }
}
