import AudioToolbox
import Foundation

final class SfizzAudioUnit: SfizzVisualAU {
    private let loader = DispatchQueue(label: "sfz.loader", qos: .userInitiated)
    private var folderBookmark: Data?
    private var relativePath: String?
    private var folder: URL?
    private(set) var status = "No instrument loaded"
    private(set) var isLoading = false
    private var loadCount = 0

    deinit { folder?.stopAccessingSecurityScopedResource() }

    /// `root` is a folder from the document picker; `path` is the .sfz inside it.
    func load(root: URL, path: String) {
        let scoped = root.startAccessingSecurityScopedResource()
        guard let bookmark = try? root.bookmarkData() else {
            if scoped { root.stopAccessingSecurityScopedResource() }
            status = "Could not save folder permission"
            return
        }
        folder?.stopAccessingSecurityScopedResource()
        folder = scoped ? root : nil
        folderBookmark = bookmark
        relativePath = path
        status = "Loading \(path)…"
        isLoading = true
        loadCount += 1
        let number = loadCount
        let file = root.appendingPathComponent(path).path
        loader.async { [weak self] in
            guard let self = self else { return }
            let ok = self.loadSFZ(file)
            sfzauTrimMemory()
            DispatchQueue.main.async {
                guard number == self.loadCount else { return }   // a newer load is queued
                self.isLoading = false
                self.status = ok ? path : "Failed to load \(path)"
            }
        }
    }

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            state["sfzBookmark"] = folderBookmark
            state["sfzPath"] = relativePath
            state["preload"] = Int(preloadSize)
            state["voices"] = Int(maxVoices)
            for p in parameterTree?.allParameters ?? [] { state["p.\(p.identifier)"] = p.value }
            return state
        }
        set {
            super.fullState = newValue
            guard let state = newValue else { return }
            if let v = state["preload"] as? Int { preloadSize = UInt32(clamping: v) }
            if let v = state["voices"] as? Int { maxVoices = Int32(clamping: v) }
            for p in parameterTree?.allParameters ?? [] {
                if let v = state["p.\(p.identifier)"] as? NSNumber { p.value = v.floatValue }
            }
            guard let data = state["sfzBookmark"] as? Data,
                  let path = state["sfzPath"] as? String else { return }
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) {
                load(root: url, path: path)   // also refreshes a stale bookmark
            } else {
                folderBookmark = data         // keep it so a re-save doesn't lose it
                relativePath = path
                status = "Folder unavailable: reconnect the drive or pick it again"
            }
        }
    }

    override var fullStateForDocument: [String: Any]? {
        get { fullState }
        set { fullState = newValue }
    }
}
