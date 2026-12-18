import AVFoundation
import AppKit
import IOKit
import MetalKit

let cyan = NSColor(srgbRed: 0.22, green: 0.81, blue: 1, alpha: 1)
let ice = NSColor(srgbRed: 0.86, green: 1, blue: 1, alpha: 1)
let gold = NSColor(srgbRed: 1, green: 0.73, blue: 0.42, alpha: 1)
let ink = NSColor(srgbRed: 0.006, green: 0.031, blue: 0.072, alpha: 1)
let tau = 2 * Double.pi

func fail(_ message: String) -> Never {
    fputs("\(message)\n", stderr)
    exit(EXIT_FAILURE)
}

func requireResource<T>(_ resource: T?, _ name: String) -> T {
    guard let resource else { fail("Unavailable resource: \(name)") }
    return resource
}

struct Meter {
    let title: String
    let detail: String
    let fraction: Double?
    var value: String {
        fraction.map { String(format: "%.1f%%", $0 * 100) } ?? "—"
    }
}

private func gpuProperty(_ gpu: io_service_t, _ key: String) -> Any? {
    guard gpu != 0 else { return nil }
    return IORegistryEntryCreateCFProperty(gpu, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

struct HardwareSample {
    let cpu: Ticks?
    let cores: [Ticks]
    let memoryParts: [UInt64]
    let stats: [String: NSNumber]?
    let seconds: Int
    let activeProcessors: Int
    let thermal: String

    init(gpu: io_service_t) {
        let info = ProcessInfo.processInfo
        seconds = Int(info.systemUptime)
        activeProcessors = info.activeProcessorCount
        var ticks = Ticks()
        cpu = readTicks(&ticks) == 0 ? nil : ticks
        var snapshots = [Ticks](repeating: Ticks(), count: info.processorCount)
        let count = Int(readCoreTicks(&snapshots, natural_t(info.processorCount)))
        cores = Array(snapshots.prefix(count))
        var usage = MemoryUsage()
        memoryParts = readMemory(&usage) != 0 && info.physicalMemory > 0 ? [usage.active, usage.wired, usage.compressed] : []
        stats = gpuProperty(gpu, "PerformanceStatistics") as? [String: NSNumber]
        switch ProcessInfo.processInfo.thermalState {
            case .nominal: thermal = "NOMINAL"
            case .fair: thermal = "FAIR"
            case .serious: thermal = "SERIOUS"
            case .critical: thermal = "CRITICAL"
            @unknown default: thermal = "—"
        }
    }
}

final class Overlay: NSWindow {
    let atmosphere = Atmosphere(frame: .zero)
    override var canBecomeKey: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            NSApp.terminate(nil)
        } else {
            super.keyDown(with: event)
        }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "q" {
            NSApp.terminate(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class Atmosphere: NSView {
    let hud = HUD(frame: .zero, device: requireResource(MTLCreateSystemDefaultDevice(), "Metal device"))

    // Keep the wide glows on a separate backing layer between frames
    override func draw(_ dirtyRect: NSRect) {
        let c = NSGraphicsContext.current!.cgContext
        c.clear(bounds)
        c.translateBy(x: bounds.midX, y: bounds.midY)
        c.scaleBy(x: hud.zoom, y: hud.zoom)
        func light(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double, _ color: NSColor) {
            c.saveGState()
            c.translateBy(x: x, y: y)
            c.scaleBy(x: rx, y: ry)
            let gradient = CGGradient(
                colorsSpace: nil,
                colors: [
                    color.cgColor,
                    color.withAlphaComponent(color.alphaComponent * 0.76).cgColor,
                    color.withAlphaComponent(0).cgColor,
                ] as CFArray, locations: [0, 0.5, 1])!
            c.drawRadialGradient(
                gradient, startCenter: .zero, startRadius: 0,
                endCenter: .zero, endRadius: 1, options: [])
            c.restoreGState()
        }
        light(0, 0, 490, 445, ink.withAlphaComponent(0.91))
        light(0, 0, 204, 204, NSColor(srgbRed: 0, green: 0.27, blue: 0.69, alpha: 0.47))
        for side in [-1.0, 1.0] {
            for level in [-1.0, 1.0] {
                light(
                    hud.reach * side, hud.rise * level, 325 * hud.unit, 299 * hud.unit,
                    ink.withAlphaComponent(0.84))
            }
        }
    }
}

final class HUD: MTKView {
    var renderer: Renderer!
    var start = CACurrentMediaTime()
    enum Section: Int {
        case system = 2
        case cores, gpu, ram
    }
    var lastFrame = CACurrentMediaTime()
    var metric = 0
    var metricRows = [CGRect]()
    var displayPixels = CGSize.zero
    var memoryParts = [UInt64]()
    var gpuHistory = [[Double?]]()
    var portrait: Bool { displayPixels.height > displayPixels.width * 1.08 }
    var zoom: Double {
        portrait
            ? min(bounds.width / 840, bounds.height / 1460)
            : min(bounds.width / 1440, bounds.height / 900)
    }
    var reach: Double { portrait ? 210 : min(608, bounds.midX / zoom - 224) }
    var rise: Double { portrait ? 490 : 216 }
    var unit: Double { portrait ? 0.91 : 1 }
    var cameraButton = CGRect.zero
    var look = CGPoint.zero

    let preview = AVCaptureVideoPreviewLayer()
    let captureQueue = DispatchQueue(label: "Jarvis.camera")
    let discovery = AVCaptureDevice.DiscoverySession(
        deviceTypes: [AVCaptureDevice.DeviceType.continuityCamera], mediaType: .video, position: .unspecified)
    var cameraNotice = ""
    var requestingCamera = false

    func stopCamera(_ session: AVCaptureSession) {
        NotificationCenter.default.removeObserver(self, name: AVCaptureSession.runtimeErrorNotification, object: session)
        preview.isHidden = true
        preview.session = nil
        captureQueue.async(execute: DispatchWorkItem(block: session.stopRunning))
    }

    @objc nonisolated func cameraFailed(_ notification: Notification) {
        guard let session = notification.object as? AVCaptureSession else { return }
        let id = ObjectIdentifier(session)
        Task { @MainActor in
            guard let current = preview.session, ObjectIdentifier(current) == id else { return }
            stopCamera(current)
            cameraNotice = "CAMERA UNAVAILABLE"
        }
    }

    func toggleCamera() {
        if let session = preview.session {
            stopCamera(session)
            return
        }
        guard let device = discovery.devices.first else {
            cameraNotice = "NO CONTINUITY CAMERA"
            return
        }
        requestingCamera = true
        cameraNotice = ""
        Task { @MainActor in
            defer { requestingCamera = false }
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                cameraNotice = "ACCESS DENIED"
                return
            }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                let session = AVCaptureSession()
                guard session.canAddInput(input) else {
                    cameraNotice = "INPUT UNAVAILABLE"
                    return
                }
                session.addInput(input)
                NotificationCenter.default.addObserver(
                    self, selector: #selector(cameraFailed(_:)),
                    name: AVCaptureSession.runtimeErrorNotification, object: session)
                preview.session = session
                preview.isHidden = false
                captureQueue.async(execute: DispatchWorkItem(block: session.startRunning))
            } catch {
                cameraNotice = "CAMERA UNAVAILABLE"
            }
        }
    }

    @objc func configureScreen(_ notification: Notification? = nil) {
        guard let screen = window?.screen ?? NSScreen.main else { return }
        fit(screen)
    }

    func fit(_ screen: NSScreen) {
        // Display mode dimensions are pixels. Window placement uses global AppKit points
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        if let number, let mode = CGDisplayCopyDisplayMode(number.uint32Value) {
            displayPixels = CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
        } else {
            displayPixels = screen.convertRectToBacking(screen.frame).size
        }
        preferredFramesPerSecond = screen.maximumFramesPerSecond
        window?.setFrame(screen.frame, display: true)
    }

    var sampled = -Double.infinity
    var previous: Ticks?
    var previousCores = [Ticks]()
    var cores = [Double?]()
    var coreHistory = [[Double?]]()
    var trackingAngle: Double?
    var meters = [Meter]()
    var history = [[Double?]]()
    let gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
    var chip = ""
    var uptime = ""
    deinit { if gpu != 0 { IOObjectRelease(gpu) } }

    override var isOpaque: Bool { false }
    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let p = convert(event.locationInWindow, from: nil)
        let local = CGPoint(x: (p.x - bounds.midX) / zoom, y: (p.y - bounds.midY) / zoom)
        if let index = metricRows.firstIndex(where: { $0.contains(local) }) {
            metric = index
            needsDisplay = true
        } else if !requestingCamera && cameraButton.contains(local) {
            toggleCamera()
            needsDisplay = true
        }
    }

    var thermal = ""
    func sample(_ reading: HardwareSample) {
        let info = ProcessInfo.processInfo
        func fraction(_ ticks: Ticks, _ old: Ticks) -> Double? {
            let busy =
                Double(ticks.user &- old.user) + Double(ticks.system &- old.system)
                + Double(ticks.nice &- old.nice)
            let total = busy + Double(ticks.idle &- old.idle)
            return total > 0 ? busy / total : nil
        }
        let cpu = reading.cpu.flatMap { now in previous.flatMap { fraction(now, $0) } }
        previous = reading.cpu
        cores = reading.cores.indices.map { i in
            previousCores.indices.contains(i) ? fraction(reading.cores[i], previousCores[i]) : nil
        }
        previousCores = reading.cores
        let ram = info.physicalMemory
        memoryParts = reading.memoryParts
        let hasRAM = !memoryParts.isEmpty
        let memory = memoryParts.reduce(0, +)
        let stats = reading.stats
        thermal = reading.thermal
        func utilization(_ name: String) -> Double? {
            guard let n = stats?["\(name) Utilization %"]?.doubleValue, (0 ... 100).contains(n) else { return nil }
            return n / 100
        }
        let load = utilization("Device")
        let renderer = utilization("Renderer")
        let tiler = utilization("Tiler")
        func percent(_ x: Double?) -> String {
            x.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
        }
        chip = (gpuProperty(gpu, "model") as? String)?.uppercased() ?? ""
        let gpuCores = (gpuProperty(gpu, "gpu-core-count") as? NSNumber).map { "\($0) CORES" } ?? ""
        let seconds = reading.seconds
        uptime = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        meters = [
            Meter(title: "CPU", detail: "\(reading.activeProcessors) LOGICAL CORES", fraction: cpu),
            Meter(title: "GPU", detail: gpuCores, fraction: load),
            Meter(title: "RAM", detail: "ACTIVE + WIRED + COMP.", fraction: hasRAM ? Double(memory) / Double(ram) : nil),
        ]
        captions = [
            "SYSTEM + USER + NICE",
            "RENDER \(percent(renderer))    TILER \(percent(tiler))",
            hasRAM ? "\(size(memory)) / \(size(ram)) GiB" : "UNAVAILABLE",
        ]
        gpuHistory.append([load, renderer, tiler])
        coreHistory.append(cores)
        history.append(meters.map(\.fraction))
        if history.count > 60 {
            history.removeFirst()
            coreHistory.removeFirst()
            gpuHistory.removeFirst()
        }
    }

    func size(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_073_741_824) }

    var captions = [String]()
    override func draw(_ dirtyRect: NSRect) {
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        let now = CACurrentMediaTime()
        if now - sampled >= 1 {
            sample(HardwareSample(gpu: gpu))
            sampled = now
        }
        let frame = prepareFrame(now: now, pixels: drawable.texture.width)
        let command = renderer.encode(pass, frame)
        command.present(drawable)
        command.commit()
    }

    func prepareFrame(now: Double, pixels: Int) -> Uniforms {
        var c = Plot()
        renderer.items.removeAll(keepingCapacity: true)
        metricRows.removeAll(keepingCapacity: true)
        cameraButton = .zero
        let scale = zoom
        let t = now - start
        let step = min(1, (now - lastFrame) * 3.4)
        lastFrame = now
        let mouse = recording ? CGPoint(x: bounds.midX, y: bounds.midY) : convert(window!.mouseLocationOutsideOfEventStream, from: nil)
        let cursor = CGPoint(x: (mouse.x - bounds.midX) / scale, y: (mouse.y - bounds.midY) / scale)
        let follow = min(1, step * 2)
        look.x += (max(-1, min(1, cursor.x / 580)) - look.x) * follow
        look.y += (max(-1, min(1, cursor.y / 380)) - look.y) * follow
        func ramp(_ delay: Double, _ duration: Double) -> Double {
            let x = min(1, max(0, (t - delay) / duration))
            return x * x * (3 - 2 * x)
        }
        func point(_ r: Double, _ a: Double) -> CGPoint {
            CGPoint(x: r * cos(a), y: r * sin(a))
        }
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }
        let mist = NSColor(srgbRed: 0.57, green: 0.78, blue: 0.86, alpha: 1)
        let blue = NSColor(srgbRed: 0.085, green: 0.49, blue: 0.98, alpha: 1)
        let dim = cyan.withAlphaComponent(0.34)
        let hair = cyan.withAlphaComponent(0.19)

        // Key motion by the element's role, not its draw order or changing numeric value
        func motion(_ pivot: CGPoint, _ key: Int) -> SIMD4<Float> {
            let seed = (key &* 7919 &+ c.state.lane &* 257) & 0x7fffff
            return SIMD4(Float(pivot.x), Float(pivot.y), Float(c.state.launch), Float(seed))
        }
        func tint(_ color: NSColor) -> SIMD4<Float> {
            SIMD4(
                Float(color.redComponent), Float(color.greenComponent), Float(color.blueComponent),
                Float(color.alphaComponent * c.state.opacity))
        }
        func emit(
            _ center: CGPoint, _ axis: CGPoint, _ other: CGPoint, _ kind: Float, _ rgba: SIMD4<Float>,
            _ entry: SIMD4<Float>, cell: Float = 0
        ) {
            renderer.items.append(
                Shape(
                    centerAxis: SIMD4(Float(center.x), Float(center.y), Float(axis.x), Float(axis.y)),
                    normalStyle: SIMD4(Float(other.x), Float(other.y), kind, cell),
                    tint: rgba, flight: entry))
        }
        func segment(_ a: CGPoint, _ b: CGPoint, _ rgba: SIMD4<Float>, _ width: Double, _ entry: SIMD4<Float>) {
            let x = (b.x - a.x) / 2
            let y = (b.y - a.y) / 2
            let r = sqrt(x * x + y * y)
            if r == 0 { return }
            let center = p(a.x + x, a.y + y)
            if c.state.orbit && center.y < -0.08 * abs(center.x) && center.x * center.x + center.y * center.y > 264 * 264 { return }
            let w = width * 0.5 / r
            emit(center, p(x, y), p(-y * w, x * w), 0, rgba, entry)
        }
        func line(_ points: [CGPoint], _ color: NSColor, _ width: Double = 1, key: Int = #line) {
            let a = points[0].applying(c.state.transform)
            let b = points[1].applying(c.state.transform)
            segment(a, b, tint(color), width, motion(p((a.x + b.x) / 2, (a.y + b.y) / 2), key))
        }
        func arc(_ r: Double, _ a: Double, _ length: Double, _ width: Double, _ color: NSColor, key: Int = #line) {
            let count = max(1, Int(ceil(length * sqrt(r) * 1.45)))
            let transform = c.state.transform
            let entry = motion(point(r, a + length / 2).applying(transform), key)
            let rgba = tint(color)
            var previous = point(r, a).applying(transform)
            for i in 1 ... count {
                let q = point(r, a + length * Double(i) / Double(count)).applying(transform)
                if !c.state.dashed || i % 2 == 0 {
                    segment(previous, q, rgba, width, entry)
                }
                previous = q
            }
        }
        func text(
            _ value: String, _ x: Double, _ y: Double, _ size: Double, _ color: NSColor,
            _ tracking: Double = 1, align: Double = 0.5, limit: Double = .infinity, key: Int = #line
        ) {
            let table = renderer.glyphs[size >= 22 ? 1 : 0]
            let transform = c.state.transform
            let width = value.reduce(0.0) { $0 + table[$1]!.advance * size + tracking }
            let fit = min(1, limit / width)
            let axis = p(transform.a * size * 0.8 * fit, transform.b * size * 0.8 * fit)
            let normal = p(transform.c * size * 0.8, transform.d * size * 0.8)
            var pos = -width * align
            var token = 0
            var startOfWord = true
            var entry = SIMD4<Float>.zero
            let rgba = tint(color)
            for character in value {
                let glyph = table[character]!
                let advance = glyph.advance * size
                let center = p(x + (pos + advance / 2) * fit, y).applying(transform)
                pos += advance + tracking
                if character == " " {
                    startOfWord = true
                    continue
                }
                let symbol = !character.isLetter && !character.isNumber && character != "."
                if startOfWord || symbol || tracking > 5 {
                    entry = motion(center, key + token * 1009)
                    token += 1
                }
                startOfWord = symbol
                emit(center, axis, normal, 4, rgba, entry, cell: glyph.cell)
            }
        }
        func polygon(_ points: [CGPoint], _ color: NSColor) {
            let a = points[0].applying(c.state.transform)
            let b = points[1].applying(c.state.transform)
            let d = points[2].applying(c.state.transform)
            let center = p((b.x + d.x) / 2, (b.y + d.y) / 2)
            emit(
                center, p((b.x - a.x) / 2, (b.y - a.y) / 2), p((d.x - a.x) / 2, (d.y - a.y) / 2),
                3, tint(color), motion(center, 37))
        }
        func disc(_ at: CGPoint, _ rx: Double, _ ry: Double, _ color: NSColor, _ kind: Float, _ key: Int) {
            let matrix = c.state.transform
            let center = at.applying(matrix)
            emit(
                center, p(matrix.a * rx, matrix.b * rx), p(matrix.c * ry, matrix.d * ry),
                kind, tint(color), motion(center, key))
        }
        func dot(_ at: CGPoint, _ radius: Double, _ color: NSColor, key: Int = #line) {
            disc(at, radius, radius, color, 1, key)
        }
        func haze(_ at: CGPoint, _ rx: Double, _ ry: Double, _ color: NSColor, key: Int = #line) {
            disc(at, rx, ry, color, 2, key)
        }
        func spark(_ at: CGPoint, _ color: NSColor, _ r: Double = 2.4, key: Int = #line) {
            haze(at, r * 6, r * 6, color.withAlphaComponent(0.68), key: key)
            line([p(at.x - 8 * r, at.y), p(at.x + 8 * r, at.y)], color.withAlphaComponent(0.55), 0.6, key: key)
            dot(at, r, ice, key: key)
        }
        func thread(
            _ a: CGPoint, _ b: CGPoint, _ u: CGPoint, _ v: CGPoint, _ color: NSColor,
            _ width: Double = 1, phase: Double? = nil, key: Int = #line
        ) {
            func position(_ k: Double) -> CGPoint {
                let h = 1 - k
                func component(_ start: Double, _ end: Double, _ first: Double, _ last: Double) -> Double {
                    h * h * h * start + 3 * h * h * k * first + 3 * h * k * k * last + k * k * k * end
                }
                return p(component(a.x, b.x, u.x, v.x), component(a.y, b.y, u.y, v.y))
            }
            let transform = c.state.transform
            let entry = motion(position(0.5).applying(transform), key)
            let rgba = tint(color)
            var previous = a.applying(transform)
            for i in 1 ... 32 {
                let q = position(Double(i) / 32).applying(transform)
                segment(previous, q, rgba, width, entry)
                previous = q
            }
            if let phase { dot(position(phase - floor(phase)), 1.6, ice, key: key + 1) }
        }
        let ignite = ramp(0, 0.55)
        let build = ramp(0.96, 1.5)
        let lock = ramp(1.54, 1.3)
        let scan = ramp(1.4, 3)
        let pulse = sin(t * 2.2)
        func begin(_ section: Section, _ center: CGPoint) {
            c.push()
            c.state.launch = 1.26 + Double(section.rawValue - 2) * 0.2
            c.translate(center.x, center.y)
            c.scale(unit, unit)
        }
        func beacon(_ section: Section, _ title: String, _ x: Double, _ y: Double) {
            c.push()
            c.state.lane = section.rawValue * 31
            c.translate(x, y)
            arc(15, 0.8, 4.8, 1.2, gold)
            arc(19, 2 + 0.4 * sin(t), 1.45, 2, gold)
            haze(.zero, 32, 32, gold.withAlphaComponent(0.35))
            text("0\(section.rawValue)", 0, 0, 11, ice, 0.2)
            text(title, 26, 0, 13, gold, 2.8, align: 0)
            c.pop()
        }
        let resources = p(-reach, rise)
        let arrayCenter = p(-reach + 14, -rise)
        let memoryCenter = p(reach - 22, rise)
        let graphicsCenter = p(reach, -rise)
        // Project the paths through the same tilted plane as their moving points
        c.push()
        c.state.opacity = lock
        c.state.launch = 0.7
        c.push()
        c.state.orbit = true
        let plane = portrait ? 0.32 : 0.16
        for i in 0 ..< 5 {
            let n = Double(i)
            c.push()
            c.rotate(plane + 0.05 * n + 0.043 * sin(t * 0.26 + n))
            let radius = (portrait ? 316.0 : reach * 0.63) + n * 8
            let ratio = (133 + 10 * n) / radius
            c.scale(1, ratio)
            let startAngle = t * 0.065 + n * 2.1
            c.state.lane = i
            c.state.dashed = i % 2 == 1
            arc(radius, startAngle, 4.7, 1.2, dim)
            arc(radius, startAngle + 4.7, 0.34, 2, cyan.withAlphaComponent(0.65))
            c.translate(radius * cos(startAngle), radius * sin(startAngle))
            c.scale(1, 1 / ratio)
            spark(.zero, i == 1 ? gold : cyan, 1.9)
            c.pop()
        }
        c.pop()
        for i in 1 ... 420 {
            c.state.lane = i
            let j = Double(i)
            let a = j * 2.399963 + 0.012 * t
            let r = 183 + 205 * pow(sin(j * 31.87), 2)
            let x = r * cos(a) + 11 * look.x
            let y = r * sin(a) * 0.94 + 9 * look.y
            if abs(x) < 98 && y > 265 { continue }
            dot(p(x, y), 0.55 + 0.49 * sin(j + t), i % 13 == 0 ? gold : dim)
        }
        c.pop()

        // The core stays visible while the peripheral readouts unfold
        c.push()
        c.translate(8 * look.x, 6 * look.y)
        c.push()
        c.state.opacity = build
        haze(.zero, 143, 143, blue.withAlphaComponent(0.52))
        c.pop()
        // Converging electrical traces collapse into the first neural shell
        if t < 2.1 {
            c.push()
            c.state.opacity = (0.35 + 0.65 * ignite) * (1 - ramp(1.03, 1.07))
            for i in 0 ..< 23 {
                let n = Double(i)
                let phase = n * 2.399963
                let age = ramp(0.024 * Double(i % 13), 0.63 + 0.02 * n)
                let angle = phase + 1.8 * age + 0.41 * t
                let tilt = 0.37 + 0.24 * sin(n * 3.41)
                let color = i % 7 == 2 ? gold : cyan
                var previous: CGPoint?
                for j in 0 ... 21 {
                    let u = Double(j) / 21
                    let radius = 16 + (1 - age) * (135 + 75 * sin(n * 1.83)) + u * (65 + 35 * cos(phase))
                    let a = angle - u * (0.42 + 0.36 * age)
                    let z = sin(a) * radius
                    let depth = 1 / (1 - z / 650)
                    let jitter = sin(phase + Double(j) * 54.1 + t * 23) * sin(u * .pi) * 4
                    let x = radius * cos(a) * depth
                    let y = (z * tilt + 25 * sin(phase) * (1 - age) + jitter) * depth
                    let q = p(x * 0.94 - y * 0.34, y * 0.94 + x * 0.34)
                    if let previous {
                        line([previous, q], color.withAlphaComponent(0.8 * (1 - u)), depth * 1.25)
                    } else {
                        spark(q, color, depth * 1.9)
                    }
                    if j == 7 || j == 14 { dot(q, depth, ice) }
                    previous = q
                }
            }
            c.pop()
        }

        renderer.coreIndex = renderer.items.count

        c.push()
        c.state.opacity = ignite
        haze(.zero, 105 + pulse * 6, 105 + pulse * 6, cyan)
        haze(.zero, 42, 42, ice)
        dot(.zero, 11 + 2 * pulse, ice)
        c.state.launch = 0
        for i in 0 ..< 3 {
            c.state.lane = i
            let a = Double(i) * tau / 3
            arc(28, a + t, 1.78, 2, ice)
            arc(36, a - t, 1.24, 4, cyan)
            arc(47, a + t * 0.6, 0.5, 1, ice)
        }
        c.state.launch = -1
        let shock = ramp(0.46, 0.86)
        if shock > 0 && shock < 1 {
            arc(13 + 214 * shock, 0, tau, 2.2 - 1.6 * shock, cyan.withAlphaComponent(1 - shock))
        }
        c.pop()

        c.push()
        c.state.opacity = build
        c.state.launch = 0.85
        for i in 0 ..< 3 {
            c.state.lane = i
            c.push()
            c.rotate(Double(i) * .pi / 3 + 0.28 * sin(t * 0.39))
            c.scale(1, 0.32 + 0.15 * cos(t * 0.6 + Double(i)))
            let a = t * 0.9 + Double(i) * 2
            arc(161, 0, tau, 1.6, cyan.withAlphaComponent(0.54))
            arc(161, a - 1.1, 1.1, 2.5, ice)
            c.translate(161 * cos(a), 161 * sin(a))
            c.scale(1, 1 / (0.32 + 0.15 * cos(t * 0.6 + Double(i))))
            haze(.zero, 13, 13, cyan)
            dot(.zero, 3, ice)
            c.pop()
        }
        c.pop()

        c.push()
        c.state.opacity = lock

        c.state.launch = 0.9
        for j in 0 ..< 6 {
            c.state.lane = j
            let a = Double(j) * tau / 6 + 0.055 * t
            let sweep = j % 2 == 0 ? 0.8 : 0.41
            arc(179, a, sweep, 0.7, cyan)
            arc(183, a, sweep * 0.52, 2, ice)
            arc(190, a, sweep * 0.76, 0.8, dim)
            for k in 0 ..< 15 {
                c.state.lane = j * 15 + k
                arc(
                    198, a + 0.026 * Double(k), 0.012, 2 + Double(k) * 0.5,
                    j == 1 ? gold : cyan.withAlphaComponent(0.66))
            }
        }
        for j in 0 ..< 156 {
            c.state.lane = j
            let a = tau * Double(j) / 156 - t * 0.07
            let major = j % 13 == 0
            let len = major ? 14.0 : 3.0 + 2 * cos(3 * a + 0.6 * t)
            line([point(221, a), point(221 + len, a)], major ? ice : dim, major ? 1.4 : 0.8)
        }
        for j in 0 ..< 3 {
            c.state.lane = j
            let a = Double(j) * tau / 3 - 0.11 * t
            arc(244, a, 1.62, 0.85, dim)
            arc(246, a, 0.45, 1.4, cyan)
            polygon([point(241, a), point(250, a - 0.016), point(250, a + 0.016)], gold)
        }
        c.state.launch = -1
        if scan < 1 {
            let a = .pi / 2 - tau * scan
            for k in 0 ..< 48 {
                let b = a + Double(k) * 0.014
                polygon(
                    [.zero, point(248, b), point(248, b + 0.015)],
                    cyan.withAlphaComponent((1 - Double(k) / 48) * 0.42))
            }
            line([.zero, point(248, a)], ice, 2)
            arc(248, a, tau * scan, 1.5, gold)
        }
        c.pop()
        c.pop()

        c.push()
        c.state.opacity = ignite
        c.state.launch = 0.32
        text("JARVIS", 6, portrait ? 305 : 338, 25, ice, 12)
        text("UPTIME    " + uptime, 1, portrait ? 276 : 308, 10, cyan, 1.5)
        c.state.launch = -1
        let phase = t < 1.4 ? "IGNITION" : t < 2.65 ? "ASSEMBLING" : "SYNCHRONIZING"
        let footerY = portrait ? -694.0 : -422.0
        if t < 3.7 {
            c.state.opacity = ignite * (1 - ramp(3.48, 0.22))
            text(phase, 0, footerY, 13, gold, 3)
        }
        c.pop()
        let focus = cores.indices.filter { cores[$0] != nil }.max { (cores[$0] ?? 0) < (cores[$1] ?? 0) }
        let live = ramp(1.74, 0.42)
        if live > 0 {
            c.push()
            c.state.opacity = live
            c.state.launch = 1.74
            for channel in 0 ..< 2 {
                c.state.lane = channel
                let side = channel == 0 ? -1.0 : 1.0
                let accent = channel == 0 ? cyan : NSColor(srgbRed: 0.42, green: 0.64, blue: 1, alpha: 1)
                let latest = meters[channel].fraction
                let startAngle = channel == 0 ? Double.pi - 1.07 : 0.18
                arc(261, startAngle, 0.89, 4, hair)
                if let latest {
                    let span = latest * 0.89
                    let angle = startAngle + (channel == 0 ? 0.89 - span : 0)
                    arc(261, angle, span, 4, accent)
                    spark(point(261, channel == 0 ? angle : angle + span), accent, 2.3)
                }
                if portrait { continue }
                let length = reach - 122
                let end = 275.0
                let samples = history.compactMap { $0[channel] }
                let peak = samples.max().map { String(format: "%.1f%%", $0 * 100) } ?? "—"
                let average = samples.isEmpty ? "—" : String(format: "%.1f%%", samples.reduce(0, +) * 100 / Double(samples.count))
                let name = meters[channel].title
                text("\(name)   AVG \(average)    PEAK \(peak)", side * (end + length * 0.63), -54, 11, mist, 0.8)
                for band in 0 ..< 5 {
                    c.state.lane = channel * 100 + band
                    let h = Double(band)
                    let y = -25 - 2.1 * h
                    thread(
                        p(side * end, -2), p(side * (end + length), -24),
                        p(side * (end + 66), y - 28 * (latest ?? 0)),
                        p(side * (end + length * 0.64), y + 14), hair, 0.55)
                }
                var last: CGPoint?
                for i in 0 ..< 60 {
                    c.state.lane = channel * 100 + i
                    let k = Double(i) / 59
                    let x = side * (end + k * length)
                    let y = -24 + 23 * pow(1 - k, 4)
                    line([p(x, y - 2), p(x, y - (i % 5 == 0 ? 9 : 4))], dim, 0.8)
                    let index = history.count - 1 - i
                    guard index >= 0, let v = history[index][channel] else {
                        last = nil
                        continue
                    }
                    let q = p(x, y + v * 48)
                    line([p(x, y), q], accent.withAlphaComponent(0.45), 3.5)
                    if let last { line([last, q], accent, 1.2) }
                    if i == 0 { spark(q, accent) }
                    last = q
                }
            }
            let span = Double.pi - 0.42
            func angle(_ index: Int) -> Double {
                .pi + 0.21 + span * Double(index) / Double(max(1, cores.count - 1))
            }
            arc(269, .pi + 0.21, span, 0.8, dim)
            for i in cores.indices {
                c.state.lane = i
                let a = angle(i)
                let strength = cores[i] ?? 0
                let q = point(284 + strength * 26, a)
                let id = point(327, a)
                let tint = i == focus ? gold : cyan
                line([point(269, a), q], tint.withAlphaComponent(0.58), 1.1)
                if cores[i] != nil {
                    line([point(284, a), q], tint, 3)
                    haze(q, 9 + 8 * strength, 9 + 8 * strength, tint.withAlphaComponent(0.6))
                    dot(q, 2.1 + 1.6 * strength, ice)
                }
                text(String(format: "%02d", i + 1), id.x, id.y, 10, tint, 0.4)
            }
            if let focus, cores.indices.contains(focus) {
                let destination = angle(focus)
                let previous = trackingAngle ?? destination
                let a = previous + (destination - previous) * min(1, step * 3.6)
                trackingAngle = a
                let q = point(284 + (cores[focus] ?? 0) * 26, a)
                c.push()
                c.translate(q.x, q.y)
                c.rotate(t * 0.46)
                for j in 0 ..< 4 {
                    c.state.lane = j
                    let pos = Double(j) * tau / 4
                    arc(12 + abs(a - destination) * 4, pos, 1.11, 1.55, gold)
                    line([point(15, pos), point(19, pos)], gold)
                }
                c.pop()
                let reading = cores[focus].map { String(format: "%.1f%%", $0 * 100) } ?? "—"
                let mid = 1.5 * Double.pi
                arc(342, min(a, mid), abs(a - mid), 0.9, gold.withAlphaComponent(0.67))
                arc(342, a - 0.035, 0.07, 2.2, gold)
                if !portrait {
                    line([p(0, -342), p(0, -359)], gold)
                    dot(p(0, -359), 1.8, ice)
                }
                let y = portrait ? -357.0 : -377.0
                text(String(format: "PEAK   /   CPU %02d    %@", focus + 1, reading), 0, y, 13, gold, 1.7)
            }
            c.pop()
        }

        begin(.system, resources)
        beacon(.system, "MULTI", -88, 152)
        text(chip, -61, 122, 11, mist, 1.3, align: 0, limit: 230)
        thread(p(56, 152), p(201, 115), p(118, 156), p(169, 134), dim, 1, phase: t * 0.21)
        thread(p(-111, 141), p(-194, -91), p(-217, 78), p(-213, 6), hair)
        for i in meters.indices {
            c.state.lane = i
            let meter = meters[i]
            let selected = metric == i
            let x = [44.0, 12, -9][i]
            let y = 73 - 64 * Double(i)
            if scan == 1 {
                metricRows.append(
                    CGRect(
                        x: resources.x + (x - 162) * unit, y: resources.y + (y - 25) * unit,
                        width: 320 * unit, height: 60 * unit))
            }
            let accent = selected ? gold : cyan
            let emphasis = selected ? 1.0 : 0.0
            text(meter.title, x - 118, y, 12, accent, 1.3, align: 1)
            text(meter.value, x - 14, y + 2, 26 + 4 * emphasis, ice, 0.5, align: 1, limit: 96)
            let length = 138 + emphasis * 12
            let bend = 15 + 2 * Double(i)
            func trace(_ k: Double, _ height: Double) -> CGPoint {
                p(x + length * k, y + bend * k * k - 5 * k + height)
            }
            let fraction = meter.fraction ?? 0
            var last: CGPoint?
            for index in 0 ..< 60 {
                c.state.lane = i * 100 + index
                let k = Double(index) / 59
                let base = trace(k, -9)
                line(
                    [base, trace(k, -5 + (index % 5 == 0 ? 3 : 0))],
                    k < fraction ? accent : dim, k < fraction ? 1.8 : 0.65)
                let j = index - 60 + history.count
                if j >= 0, let value = history[j][i] {
                    let q = trace(k, 1 + value * (16 + 9 * emphasis))
                    if let last { line([last, q], accent, 1.25) }
                    last = q
                } else {
                    last = nil
                }
            }
            if let last { spark(last, accent, 1.65) }
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let y = -110.0
        text(meters[metric].detail + "    /    " + captions[metric], -12, y, 11, ice, 0.55, limit: 375)
        text(
            "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)    ·    THERMAL  " + thermal,
            -14, y - 23, 10, mist, 0.75)
        c.pop()

        begin(.cores, arrayCenter)
        beacon(.cores, "CPU", 40, 115)
        text(meters[0].value, 5, 112, 34, ice, 1, align: 1)
        text("\(cores.count) CORES", 65, 89, 11, mist, 1, align: 0)
        // Historical slices recede from the live front edge
        let slices = coreHistory.count
        for depth in (0 ..< slices).reversed() {
            let k = Double(depth) / Double(max(slices - 1, 1))
            let values = coreHistory[coreHistory.count - depth - 1]
            let spacing = 288 / Double(max(1, values.count - 1))
            var previous: CGPoint?
            for i in values.indices {
                c.state.lane = depth * 128 + i
                guard let v = values[i] else {
                    previous = nil
                    continue
                }
                let u = Double(i) * spacing
                let x = u - 171 + k * 66
                let y = -101 + k * 85 + 0.11 * u
                let q = p(x, y + v * 72)
                if let previous {
                    line(
                        [previous, q], depth == 0 ? cyan : cyan.withAlphaComponent(0.27 * (1 - k) + 0.04),
                        depth == 0 ? 1.4 : 0.7)
                }
                previous = q
                if depth == 0 {
                    let color = i == focus ? gold : cyan
                    line([p(x, y), q], color.withAlphaComponent(0.7), min(6, spacing / 2))
                    if i == focus { spark(q, color) } else { dot(q, 1.5, ice) }
                    if i % 3 == 0 || i == values.count - 1 {
                        text(String(format: "%02d", i + 1), x, y - 16, 10, color)
                    }
                }
            }
        }
        c.state.lane = 0
        text("CORE LOAD    /    \(slices) SAMPLES", -18, -154, 11, mist, 1.1)
        if let focus {
            let values = coreHistory.compactMap { $0.indices.contains(focus) ? $0[focus] : nil }
            if let peak = values.max() {
                let mean = values.reduce(0, +) / Double(values.count)
                text(
                    String(format: "CPU %02d    AVG %.1f%%    PEAK %.1f%%", focus + 1, mean * 100, peak * 100),
                    0, -181, 12, gold)
            }
        }
        c.pop()

        begin(.ram, memoryCenter)
        let offset = 34.0
        c.push()
        c.translate(0, offset)
        let capacity = Double(ProcessInfo.processInfo.physicalMemory)
        let colors = [cyan, blue, gold]
        let extent = tau - 0.92
        let base = -Double.pi / 2 - 0.46
        var cursorAngle = base
        arc(126, base - extent, extent, 7, hair)
        for (i, bytes) in memoryParts.enumerated() {
            c.state.lane = i
            let span = extent * Double(bytes) / capacity
            cursorAngle -= span
            arc(126, cursorAngle, span, 7, colors[i])
            line([point(119, cursorAngle), point(134, cursorAngle)], ice, 1.15)
        }
        if !memoryParts.isEmpty { spark(point(126, cursorAngle), ice, 2) }
        for j in 0 ... 100 {
            c.state.lane = j
            let a = base - extent * Double(j) / 100
            let major = j % 10 == 0
            let r = 143 + 5 * cos(a * 2 + 0.42 * t)
            line([point(r, a), point(r + (major ? 14 : 4), a)], major ? ice : dim, major ? 1.4 : 0.85)
        }
        arc(111, 0.22, 2.45, 1, dim)
        arc(111, 3.33, 1.21, 1, dim)
        text(meters[2].value, 0, 4, 43, ice)
        text(captions[2], 0, -35, 12, cyan, 0.35, limit: 188)
        c.pop()
        beacon(.ram, "RAM", -32, 64 + offset)
        let labels = ["ACTIVE", "WIRED", "COMPRESSED"]
        for (i, bytes) in memoryParts.enumerated() {
            c.state.lane = i
            let x = [-118.0, -10, 107][i]
            let y = -120 - (i == 1 ? 19.0 : 0)
            text(labels[i], x, y, 10, colors[i], 1)
            text(size(bytes) + " GiB", x, y - 21, 12, ice, 0.6)
        }
        c.pop()

        begin(.gpu, graphicsCenter)
        beacon(.gpu, "GPU", -106, 115)
        text(meters[1].detail, -81, 89, 11, mist, 1, align: 0)
        text(meters[1].value, 30, 112, 34, ice, 1, align: 0)
        let names = ["DEVICE", "RENDER", "TILER"]
        let channels = [cyan, NSColor(srgbRed: 0.44, green: 0.61, blue: 1, alpha: 1), gold]
        for channel in 0 ..< 3 {
            c.state.lane = channel
            let n = Double(channel)
            let color = channels[channel]
            let x = -174 + 17 * n
            let y = 18 - n * 61
            let load = gpuHistory.last?[channel]
            let percent = load.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
            text(names[channel], x, y + 14, 10, color, 1, align: 0)
            text(percent, x, y - 6, 16, ice, 0.5, align: 0)
            var last: CGPoint?
            for j in 0 ..< 60 {
                c.state.lane = channel * 100 + j
                let k = Double(j) / 59
                let px = x + 65 + k * 260
                let py = y - 11 + 27 * k * k - 8 * k
                let base = p(px, py)
                line([base, p(px, py - (j % 5 == 0 ? 4 : 1.6))], dim, 0.8)
                let index = j + gpuHistory.count - 60
                guard index >= 0, let value = gpuHistory[index][channel] else {
                    last = nil
                    continue
                }
                let q = p(px + value * 4, py + 44 * value)
                line([base, q], color.withAlphaComponent(0.47), 2.8)
                if let last { line([last, q], color, 1.2) }
                last = q
            }
            if let last { spark(last, color, 2.1) }
            let values = gpuHistory.compactMap { $0[channel] }
            if let peak = values.max() {
                let avg = values.reduce(0, +) / Double(values.count)
                text(
                    String(format: "AVG %.0f%%   PEAK %.0f%%", avg * 100, peak * 100),
                    x + 72, y - 24, 10, mist, 0.55, align: 0)
            }
        }
        c.pop()

        if t >= 3.7 {
            c.push()
            c.state.launch = 3.7
            c.translate(0, footerY)
            c.scale(unit, unit)
            if requestingCamera {
                text("REQUESTING ACCESS", 0, 0, 11, mist)
            } else {
                if scan == 1 {
                    cameraButton = CGRect(x: -58 * unit, y: footerY - 18 * unit, width: 116 * unit, height: 36 * unit)
                }
                let hover = cameraButton.contains(cursor)
                let color = hover ? gold : cyan
                let title = preview.session == nil ? "CAMERA" : "BLACK"
                text(title, 0, 0, 13, color, 2.4)
                for side in [-1.0, 1.0] {
                    c.state.lane = side < 0 ? 0 : 1
                    let q = p(side * 49, 0)
                    if hover { spark(q, color, 1.7) } else { dot(q, 1.7, color) }
                }
                if !cameraNotice.isEmpty { text(cameraNotice, 151, 0, 10, gold) }
            }
            c.pop()
        }
        return Uniforms(
            clip: SIMD2(Float(scale / bounds.midX), Float(scale / bounds.midY)),
            density: Float(Double(pixels) * scale / bounds.width), time: Float(t),
            look: SIMD2(Float(look.x), Float(look.y)), count: UInt32(renderer.count))
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
let recording = !arguments.isEmpty
if recording {
    guard arguments.count == 3, arguments[0] == "--record",
        arguments[1] == "--pq" || arguments[1] == "--hlg",
        arguments[2] == "--limited" || arguments[2] == "--full"
    else {
        fputs("Usage: Jarvis [--record (--pq|--hlg) (--limited|--full)]\n", stderr)
        exit(EX_USAGE)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let frame = recording ? NSRect(x: 0, y: 0, width: 3008, height: 1692) : requireResource(NSScreen.main, "main screen").frame
let window = Overlay(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
window.isOpaque = false
window.backgroundColor = .black
window.hasShadow = false
window.isRestorable = false
window.level = .floating
let canvas = NSView(frame: NSRect(origin: .zero, size: frame.size))
canvas.wantsLayer = true
let atmosphere = window.atmosphere
atmosphere.frame = canvas.bounds
atmosphere.autoresizingMask = [.width, .height]
let hud = atmosphere.hud
hud.isPaused = true
do {
    hud.renderer = try Renderer(device: hud.device!, format: recording ? .rgba16Float : .bgra8Unorm)
} catch {
    fail("Renderer initialization failed: \(error.localizedDescription)")
}
hud.clearColor = MTLClearColorMake(0, 0, 0, 0)
hud.colorPixelFormat = .bgra8Unorm
hud.frame = atmosphere.bounds
hud.autoresizingMask = [.width, .height]
atmosphere.wantsLayer = true
hud.wantsLayer = true
hud.layer?.isOpaque = false
atmosphere.addSubview(hud)
hud.preview.isHidden = true
hud.preview.frame = canvas.bounds
hud.preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
hud.preview.videoGravity = .resizeAspectFill
canvas.layer!.addSublayer(hud.preview)
canvas.addSubview(atmosphere)
window.contentView = canvas
if recording {
    hud.displayPixels = CGSize(width: 6016, height: 3384)
    do {
        try recordBoot(hud, hlg: arguments[1] == "--hlg", full: arguments[2] == "--full")
    } catch {
        fail("Recording failed: \(error.localizedDescription)")
    }
    exit(0)
}
hud.configureScreen()
NotificationCenter.default.addObserver(
    hud, selector: #selector(HUD.configureScreen),
    name: NSApplication.didChangeScreenParametersNotification, object: nil)
hud.sample(HardwareSample(gpu: hud.gpu))
hud.sampled = CACurrentMediaTime()
hud.start = hud.sampled
hud.lastFrame = hud.sampled
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.presentationOptions = [.hideDock, .hideMenuBar]
hud.isPaused = false
app.run()
