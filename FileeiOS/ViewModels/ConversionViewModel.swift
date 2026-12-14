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
    func convertAll() async {
        guard !jobs.isEmpty else { return }
        isConverting = true
        defer { isConverting = false }

        let snapshot = jobs
        let currentSettings = settings  // 在进入非隔离闭包前捕获，避免 actor 边界问题
        await withTaskGroup(of: (UUID, Result<[URL], Error>).self) { group in
            for job in snapshot {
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
        toast = "转换完成"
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
        jobs.remove(at offsets: offsets)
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
