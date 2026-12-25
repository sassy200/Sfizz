import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers

struct Patch: Codable, Identifiable {
    var bookmark: Data
    var folder: String
    var path: String
    var favorite = false
    var id: String { folder + "/" + path }
}

final class PatchStore: ObservableObject {
    @Published var patches: [Patch] = [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(patches), forKey: "patches") }
    }
    init() {
        if let d = UserDefaults.standard.data(forKey: "patches"),
           let p = try? JSONDecoder().decode([Patch].self, from: d) { patches = p }
    }
    var sorted: [Patch] { patches.filter(\.favorite) + patches.filter { !$0.favorite } }

    func use(root: URL, path: String) {
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        guard let b = try? root.bookmarkData() else { return }
        var patch = Patch(bookmark: b, folder: root.lastPathComponent, path: path)
        patch.favorite = patches.first { $0.id == patch.id }?.favorite ?? false
        patches.removeAll { $0.id == patch.id }
        patches.insert(patch, at: 0)
    }
    func toggle(_ patch: Patch) {
        if let i = patches.firstIndex(where: { $0.id == patch.id }) { patches[i].favorite.toggle() }
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @ObservedObject private var library = Library.shared
    @StateObject private var store = PatchStore()
    @State private var preload: UInt32 = 16384
    @State private var voices: Int32 = 64
    @State private var showKeys = false
    @State private var octave = 4
    @State private var sustain = false
    @State private var search = ""
    @State private var mpe = false
    @State private var bend: Int32 = 48

    var body: some View {
        if let unit = model.unit {
            VStack(spacing: 8) {
                header(unit)
                List {
                    Section("Folder") {
                        Button("Open library folder…") { chooseFolder(unit) }
                        Button("Open .sfz file…") { library.pick([.data]) { openFile($0, unit) } }
                        Button("Import files (copy)…") { library.importCopies() }
                        Button("Import ZIP (keeps folders)…") { library.importZip() }
                        Button("Import folder (copy)…") { library.importFolder() }
                        Text("If Open does nothing, use Import: select the .sfz and its samples together.")
                            .font(.caption).foregroundColor(.secondary)
                        Button("Diagnostics") { library.diagnose() }
                        if !library.report.isEmpty {
                            Text(library.report).font(.caption2.monospaced()).textSelection(.enabled)
                        }
                        if !library.message.isEmpty { Text(library.message).font(.caption) }
                        if !unit.problems.isEmpty {
                            Text(unit.problems).font(.caption).foregroundColor(.orange).textSelection(.enabled)
                        }
                        if library.files.count > 5 { TextField("Search", text: $search) }
                        ForEach(library.files.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) },
                                id: \.self) { file in
                            Button(file) {
                                if let r = library.root { load(r, file, unit) }
                            }
                        }
                    }
                    Section("Recent and favorites") {
                        ForEach(store.sorted.filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search) }) { patch in
                            HStack {
                                Button { store.toggle(patch) } label: {
                                    Image(systemName: patch.favorite ? "star.fill" : "star")
                                }
                                Button(patch.id) { open(patch, unit) }
                            }.buttonStyle(.borderless)
                        }
                        .onDelete { rows in
                            let shown = store.sorted.filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search) }
                            let ids = rows.map { shown[$0].id }
                            store.patches.removeAll { ids.contains($0.id) }
                        }
                    }
                    Section("Controls") { controls(unit) }
                }
                keyboard(unit)
            }
            .padding(8)
            .background(Anchor())
        } else {
            ProgressView()
        }
    }

    private func header(_ u: SfizzAudioUnit) -> some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            let mb = u.footprintMB
            VStack {
                HStack {
                    Text(u.status).font(.headline).lineLimit(1)
                    Spacer()
                    Button("Panic") { sustain = false; u.playMIDI(0xB0, data1: 64, data2: 0); u.panic() }
                        .buttonStyle(.borderedProminent).tint(.red)
                }
                if u.isLoading {
                    ProgressView(value: u.loadProgress) {
                        Text("\(Int(u.loadProgress * 100))%").font(.caption.monospacedDigit())
                    }
                }
                Text("\(u.activeVoices) voices · \(u.sampleCount) samples · \(Int(mb)) MB\(mb > 240 ? " ⚠️ high memory" : "")")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(mb > 240 ? .orange : .secondary)
            }
        }
    }

    @ViewBuilder private func controls(_ u: SfizzAudioUnit) -> some View {
        ForEach((u.parameterTree?.allParameters ?? []).filter { $0.address < 100 }, id: \.address) { ParamSlider(param: $0) }
        Toggle("MPE", isOn: $mpe)
            .onAppear { mpe = u.mpe; bend = u.bendRange }
            .onChange(of: mpe) { u.mpe = $0 }
        if mpe {
            Stepper("Per-note bend: \(bend) semitones", value: $bend, in: 1...96)
                .onChange(of: bend) { u.bendRange = $0 }
        }
        Button("Load Scala tuning (.scl)…") {
            library.pick([.data]) { url in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let text = (try? String(contentsOf: url, encoding: .utf8))
                    ?? (try? String(contentsOf: url, encoding: .isoLatin1)) ?? ""
                let ok = !text.isEmpty && u.loadScale(name: url.lastPathComponent, text: text)
                library.message = ok ? "Tuning: \(url.lastPathComponent)" : "That tuning could not be read"
            }
        }
        Button("Equal temperament") { _ = u.loadScale(name: "", text: ""); library.message = "Equal temperament" }
        Picker("Preload frames", selection: $preload) {
            ForEach([4096, 8192, 16384, 32768, 65536] as [UInt32], id: \.self) { Text("\($0)").tag($0) }
        }
        .onAppear { preload = u.preloadSize; voices = u.maxVoices }
        .onChange(of: preload) { v in
            if v != u.preloadSize { DispatchQueue.global().async { u.preloadSize = v } }
        }
        Stepper("Max polyphony: \(voices)", value: $voices, in: 16...256, step: 16)
            .onChange(of: voices) { v in
                if v != u.maxVoices { DispatchQueue.global().async { u.maxVoices = v } }
            }
    }

    private func keyboard(_ u: SfizzAudioUnit) -> some View {
        VStack {
            HStack {
                Button(showKeys ? "Hide keys" : "Show keys") { showKeys.toggle() }
                Spacer()
                if showKeys {
                    Stepper("C\(octave - 1)", value: $octave, in: 0...8).fixedSize()
                    Toggle("Sustain", isOn: $sustain).toggleStyle(.button)
                }
            }
            if showKeys {
                PianoKeyboard(base: octave * 12, noteDown: { u.noteDown(Int32($0)) }) { status, note, velocity in
                    u.playMIDI(status, data1: note, data2: velocity)
                }
                .frame(height: 140)
            }
        }
        .onChange(of: sustain) { u.playMIDI(0xB0, data1: 64, data2: $0 ? 127 : 0) }
        .onChange(of: showKeys) { if !$0 { sustain = false } }
    }

    private func load(_ root: URL, _ path: String, _ unit: SfizzAudioUnit) {
        unit.load(root: root, path: path, layer: unit.targetLayer)
        store.use(root: root, path: path)
    }

    private func chooseFolder(_ unit: SfizzAudioUnit) {
        library.pick([.folder]) { url in
            library.scan(url)
            if let file = library.pending, let path = relative(file, to: url) { load(url, path, unit) }
            library.pending = nil
        }
    }

    private func open(_ patch: Patch, _ unit: SfizzAudioUnit) {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: patch.bookmark, bookmarkDataIsStale: &stale) else {
            library.message = "Folder unavailable: open it again"
            return
        }
        load(url, patch.path, unit)
    }

    /// Loads straight away if the file sits in a folder we already have access to.
    private func openFile(_ file: URL, _ unit: SfizzAudioUnit) {
        guard file.pathExtension.lowercased() == "sfz" else {
            library.message = "That is not an .sfz file"
            return
        }
        let known = [library.root].compactMap { $0 } + store.patches.compactMap {
            var stale = false
            return try? URL(resolvingBookmarkData: $0.bookmark, bookmarkDataIsStale: &stale)
        }
        for folder in known {
            if let path = relative(file, to: folder) {
                load(folder, path, unit)
                return
            }
        }
        library.pending = file
        library.message = "Now tap Open library folder and choose the folder holding this file and its samples"
    }

    private func relative(_ file: URL, to folder: URL) -> String? {
        let base = folder.resolvingSymlinksInPath().path + "/"
        let full = file.resolvingSymlinksInPath().path
        return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : nil
    }
}

/// Gives the library a view controller to present from.
private struct Anchor: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }
    func updateUIViewController(_ host: UIViewController, context: Context) {
        Library.shared.anchor = host
    }
}

struct ParamSlider: View {
    let param: AUParameter
    @State private var value: Float = 0
    @State private var editing = false
    private let timer = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading) {
            Text("\(param.displayName): \(value, specifier: "%.2f")").font(.caption)
            Slider(value: Binding(get: { value }, set: { value = $0; param.value = $0 }),
                   in: param.minValue...param.maxValue) { editing = $0 }
        }
        .onAppear { value = param.value }
        .onReceive(timer) { _ in if !editing { value = param.value } }   // follows host automation
    }
}

struct PianoKeyboard: UIViewRepresentable {
    let base: Int
    let noteDown: (Int) -> Bool
    let send: (UInt8, UInt8, UInt8) -> Void

    func makeUIView(context: Context) -> PianoView { PianoView() }
    func updateUIView(_ view: PianoView, context: Context) {
        view.send = send
        view.noteDown = noteDown
        view.base = base
    }
    static func dismantleUIView(_ view: PianoView, coordinator: ()) { view.releaseAll() }
}

/// Two octaves driven by raw UIKit touches, so quick taps and chords are not lost
/// to gesture recognition inside a host. Touch lower on a key to play louder.
final class PianoView: UIView {
    var send: (UInt8, UInt8, UInt8) -> Void = { _, _, _ in }
    var noteDown: (Int) -> Bool = { _ in false }
    var base = 48 { didSet { if base != oldValue { setNeedsDisplay() } } }
    private var held: [UITouch: Int] = [:]
    private var lit: Set<Int> = []
    private var timer: Timer?
    private let whites = [0, 2, 4, 5, 7, 9, 11, 12, 14, 16, 17, 19, 21, 23]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        contentMode = .redraw
        backgroundColor = .clear
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // Keeps scroll and swipe recognizers above the keyboard from taking the touch.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool { false }

    private func keys() -> [(note: Int, black: Bool, rect: CGRect)] {
        let w = bounds.width / CGFloat(whites.count)
        var result: [(note: Int, black: Bool, rect: CGRect)] = []
        for (i, semitone) in whites.enumerated() {
            result.append((base + semitone, false,
                           CGRect(x: CGFloat(i) * w, y: 0, width: w, height: bounds.height)))
        }
        for (i, semitone) in whites.enumerated() where [0, 2, 5, 7, 9].contains(semitone % 12) {
            result.append((base + semitone + 1, true,
                           CGRect(x: w * (CGFloat(i) + 0.675), y: 0, width: w * 0.65, height: bounds.height * 0.6)))
        }
        return result
    }

    private func hit(_ point: CGPoint) -> (note: Int, velocity: UInt8)? {
        let p = CGPoint(x: min(max(point.x, 0), bounds.width - 0.5),
                        y: min(max(point.y, 0), bounds.height - 0.5))
        // Black keys come last in the list and lie on top
        guard let key = keys().reversed().first(where: { $0.rect.contains(p) }),
              (0...127).contains(key.note) else { return nil }
        let depth = p.y / key.rect.height
        return (key.note, UInt8(max(1, min(127, 40 + depth * 87))))
    }

    private func update(_ touch: UITouch) {
        let next = hit(touch.location(in: self))
        if held[touch] == next?.note { return }
        lift(touch)
        guard let key = next else { return }
        if !held.values.contains(key.note) { send(0x90, UInt8(key.note), key.velocity) }
        held[touch] = key.note
        setNeedsDisplay()
    }

    private func lift(_ touch: UITouch) {
        guard let note = held.removeValue(forKey: touch) else { return }
        if !held.values.contains(note) { send(0x80, UInt8(note), 0) }
        setNeedsDisplay()
    }

    func releaseAll() { for touch in Array(held.keys) { lift(touch) } }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(update) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(update) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(lift) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(lift) }
    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        timer?.invalidate()
        timer = nil
        if newWindow == nil { releaseAll(); return }
        // Poll notes held by the host or a MIDI controller.
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func poll() {
        let now = Set((0..<128).filter(noteDown))
        if now != lit { lit = now; setNeedsDisplay() }
    }

    override func draw(_ rect: CGRect) {
        let down = lit.union(held.values)
        for key in keys() {
            (down.contains(key.note) ? tintColor! : (key.black ? UIColor.black : UIColor.white)).setFill()
            UIRectFill(key.rect)
            UIColor.gray.setStroke()
            UIBezierPath(rect: key.rect).stroke()
        }
    }
}
