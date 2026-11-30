import AppKit
import CoreText
import Darwin

let socketPath = "/Volumes/TMP/Codex/tokens.sock"

struct TokenInfo: Decodable {
    var input_tokens: Int?
    var cached_input_tokens: Int?
    var output_tokens: Int?
    var reasoning_tokens: Int?
    var total_tokens: Int?
    let model: String?
    var conversationName: String?
    var duration_ms: Double?
    var isConversation = false

    enum CodingKeys: String, CodingKey {
        case input_tokens, cached_input_tokens, output_tokens, reasoning_tokens, reasoning_output_tokens
        case total_tokens, model, duration_ms, token_usage, transcript_path, session_id
    }

    init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: CodingKeys.self)
        let usage: KeyedDecodingContainer<CodingKeys>
        if root.contains(.token_usage), try !root.decodeNil(forKey: .token_usage) {
            usage = try root.nestedContainer(keyedBy: CodingKeys.self, forKey: .token_usage)
        } else {
            usage = root
        }
        cached_input_tokens = try usage.decodeIfPresent(Int.self, forKey: .cached_input_tokens)
        input_tokens = try usage.decodeIfPresent(Int.self, forKey: .input_tokens)
        output_tokens = try usage.decodeIfPresent(Int.self, forKey: .output_tokens)
        reasoning_tokens = try usage.decodeIfPresent(Int.self, forKey: .reasoning_output_tokens) ?? usage.decodeIfPresent(Int.self, forKey: .reasoning_tokens)
        total_tokens = try usage.decodeIfPresent(Int.self, forKey: .total_tokens)
        model = try root.decodeIfPresent(String.self, forKey: .model)
        if let sessionID = try root.decodeIfPresent(String.self, forKey: .session_id) {
            let indexURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/session_index.jsonl")
            let index = try String(contentsOf: indexURL, encoding: .utf8)
            let decoder = JSONDecoder()
            for line in index.components(separatedBy: "\n").dropLast() where !line.isEmpty {
                let entry = try decoder.decode(SessionIndexEntry.self, from: Data(line.utf8))
                if entry.id == sessionID {
                    conversationName = entry.thread_name
                }
            }
        }
        duration_ms = try root.decodeIfPresent(Double.self, forKey: .duration_ms)
        if let path = try root.decodeIfPresent(String.self, forKey: .transcript_path) {
            try loadTranscript(path)
        }
    }

    mutating func loadTranscript(_ path: String) throws {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let decoder = JSONDecoder()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var latest: Usage?
        var started: Date?
        var elapsed: Double = 0
        var hasTime = false
        for line in text.components(separatedBy: "\n").dropLast() where !line.isEmpty {
            let event = try decoder.decode(TranscriptEvent.self, from: Data(line.utf8))
            guard event.type == "event_msg", let payload = event.payload else {
                continue
            }
            if payload.type == "token_count", let total = payload.info?.total_token_usage {
                latest = total
            }
            let timestamp = event.timestamp.flatMap { fractional.date(from: $0) ?? plain.date(from: $0) }
            if payload.type == "task_started" {
                started = timestamp
            }
            if payload.type == "task_complete", let begin = started, let end = timestamp {
                elapsed += end.timeIntervalSince(begin)
                hasTime = true
                started = nil
            }
        }
        if let begin = started {
            elapsed += Date().timeIntervalSince(begin)
            hasTime = true
        }
        input_tokens = latest?.input_tokens
        cached_input_tokens = latest?.cached_input_tokens
        output_tokens = latest?.output_tokens
        reasoning_tokens = latest?.reasoning_output_tokens
        total_tokens = latest?.total_tokens
        duration_ms = hasTime ? elapsed * 1000 : nil
        isConversation = true
    }
}

struct SessionIndexEntry: Decodable {
    let id: String
    let thread_name: String?
}

struct Usage: Decodable {
    let input_tokens: Int?
    let cached_input_tokens: Int?
    let output_tokens: Int?
    let reasoning_output_tokens: Int?
    let total_tokens: Int?
}

struct TranscriptEvent: Decodable {
    let type: String
    let timestamp: String?
    let payload: Payload?

    struct Payload: Decodable {
        let type: String?
        let info: Info?
    }

    struct Info: Decodable {
        let total_token_usage: Usage?
    }
}

func formatTokens(_ value: Int?) -> String {
    guard let value else {
        return "—"
    }
    if value >= 1_000_000 {
        return String(format: "%.2fM", Double(value) / 1_000_000)
    }
    if value >= 1_000 {
        return String(format: "%.2fK", Double(value) / 1_000)
    }
    return String(value)
}

func formatRate(_ tokens: Int?, _ milliseconds: Double?) -> String {
    guard let tokens, let milliseconds, milliseconds > 0 else {
        return "—"
    }
    let rate = Double(tokens) / (milliseconds / 1000)
    if rate >= 1_000_000 {
        return String(format: "%.2fMT/s", rate / 1_000_000)
    }
    if rate >= 1_000 {
        return String(format: "%.2fKT/s", rate / 1_000)
    }
    return String(format: "%.2fT/s", rate)
}

final class OverlayLabel: NSTextField {
    override var isFlipped: Bool {
        true
    }

    func measuredLines() -> [(line: CTLine, ink: CGRect)] {
        stringValue.components(separatedBy: "\n").map {
            let text = NSAttributedString(string: $0, attributes: [.font: font!, .foregroundColor: textColor!])
            let line = CTLineCreateWithAttributedString(text)
            return (line, CTLineGetImageBounds(line, nil))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else {
            return
        }
        let lines = measuredLines()
        guard let statistics = lines.last else {
            return
        }
        let startX = (bounds.width - statistics.ink.width) / 2
        let textHeight = lines.reduce(CGFloat(0)) { $0 + $1.ink.height } + CGFloat(lines.count - 1) * 4
        var bottom = (bounds.height - textHeight) / 2
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        for entry in lines.reversed() {
            context.textPosition = CGPoint(x: startX - entry.ink.minX, y: bottom - entry.ink.minY)
            CTLineDraw(entry.line, context)
            bottom += entry.ink.height + 4
        }
        context.restoreGState()
    }
}

@MainActor
final class Overlay: NSObject, NSApplicationDelegate {
    let label = OverlayLabel(labelWithString: "Token：等待数据")
    var panel: NSPanel!
    var lockFile: Int32 = -1
    var listener: Int32 = -1
    var ownsSocket = false
    var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.78)
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let chineseName = "PingFangSC-Regular"
        guard let latin = NSFont(name: "JetBrains Mono NL", size: 16),
            let chinese = NSFont(name: chineseName, size: 16)
        else {
            fputs("Required font unavailable\n", stderr)
            NSApp.terminate(nil)
            return
        }
        label.font = NSFont(descriptor: latin.fontDescriptor.addingAttributes([.cascadeList: [chinese.fontDescriptor]]), size: 16)
        print("Fonts: \(latin.fontName) + \(chinese.fontName), size: 16")
        label.maximumNumberOfLines = 2
        label.cell?.usesSingleLineMode = false
        label.textColor = .white
        panel.contentView?.addSubview(label)
        layout()
        panel.orderFrontRegardless()
        NotificationCenter.default.addObserver(self, selector: #selector(layout), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }
        startServer()
    }

    @objc func layout() {
        guard let screen = NSScreen.screens.min(by: { $0.frame.minX < $1.frame.minX }) else {
            return
        }
        let dockHeight = screen.visibleFrame.minY - screen.frame.minY
        let height: CGFloat = dockHeight > 3 ? min(48, dockHeight - 3) : 48
        let textWidth = label.measuredLines().lazy.map { $0.ink.width }.max() ?? 0
        let width = min(ceil(textWidth) + 16, screen.frame.width - 12)
        panel.setFrame(NSRect(x: screen.frame.minX + 6, y: screen.frame.minY + 3, width: width, height: height), display: true)
        label.frame = NSRect(x: 0, y: 0, width: width, height: height)
        label.needsDisplay = true
    }

    func show(_ info: TokenInfo) {
        let output = info.output_tokens.flatMap { tokens in info.reasoning_tokens.map { tokens - $0 } }
        var parts = [
            "📥 " + formatTokens(info.input_tokens), "📤 " + formatTokens(output),
            "💭 " + formatTokens(info.reasoning_tokens), formatTokens(info.total_tokens),
        ]
        if let cached = info.cached_input_tokens, let input = info.input_tokens, input > 0 {
            parts.append(String(format: "%.1f%%", Double(cached) / Double(input) * 100))
        } else {
            parts.append("—")
        }
        parts.append(formatRate(info.output_tokens, info.duration_ms))
        let title = info.conversationName ?? "名称未提供"
        label.stringValue = "【\(title)】\n" + parts.joined(separator: " / ")
        layout()
        panel.orderFrontRegardless()
    }

    func startServer() {
        lockFile = open("/Volumes/TMP/Codex/tokens.lock", O_CREAT | O_RDWR, 0o600)
        guard lockFile >= 0 else {
            fail("open lock")
            return
        }
        guard flock(lockFile, LOCK_EX | LOCK_NB) == 0 else {
            fail("flock")
            return
        }
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else {
            fail("socket")
            return
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let path = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            path.withUnsafeBytes { source in target.copyBytes(from: source) }
        }
        unlink(socketPath)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            fail("bind")
            return
        }
        ownsSocket = true
        chmod(socketPath, 0o600)
        guard listen(listener, 8) == 0 else {
            fail("listen")
            return
        }
        print("Listening on \(socketPath)")
        fflush(stdout)
        DispatchQueue.global(qos: .utility).async { [self, listener] in
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 {
                    break
                }
                handle(client)
                close(client)
            }
        }
    }

    nonisolated func handle(_ client: Int32) {
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var bodyStart: Int?
        var contentLength = 0
        while true {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 {
                return
            }
            request.append(contentsOf: buffer.prefix(count))
            if bodyStart == nil, let separator = request.range(of: Data("\r\n\r\n".utf8)) {
                let headers = String(decoding: request[..<separator.lowerBound], as: UTF8.self)
                let lines = headers.components(separatedBy: "\r\n")
                guard lines.first == "POST /tokens HTTP/1.1" else {
                    respond(client, status: "404 Not Found", text: "POST /tokens required\n")
                    return
                }
                guard let lengthLine = lines.dropFirst().first(where: { $0.lowercased().hasPrefix("content-length:") }),
                    let length = Int(lengthLine.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)), length >= 0
                else {
                    respond(client, status: "411 Length Required", text: "Content-Length required\n")
                    return
                }
                contentLength = length
                bodyStart = separator.upperBound
            }
            if let start = bodyStart, request.count - start >= contentLength {
                do {
                    let info = try JSONDecoder().decode(TokenInfo.self, from: request.subdata(in: start ..< (start + contentLength)))
                    DispatchQueue.main.async { [self] in show(info) }
                    respond(client, status: "200 OK", text: "ok\n")
                } catch {
                    respond(client, status: "400 Bad Request", text: "Invalid token JSON\n")
                }
                return
            }
        }
    }

    nonisolated func respond(_ client: Int32, status: String, text: String) {
        let response = Data("HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(text.utf8.count)\r\nConnection: close\r\n\r\n\(text)".utf8)
        response.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(client, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count <= 0 {
                    return
                }
                offset += count
            }
        }
    }

    func fail(_ operation: String) {
        fputs("\(operation): \(String(cString: strerror(errno)))\n", stderr)
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if listener >= 0 {
            close(listener)
        }
        if ownsSocket {
            unlink(socketPath)
        }
        if lockFile >= 0 {
            close(lockFile)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = Overlay()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    app.run()
}
