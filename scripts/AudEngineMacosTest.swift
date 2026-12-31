import Cocoa
import Foundation
import WebKit

// 用法：AudEngineMacosTest <AudToMp3Engine.html> <opus_raw_v1.aud>
// 在 macOS runner 上用真实 WebKit 验证 OPUS 解码、预热状态与轮询通道。
let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("用法：AudEngineMacosTest <html> <aud>\n", stderr)
    exit(2)
}
let html = try String(contentsOfFile: args[1], encoding: .utf8)
let audBase64 = try Data(contentsOf: URL(fileURLWithPath: args[2])).base64EncodedString()

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
    styleMask: [],
    backing: .buffered,
    defer: false
)
let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
window.contentView = webView
window.orderFrontRegardless()
webView.loadHTMLString(html, baseURL: URL(string: "https://localhost/"))

func evalSync(_ js: String) -> Any? {
    var value: Any?
    var jsError: Error?
    var finished = false
    let done = Date().addingTimeInterval(5)
    webView.evaluateJavaScript(js) { v, e in
        value = v
        jsError = e
        finished = true
    }
    while !finished && Date() < done {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    if let jsError {
        print("evaluateJavaScript 失败：\(jsError.localizedDescription)")
        exit(1)
    }
    return value
}

func jsonLiteral(_ value: Any) -> String {
    // macOS Foundation 默认不允许顶层标量，需要显式 .fragmentsAllowed。
    String(data: try! JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]), encoding: .utf8)!
}

// 等待 SILK/OPUS 两个 WASM 预热完成。
var ready = false
for _ in 0..<150 {
    let silkReady = (evalSync("window.ENGINE_READY === true") as? Bool) == true
    if let error = evalSync("window.ENGINE_ERROR") as? String, !error.isEmpty {
        print("SILK 预热失败：\(error)")
        exit(1)
    }
    if silkReady {
        ready = true
        break
    }
    usleep(100_000)
}
guard ready else {
    print("SILK 引擎未在 15 秒内就绪")
    exit(1)
}
var opusReady = false
for _ in 0..<150 {
    if let error = evalSync("window.OPUS_ERROR") as? String, !error.isEmpty {
        print("OPUS 预热失败：\(error)")
        exit(1)
    }
    if (evalSync("window.OPUS_READY === true") as? Bool) == true {
        opusReady = true
        break
    }
    usleep(100_000)
}
guard opusReady else {
    print("OPUS 引擎未在 15 秒内就绪")
    exit(1)
}

// 回归 v1.9.11：把 atob/btoa 覆盖为抛异常，证明引擎已完全不依赖 WebKit 内置 Base64。
_ = evalSync("""
(atob = function() { throw new Error("atob is banned"); }, btoa = function() { throw new Error("btoa is banned"); }, true);
""")
if (evalSync("typeof atob === 'function' && typeof btoa === 'function'") as? Bool) != true {
    print("atob/btoa 覆盖失败")
    exit(1)
}

// 走备用轮询通道，直接覆盖真机曾出错的参数展开和 __fileeJobs 查询。
// 连续多轮可同时暴露 OPUS 解码器 alloc/free 不配对造成的 WASM 堆损坏。
func pollConvert() -> (bytes: Int, duration: Int)? {
    let callId = UUID().uuidString
    let arguments = [
        jsonLiteral(callId),
        jsonLiteral(audBase64),
        jsonLiteral(48000),
        jsonLiteral(96),
        jsonLiteral(0)
    ].joined(separator: ",")
    guard (evalSync("window.audToMp3Start(\(arguments)); true;") as? NSNumber)?.boolValue == true else {
        print("无法启动 OPUS 转码任务")
        return nil
    }
    let callIdJson = jsonLiteral(callId)
    for _ in 0..<150 {
        guard let text = evalSync("window.audToMp3Poll(\(callIdJson))") as? String,
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            usleep(200_000)
            continue
        }
        let status = obj["status"] as? String ?? ""
        if status == "done" {
            guard let mp3Base64 = obj["mp3Base64"] as? String,
                  let mp3 = Data(base64Encoded: mp3Base64),
                  mp3.count > 128 else {
                print("OPUS 轮询返回的 MP3 无效")
                return nil
            }
            return (mp3.count, (obj["durationMs"] as? NSNumber)?.intValue ?? 0)
        }
        if status == "failed" {
            print("OPUS 转码失败：\(obj["error"] as? String ?? "未知错误")")
            return nil
        }
        usleep(200_000)
    }
    print("OPUS 轮询超时")
    return nil
}

var expectedBytes = 0
for round in 1...10 {
    guard let result = pollConvert() else {
        print("OPUS 第 \(round) 轮失败")
        exit(1)
    }
    if round == 1 {
        expectedBytes = result.bytes
        print("WebKit OPUS E2E OK：MP3 \(result.bytes) bytes，duration \(result.duration) ms")
    } else if result.bytes != expectedBytes {
        print("OPUS 第 \(round) 轮输出不稳定：\(result.bytes) != \(expectedBytes)")
        exit(1)
    }
}
print("WebKit OPUS 连续 10 轮通过：每次 \(expectedBytes) bytes")
exit(0)
