import AudioToolbox
import Foundation

/// Where one layer's instrument lives.
struct LayerFile {
    var bookmark: Data
    var root: URL?
    var path: String
}

/// Saved whole-instrument snapshots, shared by all instances.
struct SetlistEntry: Codable, Identifiable {
    var id = UUID()
    var name: String
    var state: Data
}

enum Setlist {
    static var entries: [SetlistEntry] {
        get {
            guard let d = UserDefaults.standard.data(forKey: "setlist") else { return [] }
            return (try? JSONDecoder().decode([SetlistEntry].self, from: d)) ?? []
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "setlist") }
    }
}

final class SfizzAudioUnit: SfizzKernelAU {
    static let layerCount = 4
    private let loader = DispatchQueue(label: "sfz.loader", qos: .userInitiated)
    private(set) var layers = [LayerFile?](repeating: nil, count: SfizzAudioUnit.layerCount)
    // Folders stay open while the plugin lives: a replaced instrument may still be reading.
    private var accessed: [String: URL] = [:]
    private var loadCounts = [Int](repeating: 0, count: SfizzAudioUnit.layerCount)
    private var pendingLoads = 0
    private var scale = ""
    private(set) var scaleName = ""
    private(set) var status = "No instrument loaded"
    private(set) var problems = ""
    private(set) var revision = 0          // bumps when something the UI shows changes
    private(set) var setlistIndex = -1
    var targetLayer = 0                    // where the browser loads into
    var isLoading: Bool { pendingLoads > 0 }
    private var housekeeping: DispatchSourceTimer?

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            let program = Int(self.takeProgramChange())
            if program >= 0 { self.recall(program) }
            self.loader.async { [weak self] in self?.collect() }
        }
        timer.resume()
        housekeeping = timer
    }

    deinit {
        housekeeping?.cancel()
        for url in accessed.values { url.stopAccessingSecurityScopedResource() }
    }

    /// `root` is a folder from the document picker; `path` is the .sfz inside it.
    /// A new main instrument on its own starts from its own knob positions.
    func load(root: URL, path: String, layer: Int = 0, keepControls: Bool = false) {
        let scoped = root.startAccessingSecurityScopedResource()
        guard let bookmark = try? root.bookmarkData() else {
            if scoped { root.stopAccessingSecurityScopedResource() }
            status = "Could not save folder permission"
            revision += 1
            return
        }
        if !keepControls && layer == 0 && layers.dropFirst().allSatisfy({ $0 == nil }) { forgetCC() }
        if scoped {
            if accessed[root.path] == nil { accessed[root.path] = root }
            else { root.stopAccessingSecurityScopedResource() }   // already held
        }
        layers[layer] = LayerFile(bookmark: bookmark, root: root, path: path)
        if layer == 0 { status = path }
        loadCounts[layer] += 1
        let number = loadCounts[layer]
        pendingLoads += 1
        revision += 1
        let file = root.appendingPathComponent(path)
        loader.async { [weak self] in
            guard let self = self else { return }
            var unknown: NSString?
            let ok = self.loadSFZ(file.path, layer: Int32(layer), unknown: &unknown)
            let missing = ok ? SFZText(file: file).missing : []
            sfzauTrimMemory()
            DispatchQueue.main.async {
                self.pendingLoads -= 1
                self.revision += 1
                guard number == self.loadCounts[layer] else { return }   // a newer load is queued
                var lines: [String] = []
                if !ok { lines.append("Failed to load \(path)") }
                if !missing.isEmpty { lines.append("Missing \(missing.count) samples, e.g. \(missing[0])") }
                if let u = unknown as String?, !u.isEmpty { lines.append("Unsupported opcodes: \(u)") }
                self.problems = lines.joined(separator: "\n")
                if layer == 0 && !ok { self.status = "Failed to load \(path)" }
            }
        }
    }

    func remove(layer: Int) {
        layers[layer] = nil
        loadCounts[layer] += 1
        revision += 1
        if layer == 0 { status = "No instrument loaded" }
        loader.async { [weak self] in self?.clearLayer(Int32(layer)) }
    }

    func loadScale(name: String, text: String) -> Bool {
        let ok = setScale(text)
        scale = ok ? text : ""
        scaleName = ok ? name : ""
        if !ok { _ = setScale("") }
        revision += 1
        return ok
    }

    // MARK: Saved state

    private func snapshot() -> [String: Any] {
        var state: [String: Any] = [:]
        state["layers"] = (0..<Self.layerCount).map { i -> [String: Any] in
            let m = mix(forLayer: Int32(i))
            var d: [String: Any] = ["lo": Int(m.lo), "hi": Int(m.hi), "transpose": Int(m.transpose),
                                    "bus": Int(m.bus), "gain": m.gainDb, "pan": m.pan]
            if let file = layers[i] {
                d["bookmark"] = file.bookmark
                d["path"] = file.path
            }
            return d
        }
        var controls: [String: Float] = [:]
        for cc in 0..<128 where cc != 64 {
            let v = ccValue(Int32(cc))
            if v >= 0 { controls[String(cc)] = v }
        }
        state["cc"] = controls
        state["learn"] = mappings()
        state["mpe"] = mpe
        state["bend"] = Int(bendRange)
        state["scale"] = scale
        state["scaleName"] = scaleName
        state["preload"] = Int(preloadSize)
        state["voices"] = Int(maxVoices)
        for p in parameterTree?.allParameters ?? [] where p.address < 100 { state["p.\(p.identifier)"] = p.value }
        return state
    }

    private func restore(_ state: [String: Any]) {
        if let v = state["preload"] as? Int { preloadSize = UInt32(clamping: v) }
        if let v = state["voices"] as? Int { maxVoices = Int32(clamping: v) }
        for p in parameterTree?.allParameters ?? [] where p.address < 100 {
            if let v = state["p.\(p.identifier)"] as? NSNumber { p.value = v.floatValue }
        }
        forgetCC()
        for (key, value) in state["cc"] as? [String: NSNumber] ?? [:] {
            if let cc = Int32(key) { setCCValue(value.floatValue, cc: cc) }
        }
        setMappings(state["learn"] as? [String: NSNumber] ?? [:])
        mpe = state["mpe"] as? Bool ?? false
        bendRange = Int32(state["bend"] as? Int ?? 48)
        _ = loadScale(name: state["scaleName"] as? String ?? "", text: state["scale"] as? String ?? "")

        var saved = state["layers"] as? [[String: Any]] ?? []
        if saved.isEmpty, let data = state["sfzBookmark"] as? Data, let path = state["sfzPath"] as? String {
            saved = [["bookmark": data, "path": path]]     // projects saved by the first version
        }
        for i in 0..<Self.layerCount {
            let d = i < saved.count ? saved[i] : [:]
            setMix(SfzauMix(lo: Int32(d["lo"] as? Int ?? 0), hi: Int32(d["hi"] as? Int ?? 127),
                            transpose: Int32(d["transpose"] as? Int ?? 0), bus: Int32(d["bus"] as? Int ?? 0),
                            gainDb: (d["gain"] as? NSNumber)?.floatValue ?? 0,
                            pan: (d["pan"] as? NSNumber)?.floatValue ?? 0), layer: Int32(i))
            guard let data = d["bookmark"] as? Data, let path = d["path"] as? String else {
                if layers[i] != nil { remove(layer: i) }
                continue
            }
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) {
                load(root: url, path: path, layer: i, keepControls: true)  // also refreshes a stale bookmark
            } else {
                layers[i] = LayerFile(bookmark: data, root: nil, path: path) // keep it so a re-save doesn't lose it
                if i == 0 { status = "Folder unavailable: reconnect the drive or pick it again" }
                loader.async { [weak self] in self?.clearLayer(Int32(i)) }
            }
        }
        revision += 1
    }

    /// Hosts may save and restore from any thread.
    private func onMain<T>(_ work: () -> T) -> T {
        Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
    }

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            // The stock parameter blob would pin all 128 controllers, so ours replaces it.
            state.removeValue(forKey: "data")
            state.merge(onMain { snapshot() }) { _, ours in ours }
            return state
        }
        set {
            var base = newValue
            base?.removeValue(forKey: "data")
            super.fullState = base
            if let state = newValue { onMain { restore(state) } }
        }
    }

    override var fullStateForDocument: [String: Any]? {
        get { fullState }
        set { fullState = newValue }
    }

    // MARK: Setlist

    func saveToSetlist(_ name: String) {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: snapshot(), format: .binary, options: 0)
        else { return }
        Setlist.entries.append(SetlistEntry(name: name.isEmpty ? status : name, state: data))
        setlistIndex = Setlist.entries.count - 1
        revision += 1
    }

    /// Also reached by MIDI program change.
    func recall(_ index: Int) {
        let all = Setlist.entries
        guard all.indices.contains(index),
              let state = (try? PropertyListSerialization.propertyList(from: all[index].state, format: nil))
                as? [String: Any] else { return }
        setlistIndex = index
        restore(state)
    }
}
