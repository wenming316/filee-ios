import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 外部 App 通过「打开方式 / 分享」传入的文件 URL 中转站。
///
/// 背景：SwiftUI 的 `.onOpenURL` 挂在 View 上时，冷启动（App 尚未运行，
/// 从微信/文件 App 点"用 Filee 打开"）阶段视图还没建立，回调会丢失。
/// 因此用 AppDelegate（`application(_:open:options:)`）在更早的生命周期
/// 捕获 URL，暂存到这里；ContentView 出现后再统一取走处理。
final class ExternalFileCoordinator: ObservableObject {
    static let shared = ExternalFileCoordinator()

    @Published var pendingURLs: [URL] = []

    /// AppDelegate / onOpenURL 调用：把外部 URL 入队（去重）
    func enqueue(_ urls: [URL]) {
        for url in urls where !pendingURLs.contains(url) {
            pendingURLs.append(url)
        }
    }

    /// ContentView 调用：取走全部待处理 URL 并清空
    @discardableResult
    func drain() -> [URL] {
        let urls = pendingURLs
        pendingURLs.removeAll()
        return urls
    }
}
