import Darwin
import Foundation
import Security

/// Finds this Mac's Tailscale address so phones can reach it from any network.
enum Tailscale {
    private static let cliPath = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    /// The Mac's address in Tailscale's 100.64.0.0/10 range, if Tailscale is connected.
    static func ipv4() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            if let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var address = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                let value = UInt32(bigEndian: address.s_addr)
                if value & 0xFFC0_0000 == 0x6440_0000 {   // 100.64.0.0/10
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN))
                    return String(cString: buffer)
                }
            }
            cursor = entry.pointee.ifa_next
        }
        return nil
    }

    /// MagicDNS name (e.g. "my-mac.tail1234.ts.net"), via the Tailscale CLI. Slow-ish: call off the main thread.
    static func dnsName() -> String? {
        guard FileManager.default.isExecutableFile(atPath: cliPath) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cliPath)
        process.arguments = ["status", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = root["Self"] as? [String: Any],
              var name = me["DNSName"] as? String, !name.isEmpty else { return nil }
        if name.hasSuffix(".") { name.removeLast() }
        return name
    }

    /// "https://my-mac.tailXXXX.ts.net" when Tailscale Funnel is publishing BatteryBar's
    /// remote port to the internet, else nil. Slow-ish: call off the main thread.
    static func funnelURL() -> String? {
        guard let data = run(["funnel", "status", "--json"]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let allow = root["AllowFunnel"] as? [String: Bool],
              let web = root["Web"] as? [String: Any] else { return nil }
        for (hostPort, config) in web where allow[hostPort] == true {
            guard let handlers = (config as? [String: Any])?["Handlers"] as? [String: Any],
                  let root = handlers["/"] as? [String: Any],
                  let proxy = root["Proxy"] as? String, proxy.hasSuffix(":\(PhoneServer.remotePort.rawValue)") else { continue }
            let host = hostPort.hasSuffix(":443") ? String(hostPort.dropLast(4)) : hostPort
            return "https://" + host
        }
        return nil
    }

    private static func run(_ arguments: [String]) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: cliPath) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cliPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}

/// The secret phones must send to reach the Mac through Funnel. Made once, kept in a 0600 file.
enum RemoteToken {
    static let value: String = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BatteryBar", isDirectory: true)
        let file = dir.appendingPathComponent("remote-token")
        if let saved = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           saved.count >= 32 { return saved }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        return token
    }()
}
