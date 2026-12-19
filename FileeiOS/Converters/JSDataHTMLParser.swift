import Foundation

/// 数据驱动型 HTML 解析器。
///
/// 背景：现代单页 HTML（如"措施总览"）正文容器 `<main id="content"></main>` 是空的，
/// 全部内容放在 `<script>` 的 `const DATA = [ ... ]`（标准 JSON）里，靠 JavaScript 运行时渲染。
/// 静态 DOM 解析器只能读到导航壳，正文会全部丢失。
///
/// 本解析器：
///   1) 用状态机从 <script> 中准确定位 `= [ ... ]` 的 JSON 数组（正确处理字符串内的括号/转义）；
///   2) 用 JSONSerialization 解析为字典数组；
///   3) 递归遍历键值，映射为 RichDocument 的标题/段落/列表，保留层级与关键标签。
///
/// 只处理"通用数据数组"：不适用于微信文章（其正文在 DOM 里），调用方应先判空再回退。
enum JSDataHTMLParser {

    // MARK: - 对外入口

    /// 尝试从 HTML 的脚本数据中提取正文；失败或不适用返回 nil。
    static func parse(html: String) -> RichDocument? {
        guard let arrays = extractJSONArrays(from: html) else { return nil }
        // 选取"看起来像文章数据"的数组：元素为字典且含中文文本字段、条目数最多。
        var best: [Any]? = nil
        var bestScore = 0
        for arr in arrays {
            let score = scoreArray(arr)
            if score > bestScore { bestScore = score; best = arr }
        }
        guard let data = best, bestScore >= 2 else { return nil }

        var doc = RichDocument()
        var ctx = DocContext()
        renderValue(data, key: nil, level: 1, doc: &doc, ctx: &ctx)
        return doc.isEmpty ? nil : doc
    }

    // MARK: - 脚本 JSON 数组提取（状态机）

    private static func extractJSONArrays(from html: String) -> [[Any]]? {
        var results: [[Any]] = []
        // 只关心 <script ...> ... </script> 内的内容
        let ns = html as NSString
        var pos = 0
        while let sRange = range(of: "<script", in: ns, from: pos, options: [.caseInsensitive]) {
            let contentStart = sRange.location + sRange.length
            guard let close = range(of: "</script>", in: ns, from: contentStart, options: [.caseInsensitive]) else { break }
            let script = ns.substring(with: NSRange(location: contentStart, length: close.location - contentStart))
            if let arrs = arraysInScript(script) { results.append(contentsOf: arrs) }
            pos = close.location + close.length
        }
        return results.isEmpty ? nil : results
    }

    private static func range(of needle: String, in ns: NSString, from: Int, options: NSString.CompareOptions) -> NSRange? {
        guard from < ns.length else { return nil }
        let r = ns.range(of: needle, options: options, range: NSRange(location: from, length: ns.length - from))
        return r.location == NSNotFound ? nil : r
    }

    /// 在一段脚本里找所有 `= [ ... ]`（或 `: [ ... ]`）形态的 JSON 数组。
    private static func arraysInScript(_ script: String) -> [[Any]]? {
        var out: [[Any]] = []
        let s = script as NSString
        var i = 0
        while i < s.length {
            let ch = s.character(at: i)
            // 寻找 '=' 或 ':' 后跟 '['（跳过空白）
            if ch == 0x3D /* = */ || ch == 0x3A /* : */ {
                var j = i + 1
                while j < s.length {
                    let c = s.character(at: j)
                    if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D { j += 1 } else { break }
                }
                if j < s.length, s.character(at: j) == 0x5B /* [ */,
                   let (arr, end) = parseArray(at: j, in: s) {
                    if arr.count >= 1 { out.append(arr) }
                    i = end
                    continue
                }
            }
            i += 1
        }
        return out.isEmpty ? nil : out
    }

    /// 从 s[start] == '[' 开始，扫描到匹配的 ']'，尝试 JSON 解析。返回数组与结束下标。
    private static func parseArray(at start: Int, in s: NSString) -> ([Any], Int)? {
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < s.length {
            let c = s.character(at: i)
            if inString {
                if escaped { escaped = false }
                else if c == 0x5C /* \ */ { escaped = true }
                else if c == 0x22 /* " */ { inString = false }
            } else {
                if c == 0x22 { inString = true }
                else if c == 0x5B { depth += 1 }
                else if c == 0x5D { // ]
                    depth -= 1
                    if depth == 0 {
                        let json = s.substring(with: NSRange(location: start, length: i - start + 1))
                        guard let data = json.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data, options: []),
                              let arr = obj as? [Any] else { return nil }
                        return (arr, i + 1)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    // MARK: - 数据评分（判断是否文章数据）

    private static func scoreArray(_ arr: [Any]) -> Int {
        guard let dicts = arr as? [[String: Any]], !dicts.isEmpty else { return 0 }
        var score = 0
        for d in dicts.prefix(6) {
            for (k, v) in d {
                guard let str = v as? String, str.count >= 4 else { continue }
                if containsChinese(str) { score += 1 }
                if isTitleKey(k) { score += 2 }
                if isContentKey(k) { score += 2 }
            }
            if d["items"] is [Any] { score += 3 }
        }
        return score
    }

    private static func containsChinese(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            if scalar.value >= 0x4E00 && scalar.value <= 0x9FFF { return true }
        }
        return false
    }

    // MARK: - 键语义映射

    private static let titleKeys = ["title", "name", "heading", "header", "h1", "h2", "h3", "标题", "名称"]
    private static let contentKeys = ["content", "text", "body", "desc", "description", "detail", "正文", "内容", "说明"]
    private static let listKeys = ["approach", "items", "list", "points", "steps", "measures", "actions", "detailList", "措施", "举措"]
    private static let skipKeys = ["no", "id", "index", "num", "key", "tag", "color", "term", "duty", "time", "date", "count", "type", "href", "url", "icon"]

    private static func isTitleKey(_ k: String) -> Bool { titleKeys.contains(k.lowercased()) }
    private static func isContentKey(_ k: String) -> Bool { contentKeys.contains(k.lowercased()) }

    // MARK: - 递归渲染

    private struct DocContext {
        var emittedTitle = false
    }

    private static func renderValue(_ value: Any, key: String?, level: Int, doc: inout RichDocument, ctx: inout DocContext) {
        if let arr = value as? [Any] {
            for item in arr { renderValue(item, key: key, level: level, doc: &doc, ctx: &ctx) }
            return
        }
        guard let dict = value as? [String: Any] else {
            if let str = value as? String, !str.isEmpty {
                appendParagraph(str, level: level, doc: &doc)
            }
            return
        }

        // 有序输出：先标题，再编号+正文，然后列表，最后其它字段
        var title: String? = nil
        for k in titleKeys { if let s = dict[k] as? String, !s.isEmpty { title = s; break } }
        let no = firstString(dict, keys: ["no", "num", "index", "编号"]) ?? ""

        if let t = title {
            var p = RichParagraph(t)
            p.headingLevel = min(max(level, 1), 3)
            p.spaceBefore = 10
            p.spaceAfter = 4
            doc.blocks.append(.paragraph(p))
        }

        // 内容字段（编号 + 正文）
        for k in contentKeys {
            if let s = dict[k] as? String, !s.isEmpty {
                let text = no.isEmpty ? s : "\(no). \(s)"
                appendParagraph(text, level: level, doc: &doc)
                break
            }
        }

        // 关键标签字段（如 approachHead / duty / term）作为加粗小段
        for (k, label) in [("approachHead", "落实举措"), ("duty", "责任分工"), ("term", "实施期限"), ("subject", "责任主体")] {
            if let s = dict[k] as? String, !s.isEmpty {
                var p = RichParagraph("\(label)：\(s)")
                if let run = p.runs.first { var r = run; r.bold = true; p.runs[0] = r }
                p.spaceBefore = 2
                doc.blocks.append(.paragraph(p))
            }
        }

        // 列表字段：approach / items / list 等
        for k in listKeys {
            guard let arr = dict[k] as? [Any] else { continue }
            for item in arr {
                if let str = item as? String, !str.isEmpty {
                    var p = RichParagraph("• \(str)")
                    p.indentLeft = 14
                    doc.blocks.append(.paragraph(p))
                } else if item is [String: Any] {
                    renderValue(item, key: k, level: min(level + 1, 3), doc: &doc, ctx: &ctx)
                }
            }
            break
        }

        // 其它未映射的、含中文的键值（通用兜底）
        for (k, v) in dict {
            let lk = k.lowercased()
            if isTitleKey(lk) || isContentKey(lk) || listKeys.contains(lk) || skipKeys.contains(lk) { continue }
            if let str = v as? String, str.count >= 2, containsChinese(str) {
                appendParagraph("\(k)：\(str)", level: level, doc: &doc)
            } else if let arr = v as? [Any], !arr.isEmpty {
                renderValue(arr, key: k, level: min(level + 1, 3), doc: &doc, ctx: &ctx)
            }
        }
    }

    private static func firstString(_ dict: [String: Any], keys: [String]) -> String? {
        for k in keys {
            if let s = dict[k] as? String, !s.isEmpty { return s }
            if let n = dict[k] as? NSNumber { return n.stringValue }
        }
        return nil
    }

    private static func appendParagraph(_ text: String, level: Int, doc: inout RichDocument) {
        var p = RichParagraph(text)
        if level >= 2 { p.indentLeft = 4 }
        doc.blocks.append(.paragraph(p))
    }
}
