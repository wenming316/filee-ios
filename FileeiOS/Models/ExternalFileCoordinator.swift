import Foundation
import SwiftUI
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
}
