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
    @StateObject private var store = PatchStore()
    @State private var picking = false
    @State private var pickingFile = false     // false: the picker chooses a folder
    @State private var pending: URL?           // chosen .sfz still waiting for folder access
    @State private var needFolder = false
    @State private var root: URL?
    @State private var files: [String] = []
    @State private var preload: UInt32 = 16384
    @State private var voices: Int32 = 64
    @State private var showKeys = false
    @State private var octave = 4
    @State private var sustain = false

    var body: some View {
        if let unit = model.unit {
            VStack(spacing: 8) {
                header(unit)
                List {
                    Section("Controls") { controls(unit) }
                    Section("Recent and favorites") {
                        ForEach(store.sorted) { patch in
                            HStack {
                                Button { store.toggle(patch) } label: {
                                    Image(systemName: patch.favorite ? "star.fill" : "star")
                                }
                                Button(patch.id) { open(patch, unit) }
                            }.buttonStyle(.borderless)
                        }
                        .onDelete { rows in
                            let ids = rows.map { store.sorted[$0].id }
                            store.patches.removeAll { ids.contains($0.id) }
                        }
                    }
                    Section("Folder") {
                        Button("Open .sfz file…") { pickingFile = true; picking = true }
                        Button("Open library folder…") { pickingFile = false; pending = nil; picking = true }
                        ForEach(files, id: \.self) { file in
                            Button(file) {
                                guard let r = root else { return }
                                unit.load(root: r, path: file)
                                store.use(root: r, path: file)
                            }
                        }
                    }
                }
                keyboard(unit)
            }
            .padding(8)
            .background(DocumentPicker(isPresented: $picking,
                                       types: pickingFile ? [.data] : [.folder]) { url in
                if pickingFile {
                    openFile(url, unit)
                } else {
                    scan(url)
                    if let file = pending, let path = relative(file, to: url) {
                        unit.load(root: url, path: path)
                        store.use(root: url, path: path)
                    }
                    pending = nil
                }
            })
            .alert("Allow access to the samples", isPresented: $needFolder) {
                Button("Choose folder") { pickingFile = false; picking = true }
                Button("Cancel", role: .cancel) { pending = nil }
            } message: {
                Text("iOS only gave access to the .sfz file. Choose the folder that holds it and its samples. You only need to do this once per library.")
            }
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
                    Button("Panic") { sustain = false; send(u, 0xB0, 64, 0); u.panic() }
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
        ForEach(u.parameterTree?.allParameters ?? [], id: \.address) { ParamSlider(param: $0) }
        Picker("Preload frames", selection: $preload) {
            ForEach([4096, 8192, 16384, 32768, 65536] as [UInt32], id: \.self) { Text("\($0)").tag($0) }
        }
        .onAppear { preload = u.preloadSize; voices = u.maxVoices }
        .onChange(of: preload) { v in
            if v != u.preloadSize { DispatchQueue.global().async { u.preloadSize = v } }
        }
        Stepper("Max polyphony: \(voices)", value: $voices, in: 32...64, step: 8)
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
                PianoKeyboard(base: octave * 12) { status, note, velocity in
                    send(u, status, note, velocity)
                }
                .frame(height: 140)
            }
        }
        .onChange(of: sustain) { send(u, 0xB0, 64, $0 ? 127 : 0) }
        .onChange(of: showKeys) { if !$0 { sustain = false } }
    }

    private func send(_ u: SfizzAudioUnit, _ status: UInt8, _ a: UInt8, _ b: UInt8) {
        u.playMIDI(status, data1: a, data2: b)
    }

    private func open(_ patch: Patch, _ unit: SfizzAudioUnit) {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: patch.bookmark, bookmarkDataIsStale: &stale) else {
            pickingFile = false; pending = nil
            picking = true   // drive missing or permission lost
            return
        }
        unit.load(root: url, path: patch.path)
        store.use(root: url, path: patch.path)
    }

    /// Loads straight away if the file sits in a folder we already have access to.
    private func openFile(_ file: URL, _ unit: SfizzAudioUnit) {
        guard file.pathExtension.lowercased() == "sfz" else { return }
        let known = [root].compactMap { $0 } + store.patches.compactMap {
            var stale = false
            return try? URL(resolvingBookmarkData: $0.bookmark, bookmarkDataIsStale: &stale)
        }
        for folder in known {
            if let path = relative(file, to: folder) {
                unit.load(root: folder, path: path)
                store.use(root: folder, path: path)
                return
            }
        }
        pending = file
        needFolder = true
    }

    private func relative(_ file: URL, to folder: URL) -> String? {
        let base = folder.resolvingSymlinksInPath().path + "/"
        let full = file.resolvingSymlinksInPath().path
        return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : nil
    }

    private func scan(_ url: URL) {
        root?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        root = url
        let all = FileManager.default.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
        files = all.filter { $0.lowercased().hasSuffix(".sfz") }.sorted()
    }
}

/// Presents the UIKit document picker from a view controller inside the plugin's own view.
private struct DocumentPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let types: [UTType]
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        context.coordinator.parent = self
        guard isPresented, host.presentedViewController == nil else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types)
        picker.delegate = context.coordinator
        DispatchQueue.main.async {
            if host.presentedViewController == nil { host.present(picker, animated: true) }
        }
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.isPresented = false
            guard let url = urls.first else { return }
            let pick = parent.onPick
            // Wait for the picker to close so a follow-up alert can appear.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { pick(url) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.isPresented = false
        }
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
    let send: (UInt8, UInt8, UInt8) -> Void

    func makeUIView(context: Context) -> PianoView { PianoView() }
    func updateUIView(_ view: PianoView, context: Context) {
        view.send = send
        view.base = base
    }
    static func dismantleUIView(_ view: PianoView, coordinator: ()) { view.releaseAll() }
}

/// Two octaves driven by raw UIKit touches, so quick taps and chords are not lost
/// to gesture recognition inside a host. Touch lower on a key to play louder.
final class PianoView: UIView {
    var send: (UInt8, UInt8, UInt8) -> Void = { _, _, _ in }
    var base = 48 { didSet { if base != oldValue { setNeedsDisplay() } } }
    private var held: [UITouch: Int] = [:]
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
        if newWindow == nil { releaseAll() }
    }

    override func draw(_ rect: CGRect) {
        let down = Set(held.values)
        for key in keys() {
            (down.contains(key.note) ? tintColor! : (key.black ? UIColor.black : UIColor.white)).setFill()
            UIRectFill(key.rect)
            UIColor.gray.setStroke()
            UIBezierPath(rect: key.rect).stroke()
        }
    }
}
