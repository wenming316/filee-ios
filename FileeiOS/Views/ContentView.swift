import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var vm: ConversionViewModel
    @EnvironmentObject var settingsStore: SettingsStore
    @ObservedObject private var externalFiles = ExternalFileCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase
    // 响应式核心：用 size class 驱动布局，而不是按机型/方向分支。
    // iPhone 竖屏 = compact/regular；iPad 全屏、折叠屏内屏（半开/展开）= regular/regular；
    // iPhone 横屏 = compact/compact。折叠屏外屏 = compact/regular（同普通 iPhone）。
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var showFileImporter = false
    @State private var showPhotoPicker = false
    @State private var showSettings = false
    @State private var showChangeLog = false
    @State private var showWeChatInput = false
    @State private var weChatLink = ""
    @State private var showCamScannerInput = false
    @State private var camScannerLink = ""
    /// v1.8.3：true 时走「提取文章全部图片 -> 逐页合成 PDF」，否则走正文 HTML 排版 PDF
    @State private var weChatImagesOnly = false

    private var accent: Color { Color(hex: settingsStore.settings.accentColorHex) }
    /// 宽松宽度（iPad / 折叠屏内屏 / 大屏横屏）走双栏，紧凑宽度（iPhone / 折叠屏外屏）走单栏。
    private var isWide: Bool { horizontalSizeClass == .regular }
    /// 紧凑高度（iPhone 横屏）用横向紧凑 hero，避免纵向空间被大图标占满。
    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    var body: some View {
        NavigationStack {
            ScrollView {
                contentLayout
                    .padding(.horizontal, isWide ? 24 : 16)
                    .padding(.top, 4)
                    // 大屏限宽居中：避免 iPad / 折叠屏内屏上内容被拉成一条极宽的长带。
                    .frame(maxWidth: isWide ? 980 : .infinity)
                    .frame(maxWidth: .infinity)
            }
            // 底部动作栏用 safeAreaInset 容纳：系统自动为其在滚动内容下方留出空间，
            // 单栏 / 双栏都不会遮挡内容，也无需硬编码 Spacer 高度。
            .safeAreaInset(edge: .bottom) {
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
            .sheet(isPresented: $showChangeLog) {
                ChangeLogView().environmentObject(settingsStore)
            }
            // 微信公众号文章转 PDF：粘贴文章链接 -> 自动识别/按指定链路 -> 转换
            // v1.8.4：「微信文章转 PDF」= 智能判别（自动区分图文与纯图片教程），
            //          「微信多图转 PDF」= 强制多图逐页；分享进入也走智能判别。
            .alert(weChatImagesOnly ? "微信文章多图转 PDF（强制）" : "微信公众号文章转 PDF（自动识别）",
                   isPresented: $showWeChatInput) {
                TextField("粘贴 mp.weixin.qq.com 文章链接", text: $weChatLink)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                Button("取消", role: .cancel) { weChatLink = "" }
                Button("抓取") {
                    let link = weChatLink
                    let mode: WeChatImportMode = weChatImagesOnly ? .imagePages : .auto
                    weChatLink = ""
                    Task { await vm.importWeChatArticle(link, mode: mode) }
                }
            } message: {
                if weChatImagesOnly {
                    Text("强制提取文章内全部正文图片，自动去重并剔除小推广图，每张图一页合成 PDF，适合纯图片教程。")
                } else {
                    Text("自动识别是图文混排还是纯图片教程，选用最合适的转换方式；完成后会提示实际采用的模式。也可点「微信多图转 PDF」强制按原图逐页合成。")
                }
            }
            .alert("扫描全能王链接转 PDF", isPresented: $showCamScannerInput) {
                TextField("粘贴 camscanner.com 分享链接", text: $camScannerLink)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                Button("取消", role: .cancel) { camScannerLink = "" }
                Button("转换") {
                    let link = camScannerLink
                    camScannerLink = ""
                    Task { await vm.importCamScanner(link) }
                }
            } message: {
                Text("自动提取分享文档的全部原始扫描页，按原顺序逐页合成 PDF；不会包含网页按钮或广告。")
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
            .onAppear { checkExternalInput() }
            // 从分享扩展回跳 / 后台回到前台时再查一次共享容器（深链可能没带到数据）
            .onChange(of: scenePhase) { phase in
                if phase == .active { checkExternalInput() }
            }
        }
    }

    /// 统一检查外部输入：先读 App Group 共享容器（分享扩展的可靠通道），
    /// 再 drain 深链 / onOpenURL 暂存的 URL，一起交给 VM 分流处理。
    private func checkExternalInput() {
        // 四通道读取：
        // 1) Documents/Inbox ——「用其他应用打开」传文件由系统落盘到这里，最可靠，不依赖回调
        // 2) App Group（付费账号可靠）
        // 3) 剪贴板（ad-hoc 自签可靠）
        // 4) 深链暂存
        // 每条通道内部会去重，且只读取一次（读到即清除标记）
        externalFiles.drainInboxFiles()
        let got = externalFiles.drainAppGroupHandoff()
        if !got { externalFiles.drainClipboardHandoff() }
        drainExternalFiles()
    }

    private func drainExternalFiles() {
        let urls = externalFiles.drain()
        if !urls.isEmpty {
            // 统一分流：网页链接（微信文章）走抓取，文件走复制导入
            Task { await vm.importExternalURLs(urls) }
        }
    }

    /// 「检查外部文件」按钮（v1.6.3）：用户点击时主动扫描所有外部输入通道。
    /// 文档类文件在"用其他应用打开"后由系统复制到 Documents/Inbox —— 该目录扫描
    /// 不依赖任何 URL 回调时机，是自签环境下最可靠的通道。剪贴板在用户点击的
    /// 交互上下文读取，系统允许（文章链接 / 文件 Base64）。
    private func handleCheckExternal() {
        externalFiles.dismissNotice()
        // 1) 扫 Documents/Inbox —— document open 落盘目录，最可靠
        let inboxFiles = externalFiles.drainInboxFiles()
        // 2) App Group 共享容器（付费签名可靠）
        let groupOK = externalFiles.drainAppGroupHandoff()
        // 3) 剪贴板（文章链接 / 文件 Base64，交互上下文读取）
        let clipboardCount = externalFiles.importFromClipboard()
        let got = inboxFiles.count + clipboardCount + (groupOK ? 1 : 0)
        // 4) drain 深链/onOpenURL 暂存的 URL
        drainExternalFiles()
        if got == 0 {
            externalFiles.updateNotice(.failed("没有检测到外部文件。请把文件用「用其他应用打开」选 Filee，或复制文章链接后回这里点本按钮。"))
        }
    }

    // MARK: - 响应式内容布局

    @ViewBuilder
    private var contentLayout: some View {
        if isWide {
            // iPad / 折叠屏内屏：左右双栏，左列操作、右列格式与队列，充分利用宽屏。
            HStack(alignment: .top, spacing: 24) {
                VStack(spacing: 20) {
                    heroSection
                    shareNoticeBanner
                    importButtons
                }
                .frame(maxWidth: .infinity, alignment: .top)

                VStack(spacing: 20) {
                    formatAndJobs
                    versionFooter
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        } else {
            // iPhone / 折叠屏外屏：单列纵排。
            VStack(spacing: 20) {
                heroSection
                shareNoticeBanner
                importButtons
                formatAndJobs
                versionFooter
            }
        }
    }

    @ViewBuilder
    private var formatAndJobs: some View {
        if !vm.jobs.isEmpty {
            formatDonutSection
            jobListSection
        } else {
            emptyState
        }
    }

    // MARK: - 顶部说明

    private var heroSection: some View {
        Group {
            if isCompactHeight {
                // 横屏紧凑布局：图标 + 文案横向排列，节省垂直空间。
                HStack(spacing: 12) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.title)
                        .foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("拖一下，放一下，转好了")
                            .font(.headline)
                        Text("选文件 → 选格式 → 本地离线转换，文件不上传。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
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
            }
        }
        .padding(.vertical, 8)
    }

    // MARK: - 外部分享状态横幅
    // 分享给 Filee 后，明确告诉用户「收到了什么 / 正在处理 / 结果如何」，
    // 并给出「立即转换 / 重试 / 关闭」入口，避免用户只看到空队列不知所措。
    @ViewBuilder
    private var shareNoticeBanner: some View {
        if let notice = externalFiles.shareNotice {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    phaseIcon(notice.phase)
                        .font(.system(size: 22))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(phaseTitle(notice.phase))
                            .font(.subheadline.weight(.semibold))
                        Text(phaseDetail(notice.phase, source: notice.source))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button {
                        externalFiles.dismissNotice()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }

                switch notice.phase {
                case .fetching:
                    ProgressView()
                        .progressViewStyle(.linear)
                case .received:
                    ProgressView()
                        .progressViewStyle(.linear)
                case .imported:
                    Button {
                        externalFiles.dismissNotice()
                        Task { await vm.convertAll() }
                    } label: {
                        Label("立即转换", systemImage: "bolt.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vm.isConverting)
                case .failed:
                    Button {
                        Task { await vm.retryLastExternal() }
                    } label: {
                        Label("重试", systemImage: "arrow.triangle.2.circlepath")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(14)
            .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(accent.opacity(0.25), lineWidth: 1)
            )
        }
    }

    private func phaseIcon(_ phase: ExternalFileCoordinator.NoticePhase) -> some View {
        Group {
            switch phase {
            case .received:
                Image(systemName: "arrow.down.circle").foregroundStyle(accent)
            case .fetching:
                Image(systemName: "arrow.down.circle.dotted").foregroundStyle(accent)
            case .imported:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    private func phaseTitle(_ phase: ExternalFileCoordinator.NoticePhase) -> String {
        switch phase {
        case .received: return "已收到分享内容"
        case .fetching: return "正在抓取内容…"
        case .imported: return "已加入转换队列"
        case .failed:   return "处理失败"
        }
    }

    private func phaseDetail(_ phase: ExternalFileCoordinator.NoticePhase, source: String) -> String {
        switch phase {
        case .received: return "来自「\(source)」，正在准备…"
        case .fetching: return "正在识别文章类型并下载内容，请稍候，完成后可直接转换。"
        case .imported(let title, let count):
            return "「\(title)」已就位（队列共 \(count) 项），点下方按钮开始转换。"
        case .failed(let msg):
            return "\(msg)。可点重试，或用下方「微信文章转 PDF」手动粘贴链接。"
        }
    }

    // MARK: - 导入按钮

    private var importButtons: some View {
        VStack(spacing: 12) {
            // 两个按钮等宽并排，frame(maxWidth: .infinity) 让它们在任意屏宽下自适应。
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
                weChatImagesOnly = false
                showWeChatInput = true
            } label: {
                Label("微信文章转 PDF", systemImage: "message.badge.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(vm.fetchProgress != nil)

            // v1.8.3：提取公众号文章内全部图片 -> 自动去重/滤小图 -> 逐页合成单个 PDF
            Button {
                weChatImagesOnly = true
                showWeChatInput = true
            } label: {
                Label("微信多图转 PDF", systemImage: "photo.stack")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(vm.fetchProgress != nil)

            Button {
                showCamScannerInput = true
            } label: {
                Label("扫描全能王链接转 PDF", systemImage: "doc.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(vm.fetchProgress != nil)

            // v1.6.3：显式检查外部文件入口。"用其他应用打开"传的文件由系统落盘到
            // Documents/Inbox，点此按钮主动扫描导入；同时兼容剪贴板文章链接。
            Button {
                handleCheckExternal()
            } label: {
                Label("检查外部文件（打开后点这里）", systemImage: "arrow.triangle.2.circlepath.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            // 抓取进度（0...1）
            if let progress = vm.fetchProgress {
                VStack(spacing: 6) {
                    ProgressView(value: progress)
                    Text("正在抓取链接与原始图片… \(Int(progress * 100))%")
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
            .frame(maxWidth: .infinity)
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

    // MARK: - 版本号入口（点击进入更新日志）
    private var versionFooter: some View {
        Button {
            showChangeLog = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "info.circle")
                Text("版本 v\(ChangeLogData.currentVersion)")
                Text("· 查看更新日志").foregroundStyle(.secondary)
            }
            .font(.caption2)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.top, 4)
        .frame(maxWidth: .infinity)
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
        .frame(maxWidth: isWide ? 980 : .infinity)
        .frame(maxWidth: .infinity)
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
