import Foundation
import Combine

/// 全局转换预设，对应 Filee 各类工具栏的"质量、尺寸、位置"等设置
struct AppSettings: Codable {
    // 图片
    var imageQuality: Double = 0.85      // JPG 压缩质量 0...1
    var maxImageDimension: Int = 0        // 最大边长度，0 表示保持原尺寸
    var convertGrayscale: Bool = false    // 转灰度

    // PDF -> 图片
    var pdfRenderScale: Double = 2.0      // 渲染倍率（影响清晰度）

    // 视频
    var videoQuality: VideoQuality = .medium
    var videoResize: VideoResize = .original

    // 微信 .aud 语音解码采样率（24000 iPhone 常用；声音变调可切 16000 / 8000）
    var audSampleRate: Int = 24000

    // 输出
    var keepOriginalName: Bool = true
    var saveToPhotoLibrary: Bool = false

    // 外观
    var accentColorHex: String = "7F77DD"
    var appearance: Appearance = .system

    enum VideoQuality: String, Codable, CaseIterable, Identifiable {
        case low, medium, high
        var id: String { rawValue }
        var title: String {
            switch self {
            case .low: return "低（体积小）"
            case .medium: return "中（推荐）"
            case .high: return "高（质量好）"
            }
        }
    }

    enum VideoResize: String, Codable, CaseIterable, Identifiable {
        case original, p720, p1080
        var id: String { rawValue }
        var title: String {
            switch self {
            case .original: return "原始尺寸"
            case .p720: return "720p"
            case .p1080: return "1080p"
            }
        }
    }

    enum Appearance: String, Codable, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var title: String {
            switch self {
            case .system: return "跟随系统"
            case .light: return "浅色"
            case .dark: return "深色"
            }
        }
    }

    /// 显式提供无参构造：实现 init(from:) 后编译器不再自动合成无参 init()
    init() {}

    /// 兼容旧版本本地设置：新增字段缺失时使用默认值，避免 JSONDecoder 报 keyNotFound
    enum CodingKeys: String, CodingKey {
        case imageQuality, maxImageDimension, convertGrayscale, pdfRenderScale
        case videoQuality, videoResize, audSampleRate
        case keepOriginalName, saveToPhotoLibrary, accentColorHex, appearance
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        imageQuality = try c.decodeIfPresent(Double.self, forKey: .imageQuality) ?? 0.85
        maxImageDimension = try c.decodeIfPresent(Int.self, forKey: .maxImageDimension) ?? 0
        convertGrayscale = try c.decodeIfPresent(Bool.self, forKey: .convertGrayscale) ?? false
        pdfRenderScale = try c.decodeIfPresent(Double.self, forKey: .pdfRenderScale) ?? 2.0
        videoQuality = try c.decodeIfPresent(VideoQuality.self, forKey: .videoQuality) ?? .medium
        videoResize = try c.decodeIfPresent(VideoResize.self, forKey: .videoResize) ?? .original
        audSampleRate = try c.decodeIfPresent(Int.self, forKey: .audSampleRate) ?? 24000
        keepOriginalName = try c.decodeIfPresent(Bool.self, forKey: .keepOriginalName) ?? true
        saveToPhotoLibrary = try c.decodeIfPresent(Bool.self, forKey: .saveToPhotoLibrary) ?? false
        accentColorHex = try c.decodeIfPresent(String.self, forKey: .accentColorHex) ?? "7F77DD"
        appearance = try c.decodeIfPresent(Appearance.self, forKey: .appearance) ?? .system
    }

    /// 输出目录：App 文档目录 /Filee Output
    static func outputDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Filee Output", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// 简单的用户默认设置持久化
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    @Published var settings: AppSettings {
        didSet { save() }
    }

    private let key = "filee.settings.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = AppSettings()
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func reset() {
        settings = AppSettings()
    }
}
