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
            // PDF -> DOCX / PPTX / TXT
            return try await DocumentConverter.convert(source: job.sourceURL, target: job.target, settings: settings)

        case .video:
            return try await MediaConverter.convertVideo(
                source: job.sourceURL, target: job.target, settings: settings, onProgress: onProgress
            )

        case .audio:
            return try await MediaConverter.convertAudio(
                source: job.sourceURL, target: job.target, settings: settings, onProgress: onProgress
            )

        case .document:
            // Office 文档 / 纯文本 <-> PDF / DOCX / XLSX / PPTX / TXT / CSV / MD
            return try await DocumentConverter.convert(source: job.sourceURL, target: job.target, settings: settings)
        }
    }
}
