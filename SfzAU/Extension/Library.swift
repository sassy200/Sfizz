import Combine
import UIKit
import UniformTypeIdentifiers

/// Owns the picker and its results, so they survive the SwiftUI pop-up closing or redrawing.
final class Library: NSObject, ObservableObject, UIDocumentPickerDelegate {
    static let shared = Library()
    @Published private(set) var root: URL?
    @Published private(set) var files: [String] = []
    @Published var message = ""
    @Published private(set) var report = ""
    var pending: URL?              // chosen .sfz still waiting for folder access
    weak var anchor: UIViewController?
    private var onPick: ((URL) -> Void)?
    private var copying = false
    private weak var lastPicker: UIViewController?
    private var events = UserDefaults.standard.stringArray(forKey: "diag") ?? []

    private func note(_ text: String) {
        let format = DateFormatter()
        format.dateFormat = "HH:mm:ss"
        events = Array((events + ["\(format.string(from: Date())) \(text)"]).suffix(20))
        UserDefaults.standard.set(events, forKey: "diag")
    }

    func diagnose() {
        let onScreen = lastPicker?.view.window != nil
        var memory = [CChar](repeating: 0, count: 512)
        sfzauMemoryReport(&memory, Int32(memory.count))
        report = (["Diagnostics 2, iOS \(UIDevice.current.systemVersion)",
                   String(cString: memory),
                   "Plugin ID: \(Bundle.main.bundleIdentifier ?? "unknown")",
                   signing(),
                   "Picker still on screen: \(onScreen ? "yes" : "no")"] + events).joined(separator: "\n")
    }

    /// Reads the profile the signing app put in the plugin.
    private func signing() -> String {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              let plist = (try? PropertyListSerialization.propertyList(
                  from: Data(text[start.lowerBound..<end.upperBound].utf8), format: nil)) as? [String: Any],
              let rights = plist["Entitlements"] as? [String: Any],
              let appID = rights["application-identifier"] as? String
        else { return "Signing: no readable profile in the plugin" }
        let signed = appID.split(separator: ".").dropFirst().joined(separator: ".")
        let verdict = signed.hasSuffix("*") ? "wildcard"
            : signed == Bundle.main.bundleIdentifier ? "matches" : "MISMATCH"
        return "Signed as: \(appID) (\(verdict))"
    }

    func pick(_ types: [UTType], then: @escaping (URL) -> Void) {
        copying = false
        onPick = then
        note(types.contains(.folder) ? "Tapped open folder" : "Tapped open file")
        present(UIDocumentPickerViewController(forOpeningContentTypes: types))
    }

    /// For sideloaded installs where Open does nothing: copies the chosen files into the plugin.
    func importCopies() {
        copying = true
        note("Tapped import")
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = true
        present(picker)
    }

    private func present(_ picker: UIDocumentPickerViewController) {
        var top = anchor?.view.window?.rootViewController ?? anchor
        while let next = top?.presentedViewController { top = next }
        guard let presenter = top else {
            message = "Could not show the file picker"
            note("No screen to show the picker from")
            return
        }
        picker.delegate = self
        lastPicker = picker
        note("Presenting from \(type(of: presenter)), in window: \(presenter.view.window != nil)")
        presenter.present(picker, animated: true) { [weak self] in self?.note("Picker appeared") }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        note("Picker returned \(urls.count): \(urls.first?.lastPathComponent ?? "-")")
        if copying { stage(urls); return }
        guard let url = urls.first else { message = "The picker returned nothing"; return }
        onPick?(url)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        note("Picker cancelled")
    }

    func scan(_ url: URL) {
        root?.stopAccessingSecurityScopedResource()
        let scoped = url.startAccessingSecurityScopedResource()
        root = url
        do {
            let top = try FileManager.default.contentsOfDirectory(atPath: url.path)
            note("Access granted: \(scoped), items in folder: \(top.count)")
        } catch {
            note("Access granted: \(scoped), read failed: \(error.localizedDescription)")
        }
        let all = FileManager.default.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
        files = all.filter { $0.lowercased().hasSuffix(".sfz") }.sorted()
        message = "\(url.lastPathComponent): \(files.count) .sfz files"
        note(message)
    }

    /// Keeps every imported file in one flat pool, then rebuilds the subfolders the .sfz text asks for.
    /// Samples that share a file name in different subfolders are not supported.
    private func stage(_ urls: [URL]) {
        let fm = FileManager.default
        let base = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Imported")
        let pool = base.appendingPathComponent("pool")
        let lib = base.appendingPathComponent("library")
        let home = lib.appendingPathComponent("instrument")   // one level down, so ../ paths stay inside
        do {
            try fm.createDirectory(at: pool, withIntermediateDirectories: true)
            for url in urls {
                let dest = pool.appendingPathComponent(url.lastPathComponent)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: url, to: dest)
            }
            try? fm.removeItem(at: lib)
            try fm.createDirectory(at: home, withIntermediateDirectories: true)

            let names = try fm.contentsOfDirectory(atPath: pool.path)
            let byName = Dictionary(names.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            var missing = Set<String>()

            func place(_ path: String) {
                let rel = path.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: .whitespaces)
                let dest = home.appendingPathComponent(rel).standardizedFileURL
                guard dest.path.hasPrefix(lib.standardizedFileURL.path + "/"),
                      !fm.fileExists(atPath: dest.path) else { return }
                guard let name = byName[dest.lastPathComponent.lowercased()] else {
                    missing.insert(dest.lastPathComponent)
                    return
                }
                try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: pool.appendingPathComponent(name), to: dest)
            }

            let pattern = try NSRegularExpression(
                pattern: "(default_path|sample)=(.+?)(?=\\s+[A-Za-z0-9_]+=|\\s*<|\\s*$)|#include\\s+\"([^\"]+)\"")
            var texts: [String] = []
            var sharedPrefix = ""
            for name in names where ["sfz", "sfzh", "inc"].contains((name as NSString).pathExtension.lowercased()) {
                if name.lowercased().hasSuffix(".sfz") { place(name) }
                guard let data = try? Data(contentsOf: pool.appendingPathComponent(name)) else { continue }
                let text = String(decoding: data, as: UTF8.self)
                texts.append(text)
                if let r = text.range(of: "default_path=[^\r\n<]+", options: .regularExpression) {
                    sharedPrefix = text[r].dropFirst("default_path=".count).trimmingCharacters(in: .whitespaces)
                }
            }
            for text in texts {
                var prefix = sharedPrefix
                for raw in text.split(whereSeparator: \.isNewline) {
                    let line = String(raw).components(separatedBy: "//")[0] as NSString
                    for m in pattern.matches(in: line as String, range: NSRange(location: 0, length: line.length)) {
                        if m.range(at: 3).location != NSNotFound {
                            place(line.substring(with: m.range(at: 3)))
                            continue
                        }
                        let value = line.substring(with: m.range(at: 2))
                        if line.substring(with: m.range(at: 1)) == "default_path" {
                            prefix = value
                        } else if !value.hasPrefix("*") {
                            place(prefix + value)
                        }
                    }
                }
            }

            scan(lib)
            if !missing.isEmpty {
                message += ". Still missing \(missing.count) files, e.g. \(missing.sorted()[0]): import them too"
                note(message)
            }
        } catch {
            message = "Import failed: \(error.localizedDescription)"
            note(message)
        }
    }
}
