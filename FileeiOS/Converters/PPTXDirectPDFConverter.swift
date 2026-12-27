import Foundation
import UIKit

/// PPTX 保真直转渲染器：按 PresentationML 绝对坐标逐页绘制形状/组合/渐变/表格/SmartArt/图片/富文本。
/// 坐标系与 Core Graphics 一致（原点左上，y 向下），页面尺寸取自 presentation.xml 的 sldSz。
enum PPTXDirectPDFConverter {

    static func convert(source: URL, to dest: URL) throws {
        let container = try PPTXDirectParser.parse(file: source)
        guard !container.pages.isEmpty else {
            throw ConvertError.readFailed(source.lastPathComponent)
        }
        let pageRect = CGRect(x: 0, y: 0, width: container.width, height: container.height)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let data = renderer.pdfData { ctx in
            for page in container.pages {
                ctx.beginPage()
                drawPage(page, ctx: ctx)
            }
        }
        try data.write(to: dest)
    }

    // MARK: - 页面

    private static func drawPage(_ page: PPPage, ctx: UIGraphicsPDFRendererContext) {
        let cg = ctx.cgContext
        cg.saveGState()
        // 背景（默认白）
        UIColor.white.setFill()
        cg.fill(CGRect(x: 0, y: 0, width: page.width, height: page.height))
        if let bg = page.background {
            uiColor(bg).setFill()
            cg.fill(CGRect(x: 0, y: 0, width: page.width, height: page.height))
        }
        for shape in page.shapes {
            drawShape(shape, ctx: cg)
        }
        cg.restoreGState()
    }

    // MARK: - 形状

    private static func drawShape(_ s: PPShape, ctx: CGContext) {
        let rect = CGRect(x: s.x, y: s.y, width: s.w, height: s.h)
        guard rect.width > 0.05 || rect.height > 0.05 else { return }
        ctx.saveGState()

        if s.rot != 0 || s.flipH || s.flipV {
            let cx = s.x + s.w / 2, cy = s.y + s.h / 2
            ctx.translateBy(x: cx, y: cy)
            if s.rot != 0 { ctx.rotate(by: s.rot * .pi / 180.0) }
            ctx.scaleBy(x: s.flipH ? -1 : 1, y: s.flipV ? -1 : 1)
            ctx.translateBy(x: -s.w / 2, y: -s.h / 2)
        } else {
            ctx.translateBy(x: s.x, y: s.y)
        }
        let local = CGRect(x: 0, y: 0, width: s.w, height: s.h)

        if let table = s.table {
            drawTable(table, in: local, ctx: ctx)
        } else if let img = s.image {
            let path = shapePath(s, in: local)
            if let p = path {
                ctx.saveGState()
                p.addClip()
                img.draw(in: local)
                ctx.restoreGState()
            } else {
                img.draw(in: local)
            }
            if s.line.on, let lc = s.line.color {
                let border = UIBezierPath(rect: local)
                border.lineWidth = max(0.3, s.line.width)
                uiColor(lc).setStroke()
                border.stroke()
            }
            if let text = s.text, !text.isEmpty {
                drawText(text, in: local, ctx: ctx)
            }
        } else {
            let path = shapePath(s, in: local)
            if let p = path, s.geom != "line" {
                drawFill(s.fill, in: local, path: p, ctx: ctx)
            }
            if s.line.on, let lc = s.line.color {
                if let p = path {
                    ctx.setStrokeColor(uiColor(lc).cgColor)
                    ctx.setLineWidth(max(0.3, s.line.width))
                    p.stroke()
                } else {
                    // 线形连接符
                    let lp = UIBezierPath()
                    lp.lineWidth = max(0.3, s.line.width)
                    lp.move(to: CGPoint(x: 0, y: s.h / 2))
                    lp.addLine(to: CGPoint(x: s.w, y: s.h / 2))
                    uiColor(lc).setStroke()
                    lp.stroke()
                }
            }
            if let text = s.text, !text.isEmpty {
                drawText(text, in: local, ctx: ctx)
            }
        }
        ctx.restoreGState()
    }

    /// 构造形状路径（局部坐标 0..w, 0..h）
    private static func shapePath(_ s: PPShape, in r: CGRect) -> UIBezierPath? {
        let w = r.width, h = r.height
        switch s.geom {
        case "rect":
            return UIBezierPath(rect: r)
        case "roundRect":
            let rad = min(w, h) * 0.1667
            return UIBezierPath(roundedRect: r, cornerRadius: max(0.5, rad))
        case "ellipse":
            return UIBezierPath(ovalIn: r)
        case "line":
            return nil
        case "triangle":
            let p = UIBezierPath()
            p.move(to: CGPoint(x: w / 2, y: 0))
            p.addLine(to: CGPoint(x: w, y: h))
            p.addLine(to: CGPoint(x: 0, y: h))
            p.close()
            return p
        case "homePlate":
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 0, y: 0))
            p.addLine(to: CGPoint(x: w, y: 0))
            p.addLine(to: CGPoint(x: w, y: h * 0.6))
            p.addLine(to: CGPoint(x: w / 2, y: h))
            p.addLine(to: CGPoint(x: 0, y: h * 0.6))
            p.close()
            return p
        case "parallelogram":
            let p = UIBezierPath()
            let dx = w * 0.2
            p.move(to: CGPoint(x: dx, y: 0))
            p.addLine(to: CGPoint(x: w, y: 0))
            p.addLine(to: CGPoint(x: w - dx, y: h))
            p.addLine(to: CGPoint(x: 0, y: h))
            p.close()
            return p
        case "chevron":
            let p = UIBezierPath()
            let dx = w * 0.2
            p.move(to: CGPoint(x: 0, y: 0))
            p.addLine(to: CGPoint(x: w - dx, y: 0))
            p.addLine(to: CGPoint(x: w, y: h / 2))
            p.addLine(to: CGPoint(x: w - dx, y: h))
            p.addLine(to: CGPoint(x: 0, y: h))
            p.addLine(to: CGPoint(x: dx, y: h / 2))
            p.close()
            return p
        case "cust":
            guard !s.subPaths.isEmpty else { return UIBezierPath(rect: r) }
            let p = UIBezierPath()
            for sub in s.subPaths {
                var first = true
                var idx = 0
                while idx < sub.points.count {
                    let pt = sub.points[idx]
                    let cgpt = CGPoint(x: pt.x * w, y: pt.y * h)
                    if first {
                        p.move(to: cgpt)
                        first = false
                    } else if pt.curve && idx + 2 < sub.points.count {
                        let c1 = CGPoint(x: sub.points[idx].x * w, y: sub.points[idx].y * h)
                        let c2 = CGPoint(x: sub.points[idx + 1].x * w, y: sub.points[idx + 1].y * h)
                        let end = CGPoint(x: sub.points[idx + 2].x * w, y: sub.points[idx + 2].y * h)
                        p.addCurve(to: end, controlPoint1: c1, controlPoint2: c2)
                        idx += 2
                    } else {
                        p.addLine(to: cgpt)
                    }
                    idx += 1
                }
                if sub.closed { p.close() }
            }
            return p
        default:
            return UIBezierPath(rect: r)
        }
    }

    private static func drawFill(_ fill: PPFill, in r: CGRect, path: UIBezierPath, ctx: CGContext) {
        switch fill {
        case .none:
            break
        case .solid(let c):
            ctx.saveGState()
            path.addClip()
            uiColor(c).setFill()
            ctx.fill(r)
            ctx.restoreGState()
        case .gradient(let stops, let angle):
            guard stops.count >= 2 else {
                if let c = stops.first?.color {
                    ctx.saveGState(); path.addClip(); uiColor(c).setFill(); ctx.fill(r); ctx.restoreGState()
                }
                return
            }
            let rad = angle * .pi / 180.0
            let dx = cos(rad) * r.width / 2, dy = sin(rad) * r.height / 2
            let cx = r.midX, cy = r.midY
            let start = CGPoint(x: cx - dx, y: cy - dy)
            let end = CGPoint(x: cx + dx, y: cy + dy)
            let sorted = stops.sorted { $0.pos < $1.pos }
            let locations = sorted.map { CGFloat(max(0.0, min(1.0, $0.pos))) }
            let colors = sorted.map { uiColor($0.color).cgColor }
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: colors as CFArray, locations: locations) {
                ctx.saveGState()
                path.addClip()
                ctx.drawLinearGradient(grad, start: start, end: end, options: [])
                ctx.restoreGState()
            }
        }
    }

    // MARK: - 文本

    private static func uiFont(_ name: String?, size: Double, bold: Bool, italic: Bool) -> UIFont {
        let sz = max(4, CGFloat(size))
        var base = UIFont.systemFont(ofSize: sz)
        if let name = name, let f = UIFont(name: name, size: sz) { base = f }
        var traits: UIFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        if !traits.isEmpty, let d = base.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: d, size: sz)
        }
        return base
    }

    private static func uiColor(_ c: RichColor) -> UIColor {
        UIColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
    }

    /// 预排版：将每段拆为文本行（含片段与宽度），供形状与表格共用
    private struct PPLine {
        var pieces: [(text: String, run: PPRun, font: UIFont, width: CGFloat)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
        var align: RichAlign = .left
        var bullet: String? = nil
    }

    private static func layoutText(_ text: PPText, width: CGFloat) -> [PPLine] {
        let avail = max(8, width)
        var out: [PPLine] = []
        for para in text.paras {
            let bullet = para.bullet
            let prefix = bullet.map { $0 + "  " } ?? ""
            var line = PPLine()
            line.align = para.align
            if !prefix.isEmpty {
                let f = uiFont(para.runs.first?.font, size: para.runs.first?.size ?? 18, bold: false, italic: false)
                line.pieces.append((prefix, PPRun(text: prefix, size: para.runs.first?.size ?? 18),
                                    f, (prefix as NSString).size(withAttributes: [.font: f]).width))
                line.width += line.pieces.last!.width
                line.height = max(line.height, f.lineHeight + 2)
            }
            func flush() {
                guard !line.pieces.isEmpty else { return }
                out.append(line)
                line = PPLine()
                line.align = para.align
            }
            for run in para.runs {
                if run.text == "\n" { flush(); continue }
                let f = uiFont(run.font, size: run.size, bold: run.bold, italic: run.italic)
                let lh = max(f.lineHeight + 2, para.exactLine > 0 ? CGFloat(para.exactLine) : CGFloat(run.size) * 1.2 * CGFloat(para.lineFactor))
                for ch in run.text {
                    let cs = String(ch)
                    let cw = (cs as NSString).size(withAttributes: [.font: f]).width
                    if cw <= 0 { continue }
                    if line.width + cw > avail && !line.pieces.isEmpty {
                        flush()
                    }
                    if line.pieces.isEmpty {
                        line.pieces.append((cs, run, f, cw))
                        line.width = cw
                    } else if let i = line.pieces.indices.last, line.pieces[i].run.size == run.size
                                && line.pieces[i].run.bold == run.bold
                                && line.pieces[i].run.italic == run.italic
                                && line.pieces[i].run.font == run.font
                                && line.pieces[i].run.color?.rgba == run.color?.rgba {
                        line.pieces[i].text += cs
                        line.pieces[i].width += cw
                        line.width += cw
                    } else {
                        line.pieces.append((cs, run, f, cw))
                        line.width += cw
                    }
                    line.height = max(line.height, lh)
                }
            }
            flush()
        }
        return out
    }

    private static func drawText(_ text: PPText, in rect: CGRect, ctx: CGContext) {
        let availW = max(8, rect.width - text.lIns - text.rIns)
        let lines = layoutText(text, width: availW)
        guard !lines.isEmpty else { return }
        var totalH: CGFloat = 0
        for ln in lines { totalH += ln.height }
        let innerH = max(0, rect.height - text.tIns - text.bIns)
        var y: CGFloat = rect.minY + text.tIns
        switch text.anchor {
        case "ctr": y = rect.minY + text.tIns + max(0, (innerH - totalH) / 2)
        case "b":   y = rect.minY + text.tIns + max(0, innerH - totalH)
        default:    break
        }
        for ln in lines {
            var x = rect.minX + text.lIns
            switch ln.align {
            case .center: x = rect.minX + text.lIns + max(0, (availW - ln.width) / 2)
            case .right:  x = rect.minX + text.lIns + max(0, availW - ln.width)
            default: break
            }
            for piece in ln.pieces {
                var attrs: [NSAttributedString.Key: Any] = [.font: piece.font,
                                                            .foregroundColor: piece.run.color.map(uiColor) ?? UIColor.black]
                if piece.run.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                (piece.text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
                x += piece.width
            }
            y += ln.height
            if y > rect.maxY + 2 { break }
        }
    }

    // MARK: - 表格

    private static func drawTable(_ table: PPTable, in rect: CGRect, ctx: CGContext) {
        guard !table.rows.isEmpty, !table.colWidths.isEmpty else { return }
        let cols = table.colWidths
        var colX: [CGFloat] = [0]
        for w in cols { colX.append(colX.last! + w) }
        let colCount = cols.count
        var rowH = table.rows.map { CGFloat($0.height) }
        // 用内容估算最小行高
        for (ri, row) in table.rows.enumerated() {
            var c = 0
            for cell in row.cells {
                let span = max(1, cell.gridSpan)
                if c >= colCount { break }
                let w = colX[min(colCount, c + span)] - colX[c]
                let avail = max(8, w - cell.margins.l - cell.margins.r)
                let lines = layoutText(cell.text, width: avail)
                var need: CGFloat = cell.margins.t + cell.margins.b
                for ln in lines { need += ln.height }
                rowH[ri] = max(rowH[ri], need)
                c += span
            }
        }
        let totalH = rowH.reduce(0, +)
        let scaleY = totalH > rect.height ? rect.height / totalH : 1
        var rowTop: [CGFloat] = [0]
        for h in rowH { rowTop.append(rowTop.last! + h * scaleY) }

        for (ri, row) in table.rows.enumerated() {
            let y0 = rowTop[ri], y1 = rowTop[ri + 1]
            var c = 0
            for cell in row.cells {
                let span = max(1, min(cell.gridSpan, max(1, colCount - c)))
                let x0 = colX[c], x1 = colX[min(colCount, c + span)]
                let cr = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                if !cell.hMerge && !cell.vMerge {
                    switch cell.fill {
                    case .solid(let col):
                        uiColor(col).setFill(); ctx.fill(cr)
                    case .gradient(let stops, let angle):
                        let path = UIBezierPath(rect: cr)
                        drawFill(.gradient(stops, angle: angle), in: cr, path: path, ctx: ctx)
                    case .none: break
                    }
                    let sides: [(String, CGPoint, CGPoint)] = [
                        ("lnT", CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y0)),
                        ("lnB", CGPoint(x: x0, y: y1), CGPoint(x: x1, y: y1)),
                        ("lnL", CGPoint(x: x0, y: y0), CGPoint(x: x0, y: y1)),
                        ("lnR", CGPoint(x: x1, y: y0), CGPoint(x: x1, y: y1))
                    ]
                    for (key, a, b) in sides {
                        if let ln = cell.borders[key], ln.on, let col = ln.color {
                            let path = UIBezierPath()
                            path.lineWidth = max(0.3, ln.width)
                            path.move(to: a); path.addLine(to: b)
                            uiColor(col).setStroke()
                            path.stroke()
                        }
                    }
                    var inner = cr.insetBy(dx: cell.margins.l, dy: cell.margins.t)
                    // 分别应用左右/上下边距
                    inner = CGRect(x: cr.minX + cell.margins.l, y: cr.minY + cell.margins.t,
                                   width: max(4, cr.width - cell.margins.l - cell.margins.r),
                                   height: max(4, cr.height - cell.margins.t - cell.margins.b))
                    var txt = cell.text
                    txt.anchor = cell.anchor
                    drawText(txt, in: inner, ctx: ctx)
                }
                c += span
            }
        }
    }
}
