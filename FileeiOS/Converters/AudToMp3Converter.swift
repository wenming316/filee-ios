import Foundation
import WebKit

// MARK: - 微信 .aud (SILK v3) → MP3 离线转码引擎封装
//
// 来源：资料库「你的 iOS 工程」中的 AudToMp3Converter.swift + AudToMp3Engine.html
// 集成：AudToMp3Engine.html 已放入 App Bundle（Copy Bundle Resources），
//       WKWebView 以 loadHTMLString 加载内联 JS/WASM，全程离线，不申请网络权限。
//
// 用法：
//   let r = try await AudToMp3Converter.shared.convert(audData: data, sampleRate: 24000)
//   try r.mp3Data.write(to: targetURL)
//
// 说明：原独立界面使用 .fileImporter，与 Filee 真机导入规范冲突，
//       故统一由 Filee 主流程（UIDocumentPickerViewController / 外部文件打开）导入，
//       本文件只保留底层转码引擎。

@MainActor
final class AudToMp3Converter {

    struct Converted {
        let mp3Data: Data
        let durationMs: Int
        let sampleRate: Int
    }

    enum EngineError: LocalizedError {
        case engineNotFound
        case engineLoadFailed(String)
        case invalidResponse(String)

        var errorDescription: String? {
            switch self {
            case .engineNotFound:
                return "找不到 AudToMp3Engine.html，请确认已加入工程并勾选 Copy Bundle Resources"
            case .engineLoadFailed(let message):
                return "转码引擎初始化失败：\(message)"
            case .invalidResponse(let message):
                return "转码失败：\(message)"
            }
        }
    }

    static let shared = AudToMp3Converter()
    private var webView: WKWebView?
    private var preparing: Task<Void, Error>?

    /// 懒加载 WKWebView 并等待内联 WASM 解码器就绪；只初始化一次，后续复用
    private func prepare() async throws -> WKWebView {
        if let webView { return webView }
        if let preparing {
            do {
                try await preparing.value
            } catch {
                self.preparing = nil
                throw error
            }
            guard let webView else { throw EngineError.engineLoadFailed("WebView 未就绪") }
            return webView
        }

        let task = Task {
            guard let path = Bundle.main.path(forResource: "AudToMp3Engine", ofType: "html") else {
                throw EngineError.engineNotFound
            }
            let html = try String(contentsOfFile: path, encoding: .utf8)
            let wv = WKWebView(frame: .zero)
            // 引擎已把 JS 和 WASM 全部内联，loadHTMLString 无需任何本地文件访问权限
            wv.loadHTMLString(html, baseURL: nil)
            // 内联 WASM 约 380 KB，低速设备解码需要时间，最多等待 15 秒
            for _ in 0..<150 {
                let ready = (try? await wv.evaluateJavaScript("window.ENGINE_READY === true")) as? Bool ?? false
                if ready {
                    self.webView = wv
                    return
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw EngineError.engineLoadFailed("WASM 解码器未在 15 秒内就绪")
        }
        preparing = task
        do {
            try await task.value
        } catch {
            preparing = nil
            throw error
        }
        guard let webView else { throw EngineError.engineLoadFailed("WebView 未就绪") }
        return webView
    }

    /// 将微信 .aud（SILK v3）转成 MP3
    /// - Parameters:
    ///   - audData: .aud 文件的原始二进制
    ///   - sampleRate: 采样率，iPhone 微信语音通常为 24000；声音变调时可试 16000 / 8000
    ///   - bitrate: MP3 码率，默认 96 kbps（语音足够清晰，体积小）
    func convert(audData: Data, sampleRate: Int = 24000, bitrate: Int = 96) async throws -> Converted {
        let wv = try await prepare()
        let b64 = audData.base64EncodedString()
        // 用 JSON 序列化生成安全字符串字面量，避免 base64 内容触发 JS 转义问题
        let jsonArg = String(data: try JSONSerialization.data(withJSONObject: [b64]), encoding: .utf8)!
        let js = "window.audToMp3Base64(\(jsonArg), \(sampleRate), \(bitrate))"
        guard let dict = try await wv.evaluateJavaScript(js) as? [String: Any],
              let mp3B64 = dict["mp3Base64"] as? String,
              let mp3 = Data(base64Encoded: mp3B64), !mp3.isEmpty else {
            throw EngineError.invalidResponse("引擎未返回 MP3 数据（可尝试调整采样率）")
        }
        return Converted(
            mp3Data: mp3,
            durationMs: (dict["durationMs"] as? NSNumber)?.intValue ?? 0,
            sampleRate: (dict["sampleRate"] as? NSNumber)?.intValue ?? sampleRate
        )
    }
}
