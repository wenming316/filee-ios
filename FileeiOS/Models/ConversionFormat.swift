import Foundation
import UniformTypeIdentifiers

/// 媒体大类，用于决定用哪个转换引擎以及可用目标格式
enum MediaKind: String, CaseIterable, Identifiable {
    case image
    case pdf
    case video
    case audio
    case document

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .image:    return "photo"
        case .pdf:      return "doc.text"
        case .video:    return "video"
        case .audio:    return "waveform"
        case .document: return "doc.plaintext"
        }
    }

    var title: String {
        switch self {
        case .image:    return "图片"
        case .pdf:      return "PDF"
        case .video:    return "视频"
        case .audio:    return "音频"
        case .document: return "文档"
        }
    }
}

/// 一种目标输出格式（对应 Filee 圆环上的一个"切片"）
struct ConversionFormat: Identifiable, Hashable {
    let id: String          // 扩展名，如 jpg
    let ext: String         // 输出文件扩展名
    let kind: MediaKind
    let label: String       // 圆环上显示的短名
    let detail: String      // 说明
    let utType: UTType?

    init(id: String, ext: String, kind: MediaKind, label: String, detail: String = "", utType: UTType? = nil) {
        self.id = id
        self.ext = ext
        self.kind = kind
        self.label = label
        self.detail = detail
        self.utType = utType
    }
}

// MARK: - 格式注册表（iOS 原生框架可离线完成的格式）

enum Formats {
    /// 图片输入：交给 ImageIO / CoreGraphics 处理
    static let imageInputs: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff",
        "bmp", "gif", "webp", "avif", "ico"
    ]

    /// Office / 纯文本输入（OOXML + 老式 DOC + 方正 CEB + 纯文本，可离线解析）
    static let documentInputs: Set<String> = [
        "docx", "xlsx", "pptx", "doc", "ceb", "cebx", "epub",
        "txt", "md", "markdown", "csv", "rtf", "html", "htm"
    ]

    /// 文档目标格式（Office 互转 + PDF）
    static let documentTargets: [ConversionFormat] = [
        .init(id: "pdf",  ext: "pdf",  kind: .pdf,      label: "PDF",  detail: "排版渲染为 PDF"),
        .init(id: "docx", ext: "docx", kind: .document, label: "DOCX", detail: "Word 文档", utType: UTType("org.openxmlformats.wordprocessingml.document")),
        .init(id: "pptx", ext: "pptx", kind: .document, label: "PPTX", detail: "演示文稿（图片版）", utType: UTType("org.openxmlformats.presentationml.presentation")),
        .init(id: "xlsx", ext: "xlsx", kind: .document, label: "XLSX", detail: "电子表格", utType: UTType("org.openxmlformats.spreadsheetml.sheet")),
        .init(id: "txt",  ext: "txt",  kind: .document, label: "TXT",  detail: "纯文本", utType: .plainText),
        .init(id: "md",   ext: "md",   kind: .document, label: "MD",   detail: "Markdown 文本", utType: UTType("net.daringfireball.markdown")),
        .init(id: "csv",  ext: "csv",  kind: .document, label: "CSV",  detail: "逗号分隔表格", utType: UTType("public.comma-separated-values-text"))
    ]

    /// 图片目标格式
    static let imageTargets: [ConversionFormat] = [
        .init(id: "jpg",  ext: "jpg",  kind: .image, label: "JPG",  detail: "有损压缩，通用性最好", utType: .jpeg),
        .init(id: "png",  ext: "png",  kind: .image, label: "PNG",  detail: "无损，支持透明", utType: .png),
        .init(id: "heic", ext: "heic", kind: .image, label: "HEIC", detail: "高能压缩，体积更小", utType: .heic),
        .init(id: "tiff", ext: "tiff", kind: .image, label: "TIFF", detail: "无损，适合归档", utType: .tiff),
        .init(id: "bmp",  ext: "bmp",  kind: .image, label: "BMP",  detail: "未压缩位图", utType: .bmp),
        .init(id: "pdf",  ext: "pdf",  kind: .pdf,   label: "PDF",  detail: "多张图片合成 PDF", utType: .pdf)
    ]

    /// PDF 目标格式：图片导出 / PDF 本身 / Office 与文本导出
    static let pdfTargets: [ConversionFormat] = [
        .init(id: "jpg",  ext: "jpg",  kind: .image,    label: "JPG",  detail: "把每页导出为 JPG", utType: .jpeg),
        .init(id: "png",  ext: "png",  kind: .image,    label: "PNG",  detail: "把每页导出为 PNG", utType: .png),
        .init(id: "pdf",  ext: "pdf",  kind: .pdf,      label: "PDF",  detail: "合并 / 压缩 PDF", utType: .pdf),
        .init(id: "docx", ext: "docx", kind: .document, label: "DOCX", detail: "每页原样嵌入 Word（高保真）", utType: UTType("org.openxmlformats.wordprocessingml.document")),
        .init(id: "pptx", ext: "pptx", kind: .document, label: "PPTX", detail: "每页一幻灯片（高保真图片版）", utType: UTType("org.openxmlformats.presentationml.presentation")),
        .init(id: "xlsx", ext: "xlsx", kind: .document, label: "XLSX", detail: "每页一工作表（高保真图片版）", utType: UTType("org.openxmlformats.spreadsheetml.sheet")),
        .init(id: "txt",  ext: "txt",  kind: .document, label: "TXT",  detail: "提取每页文字", utType: .plainText)
    ]

    /// 视频目标格式（AVFoundation 转码）
    static let videoTargets: [ConversionFormat] = [
        .init(id: "mp4", ext: "mp4", kind: .video, label: "MP4", detail: "H.264，兼容性最好", utType: .mpeg4Movie),
        .init(id: "mov", ext: "mov", kind: .video, label: "MOV", detail: "QuickTime 容器", utType: .quickTimeMovie),
        .init(id: "m4v", ext: "m4v", kind: .video, label: "M4V", detail: "iTunes 视频", utType: UTType("com.apple.m4v-video"))
    ]

    /// 音频目标格式（AVFoundation 转码）
    /// 说明：iOS 的 AVAssetExportSession 不直接支持导出 MP3/FLAC 编码。
    /// MP3 仅由微信 .aud（SILK v3）离线引擎生成，故不列入普通音频目标。
    static let audioTargets: [ConversionFormat] = [
        .init(id: "m4a", ext: "m4a", kind: .audio, label: "M4A", detail: "AAC，Apple 生态通用", utType: UTType("com.apple.m4a-audio")),
        .init(id: "caf", ext: "caf", kind: .audio, label: "CAF", detail: "无损容器", utType: UTType("com.apple.coreaudio-format")),
        .init(id: "wav", ext: "wav", kind: .audio, label: "WAV", detail: "PCM 无损", utType: UTType("public.wav-audio"))
    ]

    /// 微信 .aud 语音目标（SILK v3 → MP3，内联 WASM + LAME 离线转码）
    static let mp3Target = ConversionFormat(
        id: "mp3", ext: "mp3", kind: .audio, label: "MP3",
        detail: "微信 .aud 语音离线转码", utType: UTType("public.mp3")
    )
    static let audTargets: [ConversionFormat] = [mp3Target]

    /// 所有目标格式（用于"全部"视图），按 ext 去重
    static let allTargets: [ConversionFormat] = {
        var seen = Set<String>()
        return (imageTargets + pdfTargets + videoTargets + audioTargets + audTargets + documentTargets).filter {
            if seen.contains($0.ext) { return false }
            seen.insert($0.ext)
            return true
        }
    }()

    /// 按扩展名查找目标格式
    static func target(ext: String) -> ConversionFormat? {
        allTargets.first { $0.ext.lowercased() == ext.lowercased() }
    }

    /// 根据输入文件推断媒体大类
    static func kind(of url: URL) -> MediaKind? {
        let ext = url.pathExtension.lowercased()
        if imageInputs.contains(ext) { return .image }
        if documentInputs.contains(ext) { return .document }
        switch ext {
        case "pdf": return .pdf
        case "mp4", "mov", "m4v", "avi", "mkv", "webm": return .video
        case "m4a", "aac", "caf", "mp3", "wav", "flac", "aif", "aiff", "aud": return .audio
        case "doc", "ceb", "cebx": return .document
        default:
            if let uti = UTType(filenameExtension: ext) {
                if uti.conforms(to: .image) { return .image }
                if uti.conforms(to: .pdf) { return .pdf }
                if uti.conforms(to: .movie) { return .video }
                if uti.conforms(to: .audio) { return .audio }
                if uti.conforms(to: .text) { return .document }
            }
            return nil
        }
    }

    /// 关键：模仿 Filee —— 只返回"适合当前文件"的目标格式
    static func targets(for url: URL) -> [ConversionFormat] {
        let ext = url.pathExtension.lowercased()
        // 老式 DOC / 方正 CEB / EPUB：按阅读顺序提取正文再排版，目标限定为 PDF / TXT / MD
        if ext == "doc" || ext == "ceb" || ext == "cebx" || ext == "epub" {
            return [
                .init(id: "pdf", ext: "pdf", kind: .pdf, label: "PDF", detail: "排版渲染为 PDF"),
                .init(id: "txt", ext: "txt", kind: .document, label: "TXT", detail: "提取文字", utType: .plainText),
                .init(id: "md", ext: "md", kind: .document, label: "MD", detail: "Markdown 文本", utType: UTType("net.daringfireball.markdown"))
            ]
        }
        // 微信 .aud（SILK v3）不是系统可直放音频，只能离线转 MP3
        if ext == "aud" { return audTargets }
        guard let kind = kind(of: url) else { return [] }
        switch kind {
        case .image:    return imageTargets
        case .pdf:      return pdfTargets
        case .video:    return videoTargets
        case .audio:    return audioTargets
        case .document: return documentTargets
        }
    }

    /// 供系统文件选择器（.fileImporter）使用的可导入类型。
    /// 关键修复：绝不能用 UTType.item 作类型过滤——真机上会导致"打开"按钮置灰、无法点击。
    /// .data（public.data）是所有普通文件的超类，作为兜底覆盖任意扩展名。
    /// 新增文件导入功能时，一律复用本常量，不要另写 allowedContentTypes。
    static let importableContentTypes: [UTType] = {
        let candidates: [UTType?] = [
            .data, .image, .pdf, .movie, .audio, .text, .plainText, .commaSeparatedText,
            UTType("org.openxmlformats.wordprocessingml.document"),   // docx
            UTType("org.openxmlformats.spreadsheetml.sheet"),          // xlsx
            UTType("org.openxmlformats.presentationml.presentation"),  // pptx
            UTType("com.microsoft.word.doc"),                          // doc（老式 Word）
            UTType("com.founder.ceb"),                                 // 方正 CEB（已在 Info.plist 声明 UTI）
            UTType("com.founder.cebx"),                                // 方正 CEBX
            UTType("net.daringfireball.markdown"),                     // Markdown
            UTType("public.html"),
            UTType("org.idpf.epub-container"),                          // EPUB 电子书
            UTType(filenameExtension: "epub"),
            UTType("com.filee.aud"),                                    // 微信语音 .aud（已在 Info.plist 声明 UTI）
            UTType(filenameExtension: "aud")
        ]
        return candidates.compactMap { $0 }
    }()
}
