import Foundation
import UIKit
import PDFKit

/// PDF 页面渲染统一入口：正确处理页面的 /Rotate 旋转标记。
///
/// 背景（v1.7.1 关键修复）：
/// iOS 上 PDFKit 的 `PDFPage.draw(with:to:)` 在 UIGraphicsImageRenderer 上下文里
/// **不会可靠地应用页面的 /Rotate**（Apple 文档声称会考虑旋转，但 iOS 真机实测
/// 带 /Rotate 90/180/270 的页面会按原始方向画出）。这就是"准考证 PDF 转出来是倒的"
/// 的根因——这类页面带 /Rotate 180，被原样绘制，视觉上整体倒转。
///
/// 策略（对 draw 是否隐式旋转都免疫）：
/// 1) 读取 page.rotation，临时把页面 rotation 归零，确保 draw 画出「未旋转的原始内容」；
/// 2) 按原始 rotation 对结果 UIImage 手动旋转到正向（UIKit 顺时针为正）；
/// 3) 90/270 时交换画布宽高，保证不裁切。
enum PDFPageRenderer {

    /// 单页渲染结果
    struct RenderedPage {
        let image: UIImage
        /// 旋转后的显示尺寸（pt），供 Office 页面尺寸匹配使用
        let displaySize: CGSize
    }

    /// 把 PDF 页面渲染为「正向」图片。
    /// - Parameters:
    ///   - page: PDF 页面
    ///   - scale: 渲染倍率（如 2.0 = 144 DPI）
    ///   - background: 背景色，默认白色
    static func render(page: PDFPage, scale: CGFloat,
                       background: UIColor = .white) -> RenderedPage? {
        let box = page.bounds(for: .mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }

        let rotation = ((page.rotation % 360) + 360) % 360
        let sideways = (rotation == 90 || rotation == 270)

        // 未旋转时的原始像素尺寸（按 mediaBox）
        let rawSize = CGSize(width: ceil(box.width * scale),
                             height: ceil(box.height * scale))
        // 旋转到正向后的显示尺寸（pt）
        let displaySize = CGSize(width: sideways ? box.height : box.width,
                                 height: sideways ? box.width : box.height)
        let finalSize = CGSize(width: ceil(displaySize.width * scale),
                               height: ceil(displaySize.height * scale))

        // ① 临时归零 rotation，画出未旋转的原始内容
        let savedRotation = page.rotation
        page.rotation = 0
        let rawImage: UIImage = autoreleasepool {
            let renderer = UIGraphicsImageRenderer(size: rawSize)
            return renderer.image { ctx in
                background.setFill()
                ctx.fill(CGRect(origin: .zero, size: rawSize))
                ctx.cgContext.scaleBy(x: scale, y: scale)
                // mediaBox 原点可能非 0，先平移到原点
                ctx.cgContext.translateBy(x: -box.origin.x, y: -box.origin.y)
                page.draw(with: .mediaBox, to: ctx.cgContext)
            }
        }
        page.rotation = savedRotation

        // ② 无旋转直接返回
        guard rotation != 0 else {
            return RenderedPage(image: rawImage, displaySize: displaySize)
        }

        // ③ 手动把原始内容旋转到「正向」。
        // UIKit 坐标系 y 向下，rotate(by:) 正角度为顺时针；
        // PDF /Rotate 表示页面需"顺时针旋转指定角度后显示"，故用 +rotation 旋正。
        let upright: UIImage = autoreleasepool {
            let renderer = UIGraphicsImageRenderer(size: finalSize)
            return renderer.image { ctx in
                background.setFill()
                ctx.fill(CGRect(origin: .zero, size: finalSize))
                let c = ctx.cgContext
                c.translateBy(x: finalSize.width / 2, y: finalSize.height / 2)
                c.rotate(by: CGFloat(rotation) * .pi / 180)
                c.translateBy(x: -rawImage.size.width / 2, y: -rawImage.size.height / 2)
                rawImage.draw(in: CGRect(origin: .zero, size: rawImage.size))
            }
        }
        return RenderedPage(image: upright, displaySize: displaySize)
    }
}
