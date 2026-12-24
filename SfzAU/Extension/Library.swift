import Combine
import UIKit
import UniformTypeIdentifiers

/// Owns the picker and its results, so they survive the SwiftUI pop-up closing or redrawing.
final class Library: NSObject, ObservableObject, UIDocumentPickerDelegate {
    static let shared = Library()
    @Published private(set) var root: URL?
    @Published private(set) var files: [String] = []
    @Published var message = ""
    var pending: URL?              // chosen .sfz still waiting for folder access
    weak var anchor: UIViewController?
    private var onPick: ((URL) -> Void)?

    func pick(_ types: [UTType], then: @escaping (URL) -> Void) {
        var top = anchor?.view.window?.rootViewController ?? anchor
        while let next = top?.presentedViewController { top = next }
        guard let presenter = top else { message = "Could not show the file picker"; return }
        onPick = then
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types)
        picker.delegate = self
        presenter.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { message = "The picker returned nothing"; return }
        onPick?(url)
    }

    func scan(_ url: URL) {
        root?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        root = url
        let all = FileManager.default.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
        files = all.filter { $0.lowercased().hasSuffix(".sfz") }.sorted()
        message = "\(url.lastPathComponent): \(files.count) .sfz files"
    }
}
