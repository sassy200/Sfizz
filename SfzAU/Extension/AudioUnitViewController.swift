import CoreAudioKit
import SwiftUI
import UniformTypeIdentifiers

final class Model: ObservableObject {
    @Published var unit: SfizzAudioUnit?
}

public final class AudioUnitViewController: AUViewController, AUAudioUnitFactory {
    private let model = Model()

    public func createAudioUnit(with desc: AudioComponentDescription) throws -> AUAudioUnit {
        let unit = try SfizzAudioUnit(componentDescription: desc, options: [])
        DispatchQueue.main.async { self.model.unit = unit }
        return unit
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ContentView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @State private var picking = false
    @State private var root: URL?
    @State private var files: [String] = []

    var body: some View {
        VStack {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                if let u = model.unit {
                    let mb = u.footprintMB
                    Text(u.status).font(.headline)
                    Text("\(u.activeVoices) voices · \(u.sampleCount) samples · \(Int(mb)) MB")
                        .foregroundColor(mb > 240 ? .orange : .secondary)
                }
            }
            HStack {
                Button("Open Library Folder") { picking = true }
                Button("Panic") { model.unit?.panic() }
            }.buttonStyle(.bordered)
            List(files, id: \.self) { file in
                Button(file) { if let r = root { model.unit?.load(root: r, path: file) } }
            }
        }
        .padding()
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { scan(url) }
        }
    }

    private func scan(_ url: URL) {
        root?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        root = url
        let all = FileManager.default.enumerator(atPath: url.path)?.compactMap { $0 as? String } ?? []
        files = all.filter { $0.lowercased().hasSuffix(".sfz") }.sorted()
    }
}
