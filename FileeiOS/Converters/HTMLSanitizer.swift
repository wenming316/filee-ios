import Foundation

/// HTML 预清洗器 —— 把微信公众号文章转换里验证过的清洗能力，复用到「本地 HTML 转 PDF」。
///
/// 解决的正是 HTML 转 PDF 的两类顽疾：
///   1) 文字超界：网页常见 `white-space:nowrap` / 固定 `width` / `position:absolute` / `transform`，
///      静态排版时文字不换行或越过页面右边界被裁掉；
///   2) 显示不全：微信/网页把正文设为 `opacity:0` / `visibility:hidden` / `display:none`，
///      靠 JS 注入后才显示；离线静态 HTML 没有 JS，直接渲染就整块丢失。
///
/// 设计：纯字符串/正则清洗，转成"排版友好"的 HTML 再交给 HTMLRichParser。
/// 不改动语义标签与文本，只中和/剔除会导致超界或隐藏的样式声明。
enum HTMLSanitizer {

    /// 清洗 HTML 文本，返回适合离线高保真排版的版本。
    static func sanitize(_ html: String) -> String {
        var s = html
        s = dropNonContentBlocks(s)     // 移除 script/style/noscript/svg 等非正文块
        s = neutralizeHiddenStyles(s)   // opacity:0 / visibility:hidden / display:none -> 可见
        s = neutralizeOverflowStyles(s) // nowrap / absolute / 固定宽 / transform -> 去除越界因素
        s = promoteLazyImages(s)        // data-src -> src（懒加载图片）
        return s
    }

    // MARK: - 非正文块

    /// script/style/noscript 内容若被误当文本会出现在 PDF 里；svg 内文本同理。直接移除整块。
    private static func dropNonContentBlocks(_ s: String) -> String {
        var out = s
        let blockTags = ["script", "style", "noscript", "svg", "canvas", "iframe", "video", "audio"]
        for tag in blockTags {
            let pattern = "<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)\\s*>"
            if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(in: out, options: [],
                    range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "")
            }
            // 单个未闭合标签也去掉
            let single = "<\(tag)\\b[^>]*/?>"
            if let re = try? NSRegularExpression(pattern: single, options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(in: out, options: [],
                    range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "")
            }
        }
        // HTML 注释
        if let re = try? NSRegularExpression(pattern: "<!--[\\s\\S]*?-->", options: []) {
            out = re.stringByReplacingMatches(in: out, options: [],
                range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "")
        }
        return out
    }

    // MARK: - 隐藏样式 -> 可见

    /// 微信/网页把正文设为不可见，靠 JS 恢复。这里在文本层把这类声明直接删掉，
    /// 让静态渲染也能显示（与 WeChatArticleConverter.stripHiddenStyles 同策略）。
    private static func neutralizeHiddenStyles(_ s: String) -> String {
        var out = s
        let patterns = [
            "(?:-webkit-)?opacity\\s*:\\s*0(?:\\.0+)?\\s*;?",
            "visibility\\s*:\\s*hidden\\s*;?",
            "display\\s*:\\s*none\\s*;?",
            "content-visibility\\s*:\\s*hidden\\s*;?"
        ]
        for p in patterns {
            if let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(in: out, options: [],
                    range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "")
            }
        }
        return out
    }

    // MARK: - 越界样式 -> 中和

    /// 中和会让文字不换行或跑出页面的样式：
    /// - white-space:nowrap/pre -> normal（允许折行）
    /// - word-break:keep-all -> break-all（中英混排可断行）
    /// - position:absolute/fixed -> static（回到文档流，避免脱离排版）
    /// - transform / 固定超大 width/height -> 删除（避免整体位移或撑破页面）
    private static func neutralizeOverflowStyles(_ s: String) -> String {
        var out = s
        let replaceMap: [(String, String)] = [
            ("white-space\\s*:\\s*(?:nowrap|pre)\\b", "white-space:normal;"),
            ("word-break\\s*:\\s*keep-all", "word-break:break-all;"),
            ("word-wrap\\s*:\\s*normal", "word-wrap:break-word;"),
            ("position\\s*:\\s*(?:absolute|fixed)", "position:static;"),
            ("float\\s*:\\s*(?:left|right)", "float:none;")
        ]
        for (p, repl) in replaceMap {
            if let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(in: out, options: [],
                    range: NSRange(location: 0, length: (out as NSString).length), withTemplate: repl)
            }
        }
        // transform 常把整块内容移出可视区，删掉
        if let re = try? NSRegularExpression(pattern: "(?:-webkit-)?transform\\s*:[^;\"']+", options: [.caseInsensitive]) {
            out = re.stringByReplacingMatches(in: out, options: [],
                range: NSRange(location: 0, length: (out as NSString).length), withTemplate: "")
        }
        // 固定像素宽度超过 A4 正文宽（约 500pt ≈ 667px）会撑破页面；过大值改为自适应
        out = clampLargeDimensions(out)
        return out
    }

    /// 把 style 中过大的 width/min-width/height（px）改为 auto，避免撑破页面。
    private static func clampLargeDimensions(_ s: String) -> String {
        let pattern = "(min-width|width|min-height|height)\\s*:\\s*(\\d{3,6})px"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        let ns = s as NSString
        var out = s
        let matches = re.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length))
        // 从后往前，按阈值替换
        for m in matches.reversed() {
            guard m.numberOfRanges >= 3 else { continue }
            let numRange = m.range(at: 2)
            let value = Int(ns.substring(with: numRange)) ?? 0
            let prop = ns.substring(with: m.range(at: 1)).lowercased()
            let limit = prop.contains("height") ? 1200 : 640
            if value > limit {
                out = (out as NSString).replacingCharacters(in: m.range, with: "\(prop):auto")
            }
        }
        return out
    }

    // MARK: - 懒加载图片

    /// 微信/很多网页把图片真实地址放 data-src，src 是占位图或空。提升到 src。
    private static func promoteLazyImages(_ s: String) -> String {
        let pattern = "<img\\b[^>]*>"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
        let ns = s as NSString
        let matches = re.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length))
        var out = s
        for m in matches.reversed() {
            let tag = ns.substring(with: m.range)
            guard let lazy = attr("data-src", in: tag) ?? attr("data-original", in: tag),
                  !lazy.isEmpty, !lazy.hasPrefix("data:") else { continue }
            var newTag = removeAttr("data-src", in: removeAttr("data-original", in: tag))
            newTag = setAttr("src", value: lazy, in: newTag)
            out = (out as NSString).replacingCharacters(in: m.range, with: newTag)
        }
        return out
    }

    // MARK: - 属性工具

    private static func attr(_ name: String, in tag: String) -> String? {
        let pattern = "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = tag as NSString
        guard let m = re.firstMatch(in: tag, options: [], range: NSRange(location: 0, length: ns.length)) else { return nil }
        for i in 1..<m.numberOfRanges {
            let r = m.range(at: i)
            if r.location != NSNotFound { return ns.substring(with: r) }
        }
        return nil
    }

    private static func removeAttr(_ name: String, in tag: String) -> String {
        let pattern = "\\s+\(name)\\s*=\\s*(?:\"[^\"]*\"|'[^']*'|[^\\s>]+)"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return tag }
        return re.stringByReplacingMatches(in: tag, options: [],
            range: NSRange(location: 0, length: (tag as NSString).length), withTemplate: "")
    }

    private static func setAttr(_ name: String, value: String, in tag: String) -> String {
        let pattern = "(\\b\(name)\\s*=\\s*)(?:\"[^\"]*\"|'[^']*'|[^\\s>]+)"
        let repl = "$1\"\(value)\""
        if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
           re.firstMatch(in: tag, options: [], range: NSRange(location: 0, length: (tag as NSString).length)) != nil {
            return re.stringByReplacingMatches(in: tag, options: [],
                range: NSRange(location: 0, length: (tag as NSString).length), withTemplate: repl)
        }
        if let gt = tag.firstIndex(of: ">") {
            var t = tag
            t.insert(contentsOf: " \(name)=\"\(value)\"", at: gt)
            return t
        }
        return tag
    }
}
