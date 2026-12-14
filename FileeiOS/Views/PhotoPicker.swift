import SwiftUI
import PhotosUI

/// 从相册多选图片/视频，导出为临时 URL 供转换使用
struct PhotoPicker: UIViewControllerRepresentable {
    let completion: ([URL]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = 0  // 不限制
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let completion: ([URL]) -> Void
        init(completion: @escaping ([URL]) -> Void) { self.completion = completion }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()

            for result in results {
                group.enter()
                let provider = result.itemProvider
                // 优先按 UTType 推断扩展名
                let ext = provider.suggestedFilename.map { URL(fileURLWithPath: $0).pathExtension.lowercased() } ?? ""
                let preferredEXT = ext.isEmpty ? "jpg" : ext

                provider.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, _ in
                    defer { group.leave() }
                    guard let url else { return }
                    let temp = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString + "." + preferredEXT)
                    if (try? FileManager.default.copyItem(at: url, to: temp)) != nil {
                        lock.lock(); urls.append(temp); lock.unlock()
                    }
                }
            }
            group.notify(queue: .main) { self.completion(urls) }
        }
    }
}
