import Foundation
import SwiftUI
import UniformTypeIdentifiers
import Photos

@MainActor
final class ConversionViewModel: ObservableObject {
    @Published var jobs: [ConversionJob] = []
    @Published var selectedFormat: ConversionFormat?
    @Published var isConverting = false
    @Published var toast: String?
    /// 微信文章抓取进度（nil 表示未在抓取），0...1
    @Published var fetchProgress: Double? = nil

    /// 外部分享/打开最近一次传入的 URL（用于重试）
    private var lastExternalURLs: [URL] = []
    private var externalFiles = ExternalFileCoordinator.shared
    /// App Group 与深链双通道可能送来同一 URL，短时间窗口内去重
    private var recentlyHandled: [String: Date] = [:]

    private let settingsStore: SettingsStore
    private var settings: AppSettings { settingsStore.settings }

    init(settingsStore: SettingsStore) {
        self.settingsStore = settingsStore
    }

    /// 导入文件（来自文件App / 相册），去重后加入队列
    func addSources(_ urls: [URL]) {
        var existing = Set(jobs.map { $0.sourceURL })
        for url in urls {
            // 获取安全访问权限（文件App 的 security scope）
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }

            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            guard let kind = Formats.kind(of: url) else {
                toast = "跳过不支持的文件：\(url.lastPathComponent)"
                continue
            }
            guard !existing.contains(url) else { continue }
            existing.insert(url)

            // 默认选中第一个可用目标格式
            let targets = Formats.targets(for: url)
            let defaultTarget = targets.first ?? Formats.imageTargets[0]
            jobs.append(ConversionJob(sourceURL: url, target: defaultTarget, kind: kind))
        }
        if selectedFormat == nil, let first = jobs.first {
            selectedFormat = first.target
        }
        if !jobs.isEmpty {
            applyFormatToAll(selectedFormat ?? Formats.imageTargets[0])
        }
    }

    /// 抓取微信公众号文章 -> 自包含 HTML -> 加入转换队列（默认转 PDF，可再选其它目标）。
    /// 抓取在各图片下载任务间回调进度，UI 用 fetchProgress 展示。
    func importWeChatArticle(_ link: String) async {
        guard !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            toast = "请先粘贴公众号文章链接"
            return
        }
        // 双通道（App Group + 深链）可能送来同一链接，10 秒内只抓一次；
        // 但手动重试时 retryLastExternal 会清掉去重，保证可重试。
        let key = "web:" + link
        if let last = recentlyHandled[key], Date().timeIntervalSince(last) < 10 {
            return
        }
        recentlyHandled[key] = Date()
        fetchProgress = 0
        externalFiles.updateNotice(.fetching)
        do {
            let htmlURL = try await WeChatArticleConverter.convert(urlString: link) { [weak self] progress in
                Task { @MainActor in self?.fetchProgress = progress }
            }
            fetchProgress = nil
            // 作为“文档”加入队列；Formats 已识别 .html，默认目标即 PDF
            addSources([htmlURL])
            let title = htmlURL.deletingPathExtension().lastPathComponent
            externalFiles.updateNotice(.imported(title: title, count: jobs.count))
            toast = "已抓取文章并加入队列，可直接转 PDF"
        } catch {
            fetchProgress = nil
            externalFiles.updateNotice(.failed(error.localizedDescription))
            toast = error.localizedDescription
        }
    }

    /// 重试最近一次外部分享（保留原始 URL）
    func retryLastExternal() async {
        guard !lastExternalURLs.isEmpty else {
            toast = "没有可重试的分享内容"
            return
        }
        // 清除去重记录，保证重试真正重新抓取
        recentlyHandled.removeAll()
        await importExternalURLs(lastExternalURLs)
    }

    /// 统一入口：处理从微信 / 其他 App「打开方式 / 分享」传入的 URL。
    /// - http/https 链接：视为网页（公众号文章），走抓取清洗流程；
    /// - 其余（file://、Inbox 文件）：走文件复制导入。
    func importExternalURLs(_ urls: [URL]) async {
        var webLinks: [String] = []
        var fileURLs: [URL] = []
        for url in urls {
            let scheme = (url.scheme ?? "").lowercased()
            if scheme == "http" || scheme == "https" {
                webLinks.append(url.absoluteString)
            } else if scheme == "filee" {
                // 分享扩展回跳：filee://open?url= / ?file= 是兜底直传；
                // 纯 filee://open 只是“唤起信号”（数据走 App Group），静默跳过。
                if let sharedFile = Self.deepLinkFile(from: url), let fu = URL(string: sharedFile) {
                    fileURLs.append(fu)
                } else if let link = Self.extractDeepLink(from: url) {
                    webLinks.append(link)
                }
            } else {
                fileURLs.append(url)
            }
        }
        // 解析出实际内容后保存，供重试使用（这些都是可重新处理的真实 URL）
        if !webLinks.isEmpty || !fileURLs.isEmpty {
            lastExternalURLs = webLinks.compactMap(URL.init(string:)) + fileURLs
        }
        for link in webLinks {
            await importWeChatArticle(link)
        }
        if !fileURLs.isEmpty {
            importExternalFiles(fileURLs)
        }
    }

    /// 从 filee://open?file=<encoded> 中还原共享文件 URL
    private static func deepLinkFile(from url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "file" })?.value
    }

    /// 从 filee:// 深链中还原真实网页链接
    private static func extractDeepLink(from url: URL) -> String? {
        let abs = url.absoluteString
        if let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let target = q.first(where: { $0.name == "url" })?.value,
           target.hasPrefix("http") {
            return target
        }
        var rest = abs
        if rest.hasPrefix("filee://") { rest = String(rest.dropFirst("filee://".count)) }
        return rest.hasPrefix("http") ? rest : nil
    }

    /// 处理从其他 App「打开方式 / 分享」传入的文件 URL。
    /// 外部 URL 带 security scope，必须在作用域内把文件复制到 App 自有目录，
    /// 否则作用域释放后读取会失败。复制后再走常规 addSources。
    func importExternalFiles(_ urls: [URL]) {
        var copied: [URL] = []
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let inbox = docs.appendingPathComponent(".FileeInbox", isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)

        for url in urls {
            // 已经在自有 .FileeInbox（由 drainInboxFiles 从系统 Inbox 转移过来）的文件，
            // 无需再复制，直接加入队列，避免产生重复副本。
            if url.deletingLastPathComponent().lastPathComponent == ".FileeInbox",
               FileManager.default.fileExists(atPath: url.path) {
                copied.append(url)
                continue
            }

            // 外部 URL 可能带 security scope，先取访问权
            let didStart = url.startAccessingSecurityScopedResource()

            let name = url.lastPathComponent.isEmpty ? "导入文件" : url.lastPathComponent
            var dest = inbox.appendingPathComponent(name)
            // 同名则加时间戳，避免覆盖
            if fm.fileExists(atPath: dest.path) {
                let base = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension
                let ts = Int(Date().timeIntervalSince1970)
                dest = inbox.appendingPathComponent(ext.isEmpty ? "\(base)-\(ts)" : "\(base)-\(ts).\(ext)")
            }

            var ok = false
            // 方式1：直接复制（沙箱内 Inbox 文件 / 有 scope 的原始文件）
            if (try? fm.copyItem(at: url, to: dest)) != nil {
                ok = true
            }
            // 方式2：先读 Data 再写出（copyItem 因属性/symlink 失败时兜底）
            if !ok, let data = try? Data(contentsOf: url), (try? data.write(to: dest)) != nil {
                ok = true
            }
            if didStart { url.stopAccessingSecurityScopedResource() }

            if ok { copied.append(dest) }
        }
        if copied.isEmpty {
            toast = "未能读取外部传入的文件，请改用「从文件App导入」"
            externalFiles.updateNotice(.failed("未能读取外部文件，请改用「从文件App导入」"))
            return
        }
        addSources(copied)
        let name = copied.first?.deletingPathExtension().lastPathComponent ?? "外部文件"
        externalFiles.updateNotice(.imported(title: copied.count == 1 ? name : "\(copied.count) 个文件", count: jobs.count))
        toast = "已导入 \(copied.count) 个文件，请选择目标格式"
    }

    /// 把某个目标格式应用到所有任务（Filee 的"选格式->批量转"逻辑）
    func applyFormatToAll(_ format: ConversionFormat) {
        selectedFormat = format
        for i in jobs.indices where !jobs[i].status.isFinished {
            // 只应用同类可用格式
            if Formats.targets(for: jobs[i].sourceURL).contains(where: { $0.id == format.id }) {
                jobs[i].target = format
            }
        }
    }

    /// 可用目标格式：只显示"适合当前文件"的格式（Filee 招牌逻辑）。
    /// 多文件时取所有文件可用格式的交集，保证选中的格式对整批都有效。
    var availableFormats: [ConversionFormat] {
        guard !jobs.isEmpty else { return Formats.allTargets }
        var common = Set(Formats.targets(for: jobs[0].sourceURL).map { $0.ext })
        for job in jobs.dropFirst() {
            common.formIntersection(Formats.targets(for: job.sourceURL).map { $0.ext })
        }
        // 保持注册表顺序，按交集过滤
        return Formats.allTargets.filter { common.contains($0.ext) }
    }

    /// 执行全部转换（并行）
    /// 特别处理：多张图片且目标均为 PDF 时，合并成一个 PDF（而非每张各出一个单页 PDF）。
    func convertAll() async {
        guard !jobs.isEmpty else { return }
        isConverting = true
        defer { isConverting = false }

        let snapshot = jobs
        let currentSettings = settings  // 在进入非隔离闭包前捕获，避免 actor 边界问题

        // —— 多图 -> 单个 PDF：先合并处理，并从后续并行任务中剔除 ——
        let imagePdfJobs = snapshot.filter { $0.kind == .image && $0.target.ext.lowercased() == "pdf" }
        var mergedImageIds = Set<UUID>()
        if imagePdfJobs.count >= 2 {
            do {
                let urls = try await PDFConverter.imagesToPDF(
                    sources: imagePdfJobs.map { $0.sourceURL }, settings: currentSettings)
                // 结果挂到第一个任务，其余标记完成但不重复产出
                for (i, job) in imagePdfJobs.enumerated() {
                    mergedImageIds.insert(job.id)
                    if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                        jobs[idx].status = .done
                        jobs[idx].outputURLs = i == 0 ? urls : []
                        jobs[idx].progress = 1.0
                    }
                }
                toast = "已将 \(imagePdfJobs.count) 张图片合并为一个 PDF"
            } catch {
                for job in imagePdfJobs {
                    mergedImageIds.insert(job.id)
                    if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
                        jobs[idx].status = .failed(error.localizedDescription)
                    }
                }
            }
        }

        // —— 其余任务并行 ——
        let remaining = snapshot.filter { !mergedImageIds.contains($0.id) }
        await withTaskGroup(of: (UUID, Result<[URL], Error>).self) { group in
            for job in remaining {
                group.addTask {
                    let result: Result<[URL], Error>
                    do {
                        let urls = try await ConversionEngine.convert(
                            job: job, settings: currentSettings
                        ) { progress in
                            Task { @MainActor in
                                if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                                    self.jobs[idx].progress = progress
                                }
                            }
                        }
                        result = .success(urls)
                    } catch {
                        result = .failure(error)
                    }
                    return (job.id, result)
                }
            }

            for await (id, result) in group {
                if let idx = jobs.firstIndex(where: { $0.id == id }) {
                    switch result {
                    case .success(let urls):
                        jobs[idx].status = .done
                        jobs[idx].outputURLs = urls
                        jobs[idx].progress = 1.0
                        if settings.saveToPhotoLibrary {
                            saveToPhotos(urls)
                        }
                    case .failure(let error):
                        jobs[idx].status = .failed(error.localizedDescription)
                    }
                }
            }
        }
        if mergedImageIds.isEmpty {
            toast = "转换完成"
        }
    }

    /// 合并同类型的多个输入（图片->PDF / PDF 合并）
    func mergeToPDF() async {
        let pdfSources = jobs.filter { ($0.kind == .image || $0.kind == .pdf) }
        guard pdfSources.count >= 2 else {
            toast = "请至少导入 2 个图片或 PDF 文件"
            return
        }
        isConverting = true
        defer { isConverting = false }
        do {
            let allPDF = pdfSources.allSatisfy { $0.kind == .pdf }
            let urls = allPDF
                ? try await PDFConverter.mergePDFs(sources: pdfSources.map { $0.sourceURL }, settings: settings)
                : try await PDFConverter.imagesToPDF(sources: pdfSources.map { $0.sourceURL }, settings: settings)
            let pdfFormat = Formats.target(ext: "pdf") ?? Formats.pdfTargets[0]
            let job = ConversionJob(sourceURL: pdfSources[0].sourceURL, target: pdfFormat, kind: .pdf,
                                    status: .done, outputURLs: urls, progress: 1)
            jobs.append(job)
            toast = "已合并为 PDF"
        } catch {
            toast = error.localizedDescription
        }
    }

    func removeJobs(at offsets: IndexSet) {
        jobs.remove(atOffsets: offsets)
    }

    func clearCompleted() {
        jobs.removeAll { $0.status.isFinished }
    }

    func clearAll() {
        jobs.removeAll()
        selectedFormat = nil
    }

    private func saveToPhotos(_ urls: [URL]) {
        guard urls.allSatisfy({ Formats.kind(of: $0) == .image }) else { return }
        PHPhotoLibrary.requestAuthorization { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges {
                for url in urls {
                    if let data = try? Data(contentsOf: url),
                       let image = UIImage(data: data) {
                        PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }
                }
            } completionHandler: { _, _ in }
        }
    }
}
