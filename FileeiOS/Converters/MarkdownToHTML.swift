import Foundation

/// Swift 原生 Markdown → HTML 转换器（离线、零依赖）。
///
/// 为什么要它：App 里 MD→PDF 旧链路是「读纯文本 → Core Graphics 逐字绘制」，
/// Markdown 语法（标题/粗斜体/列表/表格/代码块/链接）完全不渲染，只是平铺文字。
/// 本解析器把 MD 转成带精排版 CSS 的 HTML，交给 WebViewPDFRenderer（WKWebView）
/// 用真正的浏览器内核分页出 PDF，排版与 md2pdf.py（Chrome 打印）一致。
///
/// 支持的语法（对标 md2pdf.py 内置解析器）：
/// - ATX 标题 `# ~ ######`（含尾部 # 清理）
/// - 水平线 `---` / `***` / `___`
/// - 围栏代码块 ``` / ~~~（带语言标签）、4 空格缩进代码块
/// - 引用 `>`（可嵌套，递归解析）
/// - 有序/无序列表（嵌套、任务列表 `- [ ]` / `- [x]`）
/// - GFM 表格（含对齐 :--- / :---: / ---:）
/// - 行内：粗体 `**` / `__`、斜体 `*` / `_`、删除线 `~~`、行内代码 `` ` ``、链接、图片、自动链接
/// - 段落、软换行、反斜杠转义
///
/// 安全：所有文本先做 HTML 转义，链接协议白名单（http/https/mailto/data 图片），
/// 防止 Markdown 里的原生 HTML/脚本注入（与 md2pdf 默认关闭 raw html 一致）。
enum MarkdownToHTML {

    // MARK: - 对外入口

    /// 把 Markdown 文本转成完整 HTML 文档（含 <head> 精排版 CSS）。
    static func convert(_ markdown: String, title: String? = nil) -> String {
        let body = renderBlocks(markdown)
        let docTitle = escapeHTML(title ?? firstHeadingText(markdown) ?? "文档")
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(docTitle)</title>
        <style>\(css)</style>
        </head>
        <body>
        <article class="markdown-body">
        \(body)
        </article>
        </body>
        </html>
        """
    }

    // MARK: - 块级解析

    private static func renderBlocks(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var out: [String] = []
        var i = 0
        let n = lines.count

        while i < n {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 空行
            if trimmed.isEmpty { i += 1; continue }

            // 围栏代码块 ``` / ~~~
            if let fence = fenceMarker(line) {
                var code: [String] = []
                let lang = fence.lang
                i += 1
                while i < n {
                    if isClosingFence(lines[i], marker: fence.marker) { i += 1; break }
                    code.append(lines[i]); i += 1
                }
                let langAttr = lang.isEmpty ? "" : " data-lang=\"\(escapeHTML(lang))\""
                out.append("<pre\(langAttr)><code>\(escapeHTML(code.joined(separator: "\n")))</code></pre>")
                continue
            }

            // ATX 标题
            if let (level, content) = atxHeading(line) {
                out.append("<h\(level)>\(renderInline(content))</h\(level)>")
                i += 1; continue
            }

            // 水平线
            if isHorizontalRule(line) { out.append("<hr>"); i += 1; continue }

            // 引用块（连续 > 行，递归解析）
            if trimmed.hasPrefix(">") {
                var quote: [String] = []
                while i < n {
                    let l = lines[i]
                    let t = l.trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix(">") {
                        var q = String(t.dropFirst())
                        if q.hasPrefix(" ") { q.removeFirst() }
                        quote.append(q); i += 1
                    } else if !t.isEmpty {
                        break
                    } else {
                        // 空行：仅当下一行仍是引用时继续
                        if i + 1 < n && lines[i + 1].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                            quote.append(""); i += 1
                        } else { break }
                    }
                }
                out.append("<blockquote>\(renderBlocks(quote.joined(separator: "\n")))</blockquote>")
                continue
            }

            // GFM 表格：当前行含 | 且下一行是分隔行
            if line.contains("|"), i + 1 < n, isTableSeparator(lines[i + 1]) {
                let (html, next) = renderTable(lines, i)
                out.append(html); i = next; continue
            }

            // 列表（有序 / 无序 / 任务）
            if listMarker(line) != nil {
                let (html, next) = renderList(lines, i)
                out.append(html); i = next; continue
            }

            // 缩进代码块（4 空格）
            if line.hasPrefix("    ") || line.hasPrefix("\t") {
                var code: [String] = []
                while i < n {
                    let l = lines[i]
                    if l.hasPrefix("    ") { code.append(String(l.dropFirst(4))); i += 1 }
                    else if l.hasPrefix("\t") { code.append(String(l.dropFirst())); i += 1 }
                    else if l.trimmingCharacters(in: .whitespaces).isEmpty { code.append(""); i += 1 }
                    else { break }
                }
                out.append("<pre><code>\(escapeHTML(code.joined(separator: "\n")))</code></pre>")
                continue
            }

            // 普通段落：合并到空行 / 下一个块级开始
            var para: [String] = []
            while i < n {
                let l = lines[i]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { break }
                if !para.isEmpty, isBlockStart(l, lines, i) { break }
                para.append(t); i += 1
            }
            if !para.isEmpty {
                out.append("<p>\(renderInline(para.joined(separator: "\n")))</p>")
            }
        }

        return out.joined(separator: "\n")
    }

    /// 判断某行是否是"新块级"的开始（用于段落中断）
    private static func isBlockStart(_ line: String, _ lines: [String], _ i: Int) -> Bool {
        if atxHeading(line) != nil { return true }
        if fenceMarker(line) != nil { return true }
        if isHorizontalRule(line) { return true }
        if line.trimmingCharacters(in: .whitespaces).hasPrefix(">") { return true }
        if listMarker(line) != nil { return true }
        if line.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) { return true }
        if line.hasPrefix("    ") || line.hasPrefix("\t") { return true }
        return false
    }

    // MARK: - 行内解析

    private static func renderInline(_ text: String) -> String {
        // 用占位符保护代码/图片/链接，避免被后续强调替换误伤
        var placeholders: [String] = []
        func stash(_ html: String) -> String {
            placeholders.append(html)
            return "\u{0}\(placeholders.count - 1)\u{0}"
        }

        var s = text

        // 行内代码（优先）
        s = replaceInlineCode(s) { stash("<code>\(escapeHTML($0))</code>") }

        // 图片 ![alt](url "title")
        s = replaceImages(s) { alt, url, title in
            let safeURL = safeHref(url)
            let titleAttr = title.isEmpty ? "" : " title=\"\(escapeHTML(title))\""
            return stash("<img src=\"\(escapeHTML(safeURL))\" alt=\"\(escapeHTML(alt))\"\(titleAttr)>")
        }

        // 链接 [text](url "title")
        s = replaceLinks(s) { label, url, title in
            let safeURL = safeHref(url)
            let titleAttr = title.isEmpty ? "" : " title=\"\(escapeHTML(title))\""
            return stash("<a href=\"\(escapeHTML(safeURL))\"\(titleAttr)>\(renderInlineSimple(label))</a>")
        }

        // 自动链接 <http://...>
        s = replaceAutoLinks(s) { stash("<a href=\"\(escapeHTML($0))\">\(escapeHTML($0))</a>") }

        // 转义剩余文本，再处理强调
        s = escapeHTML(s, preservingPlaceholders: true)
        s = applyEmphasis(s)

        // 换行 -> <br>
        s = s.replacingOccurrences(of: "\n", with: "<br>")

        // 还原占位符
        for (idx, html) in placeholders.enumerated() {
            s = s.replacingOccurrences(of: "\u{0}\(idx)\u{0}", with: html)
        }
        return s
    }

    /// 链接文字里的简化行内（避免递归占位符复杂度）
    private static func renderInlineSimple(_ text: String) -> String {
        var s = escapeHTML(text)
        s = applyEmphasis(s)
        return s
    }

    private static func applyEmphasis(_ escaped: String) -> String {
        var s = escaped
        s = replaceDelimited(s, marker: "***", tag: "strong><em", closeTag: "em</strong")
        s = replaceDelimited(s, marker: "___", tag: "strong><em", closeTag: "em</strong")
        s = replaceDelimited(s, marker: "**", tag: "strong", closeTag: "strong")
        s = replaceDelimited(s, marker: "__", tag: "strong", closeTag: "strong")
        s = replaceDelimited(s, marker: "~~", tag: "del", closeTag: "del")
        s = replaceDelimited(s, marker: "*", tag: "em", closeTag: "em")
        s = replaceDelimited(s, marker: "_", tag: "em", closeTag: "em")
        return s
    }

    // MARK: - 表格

    private static func renderTable(_ lines: [String], _ start: Int) -> (String, Int) {
        let header = splitTableRow(lines[start])
        let seps = splitTableRow(lines[start + 1])
        let aligns: [String] = seps.map { cell in
            let c = cell.trimmingCharacters(in: .whitespaces)
            let left = c.hasPrefix(":")
            let right = c.hasSuffix(":")
            if left && right { return "center" }
            if right { return "right" }
            if left { return "left" }
            return ""
        }
        func style(_ idx: Int) -> String {
            guard idx < aligns.count, !aligns[idx].isEmpty else { return "" }
            return " style=\"text-align:\(aligns[idx])\""
        }
        var html = "<table><thead><tr>"
        for (idx, cell) in header.enumerated() {
            html += "<th\(style(idx))>\(renderInline(cell.trimmingCharacters(in: .whitespaces)))</th>"
        }
        html += "</tr></thead><tbody>"
        var i = start + 2
        while i < lines.count {
            let l = lines[i]
            if l.trimmingCharacters(in: .whitespaces).isEmpty { break }
            if !l.contains("|") { break }
            let cells = splitTableRow(l)
            html += "<tr>"
            for idx in 0..<header.count {
                let val = idx < cells.count ? cells[idx] : ""
                html += "<td\(style(idx))>\(renderInline(val.trimmingCharacters(in: .whitespaces)))</td>"
            }
            html += "</tr>"
            i += 1
        }
        html += "</tbody></table>"
        return (html, i)
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        // 按未转义的 | 分割
        var cells: [String] = []
        var cur = ""
        var escaped = false
        for ch in s {
            if escaped { cur.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; cur.append(ch); continue }
            if ch == "|" { cells.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        cells.append(cur)
        return cells.map { $0.replacingOccurrences(of: "\\|", with: "|") }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let cells = splitTableRow(line)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let c = cell.trimmingCharacters(in: .whitespaces)
            let core = c.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return !core.isEmpty && core.allSatisfy { $0 == "-" }
        }
    }

    // MARK: - 列表

    private static func renderList(_ lines: [String], _ start: Int) -> (String, Int) {
        let baseMarker = listMarker(lines[start])!
        var html = baseMarker.ordered ? "<ol>" : "<ul>"
        var i = start
        while i < lines.count {
            guard let marker = listMarker(lines[i]), marker.ordered == baseMarker.ordered else { break }
            let indent = marker.indent
            if indent > baseMarker.indent { break } // 更深的缩进交给子列表递归

            var content = marker.content
            // 任务列表：checkbox 用哨兵占位，避免被 renderInline 的 HTML 转义吃掉。
            var taskClass = ""
            var inlineHTML = ""
            if let task = taskItem(content) {
                taskClass = " class=\"task-item\""
                let checked = task.checked ? " checked" : ""
                inlineHTML = "<input type=\"checkbox\" disabled\(checked)> "
                content = task.text
            }
            html += "<li\(taskClass)>\(inlineHTML)\(renderInline(content))"
            i += 1

            // 收集该列表项下的续行 / 子列表
            var children: [String] = []
            while i < lines.count {
                let l = lines[i]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty {
                    if i + 1 < lines.count, listMarker(lines[i + 1]) != nil { children.append(""); i += 1; continue }
                    break
                }
                if let cm = listMarker(l), cm.indent > indent {
                    children.append(String(l.dropFirst(indent + 1))); i += 1; continue
                }
                if l.hasPrefix(String(repeating: " ", count: indent + 2)) {
                    children.append(String(l.dropFirst(indent + 2))); i += 1; continue
                }
                break
            }
            if !children.isEmpty {
                let childHTML = renderBlocks(children.joined(separator: "\n"))
                html += childHTML
            }
            html += "</li>"
        }
        html += baseMarker.ordered ? "</ol>" : "</ul>"
        return (html, i)
    }

    private struct ListMarker {
        let ordered: Bool
        let indent: Int
        let content: String
    }

    private static func listMarker(_ line: String) -> ListMarker? {
        let indent = line.prefix(while: { $0 == " " }).count
        guard indent <= 8 else { return nil }
        let rest = String(line.dropFirst(indent))

        // 无序 - * +
        if rest.count >= 2, ["-", "*", "+"].contains(rest.first!), rest[rest.index(after: rest.startIndex)] == " " {
            return ListMarker(ordered: false, indent: indent, content: String(rest.dropFirst(2)))
        }
        // 有序 1. / 1)
        var digits = ""
        for ch in rest {
            if ch.isNumber { digits.append(ch) } else { break }
        }
        guard !digits.isEmpty, rest.count > digits.count else { return nil }
        let after = rest[rest.index(rest.startIndex, offsetBy: digits.count)]
        if (after == "." || after == ")"), rest.count > digits.count + 1 {
            let idx = rest.index(rest.startIndex, offsetBy: digits.count + 1)
            if rest[idx] == " " {
                return ListMarker(ordered: true, indent: indent, content: String(rest[rest.index(after: idx)...]))
            }
        }
        return nil
    }

    private static func taskItem(_ text: String) -> (checked: Bool, text: String)? {
        guard text.hasPrefix("[") else { return nil }
        let close = text.firstIndex(of: "]")
        guard let close = close, text.distance(from: close, to: text.endIndex) > 1 else { return nil }
        let after = text.index(after: close)
        guard after < text.endIndex, text[after] == " " else { return nil }
        let mark = String(text[text.index(after: text.startIndex)..<close]).lowercased()
        if mark == "x" || mark == "X" {
            return (true, String(text[text.index(after: after)...]))
        }
        if mark.isEmpty { return (false, String(text[text.index(after: after)...])) }
        return nil
    }

    // MARK: - 基础识别

    private struct Fence { let marker: Character; let lang: String }

    private static func fenceMarker(_ line: String) -> Fence? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.count >= 3 else { return nil }
        guard let first = t.first, first == "`" || first == "~" else { return nil }
        let run = t.prefix(while: { $0 == first })
        guard run.count >= 3 else { return nil }
        let rest = String(t.dropFirst(run.count)).trimmingCharacters(in: .whitespaces)
        return Fence(marker: first, lang: rest)
    }

    private static func isClosingFence(_ line: String, marker: Character) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let first = t.first, first == marker else { return false }
        return t.prefix(while: { $0 == marker }).count >= 3
    }

    private static func atxHeading(_ line: String) -> (Int, String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let first = t.first, first == "#" else { return nil }
        let hashes = t.prefix(while: { $0 == "#" }).count
        guard hashes >= 1, hashes <= 6 else { return nil }
        let after = t.index(t.startIndex, offsetBy: hashes)
        guard after < t.endIndex, t[after] == " " else { return nil }
        var content = String(t[after...]).trimmingCharacters(in: .whitespaces)
        // 去掉尾部 #
        while content.hasSuffix("#") {
            content.removeLast()
            content = content.trimmingCharacters(in: .whitespaces)
        }
        return (hashes, content)
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.count >= 3 else { return false }
        let chars = Set(t.filter { !$0.isWhitespace })
        guard chars.count == 1 else { return false }
        return chars.first == "-" || chars.first == "*" || chars.first == "_"
    }

    private static func firstHeadingText(_ text: String) -> String? {
        for line in text.components(separatedBy: "\n") {
            if let (_, content) = atxHeading(line) { return content }
        }
        return nil
    }

    // MARK: - 行内扫描工具

    private static func replaceInlineCode(_ s: String, using: (String) -> String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "`" {
                // 支持多个反引号
                var ticks = ""
                var j = i
                while j < s.endIndex, s[j] == "`" { ticks.append(s[j]); j = s.index(after: j) }
                // 找相同数量的闭合
                if let close = findClosingTicks(s, from: j, ticks: ticks.count) {
                    let code = String(s[j..<close])
                    let normalized = code.trimmingCharacters(in: .whitespaces)
                    out += using(normalized)
                    i = s.index(close, offsetBy: ticks.count)
                    continue
                }
            }
            out.append(s[i]); i = s.index(after: i)
        }
        return out
    }

    private static func findClosingTicks(_ s: String, from: String.Index, ticks: Int) -> String.Index? {
        var j = from
        while j < s.endIndex {
            if s[j] == "`" {
                var k = j
                var cnt = 0
                while k < s.endIndex, s[k] == "`" { cnt += 1; k = s.index(after: k) }
                if cnt == ticks { return j }
                j = k
            } else { j = s.index(after: j) }
        }
        return nil
    }

    private static func replaceImages(_ s: String, using: (String, String, String) -> String) -> String {
        replaceLinkLike(s, prefix: "!") { alt, url, title in using(alt, url, title) }
    }

    private static func replaceLinks(_ s: String, using: (String, String, String) -> String) -> String {
        replaceLinkLike(s, prefix: "") { label, url, title in using(label, url, title) }
    }

    /// 解析 [label](url "title") 或 ![label](url "title")
    private static func replaceLinkLike(_ s: String, prefix: String,
                                        using: (String, String, String) -> String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "!" && prefix == "!" {
                if let parsed = parseLinkAt(s, i, image: true) {
                    out += using(parsed.label, parsed.url, parsed.title)
                    i = parsed.end
                    continue
                }
            }
            if s[i] == "[" && prefix.isEmpty {
                if let parsed = parseLinkAt(s, i, image: false) {
                    out += using(parsed.label, parsed.url, parsed.title)
                    i = parsed.end
                    continue
                }
            }
            out.append(s[i]); i = s.index(after: i)
        }
        return out
    }

    private static func parseLinkAt(_ s: String, _ start: String.Index, image: Bool) -> (label: String, url: String, title: String, end: String.Index)? {
        var i = start
        if image {
            guard i < s.endIndex, s[i] == "!" else { return nil }
            i = s.index(after: i)
        }
        guard i < s.endIndex, s[i] == "[" else { return nil }
        i = s.index(after: i)
        let labelStart = i
        var depth = 1
        while i < s.endIndex {
            if s[i] == "[" { depth += 1 }
            if s[i] == "]" {
                depth -= 1
                if depth == 0 { break }
            }
            i = s.index(after: i)
        }
        guard i < s.endIndex else { return nil }
        let label = String(s[labelStart..<i])
        i = s.index(after: i) // 跳过 ]
        guard i < s.endIndex, s[i] == "(" else { return nil }
        i = s.index(after: i)
        let urlStart = i
        while i < s.endIndex, s[i] != ")" { i = s.index(after: i) }
        guard i < s.endIndex else { return nil }
        let inner = String(s[urlStart..<i]).trimmingCharacters(in: .whitespaces)

        var url = inner
        var title = ""
        // url "title" 形式
        if let tIdx = inner.firstIndex(of: " ") {
            url = String(inner[..<tIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            let rest = String(inner[inner.index(after: tIdx)...]).trimmingCharacters(in: .whitespaces)
            if rest.count >= 2, (rest.hasPrefix("\"") && rest.hasSuffix("\"")) || (rest.hasPrefix("'") && rest.hasSuffix("'")) {
                title = String(rest.dropFirst().dropLast())
            }
        } else {
            url = inner.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        }
        let end = s.index(after: i) // 跳过 )
        return (label, url, title, end)
    }

    private static func replaceAutoLinks(_ s: String, using: (String) -> String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "<" {
                if let gt = s[i...].firstIndex(of: ">") {
                    let inner = String(s[s.index(after: i)..<gt])
                    let low = inner.lowercased()
                    if low.hasPrefix("http://") || low.hasPrefix("https://") || low.hasPrefix("mailto:") {
                        out += using(inner)
                        i = s.index(after: gt)
                        continue
                    }
                }
            }
            out.append(s[i]); i = s.index(after: i)
        }
        return out
    }

    private static func replaceDelimited(_ s: String, marker: String, tag: String, closeTag: String) -> String {
        guard !marker.isEmpty else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s.range(of: marker, range: i..<s.endIndex)?.lowerBound == i {
                let after = s.index(i, offsetBy: marker.count)
                if let close = s.range(of: marker, range: after..<s.endIndex)?.lowerBound {
                    let inner = String(s[after..<close])
                    if let first = inner.first, let last = inner.last, first != " ", last != " " {
                        out += "<\(tag)>\(inner)</\(closeTag)>"
                        i = s.index(close, offsetBy: marker.count)
                        continue
                    }
                }
            }
            out.append(s[i]); i = s.index(after: i)
        }
        return out
    }

    // MARK: - 安全与转义

    private static func safeHref(_ url: String) -> String {
        let low = url.lowercased().trimmingCharacters(in: .whitespaces)
        if low.hasPrefix("http://") || low.hasPrefix("https://") || low.hasPrefix("mailto:") {
            return url
        }
        // data: 仅允许图片
        if low.hasPrefix("data:image/") { return url }
        // 相对路径 / 锚点 / 普通文件名：允许
        if low.hasPrefix("#") || low.hasPrefix("./") || low.hasPrefix("../") || low.hasPrefix("/") {
            return url
        }
        if low.contains(":") { return "#" } // 其他协议（javascript: 等）拦截
        return url
    }

    private static func escapeHTML(_ s: String) -> String {
        escapeHTML(s, preservingPlaceholders: false)
    }

    private static func escapeHTML(_ s: String, preservingPlaceholders: Bool) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if preservingPlaceholders, ch == "\u{0}" {
                // 占位符 \0<数字>\0 原样保留
                out.append(ch); i = s.index(after: i)
                while i < s.endIndex, s[i].isNumber { out.append(s[i]); i = s.index(after: i) }
                if i < s.endIndex, s[i] == "\u{0}" { out.append(s[i]); i = s.index(after: i) }
                continue
            }
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
            i = s.index(after: i)
        }
        return out
    }

    // MARK: - 精排版 CSS（针对 WKWebView 打印，移植自 md2pdf.py default.css）

    private static let css = """
    @page { size: A4; margin: 16mm 14mm; }
    :root {
      --ink: #1f2328; --ink-soft: #57606a; --accent: #0969da;
      --line: #d8dee4; --panel: #f6f8fa;
    }
    * { -webkit-print-color-adjust: exact; print-color-adjust: exact; box-sizing: border-box; }
    html { font-size: 11pt; }
    body {
      margin: 0; color: var(--ink); background: #fff;
      font-family: -apple-system, "PingFang SC", "Hiragino Sans GB", "Heiti SC",
                   "Songti SC", "STSong", "Microsoft YaHei", sans-serif;
      font-size: 10.5pt; line-height: 1.7; text-align: justify;
      text-justify: inter-ideograph; word-wrap: break-word;
    }
    article.markdown-body { max-width: 100%; }
    h1, h2, h3, h4, h5, h6 {
      font-weight: 700; line-height: 1.35; text-align: left;
      break-after: avoid; page-break-after: avoid; color: #111827;
    }
    h1 { font-size: 20pt; margin: 0 0 12pt; padding-bottom: 7pt; border-bottom: 2px solid var(--accent); }
    h2 { font-size: 15pt; margin: 18pt 0 8pt; padding-bottom: 4pt; border-bottom: 1px solid var(--line); }
    h3 { font-size: 12.5pt; margin: 14pt 0 6pt; }
    h4 { font-size: 11pt; margin: 10pt 0 5pt; }
    h5, h6 { font-size: 10pt; margin: 8pt 0 4pt; color: var(--ink-soft); }
    p { margin: 0 0 8pt; orphans: 2; widows: 2; }
    strong { font-weight: 700; }
    em { font-style: italic; }
    del { color: var(--ink-soft); }
    hr { border: 0; border-top: 1px solid var(--line); margin: 16pt 0; }
    a { color: var(--accent); text-decoration: none; border-bottom: 0.5px solid #b6d4f5; }
    code, pre, kbd, samp {
      font-family: "Cascadia Mono", "Consolas", "Menlo", "Courier New", monospace;
      font-size: 9pt;
    }
    :not(pre) > code {
      background: #f0f3f6; color: #b1361e; padding: 1pt 4pt;
      border-radius: 3px; white-space: break-spaces;
    }
    pre {
      position: relative; background: var(--panel); border: 1px solid var(--line);
      border-radius: 5px; padding: 10pt 12pt; margin: 0 0 10pt;
      white-space: pre-wrap; word-break: break-word; line-height: 1.5; text-align: left;
      break-inside: avoid; page-break-inside: avoid;
    }
    pre code { background: none; padding: 0; color: #24292f; white-space: pre-wrap; }
    pre[data-lang] { padding-top: 15pt; }
    pre[data-lang]::before {
      content: attr(data-lang); position: absolute; top: 3pt; right: 9pt;
      font-size: 7.5pt; letter-spacing: .05em; text-transform: uppercase; color: var(--ink-soft);
    }
    blockquote {
      margin: 0 0 10pt; padding: 6pt 12pt; border-left: 3px solid var(--accent);
      background: #f2f7fd; color: #3b4653;
      break-inside: avoid; page-break-inside: avoid;
    }
    blockquote > :last-child { margin-bottom: 0; }
    ul, ol { margin: 0 0 10pt; padding-left: 22pt; }
    li { margin: 3pt 0; break-inside: avoid; page-break-inside: avoid; }
    li > p { margin: 0 0 4pt; }
    li > ul, li > ol { margin: 3pt 0; }
    li.task-item { list-style: none; margin-left: -16pt; }
    li.task-item input[type="checkbox"] { width: 9pt; height: 9pt; margin-right: 5pt; vertical-align: -1pt; accent-color: var(--accent); }
    table {
      width: 100%; border-collapse: collapse; margin: 0 0 12pt; font-size: 9.5pt;
      break-inside: avoid; page-break-inside: avoid; text-align: left;
    }
    thead { display: table-header-group; }
    tr { break-inside: avoid; page-break-inside: avoid; }
    th, td { border: 1px solid var(--line); padding: 5pt 7pt; vertical-align: top; line-height: 1.55; }
    th { background: #eef2f6; font-weight: 700; color: #111827; }
    tbody tr:nth-child(even) { background: #fafbfc; }
    img { max-width: 100%; height: auto; display: block; margin: 8pt auto 12pt; break-inside: avoid; page-break-inside: avoid; }
    """
}
