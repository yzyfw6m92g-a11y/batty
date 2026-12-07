import Foundation
import Network

/// Tiny HTTP server on the local network. The Android app finds it over Bonjour
/// (`_batterybar._tcp`) and POSTs its battery to `/report`; the reply carries the Mac's batteries.
final class PhoneServer {
    static let port: NWEndpoint.Port = 47821
    /// Loopback-only port that Tailscale Funnel forwards to from the internet.
    static let remotePort: NWEndpoint.Port = 47822
    static let serviceType = "_batterybar._tcp"

    /// nil: the home/Tailscale server (trusted networks, Bonjour).
    /// Set: the internet-facing server behind Funnel. It listens on loopback only, every
    /// request must carry this token, and only /report, /wait and /apk are served.
    private let remoteToken: String?

    init(remoteToken: String? = nil) {
        self.remoteToken = remoteToken
    }

    /// Called on the main queue with a report body; returns the response body.
    /// The Bool is true when the phone came in over Tailscale (an authenticated device of yours).
    var onReport: ((Data, Bool) -> Data)?
    /// Called on the main queue for `GET /status`.
    var onStatus: (() -> Data)?
    /// `POST /refresh` from this Mac only: same as pressing the refresh button.
    var onRefresh: (() -> Void)?
    /// `GET /apk`: the Android build on offer (nil: nothing published).
    var onAPK: (() -> Data?)?
    /// The desktop widget fetched /status (it says so in a header): proof that it's being reloaded.
    var onWidgetFetch: (() -> Void)?
    /// `POST /widget/reload` from this Mac only: asks WidgetKit to reload the widget now (for tests).
    var onWidgetReload: (() -> Void)?

    private var listener: NWListener?
    /// Connections that arrived but haven't sent a full request yet (dropped after 15 s).
    private var unfinished: [ObjectIdentifier: DispatchWorkItem] = [:]
    /// Phones waiting on GET /wait for the Mac to ask for a fresh report.
    private var waiting: [ObjectIdentifier: (connection: NWConnection, timeout: DispatchWorkItem)] = [:]
    /// How long a phone's /wait is held before the Mac answers "nothing to do" and it re-asks.
    static let holdSeconds: Double = 240

    var waitingPhones: Int { waiting.count }

    func start() {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        if remoteToken != nil {
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: Self.remotePort)
            guard let l = try? NWListener(using: parameters) else { return retryLater() }
            listener = l
        } else {
            guard let l = try? NWListener(using: parameters, on: Self.port) else { return retryLater() }
            listener = l
            listener.service = NWListener.Service(name: Host.current().localizedName, type: Self.serviceType)
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                self?.listener?.cancel()
                self?.listener = nil
                self?.retryLater()
            }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    private func retryLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.start() }
    }

    private func accept(_ connection: NWConnection) {
        let allowed = remoteToken != nil ? Self.isLoopback(connection.endpoint) : Self.isTrusted(connection.endpoint)
        guard allowed else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.unfinished.removeValue(forKey: id)?.cancel()
                self?.waiting.removeValue(forKey: id)?.timeout.cancel()
            default:
                break
            }
        }
        connection.start(queue: .main)
        receive(on: connection, buffer: Data())

        // Drop connections that never finish sending a request.
        let drop = DispatchWorkItem { connection.cancel() }
        unfinished[id] = drop
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: drop)
    }

    /// Asks every waiting phone to send a fresh report right now (refresh button, panel opened).
    func wakePhones() {
        let phones = waiting.values
        waiting.removeAll()
        for phone in phones {
            phone.timeout.cancel()
            send(status: "200 OK", body: Data(#"{"report":true}"#.utf8), on: phone.connection)
        }
    }

    private func hold(_ connection: NWConnection, seconds: Double) {
        let id = ObjectIdentifier(connection)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.waiting.removeValue(forKey: id) != nil else { return }
            self.send(status: "200 OK", body: Data(#"{"report":false}"#.utf8), on: connection)
        }
        waiting[id] = (connection, timeout)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timeout)
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return [UInt8](a.rawValue).first == 127
        case .ipv6(let a): return a == .loopback || ([UInt8](a.asIPv4?.rawValue ?? Data()).first == 127)
        default: return false
        }
    }

    /// Tailscale's ranges: 100.64.0.0/10 and fd7a:115c:a1e0::/48.
    static func isTailscale(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a):
            let b = [UInt8](a.rawValue)
            return b.count == 4 && b[0] == 100 && (64...127).contains(b[1])
        case .ipv6(let a):
            if let v4 = a.asIPv4 { return isTailscale(.hostPort(host: .ipv4(v4), port: 0)) }
            let b = [UInt8](a.rawValue)
            return b.count == 16 && b[0...5] == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        default:
            return false
        }
    }

    /// Home/hotspot networks, loopback, link-local and Tailscale only — never the open internet.
    static func isTrusted(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address):
            let b = [UInt8](address.rawValue)
            guard b.count == 4 else { return false }
            return b[0] == 10 || b[0] == 127
                || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168)
                || (b[0] == 169 && b[1] == 254)
                || (b[0] == 100 && (64...127).contains(b[1]))          // Tailscale 100.64.0.0/10
        case .ipv6(let address):
            if address == .loopback { return true }
            if let v4 = address.asIPv4 { return isTrusted(.hostPort(host: .ipv4(v4), port: 0)) }
            let b = [UInt8](address.rawValue)
            guard b.count == 16 else { return false }
            return (b[0] == 0xFE && (b[1] & 0xC0) == 0x80)             // link-local fe80::/10
                || (b[0] & 0xFE) == 0xFC                                // unique-local fc00::/7 (incl. Tailscale)
        default:
            return false
        }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }

            if let request = HTTPRequest(buffer) {
                self.unfinished.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
                self.respond(to: request, on: connection)
            } else if isComplete || error != nil || buffer.count > 1_000_000 {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: HTTPRequest, on connection: NWConnection) {
        let status: String
        let body: Data
        if let token = remoteToken {
            // Internet-facing: right token, and only the calls a phone makes.
            guard Self.matches(request.bearer, token) else {
                return send(status: "401 Unauthorized", body: Data("{}".utf8), on: connection)
            }
            switch (request.method, request.path) {
            case ("POST", "/report"), ("GET", "/wait"), ("GET", "/apk"): break
            default: return send(status: "404 Not Found", body: Data("{}".utf8), on: connection)
            }
        }
        switch (request.method, request.path) {
        case ("POST", "/report"):
            status = "200 OK"
            body = onReport?(request.body, remoteToken == nil && Self.isTailscale(connection.endpoint)) ?? Data("{}".utf8)
        case ("GET", "/status"):
            status = "200 OK"
            if request.fromWidget { onWidgetFetch?() }
            body = onStatus?() ?? Data("{}".utf8)
        case ("POST", "/widget/reload") where Self.isLoopback(connection.endpoint):
            onWidgetReload?()
            status = "200 OK"
            body = Data(#"{"ok":true}"#.utf8)
        case ("GET", "/apk"):
            guard let apk = onAPK?() else {
                return send(status: "404 Not Found", body: Data("{}".utf8), on: connection)
            }
            return send(status: "200 OK", body: apk, contentType: "application/vnd.android.package-archive", on: connection)
        case ("POST", "/refresh") where Self.isLoopback(connection.endpoint):
            onRefresh?()
            status = "200 OK"
            body = Data(#"{"ok":true}"#.utf8)
        case ("GET", "/wait"):
            // Answered later by wakePhones() or the hold timeout. Newer phones ask for a longer
            // hold (?hold=600): fewer reconnects means fewer wake-ups for them.
            hold(connection, seconds: request.holdSeconds.map { min(max($0, 60), 900) } ?? Self.holdSeconds)
            return
        default:
            status = "404 Not Found"
            body = Data("{}".utf8)
        }
        send(status: status, body: body, on: connection)
    }

    /// Constant-time comparison so the token can't be guessed byte by byte.
    private static func matches(_ given: String?, _ expected: String) -> Bool {
        guard let given else { return false }
        let a = Array(given.utf8), b = Array(expected.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func send(status: String, body: Data, contentType: String = "application/json", on connection: NWConnection) {
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// Minimal HTTP/1.1 request parser; returns nil until the full body has arrived.
private struct HTTPRequest {
    let method: String
    let path: String
    let body: Data
    /// The token from "Authorization: Bearer …", if any.
    let bearer: String?
    /// "?hold=N" on /wait.
    let holdSeconds: Double?
    /// "X-Batron-Widget: 1": the request comes from the desktop widget.
    let fromWidget: Bool

    init?(_ data: Data) {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 2 else { return nil }

        var contentLength = 0
        var bearer: String?
        var fromWidget = false
        for line in lines.dropFirst() {
            let pieces = line.split(separator: ":", maxSplits: 1)
            guard pieces.count == 2 else { continue }
            let value = pieces[1].trimmingCharacters(in: .whitespaces)
            switch pieces[0].lowercased() {
            // Clamped: a negative length used to crash the app when the body was sliced.
            case "content-length": contentLength = min(max(Int(value) ?? 0, 0), 1_000_000)
            case "authorization" where value.hasPrefix("Bearer "): bearer = String(value.dropFirst(7))
            case "x-batron-widget": fromWidget = value == "1"
            default: break
            }
        }
        self.bearer = bearer
        self.fromWidget = fromWidget

        let bodyStart = headerEnd.upperBound
        guard data.count - bodyStart >= contentLength else { return nil }

        method = String(requestLine[0])
        let target = requestLine[1].split(separator: "?", maxSplits: 1)
        path = String(target.first ?? "")
        holdSeconds = target.count > 1
            ? target[1].split(separator: "&").first { $0.hasPrefix("hold=") }.flatMap { Double($0.dropFirst(5)) }
            : nil
        body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
    }
}
