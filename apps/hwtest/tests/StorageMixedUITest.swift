import Darwin
import Foundation
import HWTestCore
import HWTestKit
import HWTestShared
import QuartzCore
import UIKit

struct StorageMixedUITest: HWTest {
    let id = "storage.mixed_ui"
    let name = "60 Hz UI pacing under mixed uncached reads, F_FULLFSYNC writes and cryptex reads"
    let subsystem = Subsystem.storage
    var timeout: TimeInterval { 30 }

    static let warmUpSeconds = 0.3
    static let baselineSeconds = 2.0
    static let loadSeconds = 4.0
    static let hitchThresholdMs = 25.0
    static let readFileSize = 8 << 20
    static let writeFileSize = 4 << 20
    static let pageSize = 4096
    static let writeChunkSize = 64 << 10

    func run(_ context: TestContext) async throws -> Outcome {
        let readURL = Disk.file("mixed_ui_read.bin")
        let writeURL = Disk.file("mixed_ui_write.bin")
        defer {
            try? FileManager.default.removeItem(at: readURL)
            try? FileManager.default.removeItem(at: writeURL)
        }
        try Self.prepareFile(readURL, size: Self.readFileSize, seed: 31)
        try Self.prepareFile(writeURL, size: Self.writeFileSize, seed: 47)

        let scene = await context.onStage(fullScreen: true) { MixedUIScene($0) }
        await MainActor.run { scene.start() }
        try await Task.sleep(nanoseconds: UInt64(Self.warmUpSeconds * 1e9))

        let baseStart = CACurrentMediaTime()
        try await Task.sleep(nanoseconds: UInt64(Self.baselineSeconds * 1e9))
        let baseEnd = CACurrentMediaTime()

        let ioStart = CACurrentMediaTime()
        let ioStats = try await Self.runBackgroundIO(
            readURL: readURL, writeURL: writeURL, duration: Self.loadSeconds
        )
        let ioEnd = CACurrentMediaTime()

        try await Task.sleep(nanoseconds: 150_000_000)
        await scene.stop()
        let (baseUI, ioUI, basePresent, ioPresent) = await MainActor.run {
            (
                scene.linkIntervals(from: baseStart, to: baseEnd),
                scene.linkIntervals(from: ioStart, to: ioEnd),
                scene.presentIntervals(from: baseStart, to: baseEnd),
                scene.presentIntervals(from: ioStart, to: ioEnd)
            )
        }
        await context.clearStage()
        return Self.judge(baseUI: baseUI, ioUI: ioUI, basePresent: basePresent, ioPresent: ioPresent, io: ioStats)
    }

    static func prepareFile(_ url: URL, size: Int, seed: Int) throws {
        let block = Disk.block(1 << 20, seed: seed)
        let fd = try Disk.open(url, write: true)
        defer { close(fd) }
        for offset in stride(from: 0, to: size, by: 1 << 20) {
            let chunk = min(1 << 20, size - offset)
            let written = block.withUnsafeBytes { pwrite(fd, $0.baseAddress, chunk, off_t(offset)) }
            guard written == chunk else { throw TestFailure("short prepare write at \(offset)") }
        }
        fsync(fd)
    }

    static func runBackgroundIO(readURL: URL, writeURL: URL, duration: Double) async throws -> MixedIOStats {
        let readFD = try Disk.open(readURL, write: false)
        let writeFD = Darwin.open(writeURL.path, O_RDWR, 0o644)
        guard writeFD >= 0 else {
            close(readFD)
            throw TestFailure("open write file: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(writeFD, F_NOCACHE, 1)
        let cryptex = Self.openCryptexFile()

        return await withCheckedContinuation { continuation in
            let deadline = CACurrentMediaTime() + duration
            let collector = MixedIOCollector(cryptexSource: cryptex.source)
            let group = DispatchGroup()

            Self.launchWorker(group, qos: .utility) {
                let samples = Self.randomReadLoop(fd: readFD, size: Self.readFileSize, deadline: deadline)
                collector.setReads(samples)
            }
            Self.launchWorker(group, qos: .utility) {
                let (writes, fsyncs) = Self.writeFsyncLoop(fd: writeFD, size: Self.writeFileSize, deadline: deadline)
                collector.setWrites(writes, fsyncs: fsyncs)
            }
            if cryptex.fd >= 0 {
                Self.launchWorker(group, qos: .utility) {
                    let samples = Self.randomReadLoop(fd: cryptex.fd, size: cryptex.size, deadline: deadline)
                    collector.setCryptex(samples)
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                close(readFD)
                close(writeFD)
                if cryptex.fd >= 0 { close(cryptex.fd) }
                continuation.resume(returning: collector.finish())
            }
        }
    }

    static func launchWorker(_ group: DispatchGroup, qos: QualityOfService, _ body: @escaping () -> Void) {
        group.enter()
        let thread = Thread {
            body()
            group.leave()
        }
        thread.qualityOfService = qos
        thread.start()
    }

    static func randomReadLoop(fd: Int32, size: Int, deadline: Double) -> [Double] {
        var raw: UnsafeMutableRawPointer?
        guard posix_memalign(&raw, Int(getpagesize()), pageSize) == 0, let buffer = raw else { return [] }
        defer { free(buffer) }
        let pages = max(1, min(size, 64 << 20) / pageSize)
        var rng = SystemRandomNumberGenerator()
        var samples: [Double] = []
        samples.reserveCapacity(4096)
        while CACurrentMediaTime() < deadline {
            let offset = off_t(Int.random(in: 0 ..< pages, using: &rng) * pageSize)
            let t0 = CACurrentMediaTime()
            let got = pread(fd, buffer, pageSize, offset)
            let ms = (CACurrentMediaTime() - t0) * 1000
            if got > 0 { samples.append(ms) }
        }
        return samples
    }

    static func writeFsyncLoop(fd: Int32, size: Int, deadline: Double) -> (writes: Int, fsyncs: [Double]) {
        let block = Disk.block(writeChunkSize, seed: 73)
        var writes = 0
        var fsyncs: [Double] = []
        var offset = 0
        while CACurrentMediaTime() < deadline {
            let wrote = block.withUnsafeBytes { pwrite(fd, $0.baseAddress, writeChunkSize, off_t(offset)) }
            if wrote == writeChunkSize {
                writes += 1
                offset = (offset + writeChunkSize) % size
            }
            if writes % 4 == 0 {
                let t0 = CACurrentMediaTime()
                if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
                fsyncs.append((CACurrentMediaTime() - t0) * 1000)
            }
        }
        return (writes, fsyncs)
    }

    static func openCryptexFile() -> (fd: Int32, size: Int, source: String) {
        let candidates: [(String, String)] = [
            ("/System/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e", "dyld_cryptex"),
            ("/System/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64", "dyld_cryptex"),
            ("/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e", "dyld"),
            ("/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64", "dyld"),
            ("/System/Cryptexes/OS/System/Library/Frameworks/QuartzCore.framework/default.metallib", "qc_cryptex"),
            ("/System/Library/Frameworks/QuartzCore.framework/default.metallib", "qc_metallib"),
            ("/System/Library/Frameworks/Metal.framework/Metal", "metal_fw"),
        ]
        for (path, label) in candidates {
            let fd = Darwin.open(path, O_RDONLY)
            guard fd >= 0 else { continue }
            var info = stat()
            if fstat(fd, &info) == 0, info.st_size >= pageSize {
                _ = fcntl(fd, F_NOCACHE, 1)
                return (fd, Int(info.st_size), label)
            }
            close(fd)
        }
        return (-1, 0, "none")
    }

    static func judge(
        baseUI: [Double], ioUI: [Double], basePresent: [Double], ioPresent: [Double], io: MixedIOStats
    ) -> Outcome {
        var metrics = Metrics()
        let baseHitches = baseUI.filter { $0 > hitchThresholdMs }.count
        let ioHitches = ioUI.filter { $0 > hitchThresholdMs }.count
        let ioP99 = Stats.percentile(ioUI, 0.99)
        let ioMax = ioUI.max() ?? 0
        let io1Pct = Stats.onePercentLowFPS(intervalsMs: ioUI)
        let ioPresentMax = ioPresent.max() ?? 0
        let ioPresentHitches = ioPresent.filter { $0 > hitchThresholdMs }.count

        Self.recordUI(&metrics, prefix: "base_", intervals: baseUI, hitches: baseHitches)
        Self.recordUI(&metrics, prefix: "io_", intervals: ioUI, hitches: ioHitches)
        metrics.set("base_present_p99_ms", Stats.percentile(basePresent, 0.99), digits: 2)
        metrics.set("base_present_max_ms", basePresent.max() ?? 0, digits: 2)
        metrics.set("io_present_p99_ms", Stats.percentile(ioPresent, 0.99), digits: 2)
        metrics.set("io_present_max_ms", ioPresentMax, digits: 2)
        metrics.set("io_present_hitches", ioPresentHitches)

        metrics.set("read_ops", io.reads.count)
        metrics.set("read_p50_ms", Stats.percentile(io.reads, 0.5), digits: 2)
        metrics.set("read_p99_ms", Stats.percentile(io.reads, 0.99), digits: 2)
        metrics.set("read_max_ms", io.reads.max() ?? 0, digits: 2)
        metrics.set("write_ops", io.writes)
        metrics.set("fsync_ops", io.fsyncs.count)
        metrics.set("fsync_p50_ms", Stats.percentile(io.fsyncs, 0.5), digits: 2)
        metrics.set("fsync_max_ms", io.fsyncs.max() ?? 0, digits: 2)
        metrics.set("cryptex_ops", io.cryptexReads.count)
        metrics.set("cryptex_read_p99_ms", Stats.percentile(io.cryptexReads, 0.99), digits: 2)
        metrics.set("cryptex_read_max_ms", io.cryptexReads.max() ?? 0, digits: 2)
        metrics.set("cryptex_source", io.cryptexSource)

        var checks: [(String, Bool)] = [
            ("baseline captured >= 80 frames (\(baseUI.count))", baseUI.count >= 80),
            ("under-IO captured >= 160 frames (\(ioUI.count))", ioUI.count >= 160),
            ("background reads/writes/fsync ran", !io.reads.isEmpty && io.writes > 0 && !io.fsyncs.isEmpty),
            ("under-IO UI max frame < 150 ms (\(String(format: "%.1f", ioMax)) ms)", ioMax < 150),
            ("under-IO UI p99 frame < 50 ms (\(String(format: "%.1f", ioP99)) ms)", ioP99 < 50),
            ("under-IO UI 1%-low fps >= 20 (\(String(format: "%.1f", io1Pct)))", io1Pct >= 20),
            (
                "under-IO hitches (\(ioHitches)) within baseline + 12 (\(baseHitches + 12))",
                ioHitches <= baseHitches + 12
            ),
        ]
        if ioPresent.count >= 100 {
            checks.append(
                (
                    "under-IO present max < 150 ms (\(String(format: "%.1f", ioPresentMax)) ms)",
                    ioPresentMax < 150
                )
            )
        }
        return .judged(checks, metrics)
    }

    static func recordUI(_ metrics: inout Metrics, prefix: String, intervals: [Double], hitches: Int) {
        metrics.set(prefix + "frames", intervals.count)
        metrics.set(prefix + "p50_ms", Stats.percentile(intervals, 0.5), digits: 2)
        metrics.set(prefix + "p95_ms", Stats.percentile(intervals, 0.95), digits: 2)
        metrics.set(prefix + "p99_ms", Stats.percentile(intervals, 0.99), digits: 2)
        metrics.set(prefix + "max_ms", intervals.max() ?? 0, digits: 2)
        metrics.set(prefix + "fps_1pct", Stats.onePercentLowFPS(intervalsMs: intervals), digits: 1)
        metrics.set(prefix + "hitches", hitches)
    }
}

struct MixedIOStats {
    let reads: [Double]
    let writes: Int
    let fsyncs: [Double]
    let cryptexReads: [Double]
    let cryptexSource: String
}

private final class MixedIOCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let cryptexSource: String
    private var reads: [Double] = []
    private var writes = 0
    private var fsyncs: [Double] = []
    private var cryptexReads: [Double] = []

    init(cryptexSource: String) {
        self.cryptexSource = cryptexSource
    }

    func setReads(_ samples: [Double]) {
        lock.lock()
        reads = samples
        lock.unlock()
    }

    func setWrites(_ count: Int, fsyncs samples: [Double]) {
        lock.lock()
        writes = count
        fsyncs = samples
        lock.unlock()
    }

    func setCryptex(_ samples: [Double]) {
        lock.lock()
        cryptexReads = samples
        lock.unlock()
    }

    func finish() -> MixedIOStats {
        lock.lock()
        defer { lock.unlock() }
        return MixedIOStats(
            reads: reads, writes: writes, fsyncs: fsyncs, cryptexReads: cryptexReads, cryptexSource: cryptexSource
        )
    }
}

@MainActor
private final class MixedUIScene: NSObject {
    private let stage: UIView
    private let bar: UIView
    private let label: UILabel
    private let probe: FrameProbe
    private var link: CADisplayLink?
    private var ticks: [Double] = []
    private var frame = 0

    init(_ stage: UIView) {
        self.stage = stage
        let screen = Self.screenBounds(for: stage)
        stage.backgroundColor = UIColor(white: 0.1, alpha: 1)
        bar = UIView(frame: CGRect(x: 40, y: screen.height * 0.4, width: 120, height: 80))
        bar.layer.cornerRadius = 16
        bar.backgroundColor = .systemBlue
        stage.addSubview(bar)
        label = UILabel(frame: CGRect(x: 40, y: 80, width: screen.width - 140, height: 40))
        label.font = .monospacedDigitSystemFont(ofSize: 24, weight: .semibold)
        label.textColor = .white
        stage.addSubview(label)
        probe = FrameProbe(frame: CGRect(x: screen.width - 58, y: 10, width: 48, height: 48))
        stage.layer.addSublayer(probe.layer)
        super.init()
    }

    static func screenBounds(for view: UIView) -> CGRect {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return view.window?.windowScene?.screen.bounds ?? scene?.screen.bounds ?? view.bounds
    }

    func start() {
        probe.start()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() async {
        link?.invalidate()
        link = nil
        await probe.stop()
    }

    func linkIntervals(from start: Double, to end: Double) -> [Double] {
        let times = ticks.filter { $0 >= start && $0 <= end }
        return zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }
    }

    func presentIntervals(from start: Double, to end: Double) -> [Double] {
        let times = probe.presented(from: start, to: end).filter { $0 > 0 }.sorted()
        return zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }
    }

    @objc private func tick(_ link: CADisplayLink) {
        frame += 1
        ticks.append(CACurrentMediaTime())
        let phase = CGFloat(frame % 120) / 120
        let travel = max(80, Self.screenBounds(for: stage).width - 200)
        bar.transform = CGAffineTransform(translationX: phase * travel, y: sin(phase * .pi * 2) * 40)
        bar.backgroundColor = UIColor(hue: phase, saturation: 0.75, brightness: 0.9, alpha: 1)
        label.text = "Storage mixed UI frame \(frame)"
    }
}
