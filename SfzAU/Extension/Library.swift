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
    @Published private(set) var instrument = ""
    var pending: URL?              // chosen .sfz still waiting for folder access
    weak var anchor: UIViewController?
    private var onPick: ((URL) -> Void)?
    private var copying = false
    private var picturing = false
    private var bundling = false      // importing a ZIP or a whole folder
    private weak var lastPicker: UIViewController?
    private var events = UserDefaults.standard.stringArray(forKey: "diag") ?? []

    override init() {
        super.init()
        let saved = UserDefaults.standard.string(forKey: "instrument") ?? ""
        if instruments().contains(saved) { select(saved) }
    }

    private static var shelf: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Instruments")
    }

    static func artwork(_ name: String) -> UIImage? {
        UIImage(contentsOfFile: shelf.appendingPathComponent(name).appendingPathComponent("artwork").path)
    }

    func instruments() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Library.shelf.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted()
    }

    func create(_ name: String) {
        let clean = name.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        guard !clean.isEmpty, clean.lowercased() != "pool", clean.lowercased() != "artwork" else {
            message = "Choose another name"
            return
        }
        do {
            try FileManager.default.createDirectory(at: Library.shelf.appendingPathComponent(clean),
                                                    withIntermediateDirectories: true)
            select(clean)
        } catch {
            message = "Could not create: \(error.localizedDescription)"
        }
    }

    func select(_ name: String) {
        instrument = name
        UserDefaults.standard.set(name, forKey: "instrument")
        // The sample folder carries the instrument's name, so recents and artwork can tell them apart.
        let samples = Library.shelf.appendingPathComponent(name).appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: samples.path) {
            scan(samples)
        } else {
            root?.stopAccessingSecurityScopedResource()
            root = nil
            files = []
            message = "\(name): tap Import files to add its .sfz and samples"
        }
    }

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
        report = (["Diagnostics 3, iOS \(UIDevice.current.systemVersion)",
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
        picturing = false
        bundling = false
        onPick = then
        note(types.contains(.folder) ? "Tapped open folder" : "Tapped open file")
        present(UIDocumentPickerViewController(forOpeningContentTypes: types))
    }

    /// For sideloaded installs where Open does nothing: copies the chosen files into the plugin.
    func importCopies() {
        guard !instrument.isEmpty else {
            message = "Create or choose an instrument first (top of this screen)"
            return
        }
        copying = true
        picturing = false
        bundling = false
        note("Tapped import")
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = true
        present(picker)
    }

    func importZip() { importBundle(.zip, "Tapped import ZIP") }
    func importFolder() { importBundle(.folder, "Tapped import folder") }

    private func importBundle(_ type: UTType, _ event: String) {
        guard !instrument.isEmpty else {
            message = "Create or choose an instrument first (top of this screen)"
            return
        }
        copying = false
        picturing = false
        bundling = true
        note(event)
        present(UIDocumentPickerViewController(forOpeningContentTypes: [type], asCopy: type == .zip))
    }

    /// Unpacks into a scratch folder first, so a bad file leaves the instrument as it was.
    private func unpack(_ url: URL) {
        let fm = FileManager.default
        let base = Library.shelf.appendingPathComponent(instrument)
        let lib = base.appendingPathComponent(instrument)
        let scratch = base.appendingPathComponent("incoming")
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
            try? fm.removeItem(at: scratch)
        }
        do {
            try? fm.removeItem(at: scratch)
            if url.pathExtension.lowercased() == "zip" {
                try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
                if sfzauUnzip(url.path, scratch.path) <= 0 {
                    message = "That ZIP could not be read (ZIP64 and passwords are not supported)"
                    return
                }
            } else {
                try fm.copyItem(at: url, to: scratch)
            }
            try? fm.removeItem(at: lib)
            try fm.moveItem(at: scratch, to: lib)
            scan(lib)
        } catch {
            message = "Import failed: \(error.localizedDescription)"
            note(message)
        }
    }

    func pickArtwork() {
        bundling = false
        copying = false
        picturing = true
        note("Tapped artwork")
        present(UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true))
    }

    private func saveArtwork(_ url: URL) {
        do {
            let data = try Data(contentsOf: url)
            guard UIImage(data: data) != nil else {
                message = "That picture could not be read"
                return
            }
            try data.write(to: Library.shelf.appendingPathComponent(instrument).appendingPathComponent("artwork"))
            message = "Artwork saved for \(instrument)"
        } catch {
            message = "Artwork failed: \(error.localizedDescription)"
        }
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
        if picturing { saveArtwork(url); return }
        if bundling { unpack(url); return }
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

    /// Keeps each instrument's imports in its own flat pool, then rebuilds the subfolders its .sfz text asks for.
    /// Samples that share a file name in different subfolders are not supported.
    private func stage(_ urls: [URL]) {
        let fm = FileManager.default
        let base = Library.shelf.appendingPathComponent(instrument)
        let pool = base.appendingPathComponent("pool")
        let lib = base.appendingPathComponent(instrument)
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
            var prefix = ""   // default_path of the .sfz being read, never shared between files

            func read(_ name: String, _ depth: Int) {
                guard depth < 5, let data = try? Data(contentsOf: pool.appendingPathComponent(name)) else { return }
                for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                    let line = String(raw).components(separatedBy: "//")[0] as NSString
                    for m in pattern.matches(in: line as String, range: NSRange(location: 0, length: line.length)) {
                        if m.range(at: 3).location != NSNotFound {
                            let path = line.substring(with: m.range(at: 3)).replacingOccurrences(of: "\\", with: "/")
                            place(path)
                            if let included = byName[(path as NSString).lastPathComponent.lowercased()] {
                                read(included, depth + 1)
                            }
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

            for name in names where name.lowercased().hasSuffix(".sfz") {
                place(name)
                prefix = ""
                read(name, 0)
            }

            scan(lib)
            if !missing.isEmpty {
                message += ". Missing \(missing.count) files, e.g. \(missing.sorted()[0])"
                note(message)
            }
        } catch {
            message = "Import failed: \(error.localizedDescription)"
            note(message)
        }
    }
}
