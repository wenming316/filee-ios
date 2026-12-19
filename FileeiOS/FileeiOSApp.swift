import SwiftUI
import UIKit

// MARK: - AppDelegate：在最早生命周期拦截外部打开的文件 URL
// 冷启动（App 未运行，从微信/文件 App 点"用 Filee 打开"）时，
// SwiftUI 视图可能尚未建立，.onOpenURL 会丢失；AppDelegate 更早且可靠。
// 注意：不自定义 scene configuration，避免接管 SwiftUI 的 WindowGroup。
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// 冷启动兜底：分享扩展回跳 filee:// 时，若 App 尚未运行，
    /// URL 会放在 launchOptions[.url]，此时视图/Scene 还没建立，只能在这里捕获。
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let coordinator = ExternalFileCoordinator.shared
        if !coordinator.drainAppGroupHandoff() {
            // 自签环境 App Group 常失效，剪贴板是最可靠通道；冷启动也必须读一次。
            coordinator.drainClipboardHandoff()
        }
        if let url = launchOptions?[.url] as? URL {
            coordinator.enqueue([url])
        }
        return true
    }

    /// 热启动 / 后台回跳：App 已运行时走这里
    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        let coordinator = ExternalFileCoordinator.shared
        // 分享扩展回跳时优先读 App Group 共享容器（数据通道），深链仅作唤醒信号；
        // App Group 不可用时改读剪贴板（自签环境主通道）。
        if !coordinator.drainAppGroupHandoff() {
            coordinator.drainClipboardHandoff()
        }
        coordinator.enqueue([url])
        return true
    }

    // 说明：不要再自定义 configurationForConnecting / SceneDelegate。
    // SwiftUI 的 WindowGroup 依赖自己的 Scene 托管宿主视图，返回自定义
    // UISceneConfiguration(delegateClass:) 会破坏窗口创建（黑屏/无内容）。
    // 冷启动 URL 由上面的 launchOptions[.url] 兜底，热启动由 .onOpenURL + 本方法覆盖，已足够。
}

@main
struct FileeiOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var settingsStore = SettingsStore.shared
    @StateObject private var viewModel = ConversionViewModel(settingsStore: .shared)

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
                .environmentObject(settingsStore)
                // 热启动补充通道：App 已在前台/后台、View 已建立时，onOpenURL 可靠
                .onOpenURL { url in
                    ExternalFileCoordinator.shared.enqueue([url])
                }
        }
    }
}
