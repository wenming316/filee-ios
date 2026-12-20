import Foundation
import UIKit
import ZIPFoundation

/// 生成最小合法的 OOXML 包（docx / xlsx / pptx）。
/// 使用系统压缩（zip）写入标准目录结构，可被 Word / Excel / PowerPoint / WPS 打开。
enum OOXMLWriter {

    // MARK: - DOCX

    static func writeDOCX(text: String, to url: URL) throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let paragraphs = text.components(separatedBy: .newlines)
            .map { "<w:p><w:r><w:t xml:space=\"preserve\">\(escapeXML($0))</w:t></w:r></w:p>" }
            .joined()

        let document = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <w:body>\(paragraphs)<w:sectPr/></w:body></w:document>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="xml" ContentType="application/xml"/>
        <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """

        try write(document, at: "word/document.xml", root: root)
        try write(contentTypes, at: "[Content_Types].xml", root: root)
        try write(rels, at: "_rels/.rels", root: root)
        try zip(root, to: url)
    }

    // MARK: - XLSX

    static func writeXLSX(rows: [[String]], to url: URL) throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        var sheetRows = ""
        for (r, row) in rows.enumerated() {
            var cells = ""
            for (c, value) in row.enumerated() {
                let ref = columnName(c) + "\(r + 1)"
                if let number = Double(value), !value.isEmpty {
                    cells += "<c r=\"\(ref)\"><v>\(number)</v></c>"
                } else {
                    cells += "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(escapeXML(value))</t></is></c>"
                }
            }
            sheetRows += "<row r=\"\(r + 1)\">\(cells)</row>"
        }

        let sheet = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetData>\(sheetRows)</sheetData></worksheet>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="xml" ContentType="application/xml"/>
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
        <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """
        let workbook = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        <sheets><sheet name="Filee" sheetId="1" r:id="rId1"/></sheets></workbook>
        """
        let workbookRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
        </Relationships>
        """

        try write(sheet, at: "xl/worksheets/sheet1.xml", root: root)
        try write(contentTypes, at: "[Content_Types].xml", root: root)
        try write(rels, at: "_rels/.rels", root: root)
        try write(workbook, at: "xl/workbook.xml", root: root)
        try write(workbookRels, at: "xl/_rels/workbook.xml.rels", root: root)
        try zip(root, to: url)
    }

    // MARK: - PPTX（图片版：每页一张图片）

    static func writePPTX(images: [UIImage], to url: URL) throws {
        guard !images.isEmpty else { throw ConvertError.encodeFailed("PPTX：无可用页面") }
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let slideCount = images.count
        for (i, image) in images.enumerated() {
            let n = i + 1
            if let data = image.pngData() {
                try writeData(data, at: "ppt/media/image\(n).png", root: root)
            }
            let slide = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                   xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                   xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
            <p:cSld><p:spTree>
              <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
              <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
              <p:pic>
                <p:nvPicPr><p:cNvPr id="\(n + 1)" name="Page\(n)"/><p:cNvPicPr/><p:nvPr/></p:nvPicPr>
                <p:blipFill><a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></p:blipFill>
                <p:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="12192000" cy="6858000"/></a:xfrm>
                  <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>
              </p:pic>
            </p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>
            """
            try write(slide, at: "ppt/slides/slide\(n).xml", root: root)
            let slideRels = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
            <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../media/image\(n).png"/>
            </Relationships>
            """
            try write(slideRels, at: "ppt/slides/_rels/slide\(n).xml.rels", root: root)
        }

        var sldIdLines = ""
        var presRels = ""
        for i in 1...slideCount {
            sldIdLines += "<p:sldId id=\"\(255 + i)\" r:id=\"rId\(i)\"/>"
            presRels += "<Relationship Id=\"rId\(i)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide\(i).xml\"/>"
        }

        let presentation = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
          xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
        <p:sldIdLst>\(sldIdLines)</p:sldIdLst>
        <p:sldSz cx="12192000" cy="6858000"/>
        </p:presentation>
        """
        let presRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \(presRels)
        </Relationships>
        """
        var overrides = ""
        for i in 1...slideCount {
            overrides += "<Override PartName=\"/ppt/slides/slide\(i).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>"
        }
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="xml" ContentType="application/xml"/>
        <Default Extension="png" ContentType="image/png"/>
        <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
        \(overrides)
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>
        </Relationships>
        """

        try write(presentation, at: "ppt/presentation.xml", root: root)
        try write(presRelsXML, at: "ppt/_rels/presentation.xml.rels", root: root)
        try write(contentTypes, at: "[Content_Types].xml", root: root)
        try write(rels, at: "_rels/.rels", root: root)
        try zip(root, to: url)
    }

    // MARK: - PDF 高保真页面图片版（DOCX / PPTX / XLSX）

    /// PDFOfficeConverter 逐页渲染的图片 + 原始页面尺寸。
    struct PageImage {
        let imageURL: URL
        let pointSize: CGSize
    }

    /// PDF → DOCX：每页渲染图以浮动方式铺满页面，页边距 0，版式 100% 还原。
    /// 参考 pdf2docx / PyMuPDF 的"以页面为单位保留版面"思路。
    static func writeDOCX(pages: [PageImage], to url: URL) throws {
        guard !pages.isEmpty else { throw ConvertError.encodeFailed("DOCX：无可用页面") }
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let firstSize = pages[0].pointSize
        var body = ""
        var imageRels = ""
        for (index, page) in pages.enumerated() {
            let n = index + 1
            let data = try Data(contentsOf: page.imageURL)
            try writeData(data, at: String(format: "word/media/page-%04d.png", n), root: root)
            let cx = emu(page.pointSize.width)
            let cy = emu(page.pointSize.height)
            imageRels += "<Relationship Id=\"rId\(n)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"media/page-\(String(format: "%04d", n)).png\"/>"

            body += """
            <w:p><w:pPr><w:spacing w:before="0" w:after="0" w:line="1" w:lineRule="exact"/></w:pPr><w:r><w:drawing>
            <wp:anchor distT="0" distB="0" distL="0" distR="0" simplePos="0" relativeHeight="\(n)" behindDoc="0" locked="0" layoutInCell="1" allowOverlap="1">
              <wp:simplePos x="0" y="0"/>
              <wp:positionH relativeFrom="page"><wp:posOffset>0</wp:posOffset></wp:positionH>
              <wp:positionV relativeFrom="page"><wp:posOffset>0</wp:posOffset></wp:positionV>
              <wp:extent cx="\(cx)" cy="\(cy)"/>
              <wp:effectExtent l="0" t="0" r="0" b="0"/>
              <wp:wrapNone/>
              <wp:docPr id="\(n)" name="Page \(n)"/>
              <wp:cNvGraphicFramePr><a:graphicFrameLocks noChangeAspect="1"/></wp:cNvGraphicFramePr>
              <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:pic>
                <pic:nvPicPr><pic:cNvPr id="\(n)" name="page-\(n).png"/><pic:cNvPicPr/></pic:nvPicPr>
                <pic:blipFill><a:blip r:embed="rId\(n)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>
                <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>
              </pic:pic></a:graphicData></a:graphic>
            </wp:anchor></w:drawing></w:r></w:p>
            """
            if index < pages.count - 1 {
                body += "<w:p><w:r><w:br w:type=\"page\"/></w:r></w:p>"
            }
        }

        let document = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
          xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"
          xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
          xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
        <w:body>\(body)<w:sectPr>
          <w:pgSz w:w="\(twips(firstSize.width))" w:h="\(twips(firstSize.height))"/>
          <w:pgMar w:top="0" w:right="0" w:bottom="0" w:left="0" w:header="0" w:footer="0" w:gutter="0"/>
        </w:sectPr></w:body></w:document>
        """
        let documentRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(imageRels)</Relationships>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Default Extension="png" ContentType="image/png"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """
        try write(document, at: "word/document.xml", root: root)
        try write(documentRels, at: "word/_rels/document.xml.rels", root: root)
        try write(contentTypes, at: "[Content_Types].xml", root: root)
        try write(rels, at: "_rels/.rels", root: root)
        try zip(root, to: url)
    }

    /// PDF → PPTX：每页一张幻灯片；演示文稿比例取第一页，其余页等比缩放居中，绝不拉伸。
    /// 直接落实 kevinmcguinness/pdf2pptx 的逐页 PNG 策略。
    static func writePPTX(pages: [PageImage], to url: URL) throws {
        guard !pages.isEmpty else { throw ConvertError.encodeFailed("PPTX：无可用页面") }
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let slideW = emu(pages[0].pointSize.width)
        let slideH = emu(pages[0].pointSize.height)
        for (index, page) in pages.enumerated() {
            let n = index + 1
            let data = try Data(contentsOf: page.imageURL)
            try writeData(data, at: "ppt/media/image\(n).png", root: root)

            let pageW = emu(page.pointSize.width)
            let pageH = emu(page.pointSize.height)
            let fit = min(Double(slideW) / Double(max(pageW, 1)), Double(slideH) / Double(max(pageH, 1)))
            let w = Int(Double(pageW) * fit)
            let h = Int(Double(pageH) * fit)
            let x = (slideW - w) / 2
            let y = (slideH - h) / 2

            let slide = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <p:sld xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
                   xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                   xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
              <p:cSld><p:spTree>
                <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
                <p:grpSpPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/><a:chOff x="0" y="0"/><a:chExt cx="0" cy="0"/></a:xfrm></p:grpSpPr>
                <p:pic>
                  <p:nvPicPr><p:cNvPr id="\(n + 1)" name="Page\(n)"/><p:cNvPicPr/><p:nvPr/></p:nvPicPr>
                  <p:blipFill><a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></p:blipFill>
                  <p:spPr><a:xfrm><a:off x="\(x)" y="\(y)"/><a:ext cx="\(w)" cy="\(h)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>
                </p:pic>
              </p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>
            """
            try write(slide, at: "ppt/slides/slide\(n).xml", root: root)
            let slideRels = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
              <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../media/image\(n).png"/>
            </Relationships>
            """
            try write(slideRels, at: "ppt/slides/_rels/slide\(n).xml.rels", root: root)
        }

        let count = pages.count
        var sldIds = ""
        var presRels = ""
        var overrides = ""
        for i in 1...count {
            sldIds += "<p:sldId id=\"\(255 + i)\" r:id=\"rId\(i)\"/>"
            presRels += "<Relationship Id=\"rId\(i)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide\(i).xml\"/>"
            overrides += "<Override PartName=\"/ppt/slides/slide\(i).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>"
        }
        let presentation = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
          xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main">
          <p:sldIdLst>\(sldIds)</p:sldIdLst>
          <p:sldSz cx="\(slideW)" cy="\(slideH)"/>
        </p:presentation>
        """
        let presentationRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(presRels)</Relationships>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Default Extension="png" ContentType="image/png"/>
          <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
          \(overrides)
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>
        </Relationships>
        """
        try write(presentation, at: "ppt/presentation.xml", root: root)
        try write(presentationRels, at: "ppt/_rels/presentation.xml.rels", root: root)
        try write(contentTypes, at: "[Content_Types].xml", root: root)
        try write(rels, at: "_rels/.rels", root: root)
        try zip(root, to: url)
    }

    /// PDF → XLSX：每页一个工作表，页面图片铺满可视区域，打印设置匹配原 PDF 页面。
    /// 这是"视觉保真"路线，适合归档/审阅；不是可编辑单元格数据。
    static func writeXLSX(pages: [PageImage], to url: URL) throws {
        guard !pages.isEmpty else { throw ConvertError.encodeFailed("XLSX：无可用页面") }
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        var sheetEntries = ""
        var workbookRels = ""
        var overrides = ""
        for (index, page) in pages.enumerated() {
            let n = index + 1
            let data = try Data(contentsOf: page.imageURL)
            try writeData(data, at: "xl/media/page\(n).png", root: root)
            let cx = emu(page.pointSize.width)
            let cy = emu(page.pointSize.height)

            sheetEntries += "<sheet name=\"Page \(n)\" sheetId=\"\(n)\" r:id=\"rId\(n)\"/>"
            workbookRels += "<Relationship Id=\"rId\(n)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\(n).xml\"/>"
            overrides += "<Override PartName=\"/xl/worksheets/sheet\(n).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
            overrides += "<Override PartName=\"/xl/drawings/drawing\(n).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.drawing+xml\"/>"

            let sheet = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
              xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
              <sheetPr><pageSetUpPr fitToPage="1"/></sheetPr>
              <sheetData/>
              <pageMargins left="0" right="0" top="0" bottom="0" header="0" footer="0"/>
              <pageSetup paperSize="9" fitToWidth="1" fitToHeight="1"/>
              <drawing r:id="rId1"/>
            </worksheet>
            """
            try write(sheet, at: "xl/worksheets/sheet\(n).xml", root: root)
            let sheetRels = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
              <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing" Target="../drawings/drawing\(n).xml"/>
            </Relationships>
            """
            try write(sheetRels, at: "xl/worksheets/_rels/sheet\(n).xml.rels", root: root)

            let drawing = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
              xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
              <xdr:oneCellAnchor>
                <xdr:from><xdr:col>0</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>
                <xdr:ext cx="\(cx)" cy="\(cy)"/>
                <xdr:pic>
                  <xdr:nvPicPr><xdr:cNvPr id="1" name="Page \(n)"/><xdr:cNvPicPr/></xdr:nvPicPr>
                  <xdr:blipFill><a:blip r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>
                  <xdr:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr>
                </xdr:pic>
                <xdr:clientData/>
              </xdr:oneCellAnchor>
            </xdr:wsDr>
            """
            try write(drawing, at: "xl/drawings/drawing\(n).xml", root: root)
            let drawingRels = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
              <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../media/page\(n).png"/>
            </Relationships>
            """
            try write(drawingRels, at: "xl/drawings/_rels/drawing\(n).xml.rels", root: root)
        }

        let workbook = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets>\(sheetEntries)</sheets>
        </workbook>
        """
        let workbookRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(workbookRels)</Relationships>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Default Extension="png" ContentType="image/png"/>
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          \(overrides)
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """
        try write(workbook, at: "xl/workbook.xml", root: root)
        try write(workbookRelsXML, at: "xl/_rels/workbook.xml.rels", root: root)
        try write(contentTypes, at: "[Content_Types].xml", root: root)
        try write(rels, at: "_rels/.rels", root: root)
        try zip(root, to: url)
    }

    /// pt -> EMU（1pt = 12700 EMU）
    private static func emu(_ points: CGFloat) -> Int {
        Int((points * 12700).rounded())
    }

    /// pt -> twip（1pt = 20 twip）
    private static func twips(_ points: CGFloat) -> Int {
        Int((points * 20).rounded())
    }

    // MARK: - 底层工具

    private static func makeTempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func write(_ string: String, at path: String, root: URL) throws {
        try writeData(Data(string.utf8), at: path, root: root)
    }

    private static func writeData(_ data: Data, at path: String, root: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    private static func zip(_ root: URL, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        // 直接压缩目录内容（shouldKeepParent: false 避免多套一层根目录），
        // 标准 OOXML 需要 [Content_Types].xml 位于压缩包顶层。
        // 注意：带 compressionMethod 的重载要求 iOS 16.4+，此处部署目标为 16.0，
        // 故使用 iOS 14+ 可用的基础重载（默认即为 deflate 压缩）。
        try FileManager.default.zipItem(
            at: root,
            to: url,
            shouldKeepParent: false
        )
    }

    private static func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func columnName(_ index: Int) -> String {
        var n = index + 1
        var name = ""
        while n > 0 {
            n -= 1
            let ch = Character(UnicodeScalar(65 + (n % 26))!)
            name = String(ch) + name
            n /= 26
        }
        return name
    }
}
