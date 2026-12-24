import MetalKit
import SwiftUI

/// The 3D home visual. It ignores touches and only draws while it is on screen.
struct SphereView: UIViewRepresentable {
    let unit: SfizzAudioUnit
    let active: Bool

    func makeCoordinator() -> SphereRenderer { SphereRenderer(unit: unit) }

    func makeUIView(context: Context) -> MTKView {
        let view = SphereMTKView(frame: .zero, device: context.coordinator.device)
        view.isUserInteractionEnabled = false
        view.clearColor = MTLClearColor(red: 0.012, green: 0.016, blue: 0.04, alpha: 1)
        view.preferredFramesPerSecond = 60
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        (view as? SphereMTKView)?.wanted = active
    }
}

final class SphereMTKView: MTKView {
    var wanted = true { didSet { refresh() } }
    private var background = false
    private var observers: [NSObjectProtocol] = []

    override init(frame: CGRect, device: MTLDevice?) {
        super.init(frame: frame, device: device)
        let center = NotificationCenter.default
        for (name, hidden) in [(Notification.Name.NSExtensionHostDidEnterBackground, true),
                               (Notification.Name.NSExtensionHostWillEnterForeground, false)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.background = hidden
                self?.refresh()
            })
        }
    }
    required init(coder: NSCoder) { fatalError("not used") }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { contentScaleFactor = min(window?.screen.scale ?? 2, 1.5) }   // saves memory
        refresh()
    }
    private func refresh() { isPaused = !wanted || background || window == nil }
}

/// Must match Uniforms in Sphere.metal
private struct SphereUniforms {
    var frame = SIMD4<Float>()
    var band = SIMD4<Float>()
    var hue = SIMD4<Float>(0.55, 0.72, 0.9, 1)
    var lobe = SIMD4<Float>(3, 3, 0, 0)
}

final class SphereRenderer: NSObject, MTKViewDelegate {
    let device = MTLCreateSystemDefaultDevice()
    private let unit: SfizzAudioUnit
    private var queue: MTLCommandQueue?
    private var rings: MTLRenderPipelineState?
    private var sparks: MTLRenderPipelineState?
    private var uniforms = SphereUniforms()
    private var bursts = [SIMD4<Float>](repeating: SIMD4(100, 0, 0, 0), count: 6)
    private var nextBurst = 0
    private var target = SIMD3<Float>(0.55, 0.72, 0.9)
    private var last = CACurrentMediaTime()

    init(unit: SfizzAudioUnit) {
        self.unit = unit
        super.init()
        queue = device?.makeCommandQueue()
        rings = pipeline("ringVertex")
        sparks = pipeline("sparkVertex")
    }

    private func pipeline(_ vertex: String) -> MTLRenderPipelineState? {
        guard let device = device,
              let library = try? device.makeDefaultLibrary(bundle: Bundle(for: SphereRenderer.self))
        else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: "lineFragment")
        let color = d.colorAttachments[0]!
        color.pixelFormat = .bgra8Unorm
        color.isBlendingEnabled = true                 // additive glow
        color.sourceRGBBlendFactor = .sourceAlpha
        color.destinationRGBBlendFactor = .one
        return try? device.makeRenderPipelineState(descriptor: d)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    private func update(size: CGSize, points: CGSize) {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.05, max(0, now - last)))
        last = now
        let still = UIAccessibility.isReduceMotionEnabled

        // Fast attack, slow release
        func follow(_ old: Float, _ rms: Float, _ gain: Float) -> Float {
            let new = min(1, (max(0, rms) * gain).squareRoot())
            return old + (new - old) * (1 - exp(-dt * (new > old ? 25 : 3)))
        }
        uniforms.band.x = follow(uniforms.band.x, unit.bandLow, 5)
        uniforms.band.y = follow(uniforms.band.y, unit.bandMid, 7)
        uniforms.band.z = follow(uniforms.band.z, unit.bandHigh, 14)
        uniforms.band.w = max(uniforms.band.x, uniforms.band.y, uniforms.band.z)

        for i in bursts.indices { bursts[i].x += dt }
        let mask = unit.takeStruckNotes()
        if mask != 0 {
            let notes = (0..<12).filter { mask & (1 << $0) != 0 }
            let hues = notes.map { Float($0 * 7 % 12) / 12 }   // neighbours in fifths get close colors
            target = SIMD3(hues[0], hues[1 % hues.count], hues[2 % hues.count])
            if hues.count == 1 { target.y += 0.09; target.z -= 0.09 }
            let newest = (nextBurst + bursts.count - 1) % bursts.count
            // Strummed or rolled chords share one burst
            if bursts[newest].x > 0.09 && !still {
                bursts[nextBurst] = SIMD4(0, target.x, target.y, target.z)
                nextBurst = (nextBurst + 1) % bursts.count
            }
            let lobes = Float(2 + notes[0] % 4)
            if uniforms.hue.w >= 1 && lobes != uniforms.lobe.y {
                uniforms.lobe = SIMD4(uniforms.lobe.y, lobes, 0, 0)
                uniforms.hue.w = 0
            }
        }
        uniforms.hue.w = min(1, uniforms.hue.w + dt * 2.5)
        for i in 0..<3 {   // glide the short way round the color wheel
            var d = target[i] - uniforms.hue[i]
            d -= d.rounded()
            uniforms.hue[i] += d * (1 - exp(-dt * 8))
        }

        if !still {
            uniforms.frame.x += dt * (0.6 + uniforms.band.w)
            uniforms.frame.y += dt * (0.22 + 0.5 * uniforms.band.x)
        }
        uniforms.frame.z = Float(size.width / max(1, size.height))
        uniforms.frame.w = 2 / Float(max(1, points.height))
    }

    func draw(in view: MTKView) {
        // Leave the CPU and GPU to loading and to a hot iPad
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let rate = hot || unit.isLoading || ProcessInfo.processInfo.isLowPowerModeEnabled ? 30 : 60
        if view.preferredFramesPerSecond != rate { view.preferredFramesPerSecond = rate }

        update(size: view.drawableSize, points: view.bounds.size)
        guard let rings = rings, let sparks = sparks,
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let buffer = queue?.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let length = MemoryLayout<SphereUniforms>.stride
        encoder.setRenderPipelineState(rings)
        encoder.setVertexBytes(&uniforms, length: length, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 33 * 96)
        encoder.setRenderPipelineState(sparks)
        encoder.setVertexBytes(bursts, length: MemoryLayout<SIMD4<Float>>.stride * bursts.count, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 180 * bursts.count)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }
}
