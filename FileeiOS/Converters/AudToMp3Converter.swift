import Foundation
import WebKit

// MARK: - 微信 .aud (SILK v3) → MP3 离线转码引擎封装
//
// 来源：资料库「你的 iOS 工程」中的 AudToMp3Converter.swift + AudToMp3Engine.html
// 集成：AudToMp3Engine.html 已放入 App Bundle（Copy Bundle Resources），
//       WKWebView 以 loadHTMLString 加载内联 JS/WASM，全程离线，不申请网络权限。
//
// 通信方式：window.audToMp3Base64 是 async 函数，返回 Promise；
//       WKWebView.evaluateJavaScript 无法序列化 Promise（会报
//       "JavaScript execution returned a result of an unsupported type"），
//       因此统一调用 window.audToMp3Native，由 messageHandlers.audToMp3Bridge
//       分块回传 MP3 数据与完成/失败事件。
//
// 说明：原独立界面使用 .fileImporter，与 Filee 真机导入规范冲突，
//       故统一由 Filee 主流程（UIDocumentPickerViewController / 外部文件打开）导入，
//       本文件只保留底层转码引擎。

@MainActor
final class AudToMp3Converter: NSObject, WKScriptMessageHandler {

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
                return "找不到转码引擎，请确认已加入工程并勾选 Copy Bundle Resources"
            case .engineLoadFailed(let message):
                return "转码引擎初始化失败：\(message)"
            case .invalidResponse(let message):
                return "转码失败：\(message)"
            }
        }
    }

    private final class PendingCall {
        var chunks: [Int: Data] = [:]
        var totalBytes = 0
        let continuation: CheckedContinuation<Converted, Error>
        init(_ continuation: CheckedContinuation<Converted, Error>) {
            self.continuation = continuation
        }
    }

    static let shared = AudToMp3Converter()
    private var webView: WKWebView?
    private var preparing: Task<Void, Error>?
    private var pendingCalls: [String: PendingCall] = [:]
    private let bridgeName = "audToMp3Bridge"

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
            // 注册原生消息桥（WKUserContentController 持有 handler，shared 为常驻单例）
            wv.configuration.userContentController.add(self, name: bridgeName)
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
        let callId = UUID().uuidString
        let b64 = audData.base64EncodedString()
        // 用 JSON 序列化生成安全参数，避免 base64 内容触发 JS 转义问题
        let jsonArg = String(data: try JSONSerialization.data(withJSONObject: [callId, b64]), encoding: .utf8)!
        let js = "window.audToMp3Native(\(jsonArg), \(sampleRate), \(bitrate)); undefined;"

        return try await withCheckedThrowingContinuation { continuation in
            let call = PendingCall(continuation)
            pendingCalls[callId] = call
            // 脚本本身立即返回 undefined；实际结果由 messageHandler 异步回调
            wv.evaluateJavaScript(js) { [weak self] _, error in
                guard let self, let error else { return }
                Task { @MainActor in
                    self.finish(callId, result: nil, error: error)
                }
            }
            // 超长语音解码可能耗时较久，设置 10 分钟保护避免永久挂起
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 600 * 1_000_000_000)
                self.finish(callId, result: nil,
                            error: EngineError.invalidResponse("转码超时，请检查音频长度后重试"))
            }
        }
    }

    private func finish(_ callId: String, result: Converted?, error: Error?) {
        guard let call = pendingCalls.removeValue(forKey: callId) else { return }
        if let error {
            call.continuation.resume(throwing: error)
        } else if let result {
            call.continuation.resume(returning: result)
        } else {
            call.continuation.resume(throwing: EngineError.invalidResponse("引擎未返回 MP3 数据"))
        }
    }

    // MARK: - WKScriptMessageHandler
    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == bridgeName, let body = message.body as? [String: Any],
              let callId = body["callId"] as? String else { return }
        let type = body["type"] as? String ?? ""
        Task { @MainActor in
            guard let call = pendingCalls[callId] else { return }
            switch type {
            case "chunk":
                if let b64 = body["b64"] as? String, let data = Data(base64Encoded: b64), !data.isEmpty {
                    let index = (body["index"] as? NSNumber)?.intValue ?? call.chunks.count
                    call.chunks[index] = data
                    call.totalBytes += data.count
                }
            case "done":
                var mp3 = Data()
                mp3.reserveCapacity(call.totalBytes)
                for index in call.chunks.keys.sorted() {
                    if let part = call.chunks[index] { mp3.append(part) }
                }
                guard !mp3.isEmpty else {
                    finish(callId, result: nil,
                           error: EngineError.invalidResponse("引擎未返回 MP3 数据（可尝试调整采样率）"))
                    return
                }
                let converted = Converted(
                    mp3Data: mp3,
                    durationMs: (body["durationMs"] as? NSNumber)?.intValue ?? 0,
                    sampleRate: (body["sampleRate"] as? NSNumber)?.intValue ?? 24000
                )
                finish(callId, result: converted, error: nil)
            case "fail":
                let msg = body["error"] as? String ?? "未知解码错误"
                finish(callId, result: nil, error: EngineError.invalidResponse(msg))
            default:
                break
            }
        }
    }
}
