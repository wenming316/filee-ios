import SwiftUI
import UIKit

// MARK: - AppDelegate：在最早生命周期拦截外部打开的文件 URL
// 冷启动（App 未运行，从微信/文件 App 点"用 Filee 打开"）时，
// SwiftUI 视图可能尚未建立，.onOpenURL 会丢失；AppDelegate 更早且可靠。
// 注意：不自定义 scene configuration，避免接管 SwiftUI 的 WindowGroup。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        ExternalFileCoordinator.shared.enqueue([url])
        return true
    }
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
