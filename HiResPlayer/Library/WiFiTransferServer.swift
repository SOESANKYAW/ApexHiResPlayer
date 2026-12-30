import Foundation
import Network
import Observation

/// Wi-Fi Transfer: a small web server inside the app, so a Mac or PC on the same Wi-Fi can drop music
/// into the library from a browser. It runs only while the Wi-Fi Transfer screen is open.
///
/// - Every request except the page itself needs the 4-digit code shown on the iPhone. After 3 wrong codes in a
///   row each answer waits at least 2 s (one at a time, without blocking the server), and after 10 wrong codes
///   a new code is made, so it can't be guessed by trying them all.
/// - Each file is written straight to disk as it arrives (a 2 GB DSD file never sits in memory), first to a
///   temporary file, then moved into place when complete, so a broken upload never leaves half a song.
/// - Paths from the browser are cleaned: no "..", no hidden names, always inside the music folder.
/// - Uses Apple's Network framework only; no third-party code. The audio engine is not touched.
@Observable
final class WiFiTransferServer {
    enum Status: Equatable {
        case stopped
        case starting
        case running(address: String)
        case noWiFi
        case failed(String)
    }

    private(set) var status: Status = .stopped
    private(set) var code = WiFiTransferServer.newCode()
    private(set) var savedCount = 0
    private(set) var current: String?
    private(set) var progress: Double = 0
    /// Newest first: "Album/01 Song.flac", or "… (already there)".
    private(set) var recent: [String] = []
    /// Called on the main thread when the browser finishes a batch, to rescan the library.
    @ObservationIgnored var onBatchFinished: (() -> Void)?

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private let queue = DispatchQueue(label: "wifi.transfer", qos: .userInitiated)
    /// Read and written on `queue` only.
    @ObservationIgnored private var activeCode = ""
    @ObservationIgnored private var gate = WiFiCodeGate()
    @ObservationIgnored private var connections: [ObjectIdentifier: TransferConnection] = [:]

    static let preferredPort: UInt16 = 8080

    private static func newCode() -> String { String(format: "%04d", Int.random(in: 0...9999)) }

    // MARK: Start and stop (main thread)

    func start() {
        guard listener == nil else { return }
        guard let ip = WiFiTransferServer.wifiAddress() else {
            status = .noWiFi
            return
        }
        status = .starting
        let code = self.code
        queue.sync {
            activeCode = code
            gate = WiFiCodeGate()
        }
        queue.async { WiFiTransferServer.cleanUpStaleTemps() }
        listen(ip: ip, port: NWEndpoint.Port(rawValue: WiFiTransferServer.preferredPort) ?? .any)
    }

    private func listen(ip: String, port: NWEndpoint.Port) {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters, on: port) else {
            status = .failed("Couldn't start the transfer server.")
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            DispatchQueue.main.async {
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    let actual = listener.port?.rawValue ?? WiFiTransferServer.preferredPort
                    self.status = .running(address: actual == 80 ? "http://\(ip)" : "http://\(ip):\(actual)")
                case .failed(let error):
                    listener.cancel()
                    self.listener = nil
                    if port != .any {
                        // 8080 is taken: let the system pick a free port.
                        self.listen(ip: ip, port: .any)
                    } else {
                        self.status = .failed("The transfer server stopped: \(error.localizedDescription)")
                    }
                default:
                    break
                }
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async {
            for connection in self.connections.values { connection.close() }
            self.connections.removeAll()
        }
        current = nil
        progress = 0
        status = .stopped
    }

    // MARK: Connections (on `queue`)

    private func accept(_ nw: NWConnection) {
        let connection = TransferConnection(nw, server: self)
        connections[ObjectIdentifier(connection)] = connection
        connection.start(on: queue)
    }

    fileprivate func finished(_ connection: TransferConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
    }

    /// Answers on `queue` whether the code is right: at once, or after 3 wrong codes in a row at the earliest
    /// 2 s later (scheduled, never sleeping on the queue). The 10th wrong code makes a new code.
    /// `nil`: too many checks are already waiting; the code was not looked at.
    fileprivate func checkCode(_ given: String?, then answer: @escaping (Bool?) -> Void) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard let at = gate.schedule(nowNanos: now) else {
            answer(nil)
            return
        }
        let evaluate = { [self] in
            let right = given != nil && given == activeCode && !activeCode.isEmpty
            if gate.record(right: right, wasScheduled: at > now) {
                let fresh = WiFiTransferServer.newCode()
                activeCode = fresh
                DispatchQueue.main.async { self.code = fresh }
            }
            answer(right)
        }
        if at > now {
            queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: at), execute: evaluate)
        } else {
            evaluate()
        }
    }

    /// Tests: checks a code the way a browser request does, answered on the server's queue.
    func checkCodeForTests(_ given: String?, then answer: @escaping @Sendable (Bool?) -> Void) {
        queue.async { self.checkCode(given) { answer($0) } }
    }

    /// Tests: the code the server checks against.
    var activeCodeForTests: String { queue.sync { activeCode } }

    /// Tests: a known code and a fresh count, without starting the server.
    func setCodeForTests(_ value: String) { queue.sync { activeCode = value; gate = WiFiCodeGate() } }

    fileprivate func uploadStarted(_ path: String) {
        DispatchQueue.main.async {
            self.current = path
            self.progress = 0
        }
    }

    fileprivate func uploadProgress(_ fraction: Double) {
        DispatchQueue.main.async { self.progress = fraction }
    }

    fileprivate func uploadEnded(_ path: String, saved: Bool, note: String?) {
        DispatchQueue.main.async {
            if saved { self.savedCount += 1 }
            self.current = nil
            self.recent.insert(note.map { "\(path) (\($0))" } ?? path, at: 0)
            if self.recent.count > 30 { self.recent.removeLast() }
        }
    }

    fileprivate func batchFinished() {
        DispatchQueue.main.async { self.onBatchFinished?() }
    }

    // MARK: Helpers

    /// Deletes orphaned temporary upload files left in tmp from interrupted sessions.
    private static func cleanUpStaleTemps() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for url in items where url.lastPathComponent.hasPrefix("wifi-") {
            try? fm.removeItem(at: url)
        }
    }

    /// The iPhone's active IPv4 address (preferring Wi-Fi `en0`, then Personal Hotspot `bridge100`,
    /// then any active non-loopback `en*` interface), or nil when unavailable.
    static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var en0: String?
        var bridge100: String?
        var otherEn: String?
        let upAndRunning = Int32(IFF_UP | IFF_RUNNING)
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = pointer.pointee
            let flags = Int32(item.ifa_flags)
            guard (flags & upAndRunning) == upAndRunning, (flags & Int32(IFF_LOOPBACK)) == 0,
                  let addr = item.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: item.ifa_name)
            guard name == "en0" || name == "bridge100" || name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: host)
            if name == "en0" {
                en0 = ip
                break
            } else if name == "bridge100" && bridge100 == nil {
                bridge100 = ip
            } else if otherEn == nil {
                otherEn = ip
            }
        }
        return en0 ?? bridge100 ?? otherEn
    }

    /// File types the transfer accepts: music, CUE sheets, lyrics, cover images and playlists.
    static let extraExtensions: Set<String> = ["cue", "lrc", "txt", "jpg", "jpeg", "png", "heic", "webp", "m3u", "m3u8"]

    static func isAccepted(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return LibraryStore.supportedExtensions.contains(ext) || extraExtensions.contains(ext)
    }

    /// "Album/CD1/01 Song.flac" from whatever the browser sent, or nil when it tries to leave the music folder.
    static func safeRelativePath(_ raw: String) -> String? {
        let parts = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var clean: [String] = []
        for part in parts {
            if part.isEmpty || part == "." { continue }
            if part == ".." || part.hasPrefix(".") || part.contains("\0") { return nil }
            clean.append(part)
        }
        guard !clean.isEmpty, clean.count <= 16 else { return nil }
        return clean.joined(separator: "/")
    }

    /// Where a file goes, or nil if it would end up outside the music folder.
    static func destination(for relative: String) -> URL? {
        let root = LibraryStore.musicRoot.standardizedFileURL
        let url = root.appendingPathComponent(relative).standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { return nil }
        return url
    }
}

/// Only touched on the main thread and on its own serial queue, as marked above.
extension WiFiTransferServer: @unchecked Sendable {}

/// When a Wi-Fi Transfer code may be checked. The first 3 wrong codes in a row are answered at once; after that
/// each check waits at least 2 s and they go one by one, 2 s apart, so a script can't try codes faster by asking
/// many at once. A right code ends the wait. A new code comes after 10 wrong ones (the wait stays until a right
/// one, so the new code is no easier to guess).
struct WiFiCodeGate: Equatable, Sendable {
    static let freeWrongTries = 3
    static let delayNanos: UInt64 = 2_000_000_000
    static let newCodeAfterWrong = 10
    /// More checks than this already waiting: the next is refused without looking at its code.
    static let maxWaiting = 4

    private(set) var wrongInARow = 0
    private(set) var wrongForThisCode = 0
    private(set) var waiting = 0
    private var nextSlot: UInt64 = 0

    /// When to look at the code (now, or later); nil = refused, too many waiting.
    mutating func schedule(nowNanos now: UInt64) -> UInt64? {
        guard wrongInARow >= Self.freeWrongTries else { return now }
        guard waiting < Self.maxWaiting else { return nil }
        let at = max(now + Self.delayNanos, nextSlot)
        nextSlot = at + Self.delayNanos
        waiting += 1
        return at
    }

    /// Counts the answer. True when a new code must be made.
    mutating func record(right: Bool, wasScheduled: Bool) -> Bool {
        if wasScheduled { waiting = max(0, waiting - 1) }
        guard !right else {
            wrongInARow = 0
            wrongForThisCode = 0
            nextSlot = 0
            return false
        }
        wrongInARow += 1
        wrongForThisCode += 1
        guard wrongForThisCode >= Self.newCodeAfterWrong else { return false }
        wrongForThisCode = 0
        return true
    }
}

// MARK: - One browser connection

/// Reads one HTTP request, answers it and closes. Uploads are streamed to a temporary file.
private final class TransferConnection {
    private let connection: NWConnection
    /// Held strongly until the connection ends (then the server drops the connection).
    private let server: WiFiTransferServer
    private var header = Data()
    private var closed = false
    /// The request line and headers have been read and answered or acted on; later bytes are only file data.
    private var routed = false
    /// An HTTP response is currently being sent; receive() must not cancel the socket on client half-close.
    private var responding = false
    /// The code is being checked (it can take 2 s): reading waits, and bytes that already came are held.
    private var awaitingCode = false
    private var receivePaused = false
    private var heldBody = Data()

    // Upload in progress
    private var path = ""
    private var expected = 0
    private var written = 0
    private var lastReported = 0
    private var file: FileHandle?
    private var tempURL: URL?

    private static let maxHeader = 32 * 1024

    init(_ connection: NWConnection, server: WiFiTransferServer) {
        self.connection = connection
        self.server = server
    }

    func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.cleanUp()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func close() {
        connection.cancel()
        cleanUp()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed, !self.responding else { return }
            if let data, !data.isEmpty { self.handle(data) }
            if self.closed || self.responding { return }
            if self.awaitingCode, error == nil {
                // Answered once the code is checked; a browser that already finished sending still gets it.
                self.receivePaused = !isComplete
            } else if error != nil || isComplete {
                self.close()
            } else {
                self.receive()
            }
        }
    }

    private func handle(_ data: Data) {
        if file != nil {
            writeBody(data)
            return
        }
        if awaitingCode {
            heldBody.append(data)
            return
        }
        guard !routed else { return }
        header.append(data)
        guard let end = header.range(of: Data("\r\n\r\n".utf8)) else {
            if header.count > TransferConnection.maxHeader {
                routed = true
                respond(431, text: "Request header too large")
            }
            return
        }
        routed = true
        let head = String(decoding: header[..<end.lowerBound], as: UTF8.self)
        let body = header[end.upperBound...]
        route(head, body: Data(body))
    }

    private func route(_ head: String, body: Data) {
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { respond(400, text: "Bad request"); return }
        let method = String(requestLine[0])
        let target = String(requestLine[1]).split(separator: "?").first.map(String.init) ?? "/"
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        switch (method, target) {
        case ("GET", "/"), ("GET", "/index.html"):
            respond(200, type: "text/html; charset=utf-8", body: Data(WiFiTransferPage.html.utf8))
        case ("GET", "/check"):
            withCode(headers) { [self] in respond(200, text: "ok") }
        case ("POST", "/done"):
            withCode(headers) { [self] in
                server.batchFinished()
                respond(200, text: "ok")
            }
        case ("POST", "/prepare"):
            withCode(headers) { [self] in prepare(headers: headers) }
        case ("POST", "/upload"):
            withCode(headers) { [self] in startUpload(headers: headers, body: body + heldBody) }
        default:
            respond(404, text: "Not found")
        }
    }

    /// Runs `action` once the code is checked (maybe 2 s later). Meanwhile nothing more is read from the browser,
    /// so an upload's bytes wait in the network instead of in memory; what already came is kept for the file.
    private func withCode(_ headers: [String: String], _ action: @escaping () -> Void) {
        awaitingCode = true
        server.checkCode(headers["x-code"]) { [weak self] right in
            guard let self, !self.closed else { return }
            self.awaitingCode = false
            switch right {
            case true?:
                action()
                self.heldBody = Data()
                if self.receivePaused, !self.responding, !self.closed {
                    self.receivePaused = false
                    self.receive()
                }
            case false?:
                self.respond(403, text: "Wrong code")
            case nil:
                self.respond(429, text: "Too many tries. Wait a few seconds, then type the code again.")
            }
        }
    }

    // MARK: Upload

    /// Checks a file before its bytes are sent (X-Path and X-Size headers), so the browser only sends files
    /// the iPhone will keep. Answers "ok", "exists", "skipped" or "error".
    private func prepare(headers: [String: String]) {
        let size = Int(headers["x-size"] ?? "") ?? -1
        switch check(headers: headers, length: size) {
        case .success(let relative):
            respondJSON(200, result: "ok", message: relative)
        case .failure(let refusal):
            if refusal.result == "exists" { server.uploadEnded(refusal.path, saved: false, note: "already there") }
            respondJSON(refusal.status, result: refusal.result, message: refusal.message)
        }
    }

    private struct Refusal: Error {
        let status: Int
        let result: String
        let message: String
        var path = ""
    }

    /// The cleaned path when the file may be saved.
    private func check(headers: [String: String], length: Int) -> Result<String, Refusal> {
        guard let raw = headers["x-path"]?.removingPercentEncoding,
              let relative = WiFiTransferServer.safeRelativePath(raw),
              let destination = WiFiTransferServer.destination(for: relative) else {
            return .failure(Refusal(status: 400, result: "error", message: "Not a safe file name"))
        }
        guard WiFiTransferServer.isAccepted(relative) else {
            return .failure(Refusal(status: 415, result: "skipped", message: "not a music, CUE, lyrics, cover or playlist file"))
        }
        guard length >= 0 else {
            return .failure(Refusal(status: 411, result: "error", message: "Missing file size"))
        }
        let free = (try? LibraryStore.musicRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? Int64.max
        guard Int64(length) < free - 200 * 1024 * 1024 else {
            return .failure(Refusal(status: 507, result: "error", message: "Not enough free space on the iPhone"))
        }
        // Same name and size already in the library: keep the one that's there.
        if let size = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? Int, size == length {
            return .failure(Refusal(status: 200, result: "exists", message: "Already there", path: relative))
        }
        return .success(relative)
    }

    private func startUpload(headers: [String: String], body: Data) {
        let length = Int(headers["content-length"] ?? "") ?? -1
        let relative: String
        switch check(headers: headers, length: length) {
        case .success(let path):
            relative = path
        case .failure(let refusal):
            respondJSON(refusal.status, result: refusal.result, message: refusal.message)
            return
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("wifi-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: temp) else {
            respondJSON(500, result: "error", message: "Couldn't write on the iPhone")
            return
        }
        path = relative
        expected = length
        written = 0
        tempURL = temp
        file = handle
        server.uploadStarted(relative)
        if !body.isEmpty || length == 0 { writeBody(body) }
    }

    private func writeBody(_ data: Data) {
        guard let file else { return }
        let chunk = data.prefix(max(0, expected - written))
        do {
            try file.write(contentsOf: chunk)
        } catch {
            failUpload("Couldn't write on the iPhone: \(error.localizedDescription)")
            return
        }
        written += chunk.count
        if written - lastReported > 4 * 1024 * 1024 {
            lastReported = written
            server.uploadProgress(Double(written) / Double(max(expected, 1)))
        }
        if written >= expected { finishUpload() }
    }

    private func finishUpload() {
        try? file?.close()
        file = nil
        guard let temp = tempURL, let destination = WiFiTransferServer.destination(for: path) else {
            failUpload("Couldn't save the file")
            return
        }
        tempURL = nil
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            var target = destination
            // A different file with the same name: keep both ("Song 2.flac").
            var n = 2
            while fm.fileExists(atPath: target.path) {
                let base = (destination.lastPathComponent as NSString).deletingPathExtension
                let ext = destination.pathExtension
                target = destination.deletingLastPathComponent()
                    .appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            try fm.moveItem(at: temp, to: target)
            server.uploadEnded(path, saved: true, note: target == destination ? nil : "saved as \(target.lastPathComponent)")
            respondJSON(200, result: "saved", message: target.lastPathComponent)
        } catch {
            try? fm.removeItem(at: temp)
            failUpload("Couldn't save the file: \(error.localizedDescription)")
        }
    }

    private func failUpload(_ message: String) {
        server.uploadEnded(path, saved: false, note: "failed")
        removeTemp()
        respondJSON(500, result: "error", message: message)
    }

    private func removeTemp() {
        try? file?.close()
        file = nil
        if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
        tempURL = nil
    }

    /// A connection that ends mid-upload leaves nothing behind.
    private func cleanUp() {
        if file != nil {
            server.uploadEnded(path, saved: false, note: "interrupted")
        }
        removeTemp()
        if !closed {
            closed = true
            server.finished(self)
        }
    }

    // MARK: Responses

    private func respondJSON(_ status: Int, result: String, message: String) {
        let object = ["result": result, "message": message]
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        respond(status, type: "application/json", body: data)
    }

    private func respond(_ status: Int, text: String) {
        respond(status, type: "text/plain; charset=utf-8", body: Data(text.utf8))
    }

    private func respond(_ status: Int, type: String, body: Data) {
        guard !responding, !closed else { return }
        responding = true
        let reasons = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 411: "Length Required",
                       415: "Unsupported Media Type", 429: "Too Many Requests", 431: "Request Header Fields Too Large",
                       500: "Internal Server Error",
                       507: "Insufficient Storage"]
        var head = "HTTP/1.1 \(status) \(reasons[status] ?? "OK")\r\n"
        head += "Content-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        let connection = self.connection
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            self?.cleanUp()
        })
    }
}
