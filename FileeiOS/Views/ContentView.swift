import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var vm: ConversionViewModel
    @EnvironmentObject var settingsStore: SettingsStore
    @ObservedObject private var externalFiles = ExternalFileCoordinator.shared

    @State private var showFileImporter = false
    @State private var showPhotoPicker = false
    @State private var showSettings = false
    @State private var showWeChatInput = false
    @State private var weChatLink = ""

    private var accent: Color { Color(hex: settingsStore.settings.accentColorHex) }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(spacing: 20) {
                        heroSection
                        importButtons
                        if !vm.jobs.isEmpty {
                            formatDonutSection
                            jobListSection
                        } else {
                            emptyState
                        }
                        Spacer(minLength: 120)
                    }
                    .padding()
                }

                if !vm.jobs.isEmpty {
                    bottomActionBar
                }
            }
            .navigationTitle("Filee")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .tint(accent)
            .sheet(isPresented: $showSettings) {
                SettingsView().environmentObject(settingsStore)
            }
            // 微信公众号文章转 PDF：粘贴文章链接 -> 抓取清洗 -> 加入队列
            .alert("微信公众号文章转 PDF", isPresented: $showWeChatInput) {
                TextField("粘贴 mp.weixin.qq.com 文章链接", text: $weChatLink)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                Button("取消", role: .cancel) { weChatLink = "" }
                Button("抓取") {
                    let link = weChatLink
                    weChatLink = ""
                    Task { await vm.importWeChatArticle(link) }
                }
            } message: {
                Text("将自动抓取正文与图片并转为可离线阅读的 PDF。部分仅微信内可见的文章可能抓取失败。")
            }
            // 关键：真机 iPhone 上 SwiftUI .fileImporter 的"打开"按钮会置灰、无法选中文件。
            // 改用 UIKit 原生 UIDocumentPickerViewController（DocumentPicker）稳定可用。
            // 新增文件导入一律走 DocumentPicker，禁止再用 .fileImporter（详见开发避坑规范.md）。
            .sheet(isPresented: $showFileImporter) {
                DocumentPicker(contentTypes: Formats.importableContentTypes) { urls in
                    vm.addSources(urls)
                }
            }
            .overlay(alignment: .top) {
                if let toast = vm.toast {
                    ToastView(text: toast)
                        .onAppear {
                            Task {
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                vm.toast = nil
                            }
                        }
                }
            }
            // 外部 App「打开方式 / 分享」传入的文件：
            // AppDelegate / onOpenURL 先把 URL 存入中转站，视图建立后在这里统一消费。
            // onReceive 覆盖 App 运行中传入；onAppear 覆盖冷启动（URL 早于视图到达）。
            .onReceive(externalFiles.$pendingURLs) { urls in
                if !urls.isEmpty { drainExternalFiles() }
            }
            .onAppear { drainExternalFiles() }
        }
    }

    private func drainExternalFiles() {
        let urls = externalFiles.drain()
        if !urls.isEmpty {
            // 统一分流：网页链接（微信文章）走抓取，文件走复制导入
            Task { await vm.importExternalURLs(urls) }
        }
    }

    // MARK: - 顶部说明

    private var heroSection: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(accent)
            Text("拖一下，放一下，转好了")
                .font(.headline)
            Text("选择文件 → 在圆环上选目标格式 → 本地离线转换。文件不会上传到任何地方。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    // MARK: - 导入按钮

    private var importButtons: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    showFileImporter = true
                } label: {
                    Label("从文件App导入", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    showPhotoPicker = true
                } label: {
                    Label("相册", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            Button {
                showWeChatInput = true
            } label: {
                Label("微信文章转 PDF", systemImage: "message.badge.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(vm.fetchProgress != nil)

            // 抓取进度（0...1）
            if let progress = vm.fetchProgress {
                VStack(spacing: 6) {
                    ProgressView(value: progress)
                    Text("正在抓取文章与图片… \(Int(progress * 100))%")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $showPhotoPicker) {
            PhotoPicker { urls in vm.addSources(urls) }
        }
    }

    // MARK: - 圆环格式选择（Filee 标志性交互）

    private var formatDonutSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("选择目标格式", systemImage: "circle.grid.3x3")
                .font(.headline)
            FormatDonutView(
                formats: vm.availableFormats,
                selected: $vm.selectedFormat,
                accent: accent
            ) { format in
                vm.applyFormatToAll(format)
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 任务列表

    private var jobListSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("文件队列 (\(vm.jobs.count))", systemImage: "list.bullet")
                    .font(.headline)
                Spacer()
                Button("清除已完成") { vm.clearCompleted() }
                    .font(.caption)
                Button("清空") { vm.clearAll() }
                    .font(.caption)
            }
            ForEach(vm.jobs) { job in
                JobRowView(job: job, accent: accent)
            }
            if vm.jobs.count >= 2 {
                Button {
                    Task { await vm.mergeToPDF() }
                } label: {
                    Label("合并为 PDF", systemImage: "rectangle.stack.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(vm.isConverting)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.system(size: 50))
                .foregroundStyle(.tertiary)
            Text("还没有文件")
                .font(.title3)
            Text("从「文件」或相册导入图片、PDF、视频、音频，\nFilee 会只显示适合它们的格式。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 50)
    }

    // MARK: - 底部转换按钮

    private var bottomActionBar: some View {
        VStack(spacing: 8) {
            Button {
                Task { await vm.convertAll() }
            } label: {
                HStack {
                    if vm.isConverting {
                        ProgressView().tint(.white)
                    }
                    Label(vm.isConverting ? "转换中…" : "开始转换", systemImage: "bolt.fill")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .padding()
            }
            .buttonStyle(.borderedProminent)
            .disabled(vm.isConverting || vm.jobs.allSatisfy { $0.status.isFinished })
            .tint(accent)

            Text("输出保存在 App 的「文件」目录中，可用「文件」App 访问")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(.bar)
    }
}

// MARK: - 颜色扩展

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r, g, b: UInt64
        switch hex.count {
        case 6:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (127, 119, 221)
        }
        self.init(.sRGB,
                  red: Double(r) / 255,
                  green: Double(g) / 255,
                  blue: Double(b) / 255)
    }
}
