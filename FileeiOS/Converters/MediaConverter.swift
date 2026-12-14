import Foundation
import AVFoundation

/// 视频 / 音频转码：基于 AVFoundation 的 AVAssetExportSession，全程离线
enum MediaConverter {

    // MARK: - 视频转码

    static func convertVideo(
        source: URL,
        target: ConversionFormat,
        settings: AppSettings,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [URL] {
        let asset = AVAsset(url: source)
        guard let preset = exportPreset(for: settings.videoQuality) else {
            throw ConvertError.unsupported("当前设备不支持该视频导出质量")
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ConvertError.unsupported("无法创建视频导出会话")
        }

        session.outputFileType = outputFileType(for: target, kind: .video)
        let baseName = source.deletingPathExtension().lastPathComponent
        let dir = AppSettings.outputDirectory()
        let url = uniqueURL(dir: dir, base: baseName, suffix: "", ext: target.ext)
        session.outputURL = url
        session.shouldOptimizeForNetworkUse = true

        if settings.videoResize != .original {
            session.videoComposition = resizeComposition(
                asset: asset,
                resize: settings.videoResize
            )
        }

        try await run(session: session, onProgress: onProgress)
        return [url]
    }

    // MARK: - 音频转码

    static func convertAudio(
        source: URL,
        target: ConversionFormat,
        settings: AppSettings,
        onProgress: @escaping (Double) -> Void
    ) async throws -> [URL] {
        let asset = AVAsset(url: source)
        guard let preset = audioExportPreset(for: target) else {
            throw ConvertError.unsupported("当前设备不支持该音频导出格式")
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ConvertError.unsupported("无法创建音频导出会话")
        }

        session.outputFileType = outputFileType(for: target, kind: .audio)
        let baseName = source.deletingPathExtension().lastPathComponent
        let dir = AppSettings.outputDirectory()
        let url = uniqueURL(dir: dir, base: baseName, suffix: "", ext: target.ext)
        session.outputURL = url

        try await run(session: session, onProgress: onProgress)
        return [url]
    }

    // MARK: - 通用导出执行 + 进度轮询

    private static func run(
        session: AVAssetExportSession,
        onProgress: @escaping (Double) -> Void
    ) async throws {
        // 用 Task 定期轮询导出进度（在导出线程上回调，主线程更新由调用方负责）
        let poller = Task.detached(priority: .utility) {
            while !Task.isCancelled && session.status == .exporting {
                onProgress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 150_000_000) // 0.15s
            }
        }
        defer { poller.cancel() }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                cont.resume()
            }
        }

        onProgress(1.0)
        if session.status != .completed {
            throw ConvertError.encodeFailed(session.error?.localizedDescription ?? "导出失败")
        }
    }

    // MARK: - 预设 / 文件类型映射

    private static func exportPreset(for quality: AppSettings.VideoQuality) -> String? {
        switch quality {
        case .low:    return AVAssetExportPresetLowQuality
        case .medium: return AVAssetExportPresetMediumQuality
        case .high:   return AVAssetExportPresetHighestQuality
        }
    }

    /// 音频：m4a 用 AAC 编码预设；caf/wav 用直通（仅换容器，不重编码）
    private static func audioExportPreset(for target: ConversionFormat) -> String? {
        switch target.ext.lowercased() {
        case "caf", "wav": return AVAssetExportPresetPassthrough
        default:           return AVAssetExportPresetAppleM4A
        }
    }

    private static func outputFileType(for target: ConversionFormat, kind: MediaKind) -> AVFileType {
        if kind == .audio {
            switch target.ext.lowercased() {
            case "caf": return AVFileType.caf
            case "wav": return AVFileType.wav
            default:    return AVFileType.m4a
            }
        }
        switch target.ext.lowercased() {
        case "mov": return AVFileType.mov
        case "m4v": return AVFileType(rawValue: "com.apple.m4v-video")
        default:    return AVFileType.mp4
        }
    }

    private static func resizeComposition(asset: AVAsset, resize: AppSettings.VideoResize) -> AVVideoComposition? {
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let natural = track.naturalSize.applying(track.preferredTransform)
        let width = abs(natural.width)
        let height = abs(natural.height)
        guard width > 0, height > 0 else { return nil }

        let targetHeight: CGFloat = resize == .p720 ? 720 : 1080
        let scale = min(1, targetHeight / height)
        guard let mutable = AVVideoComposition(propertiesOf: asset) as? AVMutableVideoComposition else { return nil }
        mutable.renderSize = CGSize(width: width * scale, height: height * scale)
        return mutable
    }

    private static func uniqueURL(dir: URL, base: String, suffix: String, ext: String) -> URL {
        let url = dir.appendingPathComponent("\(base)\(suffix).\(ext)")
        if FileManager.default.fileExists(atPath: url.path) {
            let ts = Int(Date().timeIntervalSince1970)
            return dir.appendingPathComponent("\(base)\(suffix)-\(ts).\(ext)")
        }
        return url
    }
}
