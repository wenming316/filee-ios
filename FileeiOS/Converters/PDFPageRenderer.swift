import Foundation
import UIKit
import PDFKit
import CoreGraphics

/// PDF 页面渲染统一入口：用 CoreGraphics 的 CGPDFPage 渲染，正确处理页面旋转（/Rotate）。
///
/// v1.7.3 关键修复（内容缩小/偏移的根因）：
/// 旧实现把「已乘 scale 的 pixelSize」同时当成 UIGraphicsImageRenderer 的画布尺寸
/// 和 getDrawingTransform 的目标矩形。UIGraphicsImageRenderer(size:) 的 size 是
/// **point**，真机上 format.scale=3 会把画布放大成 3 倍物理像素；于是 getDrawingTransform
/// 按 point 尺寸把页面画进画布左上 1/3 区域，最终 PNG 里的内容只占约 1/3 并偏移——
/// 这就是「PDF 转 DOCX 内容缩小、与原文档不一致」的真正原因（不是旋转）。
///
/// 正确做法（本版）：
/// 1. 画布 size 用 **point 尺寸**（displaySize，即 PDF 的 pt 大小），不预乘 scale；
/// 2. 用 format.scale = scale 控制物理像素倍率（2.0=144DPI）；
/// 3. getDrawingTransform 的目标 rect 用同一个 point 尺寸的 CGRect；
/// 4. 先翻转坐标系（PDF 左下原点 -> UIKit 左上原点），再 concatenate，最后 drawPDFPage。
/// 这样无论 /Rotate 多少、scale 多少，输出都与原页面 1:1 对齐、方向正确。
enum PDFPageRenderer {

    struct RenderedPage {
        let image: UIImage
        /// 正向显示尺寸（pt），供 Office 页面尺寸匹配使用
        let displaySize: CGSize
    }

    /// 从 PDF 文件 URL 渲染指定页（0-based）。
    static func render(url: URL, pageIndex: Int, scale: CGFloat,
                       background: UIColor = .white) -> RenderedPage? {
        guard let document = CGPDFDocument(url as CFURL),
              let page = document.page(at: pageIndex + 1) else { return nil }
        return render(page: page, scale: scale, background: background)
    }

    /// 渲染单个 CGPDFPage，自动应用 /Rotate，输出与原页面 1:1 对齐的正向图片。
    static func render(page: CGPDFPage, scale: CGFloat,
                       background: UIColor = .white) -> RenderedPage? {
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }

        let angle = ((page.rotationAngle % 360) + 360) % 360
        let sideways = (angle == 90 || angle == 270)
        // 正向显示尺寸（pt）：90/270 时宽高交换
        let displaySize = CGSize(width: sideways ? box.height : box.width,
                                 height: sideways ? box.width : box.height)
        // 画布用 point 尺寸，绝不预乘 scale；像素倍率交给 format.scale。
        let pointRect = CGRect(origin: .zero, size: displaySize)

        // format.scale 显式控制物理像素倍率，避免真机默认 3x 与手动 scale 叠加。
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = scale
        format.opaque = true

        let image = autoreleasepool {
            UIGraphicsImageRenderer(size: displaySize, format: format).image { ctx in
                let c = ctx.cgContext
                // 背景先铺满整个 point 画布（UIKit 坐标系，左上原点）。
                background.setFill()
                c.fill(pointRect)

                // CoreGraphics PDF 原点在左下、y 向上；UIKit 图像上下文原点在左上、y 向下。
                // 按 Apple QuartzDemo：先翻转上下文，再拼接 getDrawingTransform，最后绘制。
                c.translateBy(x: 0, y: displaySize.height)
                c.scaleBy(x: 1, y: -1)

                let transform = page.getDrawingTransform(
                    .mediaBox, rect: pointRect, rotate: 0, preserveAspectRatio: true)
                c.concatenate(transform)
                c.drawPDFPage(page)
            }
        }
        return RenderedPage(image: image, displaySize: displaySize)
    }
}
