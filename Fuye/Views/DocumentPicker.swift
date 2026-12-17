import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 系统文档选择器（复制模式）。
///
/// 为什么不用 SwiftUI fileImporter：
/// - allowedContentTypes 按 UTType 过滤，微信/网盘转存的 EPUB、JSON 常被
///   标成 public.data，在选择器里灰着选不了，用户看到的就是「不能导入」。
/// - asCopy: true 让系统先把文件复制到应用临时目录再交回来，
///   没有 security-scoped 权限时序问题，iCloud 未下载文件也会先拉下来。
/// 这里放开全部文件可选，格式对不对由导入逻辑按扩展名+文件头判定并如实报错。
struct DocumentPicker: UIViewControllerRepresentable {
    var allowsMultipleSelection: Bool = true
    var onPick: ([URL]) -> Void
    var onCancel: () -> Void = {}

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            parent.onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}
