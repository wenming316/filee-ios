import SwiftUI

@main
struct FileeiOSApp: App {
    @StateObject private var settingsStore = SettingsStore.shared
    @StateObject private var viewModel = ConversionViewModel(settingsStore: .shared)

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
                .environmentObject(settingsStore)
                // 其他 App「打开方式 / 分享」把文件交给 Filee 时，
                // 复制到 App 自有目录并加入转换队列（保留 security scope 内的读取）。
                .onOpenURL { url in
                    viewModel.importExternalFiles([url])
                }
        }
    }
}
