import SwiftUI

/// Layers, splits and the mixer.
struct LayersView: View {
    let u: SfizzAudioUnit
    let browse: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var tick = 0

    var body: some View {
        _ = tick   // redraw after a change
        return NavigationStack {
            List {
                ForEach(0..<SfizzAudioUnit.layerCount, id: \.self) { i in
                    Section("Layer \(i + 1)") {
                        HStack {
                            Button(u.layers[i]?.path ?? "Choose instrument…") { browse(i) }
                            Spacer()
                            if u.layers[i] != nil {
                                Button("Remove", role: .destructive) { u.remove(layer: i); tick += 1 }
                            }
                        }.buttonStyle(.borderless)
                        if u.layers[i] != nil { mixer(i) }
                    }
                }
            }
            .navigationTitle("Layers and splits")
            .toolbar { Button("Done") { dismiss() } }
        }
    }

    @ViewBuilder private func mixer(_ i: Int) -> some View {
        Stepper("Lowest key: \(Self.name(get(i).lo))", value: field(i, \.lo), in: 0...127)
        Stepper("Highest key: \(Self.name(get(i).hi))", value: field(i, \.hi), in: 0...127)
        Stepper("Transpose: \(get(i).transpose)", value: field(i, \.transpose), in: -48...48)
        Stepper("Output: \(get(i).bus + 1)", value: field(i, \.bus), in: 0...3)
        HStack {
            Text("Level \(Int(get(i).gainDb)) dB").frame(width: 110, alignment: .leading)
            Slider(value: field(i, \.gainDb), in: -40...12)
        }
        HStack {
            Text("Pan").frame(width: 110, alignment: .leading)
            Slider(value: field(i, \.pan), in: -1...1)
        }
    }

    private func get(_ i: Int) -> SfzauMix { u.mix(forLayer: Int32(i)) }

    private func field<T>(_ i: Int, _ key: WritableKeyPath<SfzauMix, T>) -> Binding<T> {
        Binding(get: { _ = tick; return get(i)[keyPath: key] },
                set: { var m = get(i); m[keyPath: key] = $0; u.setMix(m, layer: Int32(i)); tick += 1 })
    }

    private static func name(_ note: Int32) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        return "\(names[Int(note) % 12])\(note / 12 - 1)"
    }
}

/// Save the whole sound and recall it, by touch or MIDI program change.
struct SetlistView: View {
    let u: SfizzAudioUnit
    @Environment(\.dismiss) private var dismiss
    @State private var entries = Setlist.entries
    @State private var name = ""

    var body: some View {
        NavigationStack {
            List {
                HStack {
                    TextField("Name", text: $name)
                    Button("Save current") {
                        u.saveToSetlist(name)
                        name = ""
                        entries = Setlist.entries
                    }.buttonStyle(.borderless)
                }
                ForEach(Array(entries.enumerated()), id: \.element.id) { i, entry in
                    Button("\(i + 1). \(entry.name)") { u.recall(i); dismiss() }
                }
                .onDelete { entries.remove(atOffsets: $0); Setlist.entries = entries }
                .onMove { entries.move(fromOffsets: $0, toOffset: $1); Setlist.entries = entries }
            }
            .navigationTitle("Setlist")
            .toolbar {
                EditButton()
                Button("Done") { dismiss() }
            }
        }
    }
}
