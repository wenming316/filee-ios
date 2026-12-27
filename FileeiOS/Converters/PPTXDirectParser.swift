import Foundation
import UIKit
import ZIPFoundation

// MARK: - PPTX 保真直转中间模型
//
// 参照 LibreOffice Impress 的 PPTX 直转策略：直接解释 PresentationML 二进制 OOXML，
// 按幻灯片绝对坐标绘制形状/组合/渐变/表格/SmartArt/图片/富文本，不经 HTML 重排。
// SmartArt 使用 PowerPoint 预生成的 diagrams/drawing*.xml（矢量形状树），无需实现布局算法。

/// 填充类型
enum PPFill {
    case none
    case solid(RichColor)
    case gradient([(pos: Double, color: RichColor)], angle: Double)
}

/// 线条
struct PPLine {
    var on: Bool = false
    var color: RichColor? = nil
    var width: Double = 0
}

/// 带样式的文字片段
struct PPRun {
    var text: String = ""
    var size: Double = 18
    var bold: Bool = false
    var italic: Bool = false
    var underline: Bool = false
    var color: RichColor? = nil
    var font: String? = nil
}

/// 段落
struct PPPara {
    var runs: [PPRun] = []
    var align: RichAlign = .left
    var lineFactor: Double = 1.0
    var exactLine: Double = 0
    var spaceBefore: Double = 0
    var spaceAfter: Double = 0
    var indent: Double = 0
    var marL: Double = 0
    var bullet: String? = nil
    var text: String { runs.map { $0.text }.joined() }
}

/// 文本框
struct PPText {
    var paras: [PPPara] = []
    var anchor: String = "t"
    var wrap: String = "square"
    var lIns: Double = 91440 / 12700.0   // 7.2 pt
    var rIns: Double = 91440 / 12700.0
    var tIns: Double = 45720 / 12700.0   // 3.6 pt
    var bIns: Double = 45720 / 12700.0
    var isEmpty: Bool { paras.allSatisfy { $0.text.isEmpty } }
}

/// 自定义几何路径节点（坐标已在 0..1 归一化空间，渲染时乘以形状宽高）
struct PPSubPath {
    var points: [(x: Double, y: Double, curve: Bool)] = []
    var closed: Bool = false
}

/// 表格单元格
struct PPCell {
    var gridSpan: Int = 1
    var rowSpan: Int = 1
    var hMerge: Bool = false
    var vMerge: Bool = false
    var fill: PPFill = .none
    var borders: [String: PPLine] = [:]
    var margins: (l: Double, r: Double, t: Double, b: Double) = (3.6, 3.6, 1.8, 1.8)
    var anchor: String = "ctr"
    var text: PPText = PPText()
}

/// 表格行
struct PPRow {
    var height: Double = 0
    var cells: [PPCell] = []
}

/// 表格
struct PPTable {
    var colWidths: [Double] = []
    var rows: [PPRow] = []
}

/// 形状（坐标均为幻灯片绝对坐标，单位 pt）
struct PPShape {
    var x: Double = 0
    var y: Double = 0
    var w: Double = 0
    var h: Double = 0
    var rot: Double = 0            // 度
    var flipH: Bool = false
    var flipV: Bool = false
    var geom: String = "rect"
    var subPaths: [PPSubPath] = []
    var fill: PPFill = .none
    var line: PPLine = PPLine()
    var text: PPText? = nil
    var table: PPTable? = nil
    var image: UIImage? = nil
    var isGroup: Bool = false
}

/// 一页幻灯片
struct PPPage {
    var width: Double = 720
    var height: Double = 405
    var background: RichColor? = nil
    var shapes: [PPShape] = []
}

// MARK: - 轻量 XML DOM（保留 localName，兼容 p:/a:/dsp:/dgm: 前缀）

fileprivate final class PPXNode {
    let name: String
    var attrs: [String: String]
    var children: [PPXNode] = []
    var text: String = ""
    init(name: String, attrs: [String: String]) {
        self.name = name
        self.attrs = attrs
    }
    func child(_ n: String) -> PPXNode? { children.first { $0.name == n } }
    func kids(_ n: String) -> [PPXNode] { children.filter { $0.name == n } }
    func first(_ path: String...) -> PPXNode? {
        var cur: PPXNode? = self
        for p in path {
            cur = cur?.child(p)
            if cur == nil { return nil }
        }
        return cur
    }
    func attr(_ k: String) -> String? { attrs[k] }
    func allText() -> String {
        if !children.isEmpty { return children.map { $0.allText() }.joined() }
        return text
    }
}

fileprivate final class PPXBuilder: NSObject, XMLParserDelegate {
    let root = PPXNode(name: "#root", attrs: [:])
    private var stack: [PPXNode] = []
    override init() {
        stack = [root]
        super.init()
    }
    private func local(_ s: String) -> String {
        if let i = s.firstIndex(of: ":") { return String(s[s.index(after: i)...]) }
        return s
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        var clean: [String: String] = [:]
        for (k, v) in attributeDict { clean[local(k)] = v }
        let n = PPXNode(name: local(elementName), attrs: clean)
        stack.last?.children.append(n)
        stack.append(n)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text += string
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        if !stack.isEmpty { stack.removeLast() }
    }
}

fileprivate func ppParseXML(_ data: Data) -> PPXNode? {
    let b = PPXBuilder()
    let p = XMLParser(data: data)
    p.delegate = b
    _ = p.parse()
    return b.root.children.first
}

// MARK: - PPTX 直转解析器

enum PPTXDirectParser {

    private static let emuPerPt: Double = 12700.0

    fileprivate struct Relations {
        var byId: [String: String] = [:]
        func target(_ id: String?) -> String? {
            guard let id = id else { return nil }
            return byId[id]
        }
    }

    fileprivate struct Theme {
        var colors: [String: RichColor] = [:]
    }

    fileprivate struct Context {
        let entries: [String: Data]
        let rels: [String: Relations]   // key: 源 xml 路径（如 ppt/slides/slide1.xml）
        let theme: Theme
        let layoutCache: [String: PPXNode?]
        let masterCache: [String: PPXNode?]
    }

    /// 解析 PPTX 文件为保真中间演示文稿
    static func parse(file: URL) throws -> PPPageContainer {
        let archive = try Archive(url: file, accessMode: .read)
        var entries: [String: Data] = [:]
        for entry in archive {
            if entry.type == .directory { continue }
            var buf = Data()
            do { _ = try archive.extract(entry) { buf.append($0) } } catch { continue }
            entries[entry.path] = buf
        }
        guard let presData = entries["ppt/presentation.xml"],
              let pres = ppParseXML(presData) else {
            throw ConvertError.readFailed(file.lastPathComponent)
        }
        let rels = loadAllRelations(entries: entries)
        let theme = loadTheme(entries: entries, rels: rels)

        // 幻灯片尺寸
        var pageW = 720.0, pageH = 405.0
        if let sz = pres.first("sldSz"), let cx = sz.attr("cx").flatMap(Double.init),
           let cy = sz.attr("cy").flatMap(Double.init), cx > 0, cy > 0 {
            pageW = cx / emuPerPt
            pageH = cy / emuPerPt
        }

        // 幻灯片顺序：presentation.xml.rels 解析 rId -> 目标路径
        let presRels = rels["ppt/presentation.xml"] ?? Relations()
        var slidePaths: [String] = []
        for sldId in pres.first("sldIdLst")?.kids("sldId") ?? [] {
            if let target = presRels.target(sldId.attr("id")) {
                slidePaths.append(resolve(base: "ppt/presentation.xml", target: target))
            }
        }
        if slidePaths.isEmpty {
            slidePaths = entries.keys.filter {
                $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml")
            }.sorted { a, b in
                let na = Int(((a as NSString).lastPathComponent as NSString).deletingPathExtension
                    .replacingOccurrences(of: "slide", with: "")) ?? 0
                let nb = Int(((b as NSString).lastPathComponent as NSString).deletingPathExtension
                    .replacingOccurrences(of: "slide", with: "")) ?? 0
                return na < nb
            }
        }
        guard !slidePaths.isEmpty else { throw ConvertError.readFailed(file.lastPathComponent) }

        let ctx = Context(entries: entries, rels: rels, theme: theme,
                          layoutCache: [:], masterCache: [:])

        var pages: [PPPage] = []
        for path in slidePaths {
            guard let data = entries[path], let root = ppParseXML(data) else { continue }
            var page = PPPage(width: pageW, height: pageH)
            let srels = rels[path] ?? Relations()

            // 背景/公共形状继承：slide > layout > master
            let layoutTarget = srels.byId.values.first { $0.contains("slideLayout") }
            let layoutPath = layoutTarget.map { resolve(base: path, target: $0) }
            let layoutNode = layoutPath.flatMap { entries[$0].flatMap(ppParseXML) }
            var masterPath: String? = nil
            if let lp = layoutPath, let lr = rels[lp],
               let mt = lr.byId.values.first(where: { $0.contains("slideMaster") }) {
                masterPath = resolve(base: lp, target: mt)
            }
            let masterXML = masterPath.flatMap { entries[$0].flatMap(ppParseXML) }

            let bgNode = root.first("cSld", "bg") ?? layoutNode?.first("cSld", "bg")
                ?? masterXML?.first("cSld", "bg")
            page.background = bgNode.flatMap { parseBackground($0, ctx: ctx) }

            // 版式公共形状（页脚图标/分隔线等）；layout 自身 spTree 非空时通常已包含母版元素，
            // 避免与母版重复叠加，故仅在 layout 无形状时回退母版。
            let layoutTree = layoutNode?.first("cSld", "spTree")
            let hasLayoutShapes = (layoutTree?.children.filter { ["sp", "grpSp", "cxnSp", "pic"].contains($0.name) }.count ?? 0) > 0
            if let lst = layoutTree, hasLayoutShapes {
                page.shapes += parseShapeTree(lst, ctx: ctx, srels: rels[layoutPath ?? ""] ?? Relations())
            } else if let lst = masterXML?.first("cSld", "spTree") {
                page.shapes += parseShapeTree(lst, ctx: ctx, srels: rels[masterPath ?? ""] ?? Relations())
            }
            // 幻灯片自身形状（最后绘制，覆盖母版）
            if let lst = root.first("cSld", "spTree") {
                page.shapes += parseShapeTree(lst, ctx: ctx, srels: srels)
            }
            pages.append(page)
        }
        return PPPageContainer(width: pageW, height: pageH, pages: pages)
    }
}

struct PPPageContainer {
    var width: Double
    var height: Double
    var pages: [PPPage]
}

// MARK: - 关系与颜色

extension PPTXDirectParser {

    private static func resolve(base: String, target: String) -> String {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        let baseDir = (base as NSString).deletingLastPathComponent
        var parts = baseDir.split(separator: "/").map(String.init)
        for comp in target.split(separator: "/") {
            if comp == ".." { if !parts.isEmpty { parts.removeLast() } }
            else if comp == "." { continue }
            else { parts.append(String(comp)) }
        }
        return parts.joined(separator: "/")
    }

    fileprivate static func loadAllRelations(entries: [String: Data]) -> [String: Relations] {
        var out: [String: Relations] = [:]
        for (path, data) in entries where path.hasSuffix(".rels") {
            let dir = (path as NSString).deletingLastPathComponent
            let file = (path as NSString).lastPathComponent
            let baseName = String(file.dropLast(5)) // 去掉 .rels
            let owner: String
            if dir == "_rels" {
                owner = baseName   // 顶层 _rels/.rels -> owner=""
            } else if dir.hasSuffix("/_rels") {
                owner = String(dir.dropLast(6)) + "/" + baseName
            } else {
                owner = dir + "/" + baseName
            }
            guard let root = ppParseXML(data) else { continue }
            var r = Relations()
            for node in root.kids("Relationship") {
                if let id = node.attr("Id"), let target = node.attr("Target") {
                    r.byId[id] = target
                }
            }
            out[owner] = r
        }
        return out
    }

    fileprivate static func loadTheme(entries: [String: Data], rels: [String: Relations]) -> Theme {
        var t = Theme()
        let path = entries.keys.first { $0.hasPrefix("ppt/theme/theme") && $0.hasSuffix(".xml") }
            ?? "ppt/theme/theme1.xml"
        guard let data = entries[path], let root = ppParseXML(data),
              let scheme = root.first("themeElements", "clrScheme") else { return t }
        func clr(_ name: String) -> RichColor? {
            guard let node = scheme.child(name), let c = node.children.first else { return nil }
            if let v = c.attr("val"), c.name == "srgbClr" { return RichColor(hex: v) }
            if c.name == "sysClr", let last = c.attr("lastClr") { return RichColor(hex: last) }
            return nil
        }
        for name in ["dk1", "lt1", "dk2", "lt2", "accent1", "accent2", "accent3",
                     "accent4", "accent5", "accent6", "hlink", "folHlink"] {
            if let c = clr(name) { t.colors[name] = c }
        }
        return t
    }

    /// 解析颜色节点（srgbClr / schemeClr / sysClr / prstClr），支持 lumMod/lumOff/shade/tint/alpha
    fileprivate static func parseColor(_ node: PPXNode?, ctx: Context) -> RichColor? {
        guard let node = node else { return nil }
        let name = node.name
        var base: RichColor? = nil
        if name == "srgbClr", let v = node.attr("val") {
            base = RichColor(hex: v)
        } else if name == "sysClr" {
            if let last = node.attr("lastClr") { base = RichColor(hex: last) }
            else if let val = node.attr("val") {
                base = val == "window" ? RichColor(hex: "FFFFFF") : RichColor(hex: "000000")
            }
        } else if name == "schemeClr", let v = node.attr("val") {
            base = ctx.theme.colors[v]
            // clrMap 映射：tx1->dk1, bg1->lt1, tx2->dk2, bg2->lt2
            if base == nil {
                let map = ["tx1": "dk1", "bg1": "lt1", "tx2": "dk2", "bg2": "lt2"]
                if let real = map[v] { base = ctx.theme.colors[real] }
            }
            if base == nil {
                switch v {
                case "tx1", "dk1": base = .black
                case "bg1", "lt1": base = RichColor(hex: "FFFFFF")
                default: base = RichColor(hex: "44546A")
                }
            }
        } else if name == "prstClr", let v = node.attr("val") {
            let table = ["black": "000000", "white": "FFFFFF", "red": "FF0000",
                         "blue": "0000FF", "gray": "808080", "grey": "808080",
                         "silver": "C0C0C0", "yellow": "FFFF00", "green": "008000"]
            base = RichColor(hex: table[v.lowercased()] ?? "000000")
        }
        guard var c = base else { return nil }
        var r = c.r, g = c.g, b = c.b, a = c.a
        for mod in node.kids("lumMod") {
            if let v = mod.attr("val").flatMap(Double.init) {
                let f = v / 100000.0
                r *= f; g *= f; b *= f
            }
        }
        for off in node.kids("lumOff") {
            if let v = off.attr("val").flatMap(Double.init) {
                let f = v / 100000.0
                r += (1 - r) * f; g += (1 - g) * f; b += (1 - b) * f
            }
        }
        for sh in node.kids("shade") {
            if let v = sh.attr("val").flatMap(Double.init) {
                let f = 1 - v / 100000.0
                r *= f; g *= f; b *= f
            }
        }
        for ti in node.kids("tint") {
            if let v = ti.attr("val").flatMap(Double.init) {
                let f = v / 100000.0
                r += (1 - r) * f; g += (1 - g) * f; b += (1 - b) * f
            }
        }
        for al in node.kids("alpha") {
            if let v = al.attr("val").flatMap(Double.init) { a *= v / 100000.0 }
        }
        func byte(_ x: Double) -> UInt32 {
            UInt32(max(0.0, min(255.0, round(x * 255))))
        }
        c.rgba = (byte(r) << 24) | (byte(g) << 16) | (byte(b) << 8) | byte(a)
        return c
    }

    fileprivate static func parseFill(_ node: PPXNode?, ctx: Context) -> PPFill {
        guard let node = node else { return .none }
        if node.child("noFill") != nil { return .none }
        if let sf = node.child("solidFill") {
            if let c = sf.children.first.flatMap({ parseColor($0, ctx: ctx) }) {
                return .solid(c)
            }
            return .none
        }
        if let gf = node.child("gradFill") {
            var stops: [(pos: Double, color: RichColor)] = []
            for gs in gf.first("gsLst")?.kids("gs") ?? [] {
                let pos = gs.attr("pos").flatMap(Double.init).map { $0 / 100000.0 } ?? 0
                if let c = gs.children.first.flatMap({ parseColor($0, ctx: ctx) }) {
                    stops.append((pos, c))
                }
            }
            if !stops.isEmpty {
                let angle = gf.first("lin")?.attr("ang").flatMap(Double.init).map { $0 / 60000.0 } ?? 90
                return .gradient(stops, angle: angle)
            }
        }
        return .none
    }

    fileprivate static func parseLine(_ node: PPXNode?, ctx: Context) -> PPLine {
        guard let node = node else { return PPLine() }
        let w = node.attr("w").flatMap(Double.init).map { $0 / emuPerPt } ?? 0.75
        if node.child("noFill") != nil { return PPLine(on: false, color: nil, width: w) }
        let color = parseFill(node, ctx: ctx)
        switch color {
        case .solid(let c): return PPLine(on: true, color: c, width: w)
        case .gradient(let stops, _): return PPLine(on: true, color: stops.first?.color, width: w)
        case .none: return PPLine(on: false, color: nil, width: w)
        }
    }

    fileprivate static func parseBackground(_ node: PPXNode?, ctx: Context) -> RichColor? {
        guard let node = node else { return nil }
        if let solid = node.first("bgPr", "solidFill") {
            if case .solid(let c) = parseFill(solid, ctx: ctx) { return c }
        }
        return nil
    }
}

// MARK: - 形状树解析

extension PPTXDirectParser {

    /// 坐标变换上下文：父组坐标系 -> 幻灯片坐标系
    fileprivate struct Transform {
        var scaleX: Double = 1
        var scaleY: Double = 1
        var offsetX: Double = 0
        var offsetY: Double = 0
        func map(_ x: Double, _ y: Double) -> (Double, Double) {
            (x * scaleX + offsetX, y * scaleY + offsetY)
        }
    }

    fileprivate static func parseShapeTree(_ tree: PPXNode, ctx: Context, srels: Relations) -> [PPShape] {
        var shapes: [PPShape] = []
        for node in tree.children {
            switch node.name {
            case "sp":
                if let s = parseShape(node, ctx: ctx, srels: srels, tf: Transform()) { shapes.append(s) }
            case "cxnSp":
                if let s = parseShape(node, ctx: ctx, srels: srels, tf: Transform()) { shapes.append(s) }
            case "pic":
                if let s = parsePicture(node, ctx: ctx, srels: srels, tf: Transform()) { shapes.append(s) }
            case "grpSp":
                shapes += parseGroup(node, ctx: ctx, srels: srels, parent: Transform())
            case "graphicFrame":
                shapes += parseGraphicFrame(node, ctx: ctx, srels: srels, tf: Transform())
            default:
                break
            }
        }
        return shapes
    }

    fileprivate static func shapeXfrm(_ node: PPXNode) -> (x: Double, y: Double, w: Double, h: Double,
                                                       rot: Double, flipH: Bool, flipV: Bool,
                                                       chOffX: Double, chOffY: Double,
                                                       chExtW: Double, chExtH: Double)? {
        guard let xfrm = node.first("spPr", "xfrm") ?? node.first("grpSpPr", "xfrm")
                ?? node.first("xfrm"),
              let off = xfrm.child("off"), let ext = xfrm.child("ext"),
              let x = off.attr("x").flatMap(Double.init),
              let y = off.attr("y").flatMap(Double.init),
              let cx = ext.attr("cx").flatMap(Double.init),
              let cy = ext.attr("cy").flatMap(Double.init) else { return nil }
        let rot = xfrm.attr("rot").flatMap(Double.init).map { $0 / 60000.0 } ?? 0
        let flipH = xfrm.attr("flipH") == "1"
        let flipV = xfrm.attr("flipV") == "1"
        let cho = xfrm.child("chOff"), che = xfrm.child("chExt")
        let chx = cho?.attr("x").flatMap(Double.init) ?? 0
        let chy = cho?.attr("y").flatMap(Double.init) ?? 0
        let chw = che?.attr("cx").flatMap(Double.init) ?? cx
        let chh = che?.attr("cy").flatMap(Double.init) ?? cy
        return (x / emuPerPt, y / emuPerPt, cx / emuPerPt, cy / emuPerPt,
                rot, flipH, flipV, chx / emuPerPt, chy / emuPerPt, chw / emuPerPt, chh / emuPerPt)
    }

    fileprivate static func parseGroup(_ node: PPXNode, ctx: Context, srels: Relations,
                                   parent: Transform) -> [PPShape] {
        guard let t = shapeXfrm(node) else { return [] }
        let (ax, ay) = parent.map(t.x, t.y)
        let sx = parent.scaleX * (t.chExtW > 0 ? t.w / t.chExtW : 1)
        let sy = parent.scaleY * (t.chExtH > 0 ? t.h / t.chExtH : 1)
        let child = Transform(scaleX: sx, scaleY: sy,
                              offsetX: ax - t.chOffX * sx, offsetY: ay - t.chOffY * sy)
        var out: [PPShape] = []
        for sub in node.children {
            switch sub.name {
            case "sp", "cxnSp":
                if let s = parseShape(sub, ctx: ctx, srels: srels, tf: child) { out.append(s) }
            case "pic":
                if let s = parsePicture(sub, ctx: ctx, srels: srels, tf: child) { out.append(s) }
            case "grpSp":
                out += parseGroup(sub, ctx: ctx, srels: srels, parent: child)
            case "graphicFrame":
                out += parseGraphicFrame(sub, ctx: ctx, srels: srels, tf: child)
            default: break
            }
        }
        return out
    }

    fileprivate static func parseShape(_ node: PPXNode, ctx: Context, srels: Relations,
                                   tf: Transform) -> PPShape? {
        guard let t = shapeXfrm(node) else { return nil }
        let (ax, ay) = tf.map(t.x, t.y)
        var s = PPShape()
        s.x = ax; s.y = ay
        s.w = t.w * tf.scaleX; s.h = t.h * tf.scaleY
        s.rot = t.rot; s.flipH = t.flipH; s.flipV = t.flipV
        let spPr = node.child("spPr")
        s.geom = spPr?.first("prstGeom")?.attr("prst") ?? (spPr?.child("custGeom") != nil ? "cust" : "rect")
        if s.geom == "cust", let cg = spPr?.child("custGeom") {
            s.subPaths = parseCustomGeom(cg)
        }
        // 显式 spPr 填充优先，否则从 p:style/fillRef 继承主题色
        var fill = parseFill(spPr, ctx: ctx)
        if case .none = fill, let ref = node.first("style", "fillRef") {
            let idx = Int(ref.attr("idx") ?? "0") ?? 0
            if idx > 0, let c = ref.children.first.flatMap({ parseColor($0, ctx: ctx) }) {
                fill = .solid(c)
            }
        }
        s.fill = fill
        s.line = parseLine(spPr?.child("ln"), ctx: ctx)
        // 图片作为形状填充（p:sp 的 a:blipFill，PPT 常见用法，非 p:pic）
        if let blipRid = spPr?.first("blipFill", "blip")?.attr("embed"),
           let target = srels.target(blipRid) {
            let path = resolve(base: "ppt/slides/x.xml", target: target)
            if let data = ctx.entries[path], let img = UIImage(data: data) {
                s.image = img
            }
        }
        s.text = parseText(node.first("txBody"), ctx: ctx)
        return s
    }

    fileprivate static func parsePicture(_ node: PPXNode, ctx: Context, srels: Relations,
                                     tf: Transform) -> PPShape? {
        guard let t = shapeXfrm(node),
              let rid = node.first("blipFill", "blip")?.attr("embed") ??
                        node.first("blipFill", "blip")?.attr("link"),
              let relTarget = srels.target(rid) else { return nil }
        let path = resolve(base: "ppt/slides/x.xml", target: relTarget)
        guard let data = ctx.entries[path], let img = UIImage(data: data) else { return nil }
        let (ax, ay) = tf.map(t.x, t.y)
        var s = PPShape()
        s.x = ax; s.y = ay; s.w = t.w * tf.scaleX; s.h = t.h * tf.scaleY
        s.rot = t.rot; s.flipH = t.flipH; s.flipV = t.flipV
        s.geom = "rect"; s.image = img
        return s
    }

    fileprivate static func parseGraphicFrame(_ node: PPXNode, ctx: Context, srels: Relations,
                                          tf: Transform) -> [PPShape] {
        guard let t = shapeXfrm(node) else { return [] }
        let (ax, ay) = tf.map(t.x, t.y)
        let w = t.w * tf.scaleX, h = t.h * tf.scaleY
        var out: [PPShape] = []
        if let tbl = node.first("graphic", "graphicData", "tbl") {
            var table = parseTable(tbl, ctx: ctx)
            // graphicFrame 的 xfrm 给出表格整体位置；列宽按 tblGrid 比例缩放到 w
            if table.colWidths.reduce(0, +) > 0 {
                let total = table.colWidths.reduce(0, +)
                table.colWidths = table.colWidths.map { $0 / total * w }
            }
            var s = PPShape()
            s.x = ax; s.y = ay; s.w = w; s.h = h
            s.geom = "rect"; s.table = table
            out.append(s)
        } else if node.first("graphic", "graphicData", "relIds") != nil {
            // SmartArt：用 PowerPoint 预生成的 drawing*.xml 矢量形状树
            if let relTarget = srels.byId.values.first(where: { $0.contains("diagrams/drawing") && $0.hasSuffix(".xml") }) {
                let path = resolve(base: "ppt/slides/x.xml", target: relTarget)
                if let data = ctx.entries[path], let root = ppParseXML(data),
                   let dst = root.child("spTree") {
                    // drawing 坐标系（chExt）映射到 graphicFrame 的绝对坐标
                    let dch = dst.first("grpSpPr", "xfrm", "chExt")
                    let dw = dch?.attr("cx").flatMap(Double.init).map { $0 / emuPerPt } ?? t.w
                    let dh = dch?.attr("cy").flatMap(Double.init).map { $0 / emuPerPt } ?? t.h
                    let child = Transform(scaleX: (dw > 0 ? w / dw : 1), scaleY: (dh > 0 ? h / dh : 1),
                                          offsetX: ax, offsetY: ay)
                    out += parseDiagramTree(dst, ctx: ctx, srels: srels, tf: child)
                }
            }
        }
        return out
    }

    fileprivate static func parseDiagramTree(_ tree: PPXNode, ctx: Context, srels: Relations,
                                         tf: Transform) -> [PPShape] {
        var out: [PPShape] = []
        for node in tree.children {
            switch node.name {
            case "sp", "cxnSp":
                if let s = parseShape(node, ctx: ctx, srels: srels, tf: tf) { out.append(s) }
            case "grpSp":
                out += parseGroup(node, ctx: ctx, srels: srels, parent: tf)
            case "pic":
                if let s = parsePicture(node, ctx: ctx, srels: srels, tf: tf) { out.append(s) }
            default: break
            }
        }
        return out
    }

    /// 自定义几何：把 a:path 的 moveTo/lnTo/cubicBezTo/close 转成 0..1 归一化路径
    fileprivate static func parseCustomGeom(_ cg: PPXNode) -> [PPSubPath] {
        var result: [PPSubPath] = []
        for path in cg.first("pathLst")?.kids("path") ?? [] {
            let pw = path.attr("w").flatMap(Double.init) ?? 1
            let ph = path.attr("h").flatMap(Double.init) ?? 1
            guard pw > 0, ph > 0 else { continue }
            var sub = PPSubPath()
            for op in path.children {
                switch op.name {
                case "moveTo", "lnTo":
                    if let pt = op.child("pt"), let x = pt.attr("x").flatMap(Double.init),
                       let y = pt.attr("y").flatMap(Double.init) {
                        sub.points.append((x / pw, y / ph, false))
                    }
                case "cubicBezTo":
                    for pt in op.kids("pt") {
                        if let x = pt.attr("x").flatMap(Double.init),
                           let y = pt.attr("y").flatMap(Double.init) {
                            sub.points.append((x / pw, y / ph, true))
                        }
                    }
                case "close":
                    sub.closed = true
                default: break
                }
            }
            if !sub.points.isEmpty { result.append(sub) }
        }
        return result
    }
}

// MARK: - 文本与表格解析

extension PPTXDirectParser {

    fileprivate static func parseText(_ node: PPXNode?, ctx: Context) -> PPText? {
        guard let node = node else { return nil }
        var t = PPText()
        if let bp = node.child("bodyPr") {
            t.anchor = bp.attr("anchor") ?? "t"
            t.wrap = bp.attr("wrap") ?? "square"
            t.lIns = bp.attr("lIns").flatMap(Double.init).map { $0 / emuPerPt } ?? t.lIns
            t.rIns = bp.attr("rIns").flatMap(Double.init).map { $0 / emuPerPt } ?? t.rIns
            t.tIns = bp.attr("tIns").flatMap(Double.init).map { $0 / emuPerPt } ?? t.tIns
            t.bIns = bp.attr("bIns").flatMap(Double.init).map { $0 / emuPerPt } ?? t.bIns
        }
        // 默认字号：lstStyle lvl1pPr defRPr sz
        let defaultSize = node.first("lstStyle")?.first("lvl1pPr", "defRPr")?.attr("sz")
            .flatMap(Double.init).map { $0 / 100.0 } ?? 18.0
        for p in node.kids("p") {
            var para = PPPara()
            let pPr = p.child("pPr")
            para.align = parseAlign(pPr?.attr("algn"))
            para.marL = pPr?.attr("marL").flatMap(Double.init).map { $0 / emuPerPt } ?? 0
            para.indent = pPr?.attr("indent").flatMap(Double.init).map { $0 / emuPerPt } ?? 0
            if let ln = pPr?.first("lnSpc", "spcPct")?.attr("val").flatMap(Double.init) {
                para.lineFactor = ln / 100000.0
            } else if let pts = pPr?.first("lnSpc", "spcPts")?.attr("val").flatMap(Double.init) {
                para.exactLine = pts / 100.0
            }
            para.spaceBefore = pPr?.first("spcBef", "spcPts")?.attr("val").flatMap(Double.init).map { $0 / 100.0 } ?? 0
            para.spaceAfter = pPr?.first("spcAft", "spcPts")?.attr("val").flatMap(Double.init).map { $0 / 100.0 } ?? 0
            if let bu = pPr?.first("buChar")?.attr("char") { para.bullet = bu }
            // 默认段落字号
            var pSize = pPr?.first("defRPr")?.attr("sz").flatMap(Double.init).map { $0 / 100.0 } ?? defaultSize
            if let ep = p.child("endParaRPr"), let sz = ep.attr("sz").flatMap(Double.init) {
                pSize = sz / 100.0
            }
            for child in p.children {
                if child.name == "r" || child.name == "fld" {
                    let rPr = child.child("rPr")
                    var run = PPRun()
                    run.text = child.child("t")?.allText() ?? ""
                    run.size = rPr?.attr("sz").flatMap(Double.init).map { $0 / 100.0 } ?? pSize
                    run.bold = rPr?.attr("b") == "1"
                    run.italic = rPr?.attr("i") == "1"
                    run.underline = rPr?.attr("u") != nil && rPr?.attr("u") != "none"
                    run.font = rPr?.first("latin")?.attr("typeface") ?? rPr?.first("ea")?.attr("typeface")
                    run.color = rPr?.first("solidFill")?.children.first.flatMap {
                        parseColor($0, ctx: ctx)
                    }
                    if !run.text.isEmpty { para.runs.append(run) }
                } else if child.name == "br" {
                    para.runs.append(PPRun(text: "\n", size: pSize))
                }
            }
            t.paras.append(para)
        }
        return t
    }

    private static func parseAlign(_ s: String?) -> RichAlign {
        switch s {
        case "ctr": return .center
        case "r": return .right
        case "just", "dist": return .justify
        default: return .left
        }
    }

    fileprivate static func parseTable(_ tbl: PPXNode, ctx: Context) -> PPTable {
        var table = PPTable()
        for gc in tbl.first("tblGrid")?.kids("gridCol") ?? [] {
            table.colWidths.append(gc.attr("w").flatMap(Double.init).map { $0 / emuPerPt } ?? 60)
        }
        for tr in tbl.kids("tr") {
            var row = PPRow()
            row.height = tr.attr("h").flatMap(Double.init).map { $0 / emuPerPt } ?? 0
            for tc in tr.kids("tc") {
                var cell = PPCell()
                let tcPr = tc.child("tcPr")
                cell.gridSpan = max(1, Int(tcPr?.attr("gridSpan") ?? "1") ?? 1)
                cell.rowSpan = max(1, Int(tcPr?.attr("rowSpan") ?? "1") ?? 1)
                cell.hMerge = tcPr?.attr("hMerge") == "1"
                cell.vMerge = tcPr?.attr("vMerge") == "1"
                cell.anchor = tcPr?.attr("anchor") ?? "ctr"
                cell.margins.l = tcPr?.attr("marL").flatMap(Double.init).map { $0 / emuPerPt } ?? 3.6
                cell.margins.r = tcPr?.attr("marR").flatMap(Double.init).map { $0 / emuPerPt } ?? 3.6
                cell.margins.t = tcPr?.attr("marT").flatMap(Double.init).map { $0 / emuPerPt } ?? 1.8
                cell.margins.b = tcPr?.attr("marB").flatMap(Double.init).map { $0 / emuPerPt } ?? 1.8
                cell.fill = parseFill(tcPr, ctx: ctx)
                for side in ["lnL", "lnR", "lnT", "lnB"] {
                    if let ln = tcPr?.child(side) { cell.borders[side] = parseLine(ln, ctx: ctx) }
                }
                cell.text = parseText(tc.child("txBody"), ctx: ctx) ?? PPText()
                row.cells.append(cell)
            }
            table.rows.append(row)
        }
        return table
    }
}
