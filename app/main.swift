// CaptureLive — low-latency, tear-free capture card viewer for macOS (video only),
// with 30 → 60 fps frame generation for console games (e.g. a PS5 through a USB capture card).
//
// Pipeline: card frame -> zero-copy GPU texture (CVMetalTextureCache) -> colour/sharpen shader ->
// CAMetalLayer with display sync ON (no tearing). Latency is kept low with "mailbox" presenting:
// at most ONE frame is ever waiting for the screen; if a newer frame arrives meanwhile, it replaces
// the waiting one, so a queue (the usual V-Sync lag) can never build up.
// Native full screen + game category = macOS Game Mode and direct-to-display.
//
// Keys: Q / Esc = quit, F = full screen on/off, C = cycle look (Pop / Vivid / Punchy / Natural),
//       T = tearing on/off (off = V-Sync, no tearing ~+20 ms; on = lowest lag, may tear),
//       P = performance overlay on/off (FPS graph, game fps, delay, GPU time),
//       U = MetalFX upscaling on/off (Apple's game upscaler, 1080p -> panel resolution),
//       G = Smooth: off → 60 → 45 → off (30 fps games -> 60 fps with Apple's ML frame interpolation; adds ~35 ms lag).
// Flags: --look pop|vivid|punchy|natural  --tear (V-Sync off)  --format yuvs|420v
//        --size 1920x1080|1280x720  --smooth / --no-smooth  --stats  --list

import Cocoa
import AVFoundation
import Metal
import QuartzCore
import CoreVideo
import VideoToolbox
import MetalFX
import ImageIO

let args = CommandLine.arguments
func argValue(_ k: String) -> String? {
    if let i = args.firstIndex(of: k), i + 1 < args.count { return args[i + 1] }
    return nil
}
let wantList = args.contains("--list")
let wantStats = args.contains("--stats")
let genDepthArg = Double(argValue("--gen-depth") ?? "2.0") ?? 2.0    // in-between frame skipped if it would show > N refreshes out
let realDepthArg = Double(argValue("--real-depth") ?? "2.0") ?? 2.0  // same for real frames when Smooth is off
let genLimitArg = Int(argValue("--gen-limit") ?? "2") ?? 2     // max frames waiting before an in-between frame is skipped
let realLimitArg = Int(argValue("--real-limit") ?? "2") ?? 2   // max frames waiting for the screen (Smooth off)
let startTear = args.contains("--tear") || (!args.contains("--no-tear") && UserDefaults.standard.bool(forKey: "tear"))
// yuvs by default. This card can't push it at a true 60 over USB (measured 58.5–59.3 fps → a repeated frame
// about once a second on a 60 Hz screen), and 420v does run at 60.0 — but live, 420v made frame generation
// twice as slow (11.3 vs 5.1 ms; not reproducible offline) and the total delay 91.8 vs 70.5 ms, with as many
// hitches. Card 30 mode is the even-pacing option. --format 420v keeps it available for testing.
let wantFormat = argValue("--format") ?? "yuvs"
let dumpFrames = args.contains("--dump")   // debug: save one A / generated / B triple to the scratch folder
let simulate30 = args.contains("--simulate30")   // test: drop every other frame to mimic a 30 fps game
/// Smooth target: 0 = off, 60 = every gap filled, 45 = every other gap filled (3 frames per 4 refreshes)
let startSmoothTarget: Int = args.contains("--smooth45") ? 45 : args.contains("--smooth") ? 60 : args.contains("--no-smooth") ? 0
    : (UserDefaults.standard.object(forKey: "smoothTarget") as? Int ?? (UserDefaults.standard.bool(forKey: "smooth") ? 60 : 0))
let startSmooth = startSmoothTarget != 0
let wantSize = (argValue("--size") ?? "1920x1080").split(separator: "x").compactMap { Int32($0) }
let logURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/CaptureLive.log")

func log(_ s: String) {
    let line = "[\(Date())] \(s)\n"
    print(line, terminator: "")
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

// MARK: - Looks

struct Look {
    let name: String
    let saturation: Float   // global saturation multiplier
    let vibrance: Float     // extra saturation for muted colours (protects skin / already-bright colours)
    let contrast: Float     // 0...1 blend toward a smooth S-curve (darkens shadows — keep small)
    let lift: Float         // midtone gamma: < 1 brightens mids without touching black/white
    let skin: Float         // 0...1 how strongly skin tones are kept at their true colour
    let sharpen: Float      // 0 = off, 0...1 adaptive (CAS-style) sharpening
    let wideGamut: Bool     // stretch the PS5's sRGB colours across the Mac's Display P3 panel
}
let looks = [
    // Pop: punchier than Vivid, brighter mids, true-colour skin. Default.
    Look(name: "Pop",     saturation: 1.10, vibrance: 0.38, contrast: 0.06, lift: 0.92, skin: 0.70, sharpen: 0.45, wideGamut: true),
    Look(name: "Vivid",   saturation: 1.00, vibrance: 0.20, contrast: 0.06, lift: 0.96, skin: 0.60, sharpen: 0.40, wideGamut: true),
    Look(name: "Punchy",  saturation: 1.12, vibrance: 0.40, contrast: 0.14, lift: 0.93, skin: 0.70, sharpen: 0.60, wideGamut: true),
    Look(name: "Natural", saturation: 1.00, vibrance: 0.00, contrast: 0.00, lift: 1.00, skin: 0.00, sharpen: 0.00, wideGamut: false),
]
func lookIndex(named n: String?) -> Int? { looks.firstIndex { $0.name.lowercased() == n?.lowercased() } }

// MARK: - Capture helpers

func fourCC(_ f: AVCaptureDevice.Format) -> String {
    let c = CMFormatDescriptionGetMediaSubType(f.formatDescription)
    return String([24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((c >> UInt32($0)) & 0xff))) })
}

func findVideo() -> AVCaptureDevice? {
    let ds = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
    return ds.devices.first { !$0.localizedName.lowercased().contains("facetime") }
}

/// Requested size @ 60 in the requested pixel format (falls back to any 60 fps format at that size).
func pickFormat(_ d: AVCaptureDevice, _ want: String = wantFormat) -> (AVCaptureDevice.Format, AVFrameRateRange)? {
    var any: (AVCaptureDevice.Format, AVFrameRateRange)?
    for f in d.formats {
        let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        guard dim.width == wantSize[0], dim.height == wantSize[1],
              let r = f.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }),
              r.maxFrameRate >= 59 else { continue }
        if fourCC(f) == want { return (f, r) }
        if any == nil { any = (f, r) }
    }
    return any
}

func hostSeconds(_ pts: CMTime, clock: CMClock?) -> Double {
    guard let clock = clock else { return CMTimeGetSeconds(pts) }
    return CMTimeGetSeconds(CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock()))
}

// MARK: - Stats

final class Stats {
    private let lock = NSLock()
    private var frames = 0, shown = 0, replaced = 0
    private var capSum = 0.0, glassSum = 0.0, glassMax = 0.0
    private var unique = 0, dups = 0, interps = 0, interpFail = 0, interpMsSum = 0.0, interpMsMax = 0.0
    var smoothActive = false
    private var last = CACurrentMediaTime()
    func frame(capToApp: Double) { lock.lock(); frames += 1; capSum += capToApp; flushIfDue(); lock.unlock() }
    private var genShown = 0
    /// Delay is measured on REAL frames only (generated ones are shown earlier and would flatter the number).
    private var p2sSum = 0.0, p2sN = 0
    /// Time from handing a frame to macOS (present) until it is on screen.
    // Refresh-timer check: are the ticks in step with the screen the frames actually appear on?
    private var lastTick = 0.0, ticks = 0, phases: [Double] = []
    func tick(_ t: Double, _ target: Double) { lock.lock(); lastTick = target; ticks += 1; lock.unlock() }
    func screenPhase(_ presented: Double) {
        lock.lock(); if lastTick > 0 { var ph = (presented - lastTick).truncatingRemainder(dividingBy: 1.0 / 60); if ph < 0 { ph += 1.0 / 60 }; phases.append(ph * 1000) }; lock.unlock()
    }
    private var missSum = 0.0, missN = 0, missHist = [0, 0, 0, 0]
    /// How far after its scheduled refresh a frame actually appeared (0 = on target).
    func scheduleMiss(_ ms: Double) {
        lock.lock(); missSum += ms; missN += 1; missHist[min(max(Int((ms / 16.7).rounded()), 0), 3)] += 1; lock.unlock()
    }
    private var c2pSum = 0.0, c2pN = 0
    /// Card → hand-over to macOS, real frames only (time spent inside the app).
    func cardToPresent(_ ms: Double) { lock.lock(); c2pSum += ms; c2pN += 1; lock.unlock() }
    private var stepSum: [String: Double] = [:], stepN: [String: Int] = [:], stepMax: [String: Double] = [:]
    func step(_ name: String, _ ms: Double) {
        lock.lock(); stepSum[name, default: 0] += ms; stepN[name, default: 0] += 1; stepMax[name] = max(stepMax[name] ?? 0, ms); lock.unlock()
    }
    func presentToScreen(_ ms: Double) { lock.lock(); p2sSum += ms; p2sN += 1; lock.unlock() }
    func glass(_ ms: Double, generated: Bool = false) {
        lock.lock(); shown += 1
        if generated { genShown += 1 } else { glassSum += ms; glassMax = max(glassMax, ms) }
        lock.unlock()
    }
    func replacedWaiting() { lock.lock(); replaced += 1; lock.unlock(); trace.ev("skip", CACurrentMediaTime(), s: "queue-full") }
    private var gpuGen = 0.0, gpuGenN = 0, gpuReal = 0.0, gpuRealN = 0
    func gpu(_ ms: Double, generated: Bool) {
        lock.lock(); if generated { gpuGen += ms; gpuGenN += 1 } else { gpuReal += ms; gpuRealN += 1 }; lock.unlock()
    }
    func uniqueFrame() { lock.lock(); unique += 1; lock.unlock() }
    private var skip: [String: Int] = [:], missed = 0, gaps = 0, lastPresent = 0.0, uniqGaps: [Int] = [0, 0, 0, 0]
    func skipped(_ why: String) { lock.lock(); skip[why, default: 0] += 1; lock.unlock(); trace.ev("skip", CACurrentMediaTime(), s: why) }
    private var capDrops: [String: Int] = [:]
    func captureDrop(_ why: String) { lock.lock(); capDrops[why, default: 0] += 1; lock.unlock() }
    func missedPresent() { lock.lock(); missed += 1; lock.unlock() }
    func presentAt(_ t: Double) {
        lock.lock(); if lastPresent > 0 && t - lastPresent > 0.025 { gaps += 1 }; lastPresent = t; lock.unlock()
    }
    /// Gap between real game frames in screen refreshes: 1, 2 (normal 30 fps), 3 (game hitch), 4+
    func uniqueGap(_ dt: Double) { lock.lock(); uniqGaps[min(max(Int((dt * 60).rounded()) - 1, 0), 3)] += 1; lock.unlock() }
    func duplicate() { lock.lock(); dups += 1; lock.unlock() }
    func interpolated(ms: Double?) {
        lock.lock()
        if let ms = ms { interps += 1; interpMsSum += ms; interpMsMax = max(interpMsMax, ms) } else { interpFail += 1 }
        lock.unlock()
    }
    private func flushIfDue() {
        let now = CACurrentMediaTime(); let dt = now - last
        guard dt >= 2 else { return }
        var s = String(format: "%.1f fps in, %.1f fps shown | card→app %.1f ms", Double(frames) / dt, Double(shown) / dt,
                       capSum / Double(max(frames, 1)))
        let real = shown - genShown
        if real > 0 { s += String(format: " | real frames card→screen avg %.1f ms, worst %.1f ms", glassSum / Double(real), glassMax) }
        if replaced > 0 { s += " | \(replaced) dropped to keep lag low" }
        if gpuRealN > 0 { s += String(format: " | GPU real %.2f ms", gpuReal / Double(gpuRealN)) }
        if gpuGenN > 0 { s += String(format: ", generated %.2f ms", gpuGen / Double(gpuGenN)) }
        gpuGen = 0; gpuGenN = 0; gpuReal = 0; gpuRealN = 0
        if smoothActive {
            s += String(format: " || SMOOTH: %.1f unique fps, %d dups, %.1f generated fps", Double(unique) / dt, dups, Double(interps) / dt)
            if interps > 0 { s += String(format: " (%.1f ms avg, %.1f worst)", interpMsSum / Double(interps), interpMsMax) }
            if interpFail > 0 { s += " | \(interpFail) skipped" }
        }
        if smoothActive {
            s += " || gaps(refreshes) 1:\(uniqGaps[0]) 2:\(uniqGaps[1]) 3:\(uniqGaps[2]) 4+:\(uniqGaps[3])"
            if !skip.isEmpty { s += " | skipped: " + skip.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", ") }
        }
        if !capDrops.isEmpty { s += " | card frames dropped: " + capDrops.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", "); capDrops = [:] }
        if !phases.isEmpty {
            let m = phases.reduce(0, +) / Double(phases.count)
            let sd = (phases.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(phases.count)).squareRoot()
            s += String(format: " | ticks %d, frame-vs-tick phase %.1f±%.1f ms", ticks, m, sd); phases = []; ticks = 0
        }
        if missN > 0 {
            s += String(format: " | vs schedule +%.1f ms (on time %d, +1 %d, +2 %d, +3+ %d)", missSum / Double(missN), missHist[0], missHist[1], missHist[2], missHist[3])
            missSum = 0; missN = 0; missHist = [0, 0, 0, 0]
        }
        if !stepN.isEmpty {
            s += " | steps: " + stepN.keys.sorted().map { k in String(format: "%@ %.1f/%.1f", k, stepSum[k]! / Double(stepN[k]!), stepMax[k]!) }.joined(separator: ", ")
            stepSum = [:]; stepN = [:]; stepMax = [:]
        }
        if c2pN > 0 { s += String(format: " | card→hand-over %.1f ms", c2pSum / Double(c2pN)); c2pSum = 0; c2pN = 0 }
        if p2sN > 0 { s += String(format: " | present→screen %.1f ms", p2sSum / Double(p2sN)); p2sSum = 0; p2sN = 0 }
        if missed > 0 { s += " | \(missed) not shown by macOS" }
        if gaps > 0 { s += " | \(gaps) screen gaps >25 ms" }
        skip = [:]; missed = 0; gaps = 0; uniqGaps = [0, 0, 0, 0]
        log("stats: " + s)
        frames = 0; shown = 0; genShown = 0; replaced = 0; capSum = 0; glassSum = 0; glassMax = 0; last = now
        unique = 0; dups = 0; interps = 0; interpFail = 0; interpMsSum = 0; interpMsMax = 0
    }
}
let stats = Stats()

// MARK: - Per-frame trace (--trace SECONDS): every event with its time, written as CSV when the time is up

final class Trace {
    struct Ev { let kind: StaticString; let t, a, b, c: Double; let s: String }
    private let lock = NSLock()
    private var evs: [Ev] = []
    private(set) var on = false
    private var until = 0.0
    private var written = false
    let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/CaptureLive-trace.csv")
    func start(seconds: Double) {
        lock.lock(); evs.reserveCapacity(Int(seconds * 600)); until = CACurrentMediaTime() + seconds; on = true; lock.unlock()
        log(String(format: "Trace: recording %.0f s to %@", seconds, url.path))
    }
    /// kind, time (host seconds), then up to three numbers and a short text
    @inline(__always) func ev(_ kind: StaticString, _ t: Double, _ a: Double = 0, _ b: Double = 0, _ c: Double = 0, s: String = "") {
        guard on else { return }
        lock.lock()
        if CACurrentMediaTime() > until { lock.unlock(); write(); return }
        evs.append(Ev(kind: kind, t: t, a: a, b: b, c: c, s: s))
        lock.unlock()
    }
    func write() {
        lock.lock(); guard on, !written else { lock.unlock(); return }; written = true; on = false; let e = evs; evs = []; lock.unlock()
        var out = "kind,t,a,b,c,s\n"
        out.reserveCapacity(e.count * 60)
        for x in e { out += "\(x.kind),\(String(format: "%.6f", x.t)),\(String(format: "%.6f", x.a)),\(String(format: "%.4f", x.b)),\(String(format: "%.4f", x.c)),\(x.s)\n" }
        try? out.write(to: url, atomically: true, encoding: .utf8)
        log("Trace: wrote \(e.count) events to \(url.path)")
    }
}
let trace = Trace()
let traceSeconds = Double(argValue("--trace") ?? "") ?? 0

// MARK: - Live metrics for the on-screen performance overlay (P)

final class Metrics {
    private let lock = NSLock()
    var enabled = false
    private var presents: [Double] = []            // presentation times (s), last ~2 s
    private var captures: [Double] = []            // card frame arrivals
    private var uniques: [Double] = []             // real game frames (Smooth only)
    private var latency: [(Double, Double)] = []   // (time, ms) real frames card→screen
    private var gpuMs = 0.0
    private(set) var shownHist: [Double] = []      // fps samples every 0.1 s, last 5 s
    private(set) var gameHist: [Double] = []

    private func trim(_ a: inout [Double], _ now: Double) { while let f = a.first, now - f > 2 { a.removeFirst() } }
    private var lastPresent = 0.0
    func presented(_ t: Double, latencyMs: Double?) {
        guard enabled else { return }
        lock.lock()
        if lastPresent > 0, t - lastPresent > 0.1, t - lastPresent < 5 {
            log(String(format: "FREEZE: screen held one picture for %.0f ms", (t - lastPresent) * 1000))
        }
        lastPresent = t
        presents.append(t); trim(&presents, t)
        if let l = latencyMs { latency.append((t, l)); while let f = latency.first, t - f.0 > 1 { latency.removeFirst() } }
        lock.unlock()
    }
    func captured() { guard enabled else { return }; let t = CACurrentMediaTime(); lock.lock(); captures.append(t); trim(&captures, t); lock.unlock() }
    func unique() { guard enabled else { return }; let t = CACurrentMediaTime(); lock.lock(); uniques.append(t); trim(&uniques, t); lock.unlock() }
    func gpu(_ ms: Double) { guard enabled else { return }; lock.lock(); gpuMs = gpuMs * 0.9 + ms * 0.1; lock.unlock() }

    struct Snapshot { var shown, card, game: Double; var latency: Double?; var worstMs: Double; var gpuMs: Double
                      var shownHist: [Double]; var gameHist: [Double] }
    /// Called ~10x per second by the overlay painter.
    func snapshot(smooth: Bool) -> Snapshot {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        // fps from the average frame-to-frame time in the window (a window *count* jumps 58/60/62 at a perfect 60)
        func rate(_ a: [Double], _ win: Double) -> Double {
            let r = a.filter { now - $0 <= win }
            guard r.count >= 3, let f = r.first, let l = r.last, l > f else { return Double(r.count) / win }
            return Double(r.count - 1) / (l - f)
        }
        let shown = rate(presents, 1), game = smooth ? rate(uniques, 1) : 0
        shownHist.append(rate(presents, 0.5)); gameHist.append(smooth ? rate(uniques, 0.5) : 0)
        if shownHist.count > 50 { shownHist.removeFirst(); gameHist.removeFirst() }
        let recent = presents.filter { now - $0 <= 1 }
        var worst = 0.0
        for i in 1..<max(recent.count, 1) { worst = max(worst, (recent[i] - recent[i - 1]) * 1000) }
        let lat = latency.isEmpty ? nil : latency.map { $0.1 }.reduce(0, +) / Double(latency.count)
        return Snapshot(shown: shown, card: rate(captures, 1), game: game, latency: lat, worstMs: worst, gpuMs: gpuMs,
                        shownHist: shownHist, gameHist: gameHist)
    }
}
let metrics = Metrics()

/// Paints the H shortcuts panel: one row per key with what it does and its current setting.
enum HelpPainter {
    static let width: CGFloat = 560
    static let scale: CGFloat = 2
    static func paint(_ rows: [(key: String, what: String, now: String)]) -> (Data, Int, Int, CGSize) {
        let rowH: CGFloat = 34, top: CGFloat = 62, bottom: CGFloat = 40
        let size = CGSize(width: width, height: top + CGFloat(rows.count) * rowH + bottom)
        let w = Int(size.width * scale), h = Int(size.height * scale)
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            ctx.scaleBy(x: scale, y: scale)
            ctx.setFillColor(NSColor(white: 0.05, alpha: 0.82).cgColor)
            ctx.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: 16, cornerHeight: 16, transform: nil))
            ctx.fillPath()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            func text(_ str: String, _ x: CGFloat, _ yTop: CGFloat, _ sz: CGFloat, _ c: NSColor, _ weight: NSFont.Weight = .medium) {
                let f = NSFont.systemFont(ofSize: sz, weight: weight)
                NSAttributedString(string: str, attributes: [.font: f, .foregroundColor: c]).draw(at: CGPoint(x: x, y: size.height - yTop - f.ascender))
            }
            text("CaptureLive — keys", 24, 20, 20, .white, .bold)
            let accent = NSColor(red: 0.35, green: 0.95, blue: 0.45, alpha: 1)
            for (i, r) in rows.enumerated() {
                let y = top + CGFloat(i) * rowH
                // key cap
                let cap = CGRect(x: 24, y: size.height - y - 26, width: 64, height: 26)
                ctx.setFillColor(NSColor(white: 1, alpha: 0.14).cgColor)
                ctx.addPath(CGPath(roundedRect: cap, cornerWidth: 6, cornerHeight: 6, transform: nil)); ctx.fillPath()
                // everything in the row is centred on the key cap's middle line
                func centred(_ str: String, _ f: NSFont, _ c: NSColor, x: CGFloat? = nil, right: CGFloat? = nil, mid: CGFloat? = nil) {
                    let a = NSAttributedString(string: str, attributes: [.font: f, .foregroundColor: c]), sz = a.size()
                    let px = mid.map { $0 - sz.width / 2 } ?? right.map { $0 - sz.width } ?? x ?? 0
                    a.draw(at: CGPoint(x: px, y: cap.midY - sz.height / 2))
                }
                centred(r.key, NSFont.monospacedSystemFont(ofSize: 14, weight: .bold), .white, mid: cap.midX)
                centred(r.what, NSFont.systemFont(ofSize: 15, weight: .medium), NSColor(white: 0.92, alpha: 1), x: 104)
                if !r.now.isEmpty { centred(r.now, NSFont.systemFont(ofSize: 14, weight: .semibold), accent, right: size.width - 24) }
            }
            text("Press H to close", 24, size.height - 30, 12, NSColor(white: 0.6, alpha: 1))
            NSGraphicsContext.restoreGraphicsState()
        }
        return (data, w, h, size)
    }
}

/// Paints the overlay (numbers + 5-second FPS graph) into a BGRA bitmap with Core Graphics.
/// Size is in points; the bitmap is drawn at 2x for the Retina panel.
enum OverlayPainter {
    static let size = CGSize(width: 340, height: 196)
    static let scale: CGFloat = 2

    static func paint(_ m: Metrics.Snapshot, modes: String, smooth: Bool) -> (Data, Int, Int) {
        let w = Int(size.width * scale), h = Int(size.height * scale)
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            ctx.scaleBy(x: scale, y: scale)
            let W = size.width, H = size.height
            // Panel
            ctx.setFillColor(NSColor(white: 0, alpha: 0.62).cgColor)
            ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: W, height: H), cornerWidth: 12, cornerHeight: 12, transform: nil))
            ctx.fillPath()

            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            func text(_ s: String, _ x: CGFloat, _ yTop: CGFloat, _ size: CGFloat, _ color: NSColor, bold: Bool = false) {
                let f = NSFont.monospacedDigitSystemFont(ofSize: size, weight: bold ? .bold : .medium)
                let a = NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: color])
                a.draw(at: CGPoint(x: x, y: H - yTop - f.ascender))
            }
            let green = NSColor(red: 0.35, green: 0.95, blue: 0.45, alpha: 1)
            let orange = NSColor(red: 1.0, green: 0.62, blue: 0.2, alpha: 1)
            let grey = NSColor(white: 0.75, alpha: 1)
            text(String(format: "%.0f", m.shown), 14, 10, 30, green, bold: true)
            text("FPS", 74, 22, 13, grey, bold: true)
            if smooth {
                text(String(format: "game %.0f fps → shown %.0f", m.game, m.shown), 120, 12, 12, orange)
            } else {
                text(String(format: "card %.0f fps", m.card), 120, 12, 12, grey)
            }
            let lat = m.latency.map { String(format: "delay %.0f ms", $0) } ?? "delay —"
            text(lat + String(format: "   worst frame %.0f ms", m.worstMs), 120, 30, 12, .white)
            text(String(format: "GPU %.1f ms", m.gpuMs) + "   " + modes, 14, 50, 11, grey)

            // Graph: last 5 s of fps (0…70), guides at 30 and 60
            let g = CGRect(x: 14, y: 12, width: W - 28, height: H - 88)
            ctx.setFillColor(NSColor(white: 1, alpha: 0.06).cgColor); ctx.fill(g)
            func y(_ fps: Double) -> CGFloat { g.minY + g.height * CGFloat(min(max(fps, 0), 70) / 70) }
            ctx.setLineWidth(1)
            for (v, label) in [(30.0, "30"), (60.0, "60")] {
                ctx.setStrokeColor(NSColor(white: 1, alpha: 0.25).cgColor)
                ctx.setLineDash(phase: 0, lengths: [3, 3])
                ctx.move(to: CGPoint(x: g.minX, y: y(v))); ctx.addLine(to: CGPoint(x: g.maxX, y: y(v))); ctx.strokePath()
                text(label, g.maxX - 16, H - y(v) - 12, 9, grey)
            }
            ctx.setLineDash(phase: 0, lengths: [])
            func plot(_ hist: [Double], _ color: NSColor) {
                guard hist.count > 1 else { return }
                ctx.setStrokeColor(color.cgColor); ctx.setLineWidth(2); ctx.setLineJoin(.round)
                let step = g.width / 49
                for (i, v) in hist.enumerated() {
                    let p = CGPoint(x: g.maxX - CGFloat(hist.count - 1 - i) * step, y: y(v))
                    i == 0 ? ctx.move(to: p) : ctx.addLine(to: p)
                }
                ctx.strokePath()
            }
            if smooth { plot(m.gameHist, orange) }
            plot(m.shownHist, green)
            text("5 s", g.minX + 4, H - g.maxY + 2, 9, grey)
            NSGraphicsContext.restoreGraphicsState()
        }
        return (data, w, h)
    }
}

// MARK: - Shaders

let shaderSource = """
#include <metal_stdlib>
using namespace metal;
struct VOut { float4 pos [[position]]; float2 uv; };
struct Params { float saturation; float vibrance; float contrast; float sharpen; float lift; float skin; float sharpenMix; float restore; float hud; float pad; float2 texel; };

vertex VOut vtx(uint vid [[vertex_id]], constant float4 &r [[buffer(0)]]) {
    float2 p[4] = { float2(r.x, r.y), float2(r.z, r.y), float2(r.x, r.w), float2(r.z, r.w) };
    float2 t[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
    VOut o; o.pos = float4(p[vid], 0, 1); o.uv = t[vid]; return o;
}

// BT.709 limited ("video") range -> RGB
static float3 yuv2rgb(float y, float cb, float cr) {
    y  = (y  - 16.0 / 255.0) * (255.0 / 219.0);
    cb = (cb - 128.0 / 255.0) * (255.0 / 224.0);
    cr = (cr - 128.0 / 255.0) * (255.0 / 224.0);
    return saturate(float3(y + 1.5748 * cr, y - 0.1873 * cb - 0.4681 * cr, y + 1.8556 * cb));
}

// sRGB <-> linear, and sRGB -> Display P3 primaries (used to show skin at its TRUE colour on the
// P3-tagged layer while everything else gets the wide-gamut stretch).
static float3 toLinear(float3 c) { return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045); }
static float3 toGamma(float3 c)  { return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308); }
constant float3x3 SRGB_TO_P3 = float3x3(float3(0.8225, 0.0332, 0.0171),
                                        float3(0.1774, 0.9669, 0.0724),
                                        float3(0.0000, 0.0000, 0.9108));

// 0..1: how much this colour looks like skin (orange-ish hue, moderate saturation)
static float skinWeight(float3 c) {
    float mx = max(c.r, max(c.g, c.b)), mn = min(c.r, min(c.g, c.b)), d = mx - mn;
    if (d < 0.03 || !(c.r >= c.g && c.g >= c.b)) return 0.0;
    float h = (c.g - c.b) / d;                       // 0 = red ... 1 = yellow
    float sat = d / max(mx, 1e-4);
    // Skin is orange-ish AND only moderately saturated; sunsets / neon are far more saturated.
    return smoothstep(0.12, 0.25, h) * (1.0 - smoothstep(0.50, 0.65, h))
         * smoothstep(0.10, 0.20, sat) * (1.0 - smoothstep(0.48, 0.62, sat))
         * smoothstep(0.12, 0.25, mx);              // ignore near-black
}

static float3 grade(float3 c, constant Params &p) {
    float skin = skinWeight(c) * p.skin;
    // Very gentle S-curve for depth, then a midtone lift so the picture never looks dark
    c = mix(c, c * c * (3.0 - 2.0 * c), p.contrast);
    c = pow(max(c, 0.0), p.lift);
    // Saturation + vibrance: muted colours get the most boost; skin gets much less
    float l = dot(c, float3(0.2126, 0.7152, 0.0722));
    float s = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
    float boost = mix(p.saturation * (1.0 + p.vibrance * (1.0 - s)), 1.0, skin * 0.75);
    c = saturate(l + (c - l) * boost);
    // On wide-gamut looks the layer is tagged Display P3 (stretches everything). For skin, blend
    // toward the accurately converted colour so faces stay natural.
    if (p.skin > 0.0) c = mix(c, toGamma(saturate(SRGB_TO_P3 * toLinear(c))), skin);
    return c;
}

static float3 fetch422(texture2d<float> t, sampler sm, float2 uv) {
    float3 v = t.sample(sm, uv).rgb;            // gbgr422: g = Y, b = Cb, r = Cr
    return yuv2rgb(v.g, v.b, v.r);
}
static float3 fetch420(texture2d<float> ty, texture2d<float> tc, sampler sm, float2 uv) {
    float2 c = tc.sample(sm, uv).rg;
    return yuv2rgb(ty.sample(sm, uv).r, c.r, c.g);
}

// AMD FidelityFX CAS-style adaptive sharpening on 5 taps
static float3 cas(float3 c, float3 n, float3 s, float3 e, float3 w, float amount) {
    float3 mn = min(c, min(min(n, s), min(e, w)));
    float3 mx = max(c, max(max(n, s), max(e, w)));
    float3 amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
    float3 wt = amp * (-1.0 / mix(8.0, 5.0, amount));
    return saturate((c + (n + s + e + w) * wt) / (1.0 + 4.0 * wt));
}

fragment float4 frag422(VOut in [[stage_in]], texture2d<float> t [[texture(0)]],
                        sampler sm [[sampler(0)]], constant Params &p [[buffer(0)]]) {
    float2 uv = in.uv, d = p.texel;
    float3 c = fetch422(t, sm, uv);
    if (p.sharpenMix > 0.0)
        c = mix(c, cas(c, fetch422(t, sm, uv + float2(0, -d.y)), fetch422(t, sm, uv + float2(0, d.y)),
                          fetch422(t, sm, uv + float2(d.x, 0)),  fetch422(t, sm, uv + float2(-d.x, 0)), p.sharpen), p.sharpenMix);
    return float4(grade(c, p), 1);
}

fragment float4 frag420(VOut in [[stage_in]], texture2d<float> ty [[texture(0)]], texture2d<float> tc [[texture(1)]],
                        sampler sm [[sampler(0)]], constant Params &p [[buffer(0)]]) {
    float2 uv = in.uv, d = p.texel;
    float3 c = fetch420(ty, tc, sm, uv);
    if (p.sharpenMix > 0.0)
        c = mix(c, cas(c, fetch420(ty, tc, sm, uv + float2(0, -d.y)), fetch420(ty, tc, sm, uv + float2(0, d.y)),
                          fetch420(ty, tc, sm, uv + float2(d.x, 0)),  fetch420(ty, tc, sm, uv + float2(-d.x, 0)), p.sharpen), p.sharpenMix);
    return float4(grade(c, p), 1);
}

// Final copy of the MetalFX-upscaled picture into the letterboxed screen (1:1 pixels).
fragment float4 fragCopy(VOut in [[stage_in]], texture2d<float> t [[texture(0)]], sampler sm [[sampler(0)]]) {
    return t.sample(sm, in.uv);
}

// Stillness counter, updated once per real (unique) frame: +1 if the pixel matches the previous real frame,
// reset to 0 if it changed. Stored as count/255 in an r8 texture.
kernel void stillUpdate(texture2d<float> af [[texture(0)]], texture2d<float> bf [[texture(1)]],
                        texture2d<float, access::read_write> still [[texture(2)]],
                        sampler sm [[sampler(0)]], uint2 gid [[thread_position_in_grid]]) {
    uint w = still.get_width(), h = still.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float3 va = af.sample(sm, uv).rgb, vb = bf.sample(sm, uv).rgb;
    float3 dd = abs(yuv2rgb(va.g, va.b, va.r) - yuv2rgb(vb.g, vb.b, vb.r));
    float a = still.read(gid).r;
    a = max(dd.r, max(dd.g, dd.b)) < 0.05 ? min(a + 1.0 / 255.0, 1.0) : 0.0;
    still.write(float4(a), gid);
}

kernel void stillUpdate420(texture2d<float> ay [[texture(0)]], texture2d<float> ac [[texture(1)]],
                           texture2d<float> by [[texture(2)]], texture2d<float> bc [[texture(3)]],
                           texture2d<float, access::read_write> still [[texture(4)]],
                           sampler sm [[sampler(0)]], uint2 gid [[thread_position_in_grid]]) {
    uint w = still.get_width(), h = still.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 uv = (float2(gid) + 0.5) / float2(w, h);
    float2 ca = ac.sample(sm, uv).rg, cb = bc.sample(sm, uv).rg;
    float3 dd = abs(yuv2rgb(ay.sample(sm, uv).r, ca.r, ca.g) - yuv2rgb(by.sample(sm, uv).r, cb.r, cb.g));
    float a = still.read(gid).r;
    a = max(dd.r, max(dd.g, dd.b)) < 0.05 ? min(a + 1.0 / 255.0, 1.0) : 0.0;
    still.write(float4(a), gid);
}

// Generated (in-between) frame: 720p interpolated picture + fine detail restored from the two real
// 1080p frames around it. Detail = real frame minus its own 720p copy (exactly what 720p lost). Where
// the two real frames disagree (motion), the restore fades out so moving edges never ghost.
// HUD protection: pixels that are the same in both real frames (crosshair, minimap, ammo, health…) are
// static overlays; the ML interpolator smears them as the world moves behind, which flickers at 60 Hz.
// Those pixels are taken straight from the real frames instead.
// Core of a generated pixel. y/c = interpolated 720p picture; va/vb = the two real 1080p pixels as (Y, Cb, Cr);
// ysa/ysb = the real frames' own 720p luma at this spot; stillv = stillness count.
static float3 genCore(float y, float2 c, float3 va, float3 vb, float ysa, float ysb, float stillv, float restore, float hud) {
    if (restore > 0.0) {
        float w = 1.0 - smoothstep(0.02, 0.08, abs(ysa - ysb));
        y += restore * w * 0.5 * ((va.x - ysa) + (vb.x - ysb));
    }
    float3 gen = yuv2rgb(y, c.r, c.g);
    if (hud > 0.0) {
        float3 ra = yuv2rgb(va.x, va.y, va.z), rb = yuv2rgb(vb.x, vb.y, vb.z);
        float3 dd = abs(ra - rb);
        // Only pixels that have stayed unchanged for ~6 real frames (~0.2 s) count as HUD. Slow-moving
        // objects also look "unchanged" between two frames, but not for that long.
        float held = smoothstep(5.0 / 255.0, 7.0 / 255.0, stillv);
        float keep = hud * held * (1.0 - smoothstep(0.035, 0.09, max(dd.r, max(dd.g, dd.b))));
        gen = mix(gen, 0.5 * (ra + rb), keep);
    }
    return gen;
}

// Real frames in yuvs (gbgr422: g = Y, b = Cb, r = Cr)
static float3 genFetch(texture2d<float> my, texture2d<float> mc, texture2d<float> af, texture2d<float> bf,
                       texture2d<float> as, texture2d<float> bs, texture2d<float> still, sampler sm, float2 uv,
                       float restore, float hud) {
    float3 a = af.sample(sm, uv).rgb, b = bf.sample(sm, uv).rgb;
    return genCore(my.sample(sm, uv).r, mc.sample(sm, uv).rg, float3(a.g, a.b, a.r), float3(b.g, b.b, b.r),
                   as.sample(sm, uv).r, bs.sample(sm, uv).r, still.sample(sm, uv).r, restore, hud);
}

// Real frames in 420v (Y plane + CbCr plane)
static float3 genFetch420(texture2d<float> my, texture2d<float> mc, texture2d<float> ay, texture2d<float> ac,
                          texture2d<float> by, texture2d<float> bc, texture2d<float> as, texture2d<float> bs,
                          texture2d<float> still, sampler sm, float2 uv, float restore, float hud) {
    float3 a = float3(ay.sample(sm, uv).r, ac.sample(sm, uv).rg), b = float3(by.sample(sm, uv).r, bc.sample(sm, uv).rg);
    return genCore(my.sample(sm, uv).r, mc.sample(sm, uv).rg, a, b,
                   as.sample(sm, uv).r, bs.sample(sm, uv).r, still.sample(sm, uv).r, restore, hud);
}

fragment float4 fragGen(VOut in [[stage_in]], texture2d<float> my [[texture(0)]], texture2d<float> mc [[texture(1)]],
                        texture2d<float> af [[texture(2)]], texture2d<float> bf [[texture(3)]],
                        texture2d<float> as [[texture(4)]], texture2d<float> bs [[texture(5)]],
                        texture2d<float> still [[texture(6)]],
                        sampler sm [[sampler(0)]], constant Params &p [[buffer(0)]]) {
    float2 uv = in.uv, d = p.texel;
    float3 c = genFetch(my, mc, af, bf, as, bs, still, sm, uv, p.restore, p.hud);
    if (p.sharpenMix > 0.0)
        c = mix(c, cas(c, genFetch(my, mc, af, bf, as, bs, still, sm, uv + float2(0, -d.y), p.restore, p.hud),
                          genFetch(my, mc, af, bf, as, bs, still, sm, uv + float2(0,  d.y), p.restore, p.hud),
                          genFetch(my, mc, af, bf, as, bs, still, sm, uv + float2( d.x, 0), p.restore, p.hud),
                          genFetch(my, mc, af, bf, as, bs, still, sm, uv + float2(-d.x, 0), p.restore, p.hud), p.sharpen), p.sharpenMix);
    return float4(grade(c, p), 1);
}

fragment float4 fragGen420(VOut in [[stage_in]], texture2d<float> my [[texture(0)]], texture2d<float> mc [[texture(1)]],
                           texture2d<float> ay [[texture(2)]], texture2d<float> ac [[texture(3)]],
                           texture2d<float> by [[texture(4)]], texture2d<float> bc [[texture(5)]],
                           texture2d<float> as [[texture(6)]], texture2d<float> bs [[texture(7)]],
                           texture2d<float> still [[texture(8)]],
                           sampler sm [[sampler(0)]], constant Params &p [[buffer(0)]]) {
    float2 uv = in.uv, d = p.texel;
    float3 c = genFetch420(my, mc, ay, ac, by, bc, as, bs, still, sm, uv, p.restore, p.hud);
    if (p.sharpenMix > 0.0)
        c = mix(c, cas(c, genFetch420(my, mc, ay, ac, by, bc, as, bs, still, sm, uv + float2(0, -d.y), p.restore, p.hud),
                          genFetch420(my, mc, ay, ac, by, bc, as, bs, still, sm, uv + float2(0,  d.y), p.restore, p.hud),
                          genFetch420(my, mc, ay, ac, by, bc, as, bs, still, sm, uv + float2( d.x, 0), p.restore, p.hud),
                          genFetch420(my, mc, ay, ac, by, bc, as, bs, still, sm, uv + float2(-d.x, 0), p.restore, p.hud), p.sharpen), p.sharpenMix);
    return float4(grade(c, p), 1);
}
"""

struct Params { var saturation, vibrance, contrast, sharpen, lift, skin, sharpenMix, restore, hud, pad: Float; var texel: SIMD2<Float> }  // must match the shader

// MARK: - Smooth (Apple VideoToolbox low-latency ML frame interpolation)

/// Wraps VTFrameProcessor + VTLowLatencyFrameInterpolation. Needs only the previous and current frame
/// (no game motion vectors). Runs at 720p: measured 3.9 ms per generated frame on the M2 vs 15.8 ms at
/// 1080p — that's ~12 ms less delay. Real frames are still shown at full 1080p; only the in-between frames
/// are 720p (sharpened to match). Small 420v copies are made by the hardware scaler straight from the
/// card's yuvs frames, so capture stays in the faster format.
final class SmoothEngine {
    static let size = (w: 1280, h: 720)
    private let proc = VTFrameProcessor()
    private let q = DispatchQueue(label: "smooth", qos: .userInteractive)
    private var outPool: CVPixelBufferPool?
    private var smallPool: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private(set) var ready = false
    private(set) var starting = false

    static var supported: Bool { VTLowLatencyFrameInterpolationConfiguration.isSupported }

    private static func pool(_ base: [String: Any]) -> CVPixelBufferPool? {
        var attrs = base
        attrs[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        attrs[kCVPixelBufferMetalCompatibilityKey as String] = true
        attrs[kCVPixelBufferWidthKey as String] = size.w
        attrs[kCVPixelBufferHeightKey as String] = size.h
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 6] as CFDictionary, attrs as CFDictionary, &p)
        return p
    }

    /// Loads the ML model (a few seconds the first time, ~0.1 s once cached) off the UI and render threads.
    func start(done: @escaping (Bool, String?) -> Void) {
        guard !ready, !starting else { done(ready, nil); return }
        starting = true
        q.async {
            guard let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: Self.size.w, frameHeight: Self.size.h,
                                                                        numberOfInterpolatedFrames: 2) else {   // phases ¼, ½, ¾ available
                self.starting = false; done(false, "not available"); return
            }
            do {
                let t0 = CACurrentMediaTime()
                try self.proc.startSession(configuration: cfg)
                self.outPool = Self.pool(cfg.destinationPixelBufferAttributes)
                self.smallPool = Self.pool(cfg.sourcePixelBufferAttributes)
                var ts: VTPixelTransferSession?
                VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &ts)
                if let ts = ts {
                    // Fast scaling is plenty here; the interpolator smooths anyway.
                    VTSessionSetProperty(ts, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
                }
                self.transfer = ts
                self.ready = self.outPool != nil && self.smallPool != nil && ts != nil
                self.starting = false
                log(String(format: "Smooth: engine ready in %.0f ms (%dx%d)", (CACurrentMediaTime() - t0) * 1000, Self.size.w, Self.size.h))
                done(self.ready, self.ready ? nil : "couldn't allocate frames")
            } catch {
                self.starting = false; done(false, error.localizedDescription)
            }
        }
    }

    /// Hardware-scale a captured frame (any format) to a 720p 420v copy for the interpolator.
    func small(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool = smallPool, let ts = transfer else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out = out,
              VTPixelTransferSessionTransferImage(ts, from: pb, to: out) == noErr else { return nil }
        return out
    }

    /// Generates the 720p frame halfway between `a` and `b` (both 720p copies). Completion runs on the smooth queue.
    func interpolate(_ a: CVPixelBuffer, _ ta: Double, _ b: CVPixelBuffer, _ tb: Double, phase: Float = 0.5,
                     completion: @escaping (CVPixelBuffer?, Double) -> Void) {
        q.async {
            let t0 = CACurrentMediaTime()
            var out: CVPixelBuffer?
            guard let pool = self.outPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out = out,
                  let prev = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(seconds: ta, preferredTimescale: 1_000_000)),
                  let src = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(seconds: tb, preferredTimescale: 1_000_000)),
                  let dst = VTFrameProcessorFrame(buffer: out, presentationTimeStamp: CMTime(seconds: ta + (tb - ta) * Double(phase), preferredTimescale: 1_000_000)),
                  let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: src, previousFrame: prev,
                                                                        interpolationPhase: [phase], destinationFrames: [dst])
            else { completion(nil, 0); return }
            self.proc.process(parameters: params) { _, err in
                if let err = err { log("Smooth: interpolation error: \(err.localizedDescription)") }
                completion(err == nil ? out : nil, (CACurrentMediaTime() - t0) * 1000)
            }
        }
    }
}

/// Keeps the Mac out of deep idle while Smooth runs. Measured on the M2: called every 33 ms (once per game
/// frame) Apple's interpolator took ~10.8 ms; with one busy thread it took ~4.4 ms and was far steadier.
/// Any sleep in the loop (even 1 ms) lets the chip idle again, so it spins; at background priority it runs
/// on an efficiency core (same 4.4 ms result, least power). Only while Smooth is on and CaptureLive is in front.
final class KeepAwake {
    static let shared = KeepAwake()
    var smoothOn = false
    var appActive = true
    private var started = false
    // Off by default: in the live app it made no difference (11.1 vs 11.3 ms per generated frame), as the
    // capture and drawing already keep the chip busy. Kept as an option for testing.
    let disabled = !args.contains("--keepawake")
    func start() {
        guard !started, !disabled else { return }
        started = true
        let t = Thread { [unowned self] in
            while true {
                if self.smoothOn && self.appActive {
                    let end = CACurrentMediaTime() + 0.05
                    while CACurrentMediaTime() < end { }       // busy: no idle state for the chip
                } else {
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
        }
        t.qualityOfService = .background
        t.name = "keep-awake"
        t.start()
    }
}

/// The real frames on either side of a generated frame (full 1080p + their 720p copies), kept alive
/// until the generated frame is drawn so its lost fine detail can be restored.
struct GenRefs { let aFull: CVPixelBuffer; let bFull: CVPixelBuffer; let aSmall: CVPixelBuffer; let bSmall: CVPixelBuffer }

// MARK: - Renderer (mailbox presenting)

final class MetalRenderer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let layer = CAMetalLayer()
    let pipe420: MTLRenderPipelineState
    let pipe422: MTLRenderPipelineState
    let pipeGen: MTLRenderPipelineState
    let pipeGen420: MTLRenderPipelineState
    let stillPipe: MTLComputePipelineState
    let stillPipe420: MTLComputePipelineState
    let pipeCopy: MTLRenderPipelineState
    let pipeOverlay: MTLRenderPipelineState
    let sampler: MTLSamplerState

    // Performance overlay (P): double-buffered BGRA texture painted ~10x/s on the main thread
    private var overlayTex: [MTLTexture?] = [nil, nil]
    private var overlayFront = 0
    private var overlayOn = false
    var viewWidthPoints: CGFloat = 1470
    let nearest: MTLSamplerState

    // MetalFX spatial upscaling (renderQueue only, except the flag)
    let metalFXSupported: Bool
    private var metalFX = false
    private var fxScaler: MTLFXSpatialScaler?
    private var fxIn: MTLTexture?, fxOut: MTLTexture?
    private var fxKey = (0, 0, 0, 0)
    /// Per-pixel "frames unchanged" count (r8, count/255), only touched on renderQueue.
    private var stillTex: MTLTexture?
    private lazy var zeroTex: MTLTexture = makeStill(1, 1)
    var cache: CVMetalTextureCache!
    var clock: CMClock?
    let renderQueue = DispatchQueue(label: "render", qos: .userInteractive)
    let captureQueue = DispatchQueue(label: "capture", qos: .userInteractive)
    /// Drawing + hand-over to macOS run here, so a wait for a free display buffer (~1 refresh, normal with
    /// V-Sync) never holds up processing of the next card frame (that cost ~10 ms per frame in Smooth).
    let presentQueue = DispatchQueue(label: "present", qos: .userInteractive)
    private var pending = 0

    private let lock = NSLock()
    private var look = looks[0]
    private var tear = false
    private var inFlightSince: Double? = nil          // a frame is presented and waiting for the screen
    /// Frames waiting for the next refresh. Normal: max 1 (newest wins). Smooth: max 2 (generated + real, in order).
    private var fifo: [(CVPixelBuffer, Double, GenRefs?)] = []   // (frame, capture time, refs if generated)

    // Smooth state (touched only on renderQueue, except `smooth` flag under lock)
    private var smooth = false
    var smoothEngine: SmoothEngine?
    private var lastUnique: (pb: CVPixelBuffer, t: Double, sig: [UInt8], small: CVPixelBuffer?)?
    private var uniqueInterval = 1.0 / 60               // smoothed time between unique frames
    private var interpBusy = false
    private var slowUntil = 0.0                         // auto-bypass window after the interpolator ran slow
    private var interpMsAvg = 4.0
    private var jobID = 0
    /// Real frames that arrive while an in-between frame is still being made wait here (≤ ~18 ms thanks to
    /// the watchdog), so they go to the screen after it — never ahead of it (that forced a visible skip).
    private var deferred: [(CVPixelBuffer, Double)] = []
    private func showReal(_ pb: CVPixelBuffer, _ t: Double) {
        if interpBusy { deferred.append((pb, t)) } else { schedule(pb, t) }
    }
    private func flushDeferred() {
        let d = deferred; deferred.removeAll()
        for (p, t) in d { schedule(p, t) }
    }

    // Smooth presenting: frames are handed to macOS immediately, in order. With V-Sync on, the layer shows
    // each one for (at least) one refresh, so in-between + real frame land on consecutive refreshes.
    // Measured alternatives were slower: handing over on the refresh tick missed the compositor's cut-off
    // (+1 refresh); scheduling each frame for an exact refresh landed +1 refresh late on the MacBook and
    // +2 on the 4K monitor. A count of frames handed over but not yet on screen stops a queue building up.
    private var tickTarget = 0.0, tickPeriod = 1.0 / 60
    private var outstanding = 0
    func noteTick(target: Double, period: Double) {
        lock.lock(); tickTarget = target; if period > 0.004 { tickPeriod = period }; lock.unlock()
    }
    fileprivate func presentedOne() { lock.lock(); outstanding = max(0, outstanding - 1); lock.unlock() }
    /// Queue length, counted the way the screen consumes it: +1 per frame handed over, −1 at every refresh
    /// tick (V-Sync shows one queued frame per refresh). Capped at 2 so the app never has to wait for one of
    /// Metal's 3 display buffers (that wait was a hidden queue: ~92 ms instead of ~42 ms).
    private func schedule(_ pb: CVPixelBuffer, _ t: Double, refs: GenRefs? = nil, realLimit: Int = 99) {
        lock.lock()
        if t < lastQueuedT { lock.unlock(); if wantStats { stats.skipped("out-of-order") }; return }
        let limit = refs != nil ? genLimitArg : realLimit
        if outstanding >= limit { lock.unlock(); if wantStats { stats.replacedWaiting() }; return }
        lastQueuedT = t
        outstanding += 1
        let o = outstanding
        lock.unlock()
        trace.ev("hand", CACurrentMediaTime(), t, refs != nil ? 1 : 0, Double(o))
        presentQueue.async { self.renderFrame(pb, t, generated: refs != nil, refs: refs) }   // serial: order kept
    }
    private var abandoned = Set<Int>()
    private var stalls = 0

    override init() {
        let dev = MTLCreateSystemDefaultDevice()!
        device = dev
        queue = dev.makeCommandQueue()!
        let lib = try! dev.makeLibrary(source: shaderSource, options: nil)
        func pipeline(_ frag: String) -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "vtx")
            d.fragmentFunction = lib.makeFunction(name: frag)
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try! dev.makeRenderPipelineState(descriptor: d)
        }
        pipe420 = pipeline("frag420")
        pipe422 = pipeline("frag422")
        pipeGen = pipeline("fragGen")
        pipeGen420 = pipeline("fragGen420")
        stillPipe = try! dev.makeComputePipelineState(function: lib.makeFunction(name: "stillUpdate")!)
        stillPipe420 = try! dev.makeComputePipelineState(function: lib.makeFunction(name: "stillUpdate420")!)
        pipeCopy = pipeline("fragCopy")
        let od = MTLRenderPipelineDescriptor()
        od.vertexFunction = lib.makeFunction(name: "vtx"); od.fragmentFunction = lib.makeFunction(name: "fragCopy")
        od.colorAttachments[0].pixelFormat = .bgra8Unorm
        od.colorAttachments[0].isBlendingEnabled = true                  // premultiplied alpha over the picture
        od.colorAttachments[0].sourceRGBBlendFactor = .one
        od.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        od.colorAttachments[0].sourceAlphaBlendFactor = .one
        od.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeOverlay = try! dev.makeRenderPipelineState(descriptor: od)
        metalFXSupported = MTLFXSpatialScalerDescriptor.supportsDevice(dev)
        let sd = MTLSamplerDescriptor(); sd.minFilter = .linear; sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge; sd.tAddressMode = .clampToEdge
        sampler = dev.makeSamplerState(descriptor: sd)!
        let nd = MTLSamplerDescriptor(); nd.minFilter = .nearest; nd.magFilter = .nearest
        nearest = dev.makeSamplerState(descriptor: nd)!
        super.init()
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
        layer.device = dev
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.maximumDrawableCount = Int(argValue("--drawables") ?? "3") ?? 3   // mailbox keeps the queue short
        layer.displaySyncEnabled = !startTear   // ON = no tearing
        tear = startTear
        layer.presentsWithTransaction = false
        layer.isOpaque = true
        layer.backgroundColor = NSColor.black.cgColor
    }

    /// Tearing allowed = present every frame immediately (no V-Sync wait).
    func setTear(_ on: Bool) {
        lock.lock(); tear = on; inFlightSince = nil; fifo.removeAll(); lock.unlock()
        DispatchQueue.main.async { self.layer.displaySyncEnabled = !on }
    }

    func setOverlay(visible: Bool) { lock.lock(); overlayOn = visible; lock.unlock() }

    // H shortcuts panel (painted on the main thread only when shown or a setting changes)
    private var helpTex: MTLTexture?, helpSize = CGSize.zero
    func setHelp(_ data: Data?, _ w: Int, _ h: Int, _ size: CGSize) {
        var t: MTLTexture?
        if let data = data {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = .shaderRead; d.storageMode = .shared
            t = device.makeTexture(descriptor: d)
            data.withUnsafeBytes { t!.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        }
        lock.lock(); helpTex = t; helpSize = size; lock.unlock()
    }
    private func drawHelp(_ enc: MTLRenderCommandEncoder, _ ds: CGSize) {
        lock.lock(); let tex = helpTex, size = helpSize; lock.unlock()
        guard let t = tex else { return }
        let px = ds.width / max(viewWidthPoints, 1)
        let w = size.width * px, h = size.height * px
        let x0 = Float((ds.width - w) / ds.width) - 1 + 0, x1 = x0 + Float(2 * w / ds.width)
        let y0 = Float(-h / ds.height), y1 = Float(h / ds.height)
        var rect = SIMD4<Float>(x0, y0, x1, y1)
        enc.setRenderPipelineState(pipeOverlay)
        enc.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        enc.setFragmentTexture(t, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// Upload a freshly painted overlay into the back buffer, then make it the front one.
    func updateOverlay(_ data: Data, _ w: Int, _ h: Int) {
        lock.lock(); let back = 1 - overlayFront; lock.unlock()
        if overlayTex[back] == nil || overlayTex[back]!.width != w {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = .shaderRead; d.storageMode = .shared
            overlayTex[back] = device.makeTexture(descriptor: d)
        }
        data.withUnsafeBytes { overlayTex[back]!.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                                                          withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        lock.lock(); overlayFront = back; lock.unlock()
    }

    /// Blend the overlay into the top-left corner of the screen picture (inside our own draw, so the
    /// app stays a single Metal layer and keeps its direct-to-display path).
    private func drawOverlay(_ enc: MTLRenderCommandEncoder, _ ds: CGSize) {
        lock.lock(); let on = overlayOn, tex = overlayTex[overlayFront]; lock.unlock()
        guard on, let t = tex else { return }
        let px = ds.width / max(viewWidthPoints, 1)                       // drawable pixels per point
        let w = OverlayPainter.size.width * px, h = OverlayPainter.size.height * px, m = 18 * px
        let x0 = Float(-1 + 2 * m / ds.width), x1 = Float(-1 + 2 * (m + w) / ds.width)
        let y1 = Float(1 - 2 * m / ds.height), y0 = Float(1 - 2 * (m + h) / ds.height)
        var rect = SIMD4<Float>(x0, y0, x1, y1)
        enc.setRenderPipelineState(pipeOverlay)
        enc.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        enc.setFragmentTexture(t, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    var metalFXOn: Bool { lock.lock(); defer { lock.unlock() }; return metalFX }
    func setMetalFX(_ on: Bool) { lock.lock(); metalFX = on && metalFXSupported; lock.unlock() }

    /// (Re)create the MetalFX spatial scaler + textures when input or output size changes.
    private func ensureFX(inW: Int, inH: Int, outW: Int, outH: Int) -> Bool {
        if fxScaler != nil && fxKey == (inW, inH, outW, outH) { return true }
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = inW; d.inputHeight = inH; d.outputWidth = outW; d.outputHeight = outH
        d.colorTextureFormat = .bgra8Unorm; d.outputTextureFormat = .bgra8Unorm
        d.colorProcessingMode = .perceptual                // our shader outputs gamma-encoded colour
        guard let sc = d.makeSpatialScaler(device: device) else { log("MetalFX: couldn't create scaler"); return false }
        let ti = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: inW, height: inH, mipmapped: false)
        ti.usage = MTLTextureUsage([.renderTarget, .shaderRead]).union(sc.colorTextureUsage); ti.storageMode = .private
        let to = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: outW, height: outH, mipmapped: false)
        to.usage = MTLTextureUsage.shaderRead.union(sc.outputTextureUsage); to.storageMode = .private
        fxIn = device.makeTexture(descriptor: ti); fxOut = device.makeTexture(descriptor: to)
        fxScaler = sc; fxKey = (inW, inH, outW, outH)
        log("MetalFX: \(inW)x\(inH) -> \(outW)x\(outH)")
        return fxIn != nil && fxOut != nil
    }

    // Our own frame pool: Smooth keeps real frames for 30–50 ms (pairing, detail restore, queue). Holding the
    // card's buffers that long starves the capture driver's small pool, and it then silently skips frames
    // (measured: 57–58 fps arriving vs 59.94 from the card alone). New game frames are GPU-copied here and
    // the card's buffer is returned immediately.
    private var ownPool: CVPixelBufferPool?
    private var ownKey = (0, 0, OSType(0))
    func own(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), pf = CVPixelBufferGetPixelFormatType(pb)
        let is420 = pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard pf == kCVPixelFormatType_422YpCbCr8_yuvs || is420 else { return nil }
        if ownPool == nil || ownKey != (w, h, pf) {
            let attrs: [String: Any] = [kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                                        kCVPixelBufferPixelFormatTypeKey as String: pf,
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                        kCVPixelBufferMetalCompatibilityKey as String: true]
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 8] as CFDictionary, attrs as CFDictionary, &ownPool)
            ownKey = (w, h, pf)
        }
        var out: CVPixelBuffer?
        guard let pool = ownPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let dst = out,
              let cb = queue.makeCommandBuffer(), let bl = cb.makeBlitCommandEncoder() else { return nil }
        var keep: [CVMetalTexture] = []
        let planes: [(Int, MTLPixelFormat)] = is420 ? [(0, .r8Unorm), (1, .rg8Unorm)] : [(0, .gbgr422)]
        for (pl, f) in planes {
            guard let ts = texture(pb, plane: pl, format: f), let td = texture(dst, plane: pl, format: f) else { bl.endEncoding(); return nil }
            bl.copy(from: CVMetalTextureGetTexture(ts)!, to: CVMetalTextureGetTexture(td)!)
            keep += [ts, td]
        }
        bl.endEncoding()
        cb.addCompletedHandler { _ in _ = keep }   // card buffer released as soon as the GPU copy ran
        cb.commit()                                 // same queue as all later GPU work → ordered, no CPU wait
        return dst
    }

    func makeStill(_ w: Int, _ h: Int) -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .shared
        let t = device.makeTexture(descriptor: d)!
        let zeros = [UInt8](repeating: 0, count: w * h)
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: zeros, bytesPerRow: w)
        return t
    }

    /// Advance the stillness count with a new real frame `b` (previous real frame `a`). Runs on the GPU
    /// queue ahead of any later draw, so the generated frame for (a, b) sees the updated count.
    func updateStill(_ a: CVPixelBuffer, _ b: CVPixelBuffer) {
        let pfa = CVPixelBufferGetPixelFormatType(a), pfb = CVPixelBufferGetPixelFormatType(b)
        guard pfa == pfb else { return }
        var tex: [CVMetalTexture] = []
        if pfa == kCVPixelFormatType_422YpCbCr8_yuvs {
            guard let ta = texture(a, plane: 0, format: .gbgr422), let tb = texture(b, plane: 0, format: .gbgr422) else { return }
            tex = [ta, tb]
        } else if pfa == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            guard let ay = texture(a, plane: 0, format: .r8Unorm), let ac = texture(a, plane: 1, format: .rg8Unorm),
                  let by = texture(b, plane: 0, format: .r8Unorm), let bc = texture(b, plane: 1, format: .rg8Unorm) else { return }
            tex = [ay, ac, by, bc]
        } else { return }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        if stillTex == nil || stillTex!.width != w || stillTex!.height != h { stillTex = makeStill(w, h) }
        let cb = queue.makeCommandBuffer()!, enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(tex.count == 2 ? stillPipe : stillPipe420)
        for (i, t) in tex.enumerated() { enc.setTexture(CVMetalTextureGetTexture(t), index: i) }
        enc.setTexture(stillTex, index: tex.count)
        enc.setSamplerState(sampler, index: 0)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        let keep = tex
        cb.addCompletedHandler { _ in _ = keep }
        cb.commit()
    }

    private var target45 = false, alt45 = false
    private var card30 = false
    func setCard30(_ on: Bool) { renderQueue.async { self.card30 = on; self.lastUnique = nil; self.recentChange.removeAll() } }
    func setSmoothTarget(_ t: Int) { renderQueue.async { self.target45 = (t == 45); self.alt45 = false } }

    func setSmooth(_ on: Bool) {
        KeepAwake.shared.smoothOn = on
        renderQueue.async {
            self.stillTex = nil
            self.lock.lock(); self.smooth = on; self.fifo.removeAll(); self.inFlightSince = nil; self.lastQueuedT = 0; self.outstanding = 0; self.lock.unlock()
            self.lastUnique = nil; self.recentChange.removeAll(); self.deferred.removeAll(); self.uniqueInterval = 1.0 / 60; self.interpBusy = false; self.slowUntil = 0
            stats.smoothActive = on
        }
    }

    private var screenWide = true
    /// Wide-gamut (P3) screen like the MacBook: the P3 tag stretches colours (TV "vivid" style).
    /// sRGB-only screen (e.g. most 4K office monitors): a P3 tag would just clip, so tag sRGB and add the
    /// punch with extra saturation in the shader instead.
    func setScreenWide(_ w: Bool) { lock.lock(); screenWide = w; let l = look; lock.unlock(); setLook(l) }

    func setLook(_ l: Look) {
        lock.lock(); look = l; let wideScreen = screenWide; lock.unlock()
        // Tagging the sRGB picture as Display P3 stretches it over the panel's wider gamut (TV "vivid" style).
        let cs = l.wideGamut && wideScreen ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        DispatchQueue.main.async { self.layer.colorspace = CGColorSpace(name: cs) }
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let capT = hostSeconds(CMSampleBufferGetPresentationTimeStamp(sb), clock: clock)
        trace.ev("cap", CACurrentMediaTime(), capT)
        if wantStats { stats.frame(capToApp: (CACurrentMediaTime() - capT) * 1000) }
        metrics.captured()

        // Hand off immediately: this runs on its own capture thread, so macOS never finds the delegate busy
        // and never throws a card frame away. A short backlog is allowed; beyond that the oldest work is
        // skipped by our own logic instead of macOS dropping a random (possibly new) game frame.
        lock.lock(); let backlog = pending; if backlog < 2 { pending += 1 }; lock.unlock()
        guard backlog < 2 else { trace.ev("skip", CACurrentMediaTime(), capT, s: "backlog"); if wantStats { stats.captureDrop("backlog") }; return }
        renderQueue.async {
            self.lock.lock(); self.pending -= 1; let smoothOn = self.smooth, tearOn = self.tear; self.lock.unlock()
            // Both modes hand frames to macOS immediately (no waiting for a refresh tick: that cost a whole
            // extra refresh whenever the PS5's frames happened to arrive just before the tick).
            if smoothOn { self.smoothFrame(pb, capT) } else if tearOn { self.enqueue(pb, capT) } else { self.schedule(pb, capT, realLimit: realLimitArg) }
        }
    }

    func captureOutput(_ o: AVCaptureOutput, didDrop sb: CMSampleBuffer, from c: AVCaptureConnection) {
        let why = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String
        trace.ev("macdrop", CACurrentMediaTime(), hostSeconds(CMSampleBufferGetPresentationTimeStamp(sb), clock: clock), s: why ?? "?")
        guard wantStats else { return }
        stats.captureDrop(why.map { String($0.split(separator: "_").last ?? "?") } ?? "?")
    }

    /// Present now if the screen slot is free, otherwise wait for the next refresh (bounded queue).
    private var lastQueuedT = 0.0
    private func enqueue(_ pb: CVPixelBuffer, _ t: Double, refs: GenRefs? = nil) {
        lock.lock()
        // Never show an older moment after a newer one (a late result would look like a jump back in time)
        if t < lastQueuedT { lock.unlock(); if wantStats { stats.skipped("out-of-order") }; return }
        lastQueuedT = t
        // Safety: if no refresh tick arrived (window hidden etc.), don't stall.
        if let since = inFlightSince, CACurrentMediaTime() - since > 0.05 { inFlightSince = nil }
        // Tear mode presents immediately — except in Smooth, where generated + real frames must be paced.
        if inFlightSince != nil && (!tear || smooth) || !fifo.isEmpty {
            let cap = smooth ? 3 : 1
            while fifo.count >= cap {
                // Keep delay bounded: drop the oldest in-between frame first; a real frame only if none is left
                if let i = fifo.firstIndex(where: { $0.2 != nil }) { fifo.remove(at: i) } else { fifo.removeFirst() }
                if wantStats { stats.replacedWaiting() }
            }
            fifo.append((pb, t, refs))
            lock.unlock(); return
        }
        inFlightSince = CACurrentMediaTime()
        lock.unlock()
        render(pb, t, refs: refs)
    }

    /// Called on every screen refresh (on renderQueue). Whatever we presented before this refresh has now
    /// been picked up by the compositor, so the slot is free: send the next waiting frame right away.
    func vsyncTick() {
        lock.lock()
        outstanding = max(0, outstanding - 1)       // the screen took one queued frame this refresh
        inFlightSince = nil
        let next = fifo.isEmpty ? nil : fifo.removeFirst()
        if next != nil { inFlightSince = CACurrentMediaTime() }
        lock.unlock()
        if let (pb, t, r) = next { render(pb, t, refs: r) }
    }

    // MARK: Smooth pipeline

    /// Sparse luma fingerprint (320x180 grid, ~58k samples) — cheap, and stable enough to see the 30 fps rhythm.
    private func signature(_ pb: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let planar = CVPixelBufferGetPlaneCount(pb) > 0
        guard let raw = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb) else { return [] }
        let base = raw.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        let step = planar ? 1 : 2                       // yuvs = Y0 Cb Y1 Cr: luma on even bytes
        var sig = [UInt8](); sig.reserveCapacity(320 * 180)
        for gy in 0..<180 {
            let row = base + (gy * h / 180 + h / 360) * bpr
            for gx in 0..<320 { sig.append(row[(gx * w / 320 + w / 640) * step]) }
        }
        return sig
    }

    /// Fraction of samples that changed by more than capture noise.
    private func changed(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var n = 0
        a.withUnsafeBufferPointer { pa in b.withUnsafeBufferPointer { pb in
            for i in 0..<pa.count where abs(Int(pa[i]) - Int(pb[i])) > 3 { n += 1 }
        } }
        return Double(n) / Double(a.count)
    }

    /// Capture cards add faint noise, so the PS5's repeated copy of a 30 fps frame is never byte-identical.
    /// Instead of a fixed threshold, learn the rhythm: a 30 fps game alternates low (repeat) / high (new)
    /// changes. Only when that rhythm is clearly present do we call the low ones repeats; a 60 fps game
    /// (no rhythm) is never touched.
    private var recentChange: [Double] = []
    private var lastLo = 0.0, lastHi = 0.0


    private func isRepeat(change d: Double, sinceLast: Double) -> Bool {
        recentChange.append(d)
        if recentChange.count > 24 { recentChange.removeFirst() }
        guard recentChange.count >= 8 else { return false }
        let srt = recentChange.sorted(), half = srt.count / 2
        let lo = srt[half / 2], hi = srt[half + (srt.count - half) / 2]       // medians of lower / upper halves
        lastLo = lo; lastHi = hi
        guard hi >= 1.5 * lo + 0.0005 else { return false }                   // no clear low/high split
        let thr = (max(lo, 1e-5) * hi).squareRoot()
        var flips = 0
        for i in 1..<recentChange.count where (recentChange[i] < thr) != (recentChange[i - 1] < thr) { flips += 1 }
        guard Double(flips) / Double(recentChange.count - 1) >= 0.75 else { return false }  // not alternating
        // Just 1 refresh after a new frame, a repeat is what the 30 fps rhythm expects. HUD bits animating at
        // 60 fps can push a repeat over the normal threshold, so here it must change like a real new frame.
        if sinceLast < 0.025 { return d < max(thr, 0.55 * hi) }
        // A 30 fps game repeats each frame once (twice only in a hitch). Once a repeat has been dropped
        // since the last new frame, the next one must be pure noise to be dropped too — otherwise small real
        // changes in a quiet scene would be dropped in a row and the picture would freeze.
        if sinceLast > 0.04 { return d < lo * 1.5 + 0.0003 }
        return d < thr
    }

    private var simToggle = false
    private var dumped = false
    /// Debug: write a 420v buffer as raw Y + CbCr planes plus a small description.
    private func dump(_ pb: CVPixelBuffer, _ name: String) {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let dir = NSHomeDirectory() + "/Library/Logs/CaptureLive-dump"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var info = "format=\(String(format: "%08x", CVPixelBufferGetPixelFormatType(pb))) w=\(CVPixelBufferGetWidth(pb)) h=\(CVPixelBufferGetHeight(pb))"
        if CVPixelBufferGetPlaneCount(pb) == 0 {
            let h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb), wb = CVPixelBufferGetWidth(pb) * 2
            var data = Data(capacity: wb * h)
            let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<h { data.append(base + y * bpr, count: wb) }
            try? data.write(to: URL(fileURLWithPath: "\(dir)/\(name).packed"))
        }
        for p in 0..<CVPixelBufferGetPlaneCount(pb) {
            let h = CVPixelBufferGetHeightOfPlane(pb, p), bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, p)
            let wb = CVPixelBufferGetWidthOfPlane(pb, p) * (p == 0 ? 1 : 2)
            info += " plane\(p): w=\(CVPixelBufferGetWidthOfPlane(pb, p)) h=\(h) bpr=\(bpr)"
            var data = Data(capacity: wb * h)
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, p)!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<h { data.append(base + y * bpr, count: wb) }
            try? data.write(to: URL(fileURLWithPath: "\(dir)/\(name).plane\(p)"))
        }
        if let att = CVBufferCopyAttachments(pb, .shouldPropagate) as? [String: Any] {
            info += " attachments=" + att.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
        }
        try? info.write(toFile: "\(dir)/\(name).txt", atomically: true, encoding: .utf8)
    }
    private func smoothFrame(_ pb: CVPixelBuffer, _ capT: Double) {
        if wantStats { stats.step("arrive→smooth", (CACurrentMediaTime() - capT) * 1000) }
        let tPre = CACurrentMediaTime(); defer { if wantStats { stats.step("prework", (CACurrentMediaTime() - tPre) * 1000) } }
        if simulate30 { simToggle.toggle(); if simToggle { if wantStats { stats.duplicate() }; return } }
        // Card at 30 fps: it already sends one copy per game frame — skip repeat detection entirely
        let sig = card30 ? [] : signature(pb)
        var isRep = false
        var chg = -1.0
        if !card30, let last = lastUnique { chg = changed(sig, last.sig); isRep = isRepeat(change: chg, sinceLast: capT - last.t) }
        trace.ev("sig", CACurrentMediaTime(), capT, chg, lastUnique.map { capT - $0.t } ?? 0, s: isRep ? "rep" : "new")
        if isRep {
            if wantStats { stats.duplicate() }
            return                                         // the game repeated this frame: generate instead
        }
        if wantStats { stats.uniqueFrame() }
        metrics.unique()
        let prev = lastUnique
        if let p = prev { uniqueInterval = uniqueInterval * 0.8 + min(capT - p.t, 0.1) * 0.2 }
        // Only generate when the game is ~30 fps (a 60 fps game is already as smooth as a 60 Hz screen).
        let gameIs30 = uniqueInterval > 0.025
        let now = CACurrentMediaTime()
        let eng = smoothEngine
        let small = (gameIs30 && eng?.ready == true) ? eng?.small(pb) : nil   // 720p copy, from the card's buffer
        let pb = own(pb) ?? pb                             // keep our own copy; the card's buffer goes back now
        if let p = prev { updateStill(p.pb, pb) }          // HUD stillness count (cheap GPU pass)
        lastUnique = (pb, capT, sig, small)
        if wantStats, let p = prev { stats.uniqueGap(capT - p.t) }
        // Gap between real game frames, in refreshes: 2 = normal 30 fps (one in-between frame at ½),
        // 3 = the game briefly dipped below 30 (two in-between frames at ¼ and ¾, so every refresh still
        // gets a new picture). A frame 1 refresh after the last one is shown as-is: generating there would
        // squeeze in an extra frame and force a drop later.
        let gap = prev.map { capT - $0.t } ?? 0
        var phases: [Float] = gap > 0.025 && gap < 0.045 ? [0.5] : gap >= 0.045 && gap < 0.062 ? [0.25, 0.75] : []
        // 45 mode: fill only every other gap, with a single centre frame → 3 frames per 4 refreshes
        if target45 && !phases.isEmpty {
            alt45.toggle()
            phases = alt45 ? [0.5] : []
            if phases.isEmpty { if wantStats { stats.skipped("45-mode") }; showReal(pb, capT); return }
        }
        guard gameIs30, let a = prev, let aSmall = a.small, let bSmall = small, !phases.isEmpty, let eng = eng,
              !interpBusy, now > slowUntil else {
            if wantStats {
                let why = !gameIs30 ? "not-30" : prev == nil ? "first" : prev?.small == nil || small == nil ? "no-copy"
                        : gap <= 0.025 ? "short-gap" : phases.isEmpty ? "long-gap" : interpBusy ? "busy" : now <= slowUntil ? "slow" : "engine"
                stats.skipped(why)
            }
            // A 60 fps picture (menus, some scenes) passes straight through: keep the normal 2-frame limit,
            // otherwise frames piled up (measured 104–126 ms instead of ~45).
            if !gameIs30 && !interpBusy { schedule(pb, capT, realLimit: realLimitArg) } else { showReal(pb, capT) }
            return
        }
        interpBusy = true
        jobID += 1
        let job = jobID
        trace.ev("gen0", CACurrentMediaTime(), capT, Double(job), Double(phases.count))
        let refs = GenRefs(aFull: a.pb, bFull: pb, aSmall: aSmall, bSmall: bSmall)
        let budget = phases.count == 1 ? 16.0 : 30.0     // ms; later than this, the in-between frames are dropped
        var made: [CVPixelBuffer] = [], total = 0.0

        // Watchdog: the interpolator occasionally stalls for 100–500 ms (Neural Engine / GPU busy with other
        // work). The real frame must never wait for it: once the budget passes, show the real frame now and
        // throw away whatever the stalled request returns later.
        renderQueue.asyncAfter(deadline: .now() + (budget + 2) / 1000) {
            guard self.jobID == job, self.interpBusy else { return }   // finished in time
            self.abandoned.insert(job)
            self.interpBusy = false
            self.stalls += 1
            if wantStats { stats.skipped("stall") }
            self.schedule(pb, capT)
            self.flushDeferred()
        }

        func step(_ i: Int) {
            eng.interpolate(aSmall, a.t, bSmall, capT, phase: phases[i]) { [weak self] mid, ms in
                guard let self = self else { return }
                trace.ev("gen1", CACurrentMediaTime(), capT, Double(job), ms, s: mid == nil ? "fail" : "")
                total += ms
                if let m = mid { made.append(m) }
                if wantStats { stats.interpolated(ms: mid != nil ? ms : nil) }
                if let m = mid, i + 1 < phases.count, total < budget {
                    // Hand this frame over now (it can be on screen while the next one is generated)
                    self.renderQueue.async { if !self.abandoned.contains(job) { self.schedule(m, capT, refs: refs) } }
                    step(i + 1); return
                }
                let tDone = CACurrentMediaTime()
                self.renderQueue.async {
                    if wantStats { stats.step("gen→renderQ", (CACurrentMediaTime() - tDone) * 1000); stats.step("arrive→genDone", (tDone - capT) * 1000) }
                    if self.abandoned.remove(job) != nil {
                        if total > 100 { log(String(format: "Smooth: interpolator stalled %.0f ms (real frame was shown on time)", total)) }
                        return                                   // the watchdog already showed the real frame
                    }
                    self.interpBusy = false
                    self.interpMsAvg = self.interpMsAvg * 0.9 + min(total / Double(phases.count), 40) * 0.1
                    var frames = Array(made.dropFirst(made.count > 1 ? made.count - 1 : 0))   // earlier ones already queued
                    if total > budget || made.count != phases.count { frames = []; if wantStats { stats.skipped("late") } }
                    if self.interpMsAvg > 25 { self.slowUntil = CACurrentMediaTime() + 2; self.interpMsAvg = 8
                        log("Smooth: interpolator overloaded, passing frames through for 2 s") }
                    if let m = frames.first, dumpFrames, !self.dumped { self.dumped = true; self.dump(a.pb, "A"); self.dump(m, "mid"); self.dump(pb, "B") }
                    for m in frames { self.schedule(m, capT, refs: refs) }
                    self.schedule(pb, capT)
                    self.flushDeferred()
                }
            }
        }
        step(0)
    }

    private func texture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        let planar = CVPixelBufferGetPlaneCount(pb) > 0
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, format, w, h, plane, &t)
        return t
    }

    private func render(_ pb: CVPixelBuffer, _ capT: Double, refs: GenRefs? = nil) {
        renderFrame(pb, capT, generated: refs != nil, refs: refs)
    }

    /// Generated frames come out of the interpolator softer than real ones (measured ~15% less detail at
    /// 1080p, more at 720p), which made Smooth look flat. They get extra sharpening to match.
    static var genSharpenBoost: Float = 0.30
    static var genNaturalMix: Float = 0.35
    static var hudKeep: Float = 1.0

    /// Draws `pb` to the screen, or (self-test) into `offscreen` with an explicit look.
    /// Standing-queue guard (present queue only). Frames handed over at the rate the screen takes them can sit
    /// one or two refreshes deep for good: measured 83–97 ms card→present instead of ~50 until something
    /// happened to drain it. Each in-between frame's age at draw time is compared with the best age of the
    /// last 15 s; if even the best of the last 1.5 s is >0.6 refresh worse, one in-between frame is left out
    /// (one refresh shows the real frame a little early) and the queue is a refresh shorter for good.
    private var ageHist: [(t: Double, age: Double)] = []
    private var lastQueueDrop = 0.0
    private func standingQueue(age: Double) -> Bool {
        let now = CACurrentMediaTime()
        ageHist.append((now, age))
        while let f = ageHist.first, now - f.t > 15 { ageHist.removeFirst() }
        guard now - lastQueueDrop > 5, let first = ageHist.first, now - first.t > 5 else { return false }
        // "best" = a low percentile (not the single luckiest frame), "recent" = the best of the last 1.5 s.
        // Normal jitter moves these ~10 ms apart; a real standing queue is a whole refresh or more.
        let sorted = ageHist.map { $0.age }.sorted()
        let best = sorted[sorted.count / 20]
        var recent = Double.infinity
        for h in ageHist where now - h.t <= 1.5 { recent = min(recent, h.age) }
        guard recent > best + 0.9 / 60 else { return false }
        lastQueueDrop = now
        ageHist.removeAll { now - $0.t <= 1.5 }       // measure afresh after the drop
        trace.ev("skip", now, s: "standing-queue")
        if wantStats { stats.skipped("standing-queue") }
        log(String(format: "Queue: frames were waiting %.0f ms longer than needed; dropped one in-between frame", (recent - best) * 1000))
        return true
    }

    func renderFrame(_ pb: CVPixelBuffer, _ capT: Double, generated: Bool = false, refs: GenRefs? = nil, countPresent: Bool = false,
                     offscreen: MTLTexture? = nil, lookOverride: Look? = nil) {
        var drawable: CAMetalDrawable?
        // Decide before taking a display buffer: one taken and not presented starved the layer (screen froze).
        if offscreen == nil && generated && standingQueue(age: CACurrentMediaTime() - capT) { return }
        if offscreen == nil {
            let t0 = CACurrentMediaTime()
            drawable = layer.nextDrawable()
            if wantStats { stats.step(generated ? "drawable-gen" : "drawable-real", (CACurrentMediaTime() - t0) * 1000) }
            if drawable == nil { lock.lock(); inFlightSince = nil; lock.unlock(); return }
        }
        lock.lock(); let l = lookOverride ?? look; let wideScreen = screenWide || offscreen != nil; lock.unlock()
        let satBoost: Float = l.wideGamut && !wideScreen ? 1.12 : 1.0   // stands in for the P3 stretch

        let vw = CVPixelBufferGetWidth(pb), vh = CVPixelBufferGetHeight(pb)
        var sharpen = l.sharpen, sharpenMix: Float = l.sharpen > 0 ? 1 : 0
        if generated {
            if l.sharpen > 0 { sharpen = min(1, l.sharpen + MetalRenderer.genSharpenBoost) }
            else { sharpen = 0; sharpenMix = MetalRenderer.genNaturalMix }
        }
        // Generated frames with real-frame references get detail restored at full (1080p) resolution.
        let refPF = refs.map { CVPixelBufferGetPixelFormatType($0.aFull) } ?? 0
        let refs420 = refPF == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let restoreOK = refs.map { (refPF == kCVPixelFormatType_422YpCbCr8_yuvs || refs420)
                                   && CVPixelBufferGetPixelFormatType($0.bFull) == refPF } ?? false
        let detailW = restoreOK ? CVPixelBufferGetWidth(refs!.aFull) : vw, detailH = restoreOK ? CVPixelBufferGetHeight(refs!.aFull) : vh
        var params = Params(saturation: l.saturation * satBoost, vibrance: l.vibrance, contrast: l.contrast, sharpen: sharpen,
                            lift: l.lift, skin: l.skin, sharpenMix: sharpenMix, restore: restoreOK ? 1 : 0, hud: restoreOK ? MetalRenderer.hudKeep : 0, pad: 0,
                            texel: SIMD2<Float>(1 / Float(detailW), 1 / Float(detailH)))
        let pf = CVPixelBufferGetPixelFormatType(pb)
        var keep: [CVMetalTexture] = []
        let cb = queue.makeCommandBuffer()!

        // Letterbox of the 16:9 picture inside the drawable / offscreen target
        let ds = offscreen.map { CGSize(width: $0.width, height: $0.height) } ?? layer.drawableSize
        let va = Double(detailW) / Double(detailH), da = Double(ds.width) / Double(max(ds.height, 1))
        var sx: Float = 1, sy: Float = 1
        if da > va { sx = Float(va / da) } else { sy = Float(da / va) }
        let outW = Int((Double(ds.width) * Double(sx)).rounded()), outH = Int((Double(ds.height) * Double(sy)).rounded())
        // MetalFX: draw the graded picture at its own resolution, then upscale to the panel's picture area.
        let useFX = offscreen == nil && metalFXOn && outW > detailW
            && ensureFX(inW: detailW, inH: detailH, outW: outW, outH: outH)

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = useFX ? fxIn! : (offscreen ?? drawable!.texture)
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        let enc = cb.makeRenderCommandEncoder(descriptor: rp)!

        if restoreOK, refs420, let r = refs,
           let y = texture(pb, plane: 0, format: .r8Unorm), let uv = texture(pb, plane: 1, format: .rg8Unorm),
           let ay = texture(r.aFull, plane: 0, format: .r8Unorm), let ac = texture(r.aFull, plane: 1, format: .rg8Unorm),
           let by = texture(r.bFull, plane: 0, format: .r8Unorm), let bc = texture(r.bFull, plane: 1, format: .rg8Unorm),
           let asm = texture(r.aSmall, plane: 0, format: .r8Unorm), let bsm = texture(r.bSmall, plane: 0, format: .r8Unorm) {
            enc.setRenderPipelineState(pipeGen420)
            let all = [y, uv, ay, ac, by, bc, asm, bsm]
            for (i, t) in all.enumerated() { enc.setFragmentTexture(CVMetalTextureGetTexture(t), index: i) }
            enc.setFragmentTexture(stillTex ?? zeroTex, index: 8)
            keep = all
        } else if restoreOK, let r = refs,
           let y = texture(pb, plane: 0, format: .r8Unorm), let uv = texture(pb, plane: 1, format: .rg8Unorm),
           let af = texture(r.aFull, plane: 0, format: .gbgr422), let bf = texture(r.bFull, plane: 0, format: .gbgr422),
           let asm = texture(r.aSmall, plane: 0, format: .r8Unorm), let bsm = texture(r.bSmall, plane: 0, format: .r8Unorm) {
            enc.setRenderPipelineState(pipeGen)
            for (i, t) in [y, uv, af, bf, asm, bsm].enumerated() { enc.setFragmentTexture(CVMetalTextureGetTexture(t), index: i) }
            enc.setFragmentTexture(stillTex ?? zeroTex, index: 6)
            keep = [y, uv, af, bf, asm, bsm]
        } else if pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
           let y = texture(pb, plane: 0, format: .r8Unorm), let uv = texture(pb, plane: 1, format: .rg8Unorm) {
            enc.setRenderPipelineState(pipe420)
            enc.setFragmentTexture(CVMetalTextureGetTexture(y), index: 0)
            enc.setFragmentTexture(CVMetalTextureGetTexture(uv), index: 1)
            keep = [y, uv]
        } else if let t = texture(pb, plane: 0, format: .gbgr422) {
            enc.setRenderPipelineState(pipe422)
            enc.setFragmentTexture(CVMetalTextureGetTexture(t), index: 0)
            keep = [t]
        }
        if !keep.isEmpty {
            var rect = useFX ? SIMD4<Float>(-1, -1, 1, 1) : SIMD4<Float>(-sx, -sy, sx, sy)
            enc.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            enc.setFragmentBytes(&params, length: MemoryLayout<Params>.size, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        if !useFX && drawable != nil { drawOverlay(enc, ds); drawHelp(enc, ds) }
        enc.endEncoding()
        if useFX, let sc = fxScaler, let drawable = drawable {
            sc.colorTexture = fxIn; sc.outputTexture = fxOut
            sc.inputContentWidth = detailW; sc.inputContentHeight = detailH
            sc.encode(commandBuffer: cb)
            let rp2 = MTLRenderPassDescriptor()
            rp2.colorAttachments[0].texture = drawable.texture
            rp2.colorAttachments[0].loadAction = .clear
            rp2.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            rp2.colorAttachments[0].storeAction = .store
            let e2 = cb.makeRenderCommandEncoder(descriptor: rp2)!
            e2.setRenderPipelineState(pipeCopy)
            var rect = SIMD4<Float>(-sx, -sy, sx, sy)
            e2.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
            e2.setFragmentTexture(fxOut, index: 0)
            e2.setFragmentSamplerState(nearest, index: 0)
            e2.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            drawOverlay(e2, ds); drawHelp(e2, ds)
            e2.endEncoding()
        }
        if let drawable = drawable {
            if trace.on {
                let g: Double = generated ? 1 : 0
                trace.ev("draw", CACurrentMediaTime(), capT, g)
                drawable.addPresentedHandler { d in trace.ev("shown", d.presentedTime, capT, g) }
            }
            if wantStats || metrics.enabled {
                let handedAt = CACurrentMediaTime()
                if wantStats && !generated { stats.cardToPresent((handedAt - capT) * 1000) }
                drawable.addPresentedHandler { d in
                    if wantStats && d.presentedTime > 0 { stats.presentToScreen((d.presentedTime - handedAt) * 1000); stats.screenPhase(d.presentedTime)
}
                    guard d.presentedTime > 0 else { if wantStats { stats.missedPresent() }; return }
                    if wantStats { stats.glass((d.presentedTime - capT) * 1000, generated: generated); stats.presentAt(d.presentedTime) }
                    metrics.presented(d.presentedTime, latencyMs: generated ? nil : (d.presentedTime - capT) * 1000)
                }
            }
            if countPresent {
                // presented handler: one fewer frame waiting for the screen (also fires if macOS skipped it)
                drawable.addPresentedHandler { [weak self] _ in self?.presentedOne() }
            }
            cb.present(drawable)
        }
        cb.addCompletedHandler { b in
            _ = keep                                   // keep textures alive until the GPU is done
            if wantStats && b.gpuEndTime > 0 { stats.gpu((b.gpuEndTime - b.gpuStartTime) * 1000, generated: generated) }
            if b.gpuEndTime > 0 && !generated { metrics.gpu((b.gpuEndTime - b.gpuStartTime) * 1000) }
        }
        cb.commit()
        if offscreen != nil { cb.waitUntilCompleted() }
    }

    /// Self-test: a fixed crosshair over a moving background, through the real interpolator + generated-frame
    /// shader, with HUD protection off/on. Prints crosshair brightness vs a real frame.
    func hudSelfTest(_ pf: OSType = kCVPixelFormatType_422YpCbCr8_yuvs) {
        let is420 = pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        log("hudtest format: \(is420 ? "420v" : "yuvs")")
        stillTex = nil
        let eng = SmoothEngine(); let sem = DispatchSemaphore(value: 0)
        eng.start { _, _ in sem.signal() }; sem.wait()
        guard eng.ready else { log("hudtest: engine not ready"); return }
        let W = 1920, H = 1080
        func frame(shift: Int, obj: Int = 0) -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, W, H, pf, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary, &pb)
            let b = pb!; CVPixelBufferLockBaseAddress(b, [])
            let base = (is420 ? CVPixelBufferGetBaseAddressOfPlane(b, 0)! : CVPixelBufferGetBaseAddress(b)!).assumingMemoryBound(to: UInt8.self)
            let bpr = is420 ? CVPixelBufferGetBytesPerRowOfPlane(b, 0) : CVPixelBufferGetBytesPerRow(b)
            if is420 {
                let c = CVPixelBufferGetBaseAddressOfPlane(b, 1)!.assumingMemoryBound(to: UInt8.self)
                memset(c, 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1) * H / 2)
            }
            for y in 0..<H { for x in 0..<W {
                var Y = UInt8(60 + ((x + shift + y / 2) / 12 % 2) * 90)            // moving diagonal stripes
                if x >= 400 && x < 700 && y >= 700 && y < 900 {                     // slow object: 3 px / frame
                    Y = UInt8(90 + ((x - obj) / 10 % 2) * 70 + ((y / 25) % 2) * 20)
                }
                let cx = abs(x - 960), cy = abs(y - 540)
                if (cy <= 1 && cx >= 6 && cx <= 24) || (cx <= 1 && cy >= 6 && cy <= 24) || (cx <= 1 && cy <= 1) { Y = 235 }  // crosshair
                if is420 { base[y * bpr + x] = Y; continue }
                let o = y * bpr + x * 2
                base[o] = Y; base[o + 1] = 128                                      // yuvs: Y0 Cb Y1 Cr
            } }
            CVPixelBufferUnlockBaseAddress(b, []); return b
        }
        // 10 real frames: background fast (36 px), object slow (3 px), crosshair fixed.
        let seq = (0..<10).map { frame(shift: $0 * 36, obj: $0 * 3) }
        for i in 1..<seq.count { updateStill(seq[i - 1], seq[i]) }
        let A = seq[8], B = seq[9]
        guard let aS = eng.small(A), let bS = eng.small(B) else { log("hudtest: scaler failed"); return }
        var mid: CVPixelBuffer?
        eng.interpolate(aS, 0, bS, 1.0 / 30) { m, _ in mid = m; sem.signal() }; sem.wait()
        guard let m = mid else { log("hudtest: interpolation failed"); return }
        func render(_ pb: CVPixelBuffer, refs: GenRefs?, hud: Float) -> (MTLTexture) {
            MetalRenderer.hudKeep = hud
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: W, height: H, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
            let t = device.makeTexture(descriptor: d)!
            renderFrame(pb, 0, generated: refs != nil, refs: refs, offscreen: t, lookOverride: looks[3])
            return t
        }
        func luma(_ t: MTLTexture, _ x: Int, _ y: Int) -> Int {
            var px = [UInt8](repeating: 0, count: 4)
            t.getBytes(&px, bytesPerRow: W * 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            return (Int(px[2]) * 2126 + Int(px[1]) * 7152 + Int(px[0]) * 722) / 10000
        }
        let refs = GenRefs(aFull: A, bFull: B, aSmall: aS, bSmall: bS)
        let real = render(B, refs: nil, hud: 0), off = render(m, refs: refs, hud: 0), on = render(m, refs: refs, hud: 1)
        let pts = [(975, 540), (960, 555), (945, 540), (960, 540)]
        func row(_ t: MTLTexture) -> String { pts.map { String(luma(t, $0.0, $0.1)) }.joined(separator: " ") }
        log("hudtest crosshair luma (4 points) real=[\(row(real))] generated HUD-off=[\(row(off))] HUD-on=[\(row(on))]")
        // Background must still be the generated (in-between) picture, not a copy of a real frame
        let bg = [(300, 300), (1500, 800)].map { "real \(luma(real, $0.0, $0.1)) gen-on \(luma(on, $0.0, $0.1))" }
        log("hudtest background: " + bg.joined(separator: " | "))
        // Ghost check: background pixels just beside the crosshair (should match nearby background, not be bright)
        let near = [(975, 543), (975, 546), (963, 555), (966, 555), (930, 540), (990, 540)]
        let ra = render(A, refs: nil, hud: 0)
        // Slow object: how many pixels would the old 2-frame rule have frozen, vs the stillness rule now?
        let cmd = queue.makeCommandBuffer()!; cmd.commit(); cmd.waitUntilCompleted()
        var still = [UInt8](repeating: 0, count: W * H)
        stillTex!.getBytes(&still, bytesPerRow: W, from: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0)
        CVPixelBufferLockBaseAddress(A, .readOnly); CVPixelBufferLockBaseAddress(B, .readOnly)
        let pa = (is420 ? CVPixelBufferGetBaseAddressOfPlane(A, 0)! : CVPixelBufferGetBaseAddress(A)!).assumingMemoryBound(to: UInt8.self)
        let pb2 = (is420 ? CVPixelBufferGetBaseAddressOfPlane(B, 0)! : CVPixelBufferGetBaseAddress(B)!).assumingMemoryBound(to: UInt8.self)
        let bpr = is420 ? CVPixelBufferGetBytesPerRowOfPlane(A, 0) : CVPixelBufferGetBytesPerRow(A)
        let step = is420 ? 1 : 2
        var objN = 0, oldFrozen = 0, newFrozen = 0
        for y in 700..<900 { for x in 400..<700 {
            objN += 1
            if abs(Int(pa[y * bpr + x * step]) - Int(pb2[y * bpr + x * step])) < 12 { oldFrozen += 1 }
            if still[y * W + x] >= 6 { newFrozen += 1 }
        } }
        CVPixelBufferUnlockBaseAddress(A, .readOnly); CVPixelBufferUnlockBaseAddress(B, .readOnly)
        let crossHeld = [(975, 540), (960, 555), (960, 540)].allSatisfy { still[$0.1 * W + $0.0] >= 6 }
        log(String(format: "hudtest slow object: old rule froze %.0f%% of its pixels, stillness rule freezes %.1f%% | crosshair held: %@",
                   Double(oldFrozen) * 100 / Double(objN), Double(newFrozen) * 100 / Double(objN), crossHeld ? "yes" : "NO"))
        log("hudtest beside crosshair: " + near.map { "(\($0.0),\($0.1)) A \(luma(ra, $0.0, $0.1)) B \(luma(real, $0.0, $0.1)) gen \(luma(on, $0.0, $0.1))" }.joined(separator: " | "))
        MetalRenderer.hudKeep = 1
    }

    /// Self-test: the same YCbCr colour through the 420v (Smooth) and yuvs (normal) paths, per look.
    func selfTest() {
        func make(_ pf: OSType) -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, pf, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                                  kCVPixelBufferMetalCompatibilityKey as String: true] as CFDictionary, &pb)
            return pb!
        }
        let colours: [(String, UInt8, UInt8, UInt8)] = [("sky blue", 150, 165, 105), ("grass", 120, 95, 100), ("red car", 80, 110, 190)]
        for (name, Y, Cb, Cr) in colours {
            let a = make(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), b = make(kCVPixelFormatType_422YpCbCr8_yuvs)
            CVPixelBufferLockBaseAddress(a, []); CVPixelBufferLockBaseAddress(b, [])
            let y0 = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
            let c1 = CVPixelBufferGetBaseAddressOfPlane(a, 1)!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(CVPixelBufferGetBytesPerRowOfPlane(a, 0) * 64) { y0[i] = Y }
            for i in 0..<(CVPixelBufferGetBytesPerRowOfPlane(a, 1) * 32) { c1[i] = i % 2 == 0 ? Cb : Cr }
            let yb = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<(CVPixelBufferGetBytesPerRow(b) * 64) { yb[i] = [Y, Cb, Y, Cr][i % 4] }   // yuvs = Y0 Cb Y1 Cr
            CVPixelBufferUnlockBaseAddress(a, []); CVPixelBufferUnlockBaseAddress(b, [])
            var line = "selftest \(name):"
            for l in [looks[3], looks[0]] {
                for (tag, pb) in [("yuvs", b), ("420v", a)] {
                    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
                    d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
                    let t = device.makeTexture(descriptor: d)!
                    renderFrame(pb, 0, offscreen: t, lookOverride: l)
                    var px = [UInt8](repeating: 0, count: 4)
                    t.getBytes(&px, bytesPerRow: 64 * 4, from: MTLRegionMake2D(32, 32, 1, 1), mipmapLevel: 0)
                    line += " \(l.name)/\(tag)=RGB(\(px[2]),\(px[1]),\(px[0]))"
                }
            }
            log(line)
        }
    }
}

// MARK: - UI

final class VideoView: NSView {
    var metalLayer: CAMetalLayer?
    /// MetalFX on = draw at full panel resolution (MetalFX does the upscale); off = draw at 1080p and let
    /// the display hardware scale.
    var fullRes: () -> Bool = { false }
    var onWidth: ((CGFloat) -> Void)?
    var onKey: ((NSEvent) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with e: NSEvent) { onKey?(e) }
    override func layout() {
        super.layout()
        if let m = metalLayer {
            let scale = window?.backingScaleFactor ?? 2
            CATransaction.begin(); CATransaction.setDisableActions(true)
            m.contentsScale = scale
            onWidth?(bounds.width)
            if m !== layer { m.frame = bounds }
            // Draw at the picture's own resolution (16:9 area = 1920x1080) and let the display hardware
            // scale to the Retina panel: ~2.3x less GPU work per frame than drawing at 2940x1912.
            let da = bounds.width / max(bounds.height, 1)
            let native = da >= 16.0 / 9.0 ? CGSize(width: (1080 * da).rounded(), height: 1080)
                                           : CGSize(width: 1920, height: (1920 / da).rounded())
            let full = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            var size = fullRes() || full.width <= native.width ? full : native
            // MetalFX cost grows with output size: ~7 ms at the MacBook's 5.6 MP, ~16 ms at 4K (8.3 MP) — a whole
            // refresh. Cap the drawable near 5.7 MP; the display hardware does the last small step to the panel.
            let maxPx: CGFloat = 5_700_000
            if size.width * size.height > maxPx {
                let k = (maxPx / (size.width * size.height)).squareRoot()
                size = CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
            }
            m.drawableSize = size
            // Exact 2x (1080p picture on a 4K panel): sharp pixel scaling, like a gaming monitor's
            // "integer scaling" — every PS5 pixel becomes a clean 2x2 block instead of being blurred.
            let k = full.width / size.width
            m.magnificationFilter = !args.contains("--linear") && abs(k - k.rounded()) < 0.01 && k >= 2 ? .nearest : .linear
            CATransaction.commit()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let session = AVCaptureSession()
    var window: NSWindow!
    var view: VideoView!
    let renderer = MetalRenderer()
    var activity: NSObjectProtocol?
    var lookIdx = lookIndex(named: argValue("--look")) ?? lookIndex(named: UserDefaults.standard.string(forKey: "look.v2")) ?? 0
    var toast: CATextLayer?
    var video: AVCaptureDevice?
    var output: AVCaptureVideoDataOutput?
    var smoothOn = startSmooth
    var smoothTarget = startSmoothTarget == 0 ? 60 : startSmoothTarget   // remembered 60/45 while off
    /// Smooth 60 input: the card itself at 1080p 30 fps (default — most even pacing) or 60 fps (lower delay).
    var card30 = args.contains("--card30") || (!args.contains("--card60") && (UserDefaults.standard.object(forKey: "card30") as? Bool ?? true))
    let captureConfigQueue = DispatchQueue(label: "capture-config", qos: .userInitiated)
    var overlayTimer: Timer?

    func applicationDidBecomeActive(_ n: Notification) { KeepAwake.shared.appActive = true }
    func applicationWillResignActive(_ n: Notification) { KeepAwake.shared.appActive = false }

    func applicationDidFinishLaunching(_ n: Notification) {
        KeepAwake.shared.start()
        if args.contains("--selftest") { renderer.selfTest(); exit(0) }
        if args.contains("--hudtest") { renderer.hudSelfTest(); renderer.hudSelfTest(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange); exit(0) }
        if args.contains("--help-png") {       // debug: save the H panel as an image
            let (d, w, h, _) = HelpPainter.paint([("H", "Show / hide these keys", ""), ("G", "Smooth frame generation: off → 60 → 45", "60 fps"),
                                                  ("C", "Colour look: Pop → Vivid → Punchy → Natural", "Pop"), ("Q", "Quit (Esc works too)", "")])
            let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                              provider: CGDataProvider(data: d as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/CaptureLive-help.png") as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest); exit(0)
        }
        if wantList {
            if let v = findVideo() {
                print("Video: \(v.localizedName)")
                for f in v.formats {
                    let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                    let r = f.videoSupportedFrameRateRanges.map { String(format: "%.2f", $0.maxFrameRate) }.joined(separator: ",")
                    print("  \(fourCC(f)) \(d.width)x\(d.height) @ \(r)")
                }
            } else { print("No capture card found") }
            exit(0)
        }
        AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { self.start(ok) } }
    }

    func fail(_ msg: String) {
        log("ERROR: " + msg)
        let a = NSAlert(); a.messageText = "CaptureLive"; a.informativeText = msg; a.runModal()
        NSApp.terminate(nil)
    }

    func start(_ ok: Bool) {
        guard ok else { return fail("Camera access was denied. Allow CaptureLive in System Settings → Privacy & Security → Camera.") }
        guard let video = findVideo() else { return fail("No capture card found. Plug it in, turn on your console, and open CaptureLive again.") }
        if smoothOn && !SmoothEngine.supported { smoothOn = false }
        // macOS camera Video Effects (Control Center) run on every frame of "camera" apps and add work/delay.
        var fx: [String] = []
        if AVCaptureDevice.isPortraitEffectEnabled { fx.append("Portrait") }
        if AVCaptureDevice.isStudioLightEnabled { fx.append("Studio Light") }
        if AVCaptureDevice.isCenterStageEnabled { fx.append("Center Stage") }
        if AVCaptureDevice.reactionEffectsEnabled { fx.append("Reactions") }
        if #available(macOS 15.0, *), AVCaptureDevice.isBackgroundReplacementEnabled { fx.append("Background") }
        log("Camera effects enabled: \(fx.isEmpty ? "none" : fx.joined(separator: ", "))")
        let chosen = pickFormat(video)   // Smooth no longer needs 420v: the scaler converts
        self.video = video

        session.beginConfiguration()
        do {
            let vin = try AVCaptureDeviceInput(device: video)
            guard session.canAddInput(vin) else { return fail("Couldn't use \(video.localizedName).") }
            session.addInput(vin)
        } catch { return fail("Couldn't open the capture card: \(error.localizedDescription)") }

        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        let nativePF: OSType = (chosen.map { fourCC($0.0) } == "420v")
            ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_422YpCbCr8_yuvs
        out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: nativePF]
        out.setSampleBufferDelegate(renderer, queue: renderer.captureQueue)
        guard session.canAddOutput(out) else { return fail("Couldn't attach the renderer.") }
        session.addOutput(out)
        session.commitConfiguration()
        output = out
        renderer.clock = session.synchronizationClock
        renderer.setLook(looks[lookIdx])
        renderer.setMetalFX(args.contains("--metalfx") ? true : args.contains("--no-metalfx") ? false
                             : UserDefaults.standard.object(forKey: "metalfx") as? Bool ?? true)
        if smoothOn { enableSmooth(true, announce: false) }
        setOverlay(args.contains("--overlay") || UserDefaults.standard.bool(forKey: "overlay"))

        // Window: native macOS full screen (enables direct-to-display + Game Mode).
        let screen = chooseScreen()
        let frame = NSRect(x: screen.frame.midX - 640, y: screen.frame.midY - 360, width: 1280, height: 720)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false, screen: screen)
        window.title = "CaptureLive"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.isOpaque = true
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.delegate = self
        view = VideoView(frame: NSRect(origin: .zero, size: frame.size))
        // The Metal layer IS the view's layer (no parent/sibling layers), so full screen can go
        // direct-to-display and skip the window compositor's extra frame.
        view.layer = renderer.layer
        view.wantsLayer = true
        view.metalLayer = renderer.layer
        view.fullRes = { [weak self] in self?.renderer.metalFXOn ?? false }
        view.onWidth = { [weak self] w in self?.renderer.viewWidthPoints = w }
        view.onKey = { [weak self] e in self?.key(e) }
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
            self?.screenChanged()
        }
        screenChanged()
        // Log when the window is hidden/shown (another app or Space in front), to tell real freezes apart
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
            guard let w = self?.window else { return }
            log("Window \(w.occlusionState.contains(.visible) ? "visible" : "hidden")")
        }
        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        if args.contains("--cover") { coverWholeScreen(true) } else { window.toggleFullScreen(nil) }
        NSCursor.setHiddenUntilMouseMoves(true)
        // Refresh-timed release of the one-frame mailbox (see MetalRenderer.vsyncTick).
        let link = view.displayLink(target: self, selector: #selector(refreshTick(_:)))
        link.add(to: .main, forMode: .common)

        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated, .latencyCritical], reason: "Showing capture card")
        log("Look: \(looks[lookIdx].name) | MetalFX: \(renderer.metalFXOn ? "on" : "off") | Smooth: \(smoothOn ? "\(smoothTarget)" : "off") | V-Sync: \(startTear ? "off (tearing allowed)" : "on, mailbox (no tearing)")")

        // Hold the device lock across startRunning so the session can't replace our 60 fps format.
        DispatchQueue.global(qos: .userInteractive).async {
            try? video.lockForConfiguration()
            if let (fmt, range) = chosen {
                video.activeFormat = fmt
                video.activeVideoMinFrameDuration = range.minFrameDuration
                video.activeVideoMaxFrameDuration = range.minFrameDuration
            }
            self.session.startRunning()
            if let (_, range) = chosen {
                video.activeVideoMinFrameDuration = range.minFrameDuration
                video.activeVideoMaxFrameDuration = range.minFrameDuration
            }
            video.unlockForConfiguration()
            let d = CMVideoFormatDescriptionGetDimensions(video.activeFormat.formatDescription)
            log("Video: \(video.localizedName) — \(fourCC(video.activeFormat)) \(d.width)x\(d.height) @ \(String(format: "%.0f", 1 / CMTimeGetSeconds(video.activeVideoMinFrameDuration))) fps")
            DispatchQueue.main.async { self.applyCardFPS() }   // startup resets the card to 60; apply the chosen rate now
            if traceSeconds > 0 {   // give Smooth's engine time to load, then record
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { trace.start(seconds: traceSeconds) }
            }
        }
    }

    /// Switch the card between formats at runtime (Smooth needs 420v; normal mode prefers yuvs, ~5 ms faster).
    func applyCaptureFormat(_ want: String) {
        guard let video = video, let out = output, let (fmt, range) = pickFormat(video, want) else { return }
        captureConfigQueue.async {
            let pf: OSType = fourCC(fmt) == "420v" ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_422YpCbCr8_yuvs
            self.session.beginConfiguration()
            do {
                try video.lockForConfiguration()
                video.activeFormat = fmt
                video.activeVideoMinFrameDuration = range.minFrameDuration
                video.activeVideoMaxFrameDuration = range.minFrameDuration
                out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pf]
                self.session.commitConfiguration()
                video.activeVideoMinFrameDuration = range.minFrameDuration
                video.activeVideoMaxFrameDuration = range.minFrameDuration
                video.unlockForConfiguration()
            } catch { self.session.commitConfiguration() }
            log("Capture format: \(fourCC(video.activeFormat))")
        }
    }

    func smoothLabel() -> String { "Smooth \(smoothTarget) fps" + (smoothTarget == 60 && card30 ? " (card 30)" : "") }

    /// Card frame rate: 60 (normal) or 30 (option for Smooth 60: the card itself sends one copy of each
    /// 30 fps game frame, so no repeat detection is needed and pairs are exactly 33 ms apart).
    func setCardFPS(_ fps: Int) {
        guard let video = video else { return }
        captureConfigQueue.async {
            guard let fmt = video.activeFormat as AVCaptureDevice.Format?,
                  let range = fmt.videoSupportedFrameRateRanges.min(by: { abs($0.maxFrameRate - Double(fps)) < abs($1.maxFrameRate - Double(fps)) })
            else { return }
            do {
                try video.lockForConfiguration()
                video.activeVideoMinFrameDuration = range.minFrameDuration
                video.activeVideoMaxFrameDuration = range.minFrameDuration
                video.unlockForConfiguration()
                log(String(format: "Card input: %.0f fps", range.maxFrameRate))
            } catch { log("Card input: couldn't set \(fps) fps") }
        }
        renderer.setCard30(fps == 30)
    }
    /// Card at 30 only while Smooth 60 is on and the option is enabled; 60 otherwise.
    func applyCardFPS() { setCardFPS(smoothOn && smoothTarget == 60 && card30 ? 30 : 60) }

    func enableSmooth(_ on: Bool, announce: Bool) {
        guard !on || SmoothEngine.supported else { showToast("Smooth isn't supported on this Mac"); return }
        smoothOn = on
        UserDefaults.standard.set(on, forKey: "smooth")
        log("Smooth: \(on ? "\(smoothTarget)" : "off")")
        defer { applyCardFPS() }
        if !on {
            renderer.setSmooth(false)
            UserDefaults.standard.set(0, forKey: "smoothTarget")
            if announce { showToast("Smooth off") }
            return
        }
        renderer.setSmoothTarget(smoothTarget)
        UserDefaults.standard.set(smoothTarget, forKey: "smoothTarget")
        renderer.setSmooth(true)
        let eng = renderer.smoothEngine ?? SmoothEngine()
        renderer.smoothEngine = eng
        if eng.ready { if announce { showToast(smoothLabel()) }; return }
        if announce { showToast("Smooth: loading…") }
        eng.start { ok, err in
            DispatchQueue.main.async {
                if ok { if self.smoothOn { self.showToast(self.smoothLabel()) } }
                else { log("Smooth: failed to start: \(err ?? "?")"); self.showToast("Smooth failed to start") }
            }
        }
    }

    // MARK: Help panel (H)

    var helpVisible = false
    func refreshHelp() {
        guard helpVisible else { renderer.setHelp(nil, 0, 0, .zero); return }
        let screens = NSScreen.screens.count
        let rows: [(key: String, what: String, now: String)] = [
            ("H", "Show / hide these keys", ""),
            ("F", "Full screen on / off", window.styleMask.contains(.fullScreen) ? "full screen" : "window"),
            ("M", "Move to the next screen", screens > 1 ? (window.screen?.localizedName ?? "") : "1 screen"),
            ("G", "Smooth frame generation: off → 60 → 45", smoothOn ? "\(smoothTarget) fps" : "off"),
            ("T", "Tearing: none (V-Sync) ↔ lowest lag", renderer.layer.displaySyncEnabled ? "no tearing" : "lowest lag"),
            ("I", "Smooth 60 card input: 30 (most even) ↔ 60 (low delay)", card30 ? "30 fps" : "60 fps"),
            ("U", "MetalFX upscaling", renderer.metalFXSupported ? (renderer.metalFXOn ? "on" : "off") : "n/a"),
            ("C", "Colour look: Pop → Vivid → Punchy → Natural", looks[lookIdx].name),
            ("P", "Performance overlay (FPS graph)", metrics.enabled ? "on" : "off"),
            ("Q", "Quit (Esc works too)", ""),
        ]
        let (d, w, h, size) = HelpPainter.paint(rows)
        renderer.setHelp(d, w, h, size)
    }

    /// Experiment (--cover only, NOT the default): a borderless window over the ENTIRE panel, notch included.
    /// macOS's own full screen keeps windows below the notch (1470x923 of 1470x956 pt), which looked like it
    /// blocked direct-to-display. Measured: cover mode was SLOWER (hand-over→screen 45–58 ms vs 32 ms), so
    /// native full screen stays.
    var covering = false
    func coverWholeScreen(_ on: Bool) {
        guard let sc = window.screen ?? NSScreen.main else { return }
        covering = on
        if on {
            window.styleMask = [.borderless]
            window.level = .normal
            NSApp.presentationOptions = [.hideDock, .hideMenuBar]
            window.setFrame(sc.frame, display: true)
        } else {
            NSApp.presentationOptions = []
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView]
            window.setFrame(NSRect(x: sc.frame.midX - 640, y: sc.frame.midY - 360, width: 1280, height: 720), display: true)
        }
        window.makeKeyAndOrderFront(nil); window.makeFirstResponder(view)
        log("Cover mode: \(on ? "on" : "off") — window \(Int(window.frame.width))x\(Int(window.frame.height)) pt")
    }

    // MARK: Screens

    /// Saved screen if connected, else the biggest external monitor, else the main screen.
    func chooseScreen() -> NSScreen {
        let screens = NSScreen.screens
        if let name = UserDefaults.standard.string(forKey: "screen"), let s = screens.first(where: { $0.localizedName == name }) { return s }
        func builtin(_ s: NSScreen) -> Bool {
            CGDisplayIsBuiltin(s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0) != 0
        }
        return screens.filter { !builtin($0) }.max { $0.frame.width * $0.backingScaleFactor < $1.frame.width * $1.backingScaleFactor }
            ?? NSScreen.main ?? screens[0]
    }

    /// MetalFX per screen: helps on uneven scales (MacBook 1.53x); on a 4K panel (exact 2x) sharp integer
    /// scaling looks clean and costs nothing, while MetalFX at 4K needs a whole refresh of GPU time.
    func metalFXDefault(for sc: NSScreen) -> Bool {
        if args.contains("--metalfx") { return true }
        if args.contains("--no-metalfx") { return false }
        if let v = UserDefaults.standard.object(forKey: "metalfx." + sc.localizedName) as? Bool { return v }
        let w = sc.frame.width * sc.backingScaleFactor, h = sc.frame.height * sc.backingScaleFactor
        let k = min(w / 1920, h / 1080)
        return !(abs(k - k.rounded()) < 0.01 && k >= 2)
    }

    func screenChanged() {
        guard let sc = window.screen else { return }
        renderer.setScreenWide(sc.canRepresent(.p3))
        renderer.setMetalFX(metalFXDefault(for: sc))
        view.needsLayout = true
        let k = sc.frame.width * sc.backingScaleFactor / 1920
        log("MetalFX on this screen: \(renderer.metalFXOn ? "on" : (abs(k - k.rounded()) < 0.01 && k >= 2 ? "off (sharp integer scaling)" : "off (display scaling)"))")
        let px = "\(Int(sc.frame.width * sc.backingScaleFactor))x\(Int(sc.frame.height * sc.backingScaleFactor))"
        log("Screen: \(sc.localizedName) \(px) @ \(sc.maximumFramesPerSecond) Hz, \(sc.canRepresent(.p3) ? "wide colour (P3)" : "sRGB colour")")
        refreshHelp()
    }

    private var pendingScreen: NSScreen?
    func moveToNextScreen() {
        let screens = NSScreen.screens
        guard screens.count > 1, let cur = window.screen, let i = screens.firstIndex(of: cur) else { showToast("Only one screen connected"); return }
        let target = screens[(i + 1) % screens.count]
        UserDefaults.standard.set(target.localizedName, forKey: "screen")
        if window.styleMask.contains(.fullScreen) { pendingScreen = target; window.toggleFullScreen(nil) }   // exit, then move
        else { place(on: target) }
    }
    private func place(on s: NSScreen) {
        window.setFrame(NSRect(x: s.frame.midX - 640, y: s.frame.midY - 360, width: 1280, height: 720), display: true)
        window.toggleFullScreen(nil)
        showToast("Moved to \(s.localizedName)")
    }
    func windowDidEnterFullScreen(_ n: Notification) {
        if let sc = window.screen {
            log("Full screen: window \(Int(window.frame.width))x\(Int(window.frame.height)) pt at y=\(Int(window.frame.minY)) | screen \(Int(sc.frame.width))x\(Int(sc.frame.height)) pt | safe-area top inset \(Int(sc.safeAreaInsets.top)) pt")
        }
    }
    func windowDidExitFullScreen(_ n: Notification) {
        if let s = pendingScreen { pendingScreen = nil; DispatchQueue.main.async { self.place(on: s) } }
    }

    /// Performance overlay: collect metrics and repaint ~10x/s only while visible.
    func setOverlay(_ on: Bool) {
        metrics.enabled = on
        renderer.setOverlay(visible: on)
        overlayTimer?.invalidate(); overlayTimer = nil
        guard on else { return }
        overlayTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let snap = metrics.snapshot(smooth: self.smoothOn)
            var modes = [looks[self.lookIdx].name]
            if self.renderer.metalFXOn { modes.append("MetalFX") }
            if self.smoothOn { modes.append("Smooth \(self.smoothTarget)" + (self.card30 && self.smoothTarget == 60 ? " card30" : "")) }
            modes.append(self.renderer.layer.displaySyncEnabled ? "no-tear" : "tearing")
            let (data, w, h) = OverlayPainter.paint(snap, modes: modes.joined(separator: " · "), smooth: self.smoothOn)
            self.renderer.updateOverlay(data, w, h)
            // Debug: save one painted overlay as PNG after a few seconds (--overlay-dump)
            if args.contains("--overlay-dump"), snap.shownHist.count == 40 {
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                if let prov = CGDataProvider(data: data as CFData),
                   let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs,
                                     bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                     provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                   let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/CaptureLive-overlay.png") as CFURL,
                                                              "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
                    log("Overlay snapshot saved")
                }
            }
        }
        RunLoop.main.add(overlayTimer!, forMode: .common)
    }

    @objc func refreshTick(_ link: CADisplayLink) {
        trace.ev("tick", CACurrentMediaTime(), link.timestamp, link.targetTimestamp)
        stats.tick(link.timestamp, link.targetTimestamp)
        renderer.noteTick(target: link.targetTimestamp, period: link.targetTimestamp - link.timestamp)
        let r = renderer
        r.renderQueue.async { r.vsyncTick() }
    }

    func showToast(_ text: String) {
        toast?.removeFromSuperlayer()
        let t = CATextLayer()
        t.string = text
        t.font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        t.fontSize = 22
        t.alignmentMode = .center
        t.foregroundColor = NSColor.white.cgColor
        t.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor
        t.cornerRadius = 10
        t.contentsScale = window.backingScaleFactor
        t.frame = CGRect(x: view.bounds.midX - 140, y: view.bounds.maxY - 90, width: 280, height: 40)
        view.layer?.addSublayer(t)
        toast = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.toast === t { t.removeFromSuperlayer(); self?.toast = nil }   // remove so nothing sits over the video
        }
    }

    func key(_ e: NSEvent) {
        defer { if e.keyCode != 4 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.refreshHelp() } } }
        switch e.keyCode {
        case 12, 53: NSApp.terminate(nil)                 // Q, Esc
        case 3: window.toggleFullScreen(nil)              // F
        case 46: moveToNextScreen()                       // M
        case 4: helpVisible.toggle(); refreshHelp()       // H
        case 34:                                          // I: Smooth 60 card input 30 ↔ 60
            card30.toggle()
            UserDefaults.standard.set(card30, forKey: "card30")
            applyCardFPS()
            showToast(card30 ? "Card 30 fps: most even" : "Card 60 fps: lowest delay")
        case 35:                                          // P
            setOverlay(!metrics.enabled)
            UserDefaults.standard.set(metrics.enabled, forKey: "overlay")
        case 32:                                          // U
            guard renderer.metalFXSupported else { showToast("MetalFX isn't supported on this Mac"); break }
            let on = !renderer.metalFXOn
            renderer.setMetalFX(on)
            UserDefaults.standard.set(on, forKey: "metalfx." + (window.screen?.localizedName ?? "?"))
            view.needsLayout = true; view.layoutSubtreeIfNeeded()
            showToast(on ? "MetalFX upscaling on" : "MetalFX upscaling off")
            log("MetalFX: \(on ? "on" : "off")")
        case 5:                                           // G: off → 60 → 45 → off
            if !smoothOn { smoothTarget = 60; enableSmooth(true, announce: true) }
            else if smoothTarget == 60 { smoothTarget = 45; enableSmooth(true, announce: true) }
            else { enableSmooth(false, announce: true) }
        case 17:                                          // T
            let on = renderer.layer.displaySyncEnabled    // currently V-Sync on -> switch to tearing
            renderer.setTear(on)
            UserDefaults.standard.set(on, forKey: "tear")
            showToast(on ? "Lowest lag (may tear)" : "No tearing")
            log("Tearing: \(on ? "allowed" : "off")")
        case 8:                                           // C
            lookIdx = (lookIdx + 1) % looks.count
            renderer.setLook(looks[lookIdx])
            UserDefaults.standard.set(looks[lookIdx].name, forKey: "look.v2")
            showToast("Look: \(looks[lookIdx].name)")
            log("Look: \(looks[lookIdx].name)")
        default: break
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { trace.write(); session.stopRunning() }
}

// One-time: carry settings over from the app's earlier name ("PS5 Live", id local.arshad.ps5live)
if !UserDefaults.standard.bool(forKey: "migrated.ps5live"),
   let old = UserDefaults.standard.persistentDomain(forName: "local.arshad.ps5live") {
    for (k, v) in old where UserDefaults.standard.object(forKey: k) == nil { UserDefaults.standard.set(v, forKey: k) }
    UserDefaults.standard.set(true, forKey: "migrated.ps5live")
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
