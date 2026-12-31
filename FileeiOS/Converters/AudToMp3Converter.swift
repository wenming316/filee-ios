import Foundation
import UIKit
import WebKit

// MARK: - 微信 .aud (SILK v3 / OPUS) → MP3 离线转码引擎封装（流式分批）
//
// 来源：资料库「你的 iOS 工程」中的 AudToMp3Converter.swift + AudToMp3Engine.html
// 集成：AudToMp3Engine.html 已放入 App Bundle（Copy Bundle Resources），
//       WKWebView 以 loadHTMLString 加载内联 JS/WASM，全程离线，不申请网络权限。
// 支持两种微信语音封装：
//   - #!SILK_V3（silk-wasm 解码）：Swift 侧按帧分批、重叠，逐批转码。
//   - #!OPUS_RAW_V1（libopus WASM 解码）：采样率/声道在文件头，整文件一次解码。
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
        case engineUnresponsive(String)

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
            case .engineUnresponsive(let message):
                return "转码引擎无响应：\(message)"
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

    // 微信 .aud 的另一种封装：#!OPUS_RAW_V1（libopus），采样率/声道在 16 字节头里
    private static let opusRawMagic = Data("#!OPUS_RAW_V1".utf8)
    private static let opusRates: [Int] = [8000, 12000, 16000, 24000, 48000]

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
            throw EngineError.engineLoadFailed("WASM 解码器未在 15 秒内就绪（引擎通信通道无响应，请保持 App 在前台）")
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

    /// 等待 OPUS 预热完成；失败时立即给出具体错误，避免主通道出现无法诊断的泛化异常。
    private func ensureOpusReady(_ wv: WKWebView) async throws {
        for _ in 0..<150 {   // 150 × 100ms = 15 秒
            if let error = (try? await wv.evaluateJavaScript("window.OPUS_ERROR")) as? String, !error.isEmpty {
                throw EngineError.engineLoadFailed("OPUS 解码器初始化失败：\(error)")
            }
            let ready = (try? await wv.evaluateJavaScript("window.OPUS_READY === true")) as? Bool ?? false
            if ready { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw EngineError.engineLoadFailed("OPUS 解码器未在 15 秒内就绪，请保持 App 在前台后重试")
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

    /// 将微信 .aud（SILK v3 / OPUS_RAW_V1）转成 MP3
    /// - Parameters:
    ///   - audData: .aud 文件的原始二进制
    ///   - sampleRate: SILK 采样率，iPhone 微信语音通常为 24000；OPUS 以文件头为准，此参数仅兜底
    ///   - bitrate: MP3 码率，默认 96 kbps
    ///   - onProgress: 逐批进度回调（0...1）
    func convert(
        audData: Data,
        sampleRate: Int = 24000,
        bitrate: Int = 96,
        onProgress: ((Double) -> Void)? = nil
    ) async throws -> Converted {
        let wv = try await prepare()

        // OPUS 语音（#!OPUS_RAW_V1）：采样率/声道在文件头，整文件一次性解码，
        // 引擎侧按文件头采样率转码，这里传的 sampleRate 仅作兜底。
        if audData.starts(with: Self.opusRawMagic) {
            // OPUS 引擎在 HTML 加载时预热；解码前等待一次结果，避免预热中的并发初始化竞争。
            try await ensureOpusReady(wv)
            let result = try await runBatch(
                wv: wv, batchData: audData, sampleRate: sampleRate, bitrate: bitrate, skipFrames: 0
            )
            onProgress?(1.0)
            return Converted(
                mp3Data: result.mp3,
                durationMs: result.durationMs,
                sampleRate: Self.opusSampleRate(audData)
            )
        }

        let (frames, header) = try Self.parseSilkFrames(audData)
        let plan = Self.makePlan(frameCount: frames.count)

        var mp3 = Data()
        var durationMs = 0
        for (batchIndex, p) in plan.enumerated() {
            var batchData = Data(header)
            for f in frames[p.start..<p.end] {
                batchData.append(audData[f.offset ..< (f.offset + 2 + f.length)])
            }
            do {
                let result = try await runBatch(
                    wv: wv,
                    batchData: batchData,
                    sampleRate: sampleRate,
                    bitrate: bitrate,
                    skipFrames: p.skip
                )
                durationMs += result.durationMs
                mp3.append(result.mp3)
            } catch {
                throw EngineError.invalidResponse(
                    "第 \(batchIndex + 1)/\(plan.count) 段失败：\(error.localizedDescription)"
                )
            }
            onProgress?(Double(batchIndex + 1) / Double(plan.count))
        }

        guard !mp3.isEmpty else {
            throw EngineError.invalidResponse("引擎未返回 MP3 数据（可尝试调整采样率）")
        }
        return Converted(mp3Data: mp3, durationMs: durationMs, sampleRate: sampleRate)
    }

    // MARK: - SILK v3 帧切分

    /// 从 #!OPUS_RAW_V1 的 16 字节头读取采样率（字节 13 为采样率索引）
    private static func opusSampleRate(_ data: Data) -> Int {
        guard data.count > 13 else { return 24000 }
        let idx = Int(data[data.startIndex + 13])
        return (idx >= 0 && idx < opusRates.count) ? opusRates[idx] : 24000
    }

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

    // MARK: - 单批解码桥接（双通道）

    /// 单批解码：优先用 `callAsyncJavaScript`（WebKit 内部 await JS Promise），
    /// 失败时退回「evaluateJavaScript 启动 + 轮询 window.__fileeJobs」。
    /// 两条通道都走 evaluateJavaScript 家族 API——真机已验证其可用；
    /// WKScriptMessageHandler 的 postMessage 在真机上不可靠，故不再作为主通道。
    private func runBatch(
        wv: WKWebView,
        batchData: Data,
        sampleRate: Int,
        bitrate: Int,
        skipFrames: Int
    ) async throws -> (durationMs: Int, mp3: Data) {
        let b64 = batchData.base64EncodedString()
        var channelErrors: [String] = []

        // 通道 A：callAsyncJavaScript
        do {
            let value = try await callAsyncWithTimeout(
                wv: wv,
                body: "return await window.audToMp3ConvertBatchSafe(arguments.b64, arguments.rate, arguments.bitrate, arguments.skip);",
                arguments: ["b64": b64, "rate": sampleRate, "bitrate": bitrate, "skip": skipFrames],
                seconds: 30
            )
            if let dict = value as? [String: Any] {
                // 安全通道把 JS 异常作为普通对象返回，真机上必须读取 error 才能看到真实根因。
                if let ok = dict["ok"] as? NSNumber, ok.boolValue {
                    if let mp3B64 = dict["mp3Base64"] as? String,
                       let data = Data(base64Encoded: mp3B64), !data.isEmpty {
                        let duration = (dict["durationMs"] as? NSNumber)?.intValue ?? 0
                        return (duration, data)
                    }
                    throw EngineError.invalidResponse("引擎返回空 MP3")
                } else {
                    // 已收到引擎的结构化失败结果，说明通信正常；同一输入立即重试只会重复解码并增加内存峰值。
                    let message = dict["error"] as? String ?? "未知 JS 异常"
                    throw EngineError.invalidResponse(message)
                }
            } else {
                channelErrors.append("通道A返回结构异常")
            }
        } catch let error as EngineError {
            // 超时或已拿到引擎返回的结构化错误时，主任务可能仍在运行；不能再启动同一文件的第二份解码。
            throw error
        } catch {
            channelErrors.append("通道A：\(Self.describeError(error))")
        }

        // 通道 B：启动任务 + 轮询结果
        do {
            return try await pollJob(
                wv: wv,
                b64: b64,
                sampleRate: sampleRate,
                bitrate: bitrate,
                skipFrames: skipFrames
            )
        } catch {
            channelErrors.append("通道B：\(Self.describeError(error))")
        }

        let combined = channelErrors.joined(separator: "；")
        let hasDetailedFailure = channelErrors.contains { message in
            !message.contains("超时") && !message.contains("无响应") && !message.contains("JavaScript exception")
        }
        if hasDetailedFailure {
            throw EngineError.invalidResponse(combined)
        }
        throw EngineError.engineUnresponsive(combined)
    }

    /// 尽可能提取 WKWebView 返回的真实 JavaScript 异常信息。
    private static func describeError(_ error: Error) -> String {
        let ns = error as NSError
        var details: [String] = []
        if let message = ns.userInfo["WKJavaScriptExceptionMessage"] as? String, !message.isEmpty {
            details.append(message)
            if let line = ns.userInfo["WKJavaScriptExceptionLineNumber"] as? NSNumber {
                details.append("第 \(line.intValue) 行")
            }
            if let column = ns.userInfo["WKJavaScriptExceptionColumnNumber"] as? NSNumber {
                details.append("第 \(column.intValue) 列")
            }
            if let source = ns.userInfo["WKJavaScriptExceptionSourceURL"] as? String, !source.isEmpty {
                details.append(source)
            }
            return details.joined(separator: "，")
        }
        let description = ns.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? "未知错误" : description
    }

    /// 调用 JS 异步函数并等待结果，带超时保护（真机 JS 挂起时不会无限等待）
    private func callAsyncWithTimeout(
        wv: WKWebView,
        body: String,
        arguments: [String: Any],
        seconds: Double
    ) async throws -> Any {
        let box = JSResultBox()
        let task = Task { @MainActor in
            do {
                let value = try await wv.callAsyncJavaScript(
                    body, arguments: arguments, in: nil, contentWorld: .page
                )
                box.complete(.success(value))
            } catch {
                box.complete(.failure(error))
            }
        }
        let deadline = Date().addingTimeInterval(seconds)
        while !box.isDone {
            if Date() >= deadline {
                task.cancel()
                throw EngineError.engineUnresponsive("JS 超过 \(Int(seconds)) 秒未返回")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return try box.result()
    }

    /// 通道 B：启动 JS 任务并轮询 window.__fileeJobs
    private func pollJob(
        wv: WKWebView,
        b64: String,
        sampleRate: Int,
        bitrate: Int,
        skipFrames: Int
    ) async throws -> (durationMs: Int, mp3: Data) {
        let callId = UUID().uuidString
        func jsonString(_ value: Any) throws -> String {
            // iOS/macOS 的 JSONSerialization 默认拒绝顶层字符串和数字。
            // 必须允许 fragments，且不能使用 try!：通信降级绝不能把可恢复错误变成 App 闪退。
            let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            guard let text = String(data: data, encoding: .utf8) else {
                throw EngineError.invalidResponse("无法编码 JavaScript 调用参数")
            }
            return text
        }
        let argsJson = try [
            jsonString(callId),
            jsonString(b64),
            jsonString(sampleRate),
            jsonString(bitrate),
            jsonString(skipFrames)
        ].joined(separator: ",")
        let callIdJson = try jsonString(callId)
        guard let started = try? await wv.evaluateJavaScript("window.audToMp3Start(\(argsJson)); true;"),
              (started as? NSNumber)?.boolValue == true else {
            throw EngineError.invalidResponse("无法启动转码任务")
        }

        var lastPollError = ""
        for _ in 0..<150 {   // 150 × 200ms = 30 秒
            try await Task.sleep(nanoseconds: 200_000_000)
            do {
                guard let polled = try await wv.evaluateJavaScript("window.audToMp3Poll(\(callIdJson))"),
                      let text = polled as? String,
                      let data = text.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data),
                      let obj = parsed as? [String: Any] else {
                    lastPollError = "轮询返回结构异常"
                    continue
                }
                switch obj["status"] as? String ?? "" {
                case "done":
                    let mp3B64 = obj["mp3Base64"] as? String ?? ""
                    guard let mp3 = Data(base64Encoded: mp3B64), !mp3.isEmpty else {
                        throw EngineError.invalidResponse("引擎返回的 MP3 数据为空")
                    }
                    return ((obj["durationMs"] as? NSNumber)?.intValue ?? 0, mp3)
                case "failed":
                    throw EngineError.invalidResponse(obj["error"] as? String ?? "解码失败")
                default:
                    continue
                }
            } catch let error as EngineError {
                throw error
            } catch {
                lastPollError = Self.describeError(error)
                continue
            }
        }
        if lastPollError.isEmpty {
            throw EngineError.engineUnresponsive("30 秒内未收到引擎结果")
        }
        throw EngineError.invalidResponse("轮询失败：\(lastPollError)")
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

/// 跨线程安全地回传 JS 调用结果（callAsyncJavaScript 走后台任务，主线程轮询读取）
final class JSResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Any, Error>?

    func complete(_ result: Result<Any, Error>) {
        lock.lock(); defer { lock.unlock() }
        if value == nil { value = result }
    }

    var isDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return value != nil
    }

    func result() throws -> Any {
        lock.lock(); defer { lock.unlock() }
        guard let value else {
            throw AudToMp3Converter.EngineError.engineUnresponsive("引擎无响应")
        }
        return try value.get()
    }
}
