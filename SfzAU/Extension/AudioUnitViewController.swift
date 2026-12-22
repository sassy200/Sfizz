import CoreAudioKit
import SwiftUI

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
        preferredContentSize = CGSize(width: 700, height: 560)
        let host = UIHostingController(rootView: ContentView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}
