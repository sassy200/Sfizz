import AudioToolbox
import SwiftUI

// Layout coordinates and colors follow sfizz-ui (layout/main.hpp, Themes/Default).
private extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
    static let frameBack = Color(hex: 0xd3d7cf)
    static let box = Color(hex: 0xbabdb6)
    static let dark = Color(hex: 0x2e3436)
    static let orange = Color(hex: 0xfd9800)
    static let track = Color(hex: 0x00aa11)
    static let knobLabel = Color(hex: 0x006b0b)
}

private extension View {
    /// Places a view at a rectangle of the original 775 x 515 canvas.
    func at(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ s: CGFloat) -> some View {
        frame(width: w * s, height: h * s).position(x: (x + w / 2) * s, y: (y + h / 2) * s)
    }
}

struct EditorView: View {
    @ObservedObject var model: Model
    var body: some View {
        if let unit = model.unit { Editor(model: model, u: unit) } else { ProgressView() }
    }
}

private enum Panel { case general, info, controls, settings }

private struct CCInfo {
    var labels: [Int: String] = [:]
    var values: [Int: Double] = [:]
}

private struct Editor: View {
    let model: Model
    let u: SfizzAudioUnit
    @State private var panel = Panel.general
    @State private var browsing = false
    @State private var volume = 100.0 / 127
    @State private var pan = 0.5
    @State private var info = CCInfo()
    @State private var shown = ""
    @State private var art: UIImage?
    @AppStorage("home3D") private var home3D = true
    @State private var octave = 4
    @State private var sustain = false
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            let s = max(0.1, min(geo.size.width / 775, geo.size.height / 515))
            ZStack {
                Color.frameBack.at(0, 0, 775, 515, s)
                Image(uiImage: UIImage(named: "background") ?? UIImage())
                    .resizable().at(0, 110, 775, 335, s)
                Color.dark.at(0, 0, 775, 110, s)
                header(s)
                page(s)
                keys(s)
            }
            .frame(width: 775 * s, height: 515 * s)
            .font(.system(size: 14 * s))
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .environment(\.colorScheme, .light)
        .sheet(isPresented: $browsing) {
            VStack {
                Button("Done") { browsing = false }.padding(.top)
                InstrumentBar()
                ContentView(model: model)
            }
        }
        .onAppear { refresh() }
        .onChange(of: browsing) { if !$0 { refresh() } }
        .onReceive(timer) { _ in if u.status != shown { refresh() } }
        .onChange(of: sustain) { u.playMIDI(0xB0, data1: 64, data2: $0 ? 127 : 0) }
        .onDisappear { sustain = false }
    }

    @ViewBuilder private func header(_ s: CGFloat) -> some View {
        ForEach([CGRect(x: 5, y: 4, width: 175, height: 101), CGRect(x: 185, y: 5, width: 365, height: 100),
                 CGRect(x: 555, y: 5, width: 215, height: 100)], id: \.minX) { r in
            RoundedRectangle(cornerRadius: 10 * s).stroke(Color.gray.opacity(0.6))
                .at(r.minX, r.minY, r.width, r.height, s)
        }
        Image(uiImage: UIImage(named: "logo_orange") ?? UIImage())
            .resizable().scaledToFit().at(32, 9, 120, 60, s)
        tab("house.fill", .general, 16, s)
        tab("info.circle", .info, 56, s)
        tab("slider.horizontal.3", .controls, 97, s)
        tab("gearshape.fill", .settings, 137, s)

        Button { browsing = true } label: {
            Text(u.status).font(.system(size: 20 * s)).lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }.foregroundColor(.white).at(195, 10, 270, 30, s)
        icon("chevron.left", 465, s) { step(-1) }
        icon("chevron.right", 490, s) { step(1) }
        icon("folder", 515, s) { browsing = true }
        Color.gray.at(195, 41, 345, 1, s)
        Color.gray.at(195, 76, 345, 1, s)
        TimelineView(.periodic(from: .now, by: 0.3)) { _ in
            Text(u.isLoading ? "Loading \(Int(u.loadProgress * 100))%"
                 : "Voices: \(u.activeVoices)    Memory: \(Int(u.footprintMB)) MB")
                .foregroundColor(u.footprintMB > 240 ? .orange : .white)
        }.at(195, 78, 230, 25, s)
        Menu("Max: \(u.maxVoices)") {
            ForEach([32, 40, 48, 56, 64] as [Int32], id: \.self) { v in
                Button("\(v)") { DispatchQueue.global().async { u.maxVoices = v } }
            }
        }.foregroundColor(.orange).at(430, 78, 110, 25, s)
        Button(sustain ? "Sustain on" : "Sustain") { sustain.toggle() }
            .foregroundColor(sustain ? .orange : .white).at(195, 45, 120, 28, s)
        Button("Panic") { sustain = false; u.playMIDI(0xB0, data1: 64, data2: 0); u.panic() }
            .foregroundColor(.red).at(460, 45, 80, 28, s)

        Knob(title: "Volume", value: $volume, s: s, light: false) { send(7, $0) }.at(560, 10, 70, 90, s)
        Knob(title: "Pan", value: $pan, s: s, light: false) { send(10, $0) }.at(635, 10, 70, 90, s)
    }

    private func tab(_ name: String, _ p: Panel, _ x: CGFloat, _ s: CGFloat) -> some View {
        Button { panel = p; if p == .controls || p == .info { refresh() } } label: {
            Image(systemName: name).font(.system(size: 24 * s))
                .foregroundColor(panel == p ? .orange : Color(hex: 0xb2b2b2))
        }.at(x, 69, 32, 32, s)
    }

    private func icon(_ name: String, _ x: CGFloat, _ s: CGFloat, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name) }.foregroundColor(.white).at(x, 10, 25, 30, s)
    }

    @ViewBuilder private func page(_ s: CGFloat) -> some View {
        switch panel {
        case .general:
            if home3D {
                SphereView(unit: u, active: !browsing).at(0, 110, 775, 335, s)
            } else if let picture = art {
                Color.frameBack.at(0, 110, 775, 335, s)
                Image(uiImage: picture).resizable().scaledToFit().at(0, 110, 775, 335, s)
            }
            Button { home3D.toggle() } label: {
                Text(home3D ? "Show artwork" : "Show 3D").font(.system(size: 12 * s))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.dark.opacity(0.85)).cornerRadius(6 * s)
            }.foregroundColor(.white).at(660, 118, 105, 28, s)
        case .info:
            Color.frameBack.at(0, 110, 775, 335, s)
            VStack(alignment: .leading, spacing: 8 * s) {
                Text(u.status)
                Text("Samples: \(u.sampleCount)")
                Text("Labelled controls: \(info.labels.count)")
                Text("Artwork and layout from sfizz-ui (BSD-2-Clause)")
            }.foregroundColor(.black).at(20, 120, 735, 200, s)
        case .controls:
            Color.frameBack.at(0, 110, 775, 335, s)
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(80 * s)), count: 9), spacing: 8 * s) {
                    ForEach(info.labels.keys.sorted(), id: \.self) { n in
                        Knob(title: info.labels[n] ?? "CC \(n)",
                             value: Binding(get: { info.values[n] ?? 0 }, set: { info.values[n] = $0 }),
                             s: s, light: true) { send(UInt8(n), $0) }
                            .frame(width: 70 * s, height: 90 * s)
                    }
                }.padding(8 * s)
                if info.labels.isEmpty { Text("This instrument has no labelled controls").foregroundColor(.black) }
            }.at(0, 110, 775, 335, s)
        case .settings:
            Color.box.at(0, 110, 775, 335, s)
            ScrollView {
                VStack(alignment: .leading) {
                    Menu("Preload size: \(u.preloadSize)") {
                        ForEach([4096, 8192, 16384, 32768, 65536] as [UInt32], id: \.self) { v in
                            Button("\(v)") { DispatchQueue.global().async { u.preloadSize = v } }
                        }
                    }
                    ForEach(u.parameterTree?.allParameters ?? [], id: \.address) { ParamSlider(param: $0) }
                }.padding().foregroundColor(.black)
            }.at(0, 110, 775, 335, s)
        }
    }

    @ViewBuilder private func keys(_ s: CGFloat) -> some View {
        Button { octave = max(0, octave - 1) } label: { Image(systemName: "chevron.left") }
            .foregroundColor(.black).at(0, 445, 35, 70, s)
        PianoKeyboard(base: octave * 12) { status, note, velocity in
            u.playMIDI(status, data1: note, data2: velocity)
        }.at(35, 445, 705, 70, s)
        Button { octave = min(8, octave + 1) } label: { Image(systemName: "chevron.right") }
            .foregroundColor(.black).at(740, 445, 35, 70, s)
    }

    private func send(_ cc: UInt8, _ value: Double) {
        guard cc < 128 else { return }
        u.playMIDI(0xB0, data1: cc, data2: UInt8(value * 127))
    }

    private func current() -> (URL, Patch)? {
        var stale = false
        guard let patch = PatchStore().patches.first,
              let root = try? URL(resolvingBookmarkData: patch.bookmark, bookmarkDataIsStale: &stale)
        else { return nil }
        return (root, patch)
    }

    private func step(_ delta: Int) {
        guard let (root, patch) = current() else { browsing = true; return }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let all = (FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? [])
            .filter { $0.lowercased().hasSuffix(".sfz") }.sorted()
        guard let i = all.firstIndex(of: patch.path) else { return }
        let next = all[(i + delta + all.count) % all.count]
        u.load(root: root, path: next)
        PatchStore().use(root: root, path: next)
    }

    /// Reads the picture, control names and start values of the current instrument.
    private func refresh() {
        shown = u.status
        info = CCInfo()
        art = current().flatMap { Library.artwork($0.1.folder) }
        guard let (root, patch) = current(), patch.path == shown else { return }
        let wanted = shown
        DispatchQueue.global(qos: .utility).async {
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            let main = root.appendingPathComponent(patch.path)
            var found = CCInfo()
            parse(main, base: main.deletingLastPathComponent(), depth: 0, into: &found)
            DispatchQueue.main.async { if wanted == shown { info = found } }
        }
    }

    private func parse(_ file: URL, base: URL, depth: Int, into info: inout CCInfo) {
        guard depth < 4, let data = try? Data(contentsOf: file) else { return }
        for raw in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = String(raw).components(separatedBy: "//")[0]
            if let m = line.firstMatch(of: #/include\s+"([^"]+)"/#) {
                let path = String(m.1).replacingOccurrences(of: "\\", with: "/")
                parse(base.appendingPathComponent(path), base: base, depth: depth + 1, into: &info)
            }
            for m in line.matches(of: #/label_cc(\d+)=([^<]+?)(?=\s+\w+=|\s*<|\s*$)/#) {
                if let n = Int(m.1), n < 128 { info.labels[n] = String(m.2) }
            }
            for m in line.matches(of: #/set_(hd)?cc(\d+)=([0-9.]+)/#) {
                if let n = Int(m.2), let v = Double(m.3) {
                    info.values[n] = min(1, m.1 == nil ? v / 127 : v)
                }
            }
        }
    }
}

/// sfizz-style knob: drag up or down.
private struct Knob: View {
    let title: String
    @Binding var value: Double
    let s: CGFloat
    let light: Bool
    let changed: (Double) -> Void
    @State private var start: Double?

    var body: some View {
        VStack(spacing: 3 * s) {
            ZStack {
                arc(1).stroke(Color(hex: light ? 0x303030 : 0x606060), lineWidth: 5 * s)
                arc(value).stroke(Color.track, lineWidth: 5 * s)
                Rectangle().frame(width: 2 * s, height: 16 * s).offset(y: -12 * s)
                    .rotationEffect(.degrees(-135 + 270 * value))
                Text("\(Int(value * 127))").font(.system(size: 11 * s))
            }
            .foregroundColor(light ? .black : .white)
            .frame(width: 48 * s, height: 48 * s)
            Text(title).font(.system(size: 12 * s)).lineLimit(1).foregroundColor(.white)
                .frame(width: 68 * s, height: 20 * s).background(Color.knobLabel).cornerRadius(4 * s)
        }
        .contentShape(Rectangle())
        .highPriorityGesture(DragGesture(minimumDistance: 1)
            .onChanged { g in
                let from = start ?? value
                start = from
                value = min(1, max(0, from - Double(g.translation.height / (150 * s))))
                changed(value)
            }
            .onEnded { _ in start = nil })
    }

    private func arc(_ v: Double) -> some Shape {
        Circle().trim(from: 0, to: 0.75 * v).rotation(.degrees(135))
    }
}
