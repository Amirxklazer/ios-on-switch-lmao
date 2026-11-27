import CoreVideo
import Foundation
import HWTestCore
import HWTestGPU
import HWTestKit
import HWTestShared
import IOSurface
import Metal
import QuartzCore
import UIKit

struct GPUCompositorBreakdownTest: HWTest {
    let id = "gpu.compositor_breakdown"
    let name = "Compositor-shaped Metal workload: CPU encode, kernel queue, GPU and present breakdown"
    let subsystem = Subsystem.compositor
    var timeout: TimeInterval { 30 }

    static let warmupFrames = 10, measuredFrames = 120, surfaceCount = 16, tileSize = 256
    static let totalFrames = warmupFrames + measuredFrames

    func run(_ context: TestContext) async throws -> Outcome {
        let gpu = try GPU.make()
        let resources = try CompositorResources(gpu: gpu)
        let collector = BreakdownCollector()
        let done = Waiter<Bool>()

        let driver = await context.onStage(fullScreen: true) { stage -> CompositorDriver in
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            let screen = stage.window?.windowScene?.screen ?? scene?.screen
            let layer = CAMetalLayer()
            layer.device = gpu.device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = true
            layer.frame = screen?.bounds ?? stage.bounds
            layer.contentsScale = screen?.scale ?? stage.traitCollection.displayScale
            stage.layer.addSublayer(layer)
            return CompositorDriver(layer: layer, resources: resources, collector: collector, done: done)
        }

        await MainActor.run { driver.start() }
        _ = await done.wait(timeout: 20)
        let lastBuffer = await MainActor.run { driver.stop() }
        if let lastBuffer {
            let drained = Waiter<Bool>()
            lastBuffer.addCompletedHandler { _ in drained.resume(true) }
            _ = await drained.wait(timeout: 5)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        await context.clearStage()
        return Self.judge(collector.snapshot(), gpu: gpu, paths: collector.commandPaths)
    }

    static func judge(_ report: BreakdownSnapshot, gpu: GPU, paths: CommandPaths) -> Outcome {
        let presentTimes = report.presentedTimes.filter { $0 > 0 }.sorted()
        let presentIntervals = zip(presentTimes.dropFirst(), presentTimes).map { ($0 - $1) * 1000 }
        let presentP99 = Stats.percentile(presentIntervals, 0.99)
        let presentMax = presentIntervals.max() ?? 0
        let fps1Pct = Stats.onePercentLowFPS(intervalsMs: presentIntervals)
        let populated = report.gpuMs.count >= max(1, report.frames / 2)

        var metrics = Metrics()
        metrics.set("frames", report.frames)
        metrics.set("nil_drawables", report.nilDrawables)
        metrics.set("failed", report.failed)
        metrics.set("timestamps_populated", populated)
        metrics.set("gpu_clock", report.gpuClock)
        Self.recordDist(&metrics, prefix: "encode_", values: report.encodeMs)
        metrics.set("drawable_wait_p50_ms", Stats.percentile(report.drawableWaitMs, 0.5), digits: 2)
        metrics.set("drawable_wait_max_ms", report.drawableWaitMs.max() ?? 0, digits: 2)
        Self.recordDist(&metrics, prefix: "queue_", values: report.queueMs)
        Self.recordDist(&metrics, prefix: "gpu_", values: report.gpuMs)
        if !populated {
            metrics.set("wall_p50_ms", Stats.percentile(report.wallMs, 0.5), digits: 2)
            metrics.set("wall_p99_ms", Stats.percentile(report.wallMs, 0.99), digits: 2)
        }
        metrics.set("present_frames", presentTimes.count)
        Self.recordDist(&metrics, prefix: "present_", values: presentIntervals)
        metrics.set("fps_1pct", fps1Pct, digits: 1)
        return .judged(
            [
                ("zero command buffer errors (\(report.failed))", report.failed == 0),
                ("zero nil drawables (\(report.nilDrawables))", report.nilDrawables == 0),
                ("at least 100 of 120 frames presented (\(presentTimes.count))", presentTimes.count >= 100),
                ("present p99 < 50 ms (\(String(format: "%.1f", presentP99)) ms)", presentP99 < 50),
                ("present max < 150 ms (\(String(format: "%.1f", presentMax)) ms)", presentMax < 150),
                ("1%-low fps >= 20 (\(String(format: "%.1f", fps1Pct)))", fps1Pct >= 20),
            ], metrics, proof: gpu.proof
        ).onRawPath(paths, device: gpu.device)
    }

    static func recordDist(_ metrics: inout Metrics, prefix: String, values: [Double]) {
        metrics.set(prefix + "p50_ms", Stats.percentile(values, 0.5), digits: 2)
        metrics.set(prefix + "p99_ms", Stats.percentile(values, 0.99), digits: 2)
        metrics.set(prefix + "max_ms", values.max() ?? 0, digits: 2)
    }
}

private final class CompositorResources {
    let gpu: GPU
    let surfaces: [IOSurface]
    let tileTextures: [MTLTexture]
    let backdrop0, backdrop1, backdrop2: MTLTexture
    let opaqueTextured, alphaTextured, alphaSolid, backdropTextured, backdropBlend: MTLRenderPipelineState
    let depthWrite, depthReadOnly: MTLDepthStencilState
    var depthTexture: MTLTexture?

    init(gpu: GPU) throws {
        self.gpu = gpu
        (surfaces, tileTextures) = try Self.makeSurfaces(gpu: gpu, count: GPUCompositorBreakdownTest.surfaceCount)
        backdrop0 = try gpu.texture(.bgra8Unorm, 640, 360)
        backdrop1 = try gpu.texture(.bgra8Unorm, 320, 180)
        backdrop2 = try gpu.texture(.bgra8Unorm, 320, 180)
        backdropTextured = try gpu.render(vertex: "textured_vertex", fragment: "linear_fragment", format: .bgra8Unorm)
        backdropBlend = try gpu.render(vertex: "textured_vertex", fragment: "linear_fragment", format: .bgra8Unorm) {
            Self.enableBlend($0, constantAlpha: true)
        }
        opaqueTextured = try gpu.render(
            vertex: "textured_vertex", fragment: "linear_fragment", format: .bgra8Unorm, depth: .depth32Float
        )
        alphaTextured = try gpu.render(
            vertex: "textured_vertex", fragment: "linear_fragment", format: .bgra8Unorm, depth: .depth32Float
        ) { Self.enableBlend($0, constantAlpha: false) }
        alphaSolid = try gpu.render(
            vertex: "quad_vertex", fragment: "solid_fragment", format: .bgra8Unorm, depth: .depth32Float
        ) { Self.enableBlend($0, constantAlpha: false) }
        depthWrite = try Self.makeDepthState(gpu.device, compare: .less, write: true)
        depthReadOnly = try Self.makeDepthState(gpu.device, compare: .lessEqual, write: false)
    }

    func depth(width: Int, height: Int) -> MTLTexture? {
        if let existing = depthTexture, existing.width == width, existing.height == height { return existing }
        depthTexture = try? gpu.texture(.depth32Float, width, height, usage: [.renderTarget])
        return depthTexture
    }

    static func enableBlend(_ descriptor: MTLRenderPipelineDescriptor, constantAlpha: Bool) {
        let color = descriptor.colorAttachments[0]!
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = constantAlpha ? .blendAlpha : .sourceAlpha
        color.destinationRGBBlendFactor = constantAlpha ? .oneMinusBlendAlpha : .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    static func makeDepthState(
        _ device: MTLDevice, compare: MTLCompareFunction, write: Bool
    ) throws -> MTLDepthStencilState {
        let desc = MTLDepthStencilDescriptor()
        desc.depthCompareFunction = compare
        desc.isDepthWriteEnabled = write
        guard let state = device.makeDepthStencilState(descriptor: desc) else {
            throw TestFailure("makeDepthStencilState returned nil")
        }
        return state
    }

    static func makeSurfaces(gpu: GPU, count: Int) throws -> ([IOSurface], [MTLTexture]) {
        let size = GPUCompositorBreakdownTest.tileSize, rowBytes = size * 4
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        var surfaces: [IOSurface] = [], textures: [MTLTexture] = []
        for index in 0 ..< count {
            let props: [IOSurfacePropertyKey: Any] = [
                .width: size, .height: size, .bytesPerElement: 4, .bytesPerRow: rowBytes,
                .allocSize: rowBytes * size, .pixelFormat: kCVPixelFormatType_32BGRA,
            ]
            guard let surface = IOSurface(properties: props) else { throw TestFailure("IOSurface failed at \(index)") }
            Self.fillSurface(surface, size: size, index: index)
            guard let tex = gpu.device.makeTexture(
                descriptor: desc, iosurface: unsafeBitCast(surface, to: IOSurfaceRef.self), plane: 0
            ) else { throw TestFailure("makeTexture(iosurface:) failed at \(index)") }
            surfaces.append(surface)
            textures.append(tex)
        }
        return (surfaces, textures)
    }

    static func fillSurface(_ surface: IOSurface, size: Int, index: Int) {
        surface.lock(options: [], seed: nil)
        let alpha: UInt32 = index < 4 ? 0xFF : 0xD0
        for y in 0 ..< size {
            let row = surface.baseAddress + y * surface.bytesPerRow
            for x in 0 ..< size {
                let pixel = (alpha << 24) | (UInt32((x + index * 17) & 0xFF) << 16)
                    | (UInt32((y + index * 29) & 0xFF) << 8) | UInt32((x ^ y ^ (index * 41)) & 0xFF)
                row.storeBytes(of: pixel, toByteOffset: x * 4, as: UInt32.self)
            }
        }
        surface.unlock(options: [], seed: nil)
    }
}

struct BreakdownSnapshot {
    let frames, nilDrawables, failed: Int
    let encodeMs, drawableWaitMs, queueMs, gpuMs, wallMs, presentedTimes: [Double]
    let gpuClock: String
}

private final class BreakdownCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0, nilDrawables = 0, failed = 0, nsClocks = 0, hostClocks = 0
    private var encodeMs: [Double] = [], drawableWaitMs: [Double] = [], queueMs: [Double] = []
    private var gpuMs: [Double] = [], wallMs: [Double] = [], presentedTimes: [Double] = []
    let commandPaths = CommandPaths()

    func recordNilDrawable() { lock.withLock { nilDrawables += 1 } }
    func recordPresented(_ time: Double) { lock.withLock { presentedTimes.append(time) } }

    func recordSubmitted(encodeMs: Double, drawableWaitMs: Double) {
        lock.withLock {
            frames += 1
            self.encodeMs.append(encodeMs)
            self.drawableWaitMs.append(drawableWaitMs)
        }
    }

    func recordCompleted(_ buffer: MTLCommandBuffer, commitAt: Double) {
        let doneAt = CACurrentMediaTime()
        let kStart = buffer.kernelStartTime, kEnd = buffer.kernelEndTime
        let gStart = buffer.gpuStartTime, gEnd = buffer.gpuEndTime
        let hasGPU = gStart > 0 && gEnd >= gStart, hasKernel = kStart > 0 && kEnd >= kStart
        let clock = GM20BFacade.gpuClock(of: buffer)
        let queueDelay: Double? =
            hasGPU && hasKernel ? max(0, (gStart - kStart) * 1000)
            : hasGPU ? max(0, (gStart - commitAt) * 1000)
            : hasKernel ? max(0, (kEnd - kStart) * 1000) : nil
        lock.withLock {
            if buffer.status == .error { failed += 1 }
            if let queueDelay { queueMs.append(queueDelay) }
            if hasGPU { gpuMs.append((gEnd - gStart) * 1000) }
            wallMs.append(max(0, (doneAt - commitAt) * 1000))
            if clock == "ns" { nsClocks += 1 } else if clock == "host" { hostClocks += 1 }
        }
    }

    func snapshot() -> BreakdownSnapshot {
        lock.withLock {
            let clock = nsClocks > 0 ? (hostClocks > 0 ? "mixed" : "ns") : (hostClocks > 0 ? "host" : "device")
            return BreakdownSnapshot(
                frames: frames, nilDrawables: nilDrawables, failed: failed, encodeMs: encodeMs,
                drawableWaitMs: drawableWaitMs, queueMs: queueMs, gpuMs: gpuMs, wallMs: wallMs,
                presentedTimes: presentedTimes, gpuClock: clock
            )
        }
    }
}

@MainActor
private final class CompositorDriver: NSObject {
    private static let uvs: [SIMD2<Float>] = [SIMD2(0, 1), SIMD2(1, 1), SIMD2(0, 0), SIMD2(1, 0)]

    private let layer: CAMetalLayer
    private let resources: CompositorResources
    private let collector: BreakdownCollector
    private let done: Waiter<Bool>
    private var link: CADisplayLink?
    private var frame = 0
    private var lastBuffer: MTLCommandBuffer?

    init(layer: CAMetalLayer, resources: CompositorResources, collector: BreakdownCollector, done: Waiter<Bool>) {
        self.layer = layer
        self.resources = resources
        self.collector = collector
        self.done = done
        super.init()
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() -> MTLCommandBuffer? {
        link?.invalidate()
        link = nil
        return lastBuffer
    }

    @objc private func tick(_ link: CADisplayLink) {
        let measuring = frame >= GPUCompositorBreakdownTest.warmupFrames
        frame += 1
        let tDrawable = CACurrentMediaTime()
        guard let drawable = layer.nextDrawable() else {
            if measuring { collector.recordNilDrawable() }
            return finishIfDone()
        }
        let tEncodeStart = CACurrentMediaTime()
        guard let commands = resources.gpu.queue.makeCommandBuffer(),
              let depth = resources.depth(width: drawable.texture.width, height: drawable.texture.height)
        else { return finishIfDone() }
        encodeBackdropPasses(commands)
        encodeCompositePass(commands, color: drawable.texture, depth: depth)
        let collector = collector, commitAt = CACurrentMediaTime()
        if measuring {
            drawable.addPresentedHandler { collector.recordPresented($0.presentedTime) }
            commands.addCompletedHandler { collector.recordCompleted($0, commitAt: commitAt) }
            collector.commandPaths.watch(commands)
        }
        commands.present(drawable)
        commands.commit()
        let tCommitDone = CACurrentMediaTime()
        lastBuffer = commands
        if measuring {
            collector.recordSubmitted(
                encodeMs: (tCommitDone - tEncodeStart) * 1000, drawableWaitMs: (tEncodeStart - tDrawable) * 1000
            )
        }
        finishIfDone()
    }

    private func finishIfDone() {
        guard frame >= GPUCompositorBreakdownTest.totalFrames else { return }
        link?.invalidate()
        link = nil
        done.resume(true)
    }

    private func encodeBackdropPasses(_ commands: MTLCommandBuffer) {
        let phase = Float(frame % 120) / 120
        let pass0 = Self.colorPass(resources.backdrop0, 0.1, 0.15, 0.25)
        if let enc = commands.makeRenderCommandEncoder(descriptor: pass0) {
            enc.setRenderPipelineState(resources.backdropTextured)
            for i in 0 ..< 4 {
                let x = -0.9 + Float(i) * 0.45 + sin(phase * .pi * 2 + Float(i)) * 0.08
                let quad = GPU.quad(x0: x, y0: -0.8, x1: x + 0.4, y1: 0.8, z: 0.5)
                Self.drawTextured(enc, corners: quad, texture: resources.tileTextures[i])
            }
            enc.endEncoding()
        }
        encodeBlurPass(commands, from: resources.backdrop0, to: resources.backdrop1, spread: 0.008)
        encodeBlurPass(commands, from: resources.backdrop1, to: resources.backdrop2, spread: 0.012)
    }

    private func encodeBlurPass(_ commands: MTLCommandBuffer, from src: MTLTexture, to dst: MTLTexture, spread: Float) {
        let pass = Self.colorPass(dst, 0, 0, 0)
        guard let enc = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(resources.backdropBlend)
        enc.setBlendColor(red: 0, green: 0, blue: 0, alpha: 0.35)
        for (dx, dy) in [(-spread, -spread), (spread, -spread), (-spread, spread), (spread, spread)] {
            let quad = GPU.quad(x0: -1 + dx, y0: -1 + dy, x1: 1 + dx, y1: 1 + dy, z: 0.5)
            Self.drawTextured(enc, corners: quad, texture: src)
        }
        enc.endEncoding()
    }

    private func encodeCompositePass(_ commands: MTLCommandBuffer, color: MTLTexture, depth: MTLTexture) {
        let pass = Self.colorPass(color, 0.05, 0.05, 0.08)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard let enc = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        let phase = Float(frame % 180) / 180
        enc.setDepthStencilState(resources.depthWrite)
        enc.setRenderPipelineState(resources.opaqueTextured)
        Self.drawTextured(enc, corners: GPU.quad(x0: -1, y0: -1, x1: 1, y1: 1, z: 0.9), texture: resources.backdrop2)
        for i in 0 ..< 4 {
            let x = -0.92 + Float(i) * 0.46
            let quad = GPU.quad(x0: x, y0: -0.88, x1: x + 0.4, y1: -0.45, z: 0.7)
            Self.drawTextured(enc, corners: quad, texture: resources.tileTextures[i])
        }
        enc.setDepthStencilState(resources.depthReadOnly)
        for i in 4 ..< resources.tileTextures.count {
            let col = Float((i - 4) % 4), row = Float((i - 4) / 4)
            let x0 = -0.92 + col * 0.46 + sin(phase * .pi * 2 + Float(i) * 0.4) * 0.04
            let y0 = -0.35 + row * 0.42, z = 0.55 - Float(i - 4) * 0.02
            enc.setRenderPipelineState(resources.alphaTextured)
            let tileQuad = GPU.quad(x0: x0, y0: y0, x1: x0 + 0.41, y1: y0 + 0.36, z: z)
            Self.drawTextured(enc, corners: tileQuad, texture: resources.tileTextures[i])
            if i % 3 == 0 {
                enc.setRenderPipelineState(resources.alphaSolid)
                let bar = GPU.quad(x0: x0 + 0.03, y0: y0 + 0.03, x1: x0 + 0.38, y1: y0 + 0.12, z: z - 0.005)
                GPU.draw(enc, corners: bar, color: SIMD4(1, 1, 1, 0.22))
            }
        }
        enc.endEncoding()
    }

    static func colorPass(_ texture: MTLTexture, _ r: Double, _ g: Double, _ b: Double) -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: r, green: g, blue: b, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        return pass
    }

    static func drawTextured(_ enc: MTLRenderCommandEncoder, corners: [SIMD4<Float>], texture: MTLTexture) {
        var verts = corners, coords = uvs
        enc.setVertexBytes(&verts, length: MemoryLayout<SIMD4<Float>>.stride * 4, index: 0)
        enc.setVertexBytes(&coords, length: MemoryLayout<SIMD2<Float>>.stride * 4, index: 1)
        enc.setFragmentTexture(texture, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
}
