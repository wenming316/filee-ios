import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// UIKit 原生文件选择器包装。
///
/// 为什么不用 SwiftUI 的 .fileImporter：
/// 真机 iPhone 上 .fileImporter 存在已知 bug——"文件"App 里选中文件后
/// "打开"按钮置灰、sheet 无法关闭、回调不触发；模拟器 / iPad / Catalyst 却正常。
/// 改用 UIDocumentPickerViewController 在真机上稳定可用。
///
/// 采用 asCopy: true：文件被复制到 App 临时目录，
/// 返回 URL 无需 security scope，后续读取不受作用域释放影响。
struct DocumentPicker: UIViewControllerRepresentable {
    var contentTypes: [UTType] = [.data]   // public.data：所有普通文件的超类，覆盖图片/PDF/视频/音频/Office/文本
    var allowsMultipleSelection: Bool = true
    let onPick: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: true
        )
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void

        init(onPick: @escaping ([URL]) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            // 用户取消，无需处理
        }
    }
}
