import Foundation
import Darwin

public struct DiscoveredCamera: Sendable, Identifiable, Equatable {
    public var id: String { ip }
    public let ip: String
    public let modeLabel: String
    public let sshBanner: String

    public init(ip: String, modeLabel: String, sshBanner: String) {
        self.ip = ip
        self.modeLabel = modeLabel
        self.sshBanner = sshBanner
    }
}

public struct SonyWiFiQRPayload: Sendable, Equatable {
    public let ssid: String
    public let password: String
    public let suggestedCameraIP: String

    /// Parses standard `WIFI:S:...;T:WPA;P:...;;` and Sony `W01:S:...;P:...;` QR codes.
    public static func parse(_ raw: String) -> SonyWiFiQRPayload? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("WIFI:") || trimmed.hasPrefix("W01:") || trimmed.contains("S:") else {
            return nil
        }

        let body: String
        if let colon = trimmed.firstIndex(of: ":") {
            body = String(trimmed[trimmed.index(after: colon)...])
        } else {
            body = trimmed
        }

        var ssid = ""
        var password = ""
        for token in body.split(separator: ";") {
            if token.hasPrefix("S:") {
                ssid = unescapeQRField(String(token.dropFirst(2)))
            } else if token.hasPrefix("P:") {
                password = unescapeQRField(String(token.dropFirst(2)))
            }
        }
        guard !ssid.isEmpty else { return nil }
        return SonyWiFiQRPayload(ssid: ssid, password: password, suggestedCameraIP: "192.168.122.1")
    }

    private static func unescapeQRField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\:", with: ":")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}

/// Fast concurrent TCP/22 + SSH-banner discovery across Wi-Fi Direct (192.168.122.1),
/// iPhone Personal Hotspot (172.20.10.2...14), and active local Wi-Fi /24 subnets.
public enum CameraDiscovery {
    /// Quick single-host TCP/22 reachability check used by 1-tap Smart Connect before falling back to full scan.
    public static func isPort22Reachable(ip: String, timeoutMS: Int32 = 1200) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            probeSSHHost(ip: ip, modeLabel: "Direct", timeoutMS: timeoutMS) != nil
        }.value
    }

    public static func discoverCameras(timeoutMS: Int32 = 350) async -> [DiscoveredCamera] {
        let candidates = buildCandidateTargets()
        guard !candidates.isEmpty else { return [] }

        return await withTaskGroup(of: DiscoveredCamera?.self) { group in
            var results: [DiscoveredCamera] = []
            let maxConcurrency = 32
            var iterator = candidates.makeIterator()

            for _ in 0..<maxConcurrency {
                guard let next = iterator.next() else { break }
                group.addTask {
                    probeSSHHost(ip: next.ip, modeLabel: next.modeLabel, timeoutMS: timeoutMS)
                }
            }

            for await found in group {
                if let cam = found {
                    results.append(cam)
                }
                if let next = iterator.next() {
                    group.addTask {
                        probeSSHHost(ip: next.ip, modeLabel: next.modeLabel, timeoutMS: timeoutMS)
                    }
                }
            }

            // Prefer Sony/Ubuntu OpenSSH banners and Wi-Fi Direct / Hotspot first
            results.sort { a, b in
                let aPriority = a.sshBanner.contains("OpenSSH_8.2") ? 0 : 1
                let bPriority = b.sshBanner.contains("OpenSSH_8.2") ? 0 : 1
                if aPriority != bPriority { return aPriority < bPriority }
                return a.ip < b.ip
            }
            return results
        }
    }

    private struct Target {
        let ip: String
        let modeLabel: String
    }

    private static func buildCandidateTargets() -> [Target] {
        var seen = Set<String>()
        var targets: [Target] = []

        func add(_ ip: String, _ label: String) {
            if seen.insert(ip).inserted {
                targets.append(Target(ip: ip, modeLabel: label))
            }
        }

        // 1. Sony Wi-Fi Direct fixed camera IP
        add("192.168.122.1", "Wi-Fi Direct")

        // 1b. Always probe iPhone Personal Hotspot range (172.20.10.2...14) regardless of iOS interface name
        for host in 2...14 {
            add("172.20.10.\(host)", "Personal Hotspot")
        }

        // 2. Active local IPv4 interfaces (Hotspot bridge/ap & Wi-Fi en0)
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return targets
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else {
                continue
            }

            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuf,
                socklen_t(hostBuf.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard rc == 0 else { continue }
            let ipStr = String(cString: hostBuf)
            let octets = ipStr.split(separator: ".")
            guard octets.count == 4 else { continue }
            let prefix = "\(octets[0]).\(octets[1]).\(octets[2])"
            let selfLast = Int(octets[3]) ?? -1

            if name.hasPrefix("bridge") || prefix == "172.20.10" {
                // iPhone Personal Hotspot assigns 172.20.10.2 .. 172.20.10.14
                for host in 2...14 where host != selfLast {
                    add("\(prefix).\(host)", "Personal Hotspot")
                }
            } else {
                // Standard /24 Wi-Fi router subnet
                for host in 1...254 where host != selfLast {
                    add("\(prefix).\(host)", "Wi-Fi LAN")
                }
            }
        }
        return targets
    }

    private static func probeSSHHost(ip: String, modeLabel: String, timeoutMS: Int32) -> DiscoveredCamera? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(22).bigEndian
        addr.sin_addr.s_addr = inet_addr(ip)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc < 0 && errno != EINPROGRESS {
            return nil
        }

        if rc < 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard Darwin.poll(&pfd, 1, timeoutMS) > 0 else { return nil }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
            guard soErr == 0 else { return nil }
        }

        // Read SSH server banner (e.g. "SSH-2.0-OpenSSH_8.2p1 Ubuntu-p2623559")
        var banner = "SSH Port 22 Open"
        var rpfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if Darwin.poll(&rpfd, 1, 300) > 0 {
            var buf = [UInt8](repeating: 0, count: 128)
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress, raw.count, 0)
            }
            if n > 0, let str = String(bytes: buf.prefix(n), encoding: .utf8) {
                let firstLine = str.split(whereSeparator: \.isNewline).first.map(String.init) ?? str
                if !firstLine.isEmpty {
                    banner = firstLine
                }
            }
        }

        return DiscoveredCamera(ip: ip, modeLabel: modeLabel, sshBanner: banner)
    }
}
