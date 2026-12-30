import Foundation
import UIKit
import WebKit

// MARK: - 微信 .aud (SILK v3) → MP3 离线转码引擎封装（流式分批）
//
// 来源：资料库「你的 iOS 工程」中的 AudToMp3Converter.swift + AudToMp3Engine.html
// 集成：AudToMp3Engine.html 已放入 App Bundle（Copy Bundle Resources），
//       WKWebView 以 loadHTMLString 加载内联 JS/WASM，全程离线，不申请网络权限。
//
// 通信方式：window.audToMp3Base64 / audToMp3Native 是 async 函数，返回 Promise；
//       WKWebView.evaluateJavaScript 无法序列化 Promise，因此统一调用
//       window.audToMp3DecodeBatch，由 messageHandlers.audToMp3Bridge 分块回传 MP3。
//
// 长语音策略：Swift 侧按 SILK v3 帧长度切分，每批约 500 帧（10 秒音频）拼上
//       标准头 0x02 + "#!SILK_V3" 后交给 WASM 解码并即时 LAME 编码回传，
//       批间重叠 8 帧以平滑解码器状态。内存恒定，UI 可显示逐批进度。
//
// 说明：原独立界面使用 .fileImporter，与 Filee 真机导入规范冲突，
//       故统一由 Filee 主流程（UIDocumentPickerViewController / 外部文件打开）导入。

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
        case unsupportedFormat(String)

        var errorDescription: String? {
            switch self {
            case .engineNotFound:
                return "找不到转码引擎，请确认已加入工程并勾选 Copy Bundle Resources"
            case .engineLoadFailed(let message):
                return "转码引擎初始化失败：\(message)"
            case .invalidResponse(let message):
                return "转码失败：\(message)"
            case .unsupportedFormat(let message):
                return "转码失败：\(message)"
            }
        }
    }

    private struct FrameRange {
        let offset: Int
        let length: Int
    }

    private struct BatchPlan {
        let index: Int
        let start: Int
        let end: Int
        let skip: Int
    }

    private final class BatchCall {
        var chunks: [Int: Data] = [:]
        var totalBytes = 0
        let continuation: CheckedContinuation<(durationMs: Int, chunks: [(Int, Data)]), Error>
        init(_ continuation: CheckedContinuation<(durationMs: Int, chunks: [(Int, Data)]), Error>) {
            self.continuation = continuation
        }
    }

    private static let silkHeader = Data([2] + Array("#!SILK_V3".utf8))
    private static let batchFrames = 500     // 每批 500 帧 × 20ms = 10 秒音频
    private static let overlapFrames = 8     // 批间重叠 8 帧（160ms）平滑解码器状态
    private static let bridgeName = "audToMp3Bridge"

    static let shared = AudToMp3Converter()
    private var webView: WKWebView?
    private var preparing: Task<Void, Error>?
    private var pendingBatches: [String: BatchCall] = [:]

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
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            wv.configuration.userContentController.add(self, name: Self.bridgeName)
            // baseURL 必须给合法的 http URL：about:blank 下 location.href 非法，
            // 任何 new URL("silk.wasm", location.href) 都会抛 "cannot be parsed as a URL"。
            // WASM 二进制已内联（wasmBinary），不会发起任何网络请求。
            wv.loadHTMLString(html, baseURL: URL(string: "https://localhost/"))
            // 关键：WKWebView 不在视图层级时，iOS 会暂停其页面进程，
            // 异步任务（WASM 编译、messageHandler 回传）全部冻结，转换会永远卡住。
            // 因此必须挂到 keyWindow 上（1x1、几乎透明、不可交互）保持活跃。
            Self.attachToWindow(wv)
            // WASM 预热是异步编译，最多等待 15 秒；失败时回传具体错误
            for _ in 0..<150 {
                if let err = (try? await wv.evaluateJavaScript("window.ENGINE_ERROR")) as? String, !err.isEmpty {
                    throw EngineError.engineLoadFailed(err)
                }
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

    /// 把离屏 WKWebView 挂到 keyWindow，保证页面进程活跃（JS/WASM 异步任务不被冻结）
    private static func attachToWindow(_ wv: WKWebView) {
        guard wv.superview == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            ?? scenes.first?.windows.first
        guard let window else { return }
        wv.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.isOpaque = true
        window.addSubview(wv)
    }

    /// 将微信 .aud（SILK v3）按帧分批转成 MP3
    /// - Parameters:
    ///   - audData: .aud 文件的原始二进制
    ///   - sampleRate: 采样率，iPhone 微信语音通常为 24000；声音变调时可试 16000 / 8000
    ///   - bitrate: MP3 码率，默认 96 kbps
    ///   - onProgress: 逐批进度回调（0...1）
    func convert(
        audData: Data,
        sampleRate: Int = 24000,
        bitrate: Int = 96,
        onProgress: ((Double) -> Void)? = nil
    ) async throws -> Converted {
        let wv = try await prepare()
        let (frames, header) = try Self.parseSilkFrames(audData)
        let plan = Self.makePlan(frameCount: frames.count)
        let callId = UUID().uuidString

        var collected: [(batch: Int, index: Int, data: Data)] = []
        var durationMs = 0
        for (batchIndex, p) in plan.enumerated() {
            var batchData = Data(header)
            for f in frames[p.start..<p.end] {
                batchData.append(audData[f.offset ..< (f.offset + 2 + f.length)])
            }
            let result = try await runBatch(
                wv: wv,
                callId: callId,
                batch: batchIndex,
                batchData: batchData,
                sampleRate: sampleRate,
                bitrate: bitrate,
                skipFrames: p.skip
            )
            durationMs += max(0, result.durationMs - p.skip * 20)
            for (index, data) in result.chunks {
                collected.append((batchIndex, index, data))
            }
            onProgress?(Double(batchIndex + 1) / Double(plan.count))
        }

        collected.sort {
            if $0.batch != $1.batch { return $0.batch < $1.batch }
            return $0.index < $1.index
        }
        var mp3 = Data()
        mp3.reserveCapacity(collected.reduce(0) { $0 + $1.data.count })
        for item in collected { mp3.append(item.data) }
        guard !mp3.isEmpty else {
            throw EngineError.invalidResponse("引擎未返回 MP3 数据（可尝试调整采样率）")
        }
        return Converted(mp3Data: mp3, durationMs: durationMs, sampleRate: sampleRate)
    }

    // MARK: - SILK v3 帧切分

    /// 解析微信 .aud 中的 SILK v3 帧边界。
    /// 兼容四类常见变体：
    ///   1. 标准 0x02 + "#!SILK_V3" + 帧
    ///   2. 微信头尾随额外 0x02：0x02 + "#!SILK_V3" + 0x02 + 帧
    ///   3. 无 "#!SILK_V3" 标记的裸 SILK v3 帧流（微信语音库/备份工具导出常见）
    ///   4. 裸帧流前带 1~2 字节前缀（如 0x02）
    /// 判定方式：从候选起点按「2 字节小端帧长 + 帧数据」走帧链，
    /// 要求单帧长度合理、帧数 >= 2，并优先选择恰好消费完整文件的起点。
    private static func parseSilkFrames(_ data: Data) throws -> (frames: [FrameRange], header: Data) {
        if data.starts(with: Data("#!AMR".utf8)) {
            throw EngineError.unsupportedFormat("这是 AMR-NB 编码语音（#!AMR），当前引擎仅支持 SILK v3")
        }
        for magic in ["RIFF", "OggS", "ID3", "fLaC", "FTYP"] {
            if data.starts(with: Data(magic.utf8)) {
                throw EngineError.unsupportedFormat("这是 \(magic) 音频容器，不是微信 SILK v3 语音")
            }
        }

        let marker = Data("#!SILK_V3".utf8)
        var starts: [Int] = []
        if let range = data.range(of: marker) {
            let end = range.upperBound
            if end < data.count && data[end] == 2 {
                starts.append(end + 1) // 优先跳过微信头尾随的额外 0x02
            }
            starts.append(end)
        } else {
            // 无文件头：按帧链完整性自动判定裸 SILK 起点
            starts = [0, 1, 2, 3, 4]
        }

        var best: (frames: [FrameRange], score: Int)?
        for start in starts where start < data.count {
            var frames: [FrameRange] = []
            var off = start
            while off + 2 <= data.count {
                let len = Int(data[off]) | (Int(data[off + 1]) << 8)
                if len < 8 || len > 4096 || off + 2 + len > data.count { break }
                frames.append(FrameRange(offset: off, length: len))
                off += 2 + len
            }
            let trailing = data.count - off
            guard frames.count >= 2 else { continue }
            let complete = trailing <= 2
            let score = (complete ? 1_000_000 : 0) + off + frames.count * 100
            if best == nil || score > best!.score {
                best = (frames, score)
            }
            if complete && frames.count >= 5 {
                return (frames, silkHeader)
            }
        }
        if let best {
            return (best.frames, silkHeader)
        }
        let headHex = data.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
        throw EngineError.unsupportedFormat(
            "无法识别 SILK v3 语音帧（大小 \(data.count) 字节，头部 \(headHex)），请上传此 .aud 原文件以便扩展解码"
        )
    }

    private static func makePlan(frameCount: Int) -> [BatchPlan] {
        var plan: [BatchPlan] = []
        var start = 0
        var index = 0
        while start < frameCount {
            let end = min(start + batchFrames, frameCount)
            let skip = start == 0 ? 0 : overlapFrames
            plan.append(BatchPlan(index: index, start: start, end: end, skip: skip))
            if end == frameCount { break }
            start = max(start + 1, end - overlapFrames)
            index += 1
        }
        return plan
    }

    // MARK: - 单批解码桥接

    private func runBatch(
        wv: WKWebView,
        callId: String,
        batch: Int,
        batchData: Data,
        sampleRate: Int,
        bitrate: Int,
        skipFrames: Int
    ) async throws -> (durationMs: Int, chunks: [(Int, Data)]) {
        let key = "\(callId)-\(batch)"
        let b64 = batchData.base64EncodedString()
        let jsonArg = String(data: try JSONSerialization.data(
            withJSONObject: [callId, batch, b64, sampleRate, bitrate, skipFrames]
        ), encoding: .utf8)!
        let js = "window.audToMp3DecodeBatch(\(jsonArg)); undefined;"

        return try await withCheckedThrowingContinuation { continuation in
            pendingBatches[key] = BatchCall(continuation)
            wv.evaluateJavaScript(js) { [weak self] _, error in
                guard let self, let error else { return }
                Task { @MainActor in
                    self.finishBatch(key, result: nil, error: error)
                }
            }
            // 单批仅约 10 秒音频，45 秒无响应视为引擎冻结
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 45 * 1_000_000_000)
                self.finishBatch(key, result: nil,
                                 error: EngineError.invalidResponse("第 \(batch + 1) 段解码超时，请保持 App 在前台后重试"))
            }
        }
    }

    private func finishBatch(
        _ key: String,
        result: (durationMs: Int, chunks: [(Int, Data)])?,
        error: Error?
    ) {
        guard let call = pendingBatches.removeValue(forKey: key) else { return }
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
        guard message.name == Self.bridgeName, let body = message.body as? [String: Any],
              let callId = body["callId"] as? String else { return }
        let type = body["type"] as? String ?? ""
        let batch = (body["batch"] as? NSNumber)?.intValue ?? 0
        let key = "\(callId)-\(batch)"
        Task { @MainActor in
            switch type {
            case "chunk":
                guard let call = pendingBatches[key],
                      let b64 = body["b64"] as? String,
                      let data = Data(base64Encoded: b64), !data.isEmpty else { return }
                let index = (body["index"] as? NSNumber)?.intValue ?? call.chunks.count
                call.chunks[index] = data
                call.totalBytes += data.count
            case "batchDone":
                guard let call = pendingBatches[key] else { return }
                let duration = (body["durationMs"] as? NSNumber)?.intValue ?? 0
                let chunks = call.chunks.keys.sorted().compactMap { idx in
                    call.chunks[idx].map { (idx, $0) }
                }
                finishBatch(key, result: (duration, chunks), error: nil)
            case "fail":
                let msg = body["error"] as? String ?? "未知解码错误"
                finishBatch(key, result: nil, error: EngineError.invalidResponse(msg))
            default:
                break
            }
        }
    }
}
