// Transport - bytes to and from control units, below the allowlist. Internal: only Car reaches it, and Car
// checks every request first. Two adapters: TcpTransport (HSFZ to the car's ENET gateway) and ReplayTransport.
import Darwin
import Foundation

protocol Transport: AnyObject, Sendable {
    /// One unit's final response; nil when it does not answer.
    func send(_ target: UInt8, _ uds: [UInt8]) throws -> [UInt8]?
    /// Every unit's response to a functional request.
    func sendAll(_ uds: [UInt8]) throws -> [UInt8: [UInt8]]
    func close()
}

public struct LinkError: Error, CustomStringConvertible {
    public let description: String
}

/// HSFZ over TCP 6801: [length u32][control u16][source][target][UDS]. Blocking; Car calls it off the main thread.
final class TcpTransport: Transport, @unchecked Sendable {
    static let port: UInt16 = 6801
    let fd: Int32
    let timeout: Double
    var last = Date.distantPast
    var quiet = 1.5, functionalLimit = 15.0

    /// `interface`: pin the connection there (see `pin`); nil leaves it to the routing table.
    init(host: String, port: UInt16 = TcpTransport.port, timeout: Double = 3, interface: UInt32? = nil) throws {
        self.timeout = timeout
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { throw LinkError(description: "bad address \(host)") }
        guard Self.isLocal(UInt32(bigEndian: addr.sin_addr.s_addr)) else {
            throw LinkError(description: "\(host) is not a local address (the ENET gateway is link-local or private)")
        }
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LinkError(description: "socket: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1, secs = Int32(max(1, timeout))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))      // a closed gateway is an error, not a crash
        setsockopt(fd, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &secs, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        if let i = interface { pin(fd, to: i) }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if ok != 0 {
            let e = String(cString: strerror(errno))                // deinit closes fd
            throw LinkError(description: "no connection to \(host): \(e)")
        }
    }

    /// 169.254/16 (ENET link-local), 10/8, 172.16/12, 192.168/16, 127/8 (tests)
    static func isLocal(_ a: UInt32) -> Bool {
        a >> 16 == 0xA9FE || a >> 24 == 10 || a >> 20 == 0xAC1 || a >> 16 == 0xC0A8 || a >> 24 == 127
    }

    private func setTimeout(_ s: Double) {
        var tv = timeval(tv_sec: Int(s), tv_usec: Int32((s - floor(s)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// n bytes, or nil on timeout
    private func read(_ n: Int) throws -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: n), got = 0
        let giveUp = Date().addingTimeInterval(timeout)
        while got < n {
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r == 0 { throw LinkError(description: "the gateway closed the connection") }
            if r < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if got == 0 { return nil }
                    if Date() > giveUp { throw LinkError(description: "the gateway stalled mid-frame") }
                    continue
                }
                throw LinkError(description: String(cString: strerror(errno)))
            }
            got += r
        }
        return buf
    }

    /// (source, payload) of the next diagnostic frame; nil on timeout. Acks and empty frames skipped.
    private func frame(within s: Double) throws -> (UInt8, [UInt8])? {
        let end = Date().addingTimeInterval(s)
        while Date() < end {
            setTimeout(max(0.05, end.timeIntervalSinceNow))
            guard let h = try read(6) else { return nil }
            let len = Int(h[0]) << 24 | Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
            let ctrl = Int(h[4]) << 8 | Int(h[5])
            setTimeout(timeout)
            guard len >= 2, len <= 65_536, let body = try read(len) else { throw LinkError(description: "bad frame length \(len)") }
            if ctrl != 1 || body.count <= 2 { continue }
            return (body[0], Array(body[2...]))
        }
        return nil
    }

    private func write(_ target: UInt8, _ uds: [UInt8]) throws {
        try Allowlist.check(target, uds)                      // second line of defence: the socket itself
        let gap = 0.04 - Date().timeIntervalSince(last)
        if gap > 0 { Thread.sleep(forTimeInterval: gap) }
        let n = UInt32(2 + uds.count)
        let msg = [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF), 0, 1, Address.tester, target] + uds
        let w = msg.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, msg.count, 0) }
        if w != msg.count { throw LinkError(description: "send failed") }
    }

    static func pending(_ p: [UInt8]) -> Bool { p.count >= 3 && p[0] == 0x7F && p[2] == 0x78 }

    func send(_ target: UInt8, _ uds: [UInt8]) throws -> [UInt8]? {
        try write(target, uds)
        defer { last = Date() }
        var end = Date().addingTimeInterval(timeout)
        while Date() < end {
            guard let (src, p) = try frame(within: end.timeIntervalSinceNow) else { return nil }
            if src != target { continue }
            if Self.pending(p) { end = Date().addingTimeInterval(5); continue }
            return p
        }
        return nil
    }

    func sendAll(_ uds: [UInt8]) throws -> [UInt8: [UInt8]] {
        try write(Address.all, uds)
        defer { last = Date() }
        var out: [UInt8: [UInt8]] = [:]
        let end = Date().addingTimeInterval(functionalLimit)
        while Date() < end, let (src, p) = try frame(within: min(quiet, end.timeIntervalSinceNow)) {
            if !Self.pending(p) { out[src] = p }
        }
        return out
    }

    /// Ends the link at once: a request waiting in another thread fails now, later ones fail too. The descriptor itself
    /// is released in deinit, so a request still in flight can never land on a reused descriptor.
    func close() { shutdown(fd, SHUT_RDWR) }
    deinit { if fd >= 0 { Darwin.close(fd) } }
}

/// Answers from a saved probe's exchanges: {"12:0100": "4100…", "df:1902ff": {"12": "5902…"}}.
final class ReplayTransport: Transport, @unchecked Sendable {
    let exchanges: [String: Any]
    init(exchanges: [String: Any]) { self.exchanges = exchanges }

    func send(_ target: UInt8, _ uds: [UInt8]) throws -> [UInt8]? {
        (exchanges[String(format: "%02x:", target) + hex(uds)] as? String).map(unhex)
    }

    func sendAll(_ uds: [UInt8]) throws -> [UInt8: [UInt8]] {
        let m = exchanges[String(format: "%02x:", Address.all) + hex(uds)] as? [String: String] ?? [:]
        return Dictionary(uniqueKeysWithValues: m.compactMap { k, v in UInt8(k, radix: 16).map { ($0, unhex(v)) } })
    }

    func close() {}
}

/// Indexes of up interfaces holding a 169.254/16 address: where an ENET cable shows up. Read again on every
/// discovery pass, since the address appears (and changes) a few seconds after the cable meets the car.
func linkLocalInterfaces() -> [UInt32] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return [] }
    defer { freeifaddrs(head) }
    var out: [UInt32] = []
    var p = head
    while let i = p {
        defer { p = i.pointee.ifa_next }
        let f = Int32(i.pointee.ifa_flags)
        guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET),
              f & IFF_UP != 0, f & IFF_RUNNING != 0, f & IFF_LOOPBACK == 0 else { continue }
        let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        let idx = if_nametoindex(i.pointee.ifa_name)
        if a >> 16 == 0xA9FE, idx != 0, !out.contains(idx) { out.append(idx) }
    }
    return out
}

/// Pins a socket to one interface. macOS routes all of 169.254/16 to a single interface, often Wi-Fi rather than
/// the ENET adapter, so an unpinned broadcast or connect never reaches the car.
@discardableResult
func pin(_ fd: Int32, to index: UInt32) -> Bool {
    var i = index
    return setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &i, socklen_t(MemoryLayout<UInt32>.size)) == 0
}

/// The ENET gateway: HSFZ identification broadcast to UDP 6811 from every link-local interface, plus one unpinned
/// socket; (ip, ident text, interface it answered on) of the first answer.
public func discoverGateway(timeout: Double = 12) -> (ip: String, ident: String, interface: UInt32?)? {
    let ident: [UInt8] = [0, 0, 0, 0, 0, 0x11]
    let targets: [sockaddr_in] = ["169.254.255.255", "255.255.255.255"].map {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = UInt16(6811).bigEndian
        inet_pton(AF_INET, $0, &a.sin_addr)
        return a
    }
    var socks: [UInt32?: Int32] = [:]
    defer { socks.values.forEach { Darwin.close($0) } }
    func open(_ iface: UInt32?) {
        guard socks[iface] == nil else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        if let i = iface, !pin(fd, to: i) { Darwin.close(fd); return }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        socks[iface] = fd
    }
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        open(nil)
        linkLocalInterfaces().forEach { open($0) }
        for fd in socks.values {
            for var a in targets {
                _ = withUnsafePointer(to: &a) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, ident, ident.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
            }
        }
        var fds = socks.values.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        guard poll(&fds, nfds_t(fds.count), 700) > 0 else { continue }
        for (iface, fd) in socks {
            var buf = [UInt8](repeating: 0, count: 2048)
            var from = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            if n > 6 {
                var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                inet_ntop(AF_INET, &from.sin_addr, &ip, socklen_t(INET_ADDRSTRLEN))
                return (String(cString: ip), String(decoding: buf[6..<n], as: UTF8.self), iface)
            }
        }
    }
    return nil
}

/// A link-local gateway is tried on the interface it answered on, then on every link-local interface, then by
/// the routing table; any other address only by the routing table.
func connectGateway(host: String, interface: UInt32? = nil) throws -> TcpTransport {
    guard host.hasPrefix("169.254.") else { return try TcpTransport(host: host) }
    var tries: [UInt32?] = interface.map { [$0] } ?? []
    for i in linkLocalInterfaces() where i != interface { tries.append(i) }
    tries.append(nil)
    var last: Error?
    for i in tries {
        do { return try TcpTransport(host: host, interface: i) } catch { last = error }
    }
    throw last ?? LinkError(description: "no connection to \(host)")
}
