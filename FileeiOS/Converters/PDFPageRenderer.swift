import Foundation
import UIKit
import PDFKit
import CoreGraphics

/// PDF 页面渲染统一入口：用 CoreGraphics 的 CGPDFPage 渲染，正确处理页面旋转（/Rotate）。
///
/// 为什么不用 PDFKit 的 `PDFPage.draw(with:to:)`（v1.7.1 失败根因）：
/// - iOS 上 `PDFPage.draw(with:to:)` 在 UIGraphicsImageRenderer 上下文里对 /Rotate
///   的处理不可靠；尝试"临时把 page.rotation 归零再手动旋"也不生效——
///   `PDFPage.rotation` setter 并不改变底层内容流的绘制方向。
/// - 改用 Apple 官方 QuartzDemo 的做法：`CGPDFPage.getDrawingTransform` 会返回
///   "including any base rotations necessary to display the PDF page correctly" 的变换，
///   无论页面带 /Rotate 0/90/180/270 都能画出正向页面，且不依赖任何 setter。
enum PDFPageRenderer {

    struct RenderedPage {
        let image: UIImage
        /// 旋转到正向后的显示尺寸（pt），供 Office 页面尺寸匹配使用
        let displaySize: CGSize
    }

    /// 从 PDF 文件 URL 渲染指定页（0-based）。
    /// - Parameters:
    ///   - url: PDF 文件地址
    ///   - pageIndex: 页码，从 0 开始
    ///   - scale: 渲染倍率（2.0 = 144 DPI）
    static func render(url: URL, pageIndex: Int, scale: CGFloat,
                       background: UIColor = .white) -> RenderedPage? {
        guard let document = CGPDFDocument(url as CFURL),
              let page = document.page(at: pageIndex + 1) else { return nil }
        return render(page: page, scale: scale, background: background)
    }

    /// 渲染单个 CGPDFPage，自动应用 /Rotate，输出正向图片。
    static func render(page: CGPDFPage, scale: CGFloat,
                       background: UIColor = .white) -> RenderedPage? {
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }

        let angle = ((page.rotationAngle % 360) + 360) % 360
        let sideways = (angle == 90 || angle == 270)
        // 正向显示尺寸（pt）：90/270 时宽高交换
        let displaySize = CGSize(width: sideways ? box.height : box.width,
                                 height: sideways ? box.width : box.height)
        let pixelSize = CGSize(width: ceil(displaySize.width * scale),
                               height: ceil(displaySize.height * scale))
        let targetRect = CGRect(origin: .zero, size: pixelSize)

        let image = autoreleasepool {
            UIGraphicsImageRenderer(size: pixelSize).image { ctx in
                let c = ctx.cgContext
                background.setFill()
                c.fill(targetRect)

                // CoreGraphics PDF 坐标原点在左下、y 向上；UIKit 图像上下文原点在左上、y 向下。
                // 先按 Apple QuartzDemo 翻转上下文，再用 getDrawingTransform 把页面
                // （含 /Rotate）等比适配到 targetRect，最后 drawPDFPage。
                c.translateBy(x: 0, y: pixelSize.height)
                c.scaleBy(x: 1, y: -1)

                let transform = page.getDrawingTransform(
                    .mediaBox, rect: targetRect, rotate: 0, preserveAspectRatio: true)
                c.concatenate(transform)
                c.drawPDFPage(page)
            }
        }
        return RenderedPage(image: image, displaySize: displaySize)
    }
}
