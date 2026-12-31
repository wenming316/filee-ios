import Foundation

enum ConvertError: LocalizedError {
    case readFailed(String)
    case encodeFailed(String)
    case unsupported(String)
    case noSources

    var errorDescription: String? {
        switch self {
        case .readFailed(let name):   return "无法读取：\(name)"
        case .encodeFailed(let msg):  return "导出失败：\(msg)"
        case .unsupported(let msg):   return "不支持：\(msg)"
        case .noSources:              return "没有可转换的文件"
        }
    }
}

/// 统一转换调度：根据任务的媒体类型与目标格式，路由到合适的引擎。
/// 批量任务用 Swift Concurrency 并行处理，模仿 Filee 的并行转换。
enum ConversionEngine {

    static func convert(
        job: ConversionJob,
        settings: AppSettings,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [URL] {
        // 文件App 导入的 URL 带安全作用域，读写期间必须保持访问
        let didStartAccess = job.sourceURL.startAccessingSecurityScopedResource()
        defer { if didStartAccess { job.sourceURL.stopAccessingSecurityScopedResource() } }

        switch job.kind {
        case .image:
            if job.target.kind == .pdf {
                // 图片 -> PDF（多张合成）
                return try await PDFConverter.imagesToPDF(sources: [job.sourceURL], settings: settings)
            }
            return try await ImageConverter.convert(source: job.sourceURL, target: job.target, settings: settings)

        case .pdf:
            let ext = job.target.ext.lowercased()
            if ext == "jpg" || ext == "png" {
                // PDF -> 图片
                return try await PDFConverter.exportPagesAsImages(source: job.sourceURL, target: job.target, settings: settings)
            }
            if ext == "pdf" {
                // PDF 压缩
                return try await PDFConverter.compressPDF(source: job.sourceURL, settings: settings)
            }
            // PDF -> Office：逐页高分辨率渲染后嵌入 DOCX/PPTX/XLSX，版式 100% 还原。
            // 参考 pdf2docx / PyMuPDF / pdf2pptx 的逐页版面保真策略。
            if ext == "docx" || ext == "pptx" || ext == "xlsx" {
                return try await PDFOfficeConverter.convert(source: job.sourceURL, target: job.target, settings: settings)
            }
            // PDF -> TXT：纯文字提取
            return try await DocumentConverter.convert(source: job.sourceURL, target: job.target, settings: settings)

        case .video:
            return try await MediaConverter.convertVideo(
                source: job.sourceURL, target: job.target, settings: settings, onProgress: onProgress
            )

        case .audio:
            // 微信 .aud（SILK v3）由内联 WASM + LAME 引擎离线转 MP3，
            // AVFoundation 无法直接解码该格式。
            if job.sourceURL.pathExtension.lowercased() == "aud" {
                return try await convertAudToMP3(job: job, settings: settings, onProgress: onProgress)
            }
            return try await MediaConverter.convertAudio(
                source: job.sourceURL, target: job.target, settings: settings, onProgress: onProgress
            )

        case .document:
            let ext = job.sourceURL.pathExtension.lowercased()
            if ext == "ceb" || ext == "cebx" {
                // 方正 CEB：解码内嵌加密 PDF。PDF 直接落盘；TXT/MD 从解出的 PDF 提取文字层。
                let dir = AppSettings.outputDirectory()
                let base = settings.keepOriginalName
                    ? job.sourceURL.deletingPathExtension().lastPathComponent
                    : job.sourceURL.deletingPathExtension().lastPathComponent + "-filee"
                let targetExt = job.target.ext.lowercased()
                if targetExt == "pdf" {
                    var url = dir.appendingPathComponent("\(base).pdf")
                    if FileManager.default.fileExists(atPath: url.path) {
                        url = dir.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).pdf")
                    }
                    try CEBConverter.convert(source: job.sourceURL, to: url)
                    return [url]
                }
                // 先解到临时 PDF，再提取文字
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(UUID().uuidString).pdf")
                try CEBConverter.convert(source: job.sourceURL, to: tmp)
                defer { try? FileManager.default.removeItem(at: tmp) }
                let text = try DocumentPDFRenderer.extractText(from: tmp)
                var url = dir.appendingPathComponent("\(base).\(targetExt)")
                if FileManager.default.fileExists(atPath: url.path) {
                    url = dir.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).\(targetExt)")
                }
                try text.data(using: .utf8)?.write(to: url)
                return [url]
            }
            if ext == "doc" {
                // 老式 Word 二进制：OLE2 解析提取正文 -> 渲染目标格式
                return try await DOCConverter.convert(source: job.sourceURL, target: job.target, settings: settings)
            }
            if ext == "epub" {
                // EPUB 电子书：解包 OPF/spine，按阅读顺序逐章渲染为 PDF / TXT / MD
                return try await EPUBConverter.convert(source: job.sourceURL, target: job.target, settings: settings)
            }
            // Office 文档 / 纯文本 <-> PDF / DOCX / XLSX / PPTX / TXT / CSV / MD
            return try await DocumentConverter.convert(source: job.sourceURL, target: job.target, settings: settings)
        }
    }

    // MARK: - 微信 .aud → MP3

    private static func convertAudToMP3(
        job: ConversionJob,
        settings: AppSettings,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [URL] {
        let data = try Data(contentsOf: job.sourceURL)
        guard !data.isEmpty else {
            throw ConvertError.readFailed(job.sourceURL.lastPathComponent)
        }
        // 按用户设置的采样率优先；仅在「解码失败」类错误时换一个采样率重试（最多 1 次），
        // 引擎无响应/格式不支持属于确定性错误，重试无意义，直接报错。
        // OPUS 的采样率由文件头决定，换采样率重试只会把同一错误再跑一遍。
        let isOpus = data.starts(with: Data("#!OPUS_RAW_V1".utf8))
        var rates = isOpus ? [settings.audSampleRate] : [settings.audSampleRate, 24000, 16000]
        var seen = Set<Int>()
        rates = rates.filter { seen.insert($0).inserted }

        var lastError: Error?
        var converted: AudToMp3Converter.Converted?
        var attempt = 0
        for rate in rates {
            attempt += 1
            do {
                converted = try await AudToMp3Converter.shared.convert(
                    audData: data, sampleRate: rate, onProgress: onProgress
                )
                break
            } catch let err as AudToMp3Converter.EngineError {
                // 引擎资源缺失、WASM 未就绪、格式不支持、引擎无响应时，换采样率无意义，直接报错
                switch err {
                case .engineNotFound, .engineLoadFailed, .unsupportedFormat, .engineUnresponsive:
                    throw err
                default:
                    lastError = err
                    if attempt >= 2 { throw err }
                }
            } catch {
                lastError = error
                if attempt >= 2 { throw error }
            }
        }
        guard let converted else {
            throw lastError ?? ConvertError.encodeFailed("微信 .aud 语音解码失败")
        }

        let dir = AppSettings.outputDirectory()
        let base = settings.keepOriginalName
            ? job.sourceURL.deletingPathExtension().lastPathComponent
            : job.sourceURL.deletingPathExtension().lastPathComponent + "-filee"
        var url = dir.appendingPathComponent("\(base).mp3")
        if FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970)).mp3")
        }
        try converted.mp3Data.write(to: url, options: .atomic)
        return [url]
    }
}
