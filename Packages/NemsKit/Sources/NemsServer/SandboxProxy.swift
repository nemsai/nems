import Foundation
import Darwin
import NemsProtocol

/// The network allowlist of one sandboxed session: an HTTP proxy on localhost that only
/// connects to allowed hosts.
///
/// The sandbox profile can only filter by IP and port, not by host name, so a sandboxed
/// session can reach localhost and nothing else, and its proxy variables point here.
/// HTTPS goes through `CONNECT host:443` (the proxy sees the host, not the traffic);
/// plain HTTP is forwarded. A refused host is reported for "allow this", and a new
/// allowlist applies to the next connection.
final class SandboxProxy: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var hosts: [String]
    private var isStopped = false
    private let acceptSource: DispatchSourceRead
    /// A host that was refused; called on a background thread.
    private let onBlocked: @Sendable (String) -> Void

    init?(hosts: [String], onBlocked: @escaping @Sendable (String) -> Void) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            close(fd)
            return nil
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
        listenFD = fd
        self.hosts = hosts
        self.onBlocked = onBlocked
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        acceptSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        acceptSource.setEventHandler { [weak self] in self?.acceptConnections() }
        acceptSource.setCancelHandler { close(fd) }
        acceptSource.resume()
    }

    /// The proxy settings a sandboxed shell gets.
    var environment: [String: String] {
        let url = "http://127.0.0.1:\(port)"
        var environment: [String: String] = [:]
        for name in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] {
            environment[name] = url
        }
        environment["NO_PROXY"] = "localhost,127.0.0.1,::1"
        environment["no_proxy"] = "localhost,127.0.0.1,::1"
        return environment
    }

    func setHosts(_ hosts: [String]) {
        lock.withLock { self.hosts = hosts }
    }

    func stop() {
        let wasStopped = lock.withLock { () -> Bool in
            defer { isStopped = true }
            return isStopped
        }
        if !wasStopped { acceptSource.cancel() }
    }

    deinit { stop() }

    private func acceptConnections() {
        while true {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            // One thread per connection: blocking reads and a simple relay.
            let thread = Thread { [weak self] in
                self?.serve(client)
                close(client)
            }
            thread.stackSize = 256 * 1024
            thread.start()
        }
    }

    // MARK: - One connection

    private func serve(_ client: Int32) {
        guard let (head, rest) = readHead(client) else { return }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ").map(String.init) ?? []
        guard parts.count >= 3 else { return respond(client, 400, "Bad request") }
        let method = parts[0]
        let target = parts[1]

        let host: String
        let port: UInt16
        var upstreamHead: Data?
        if method.uppercased() == "CONNECT" {
            guard let (h, p) = Self.split(hostPort: target, defaultPort: 443) else { return respond(client, 400, "Bad request") }
            host = h
            port = p
        } else {
            // A proxied plain-HTTP request: "GET http://host/path HTTP/1.1".
            guard let url = URL(string: target), let h = url.host else { return respond(client, 400, "Bad request") }
            host = h
            port = UInt16(url.port ?? 80)
            var path = url.path.isEmpty ? "/" : url.path
            if let query = url.query { path += "?" + query }
            var rewritten = ["\(method) \(path) \(parts[2])"]
            rewritten.append(contentsOf: lines.dropFirst().filter { !$0.lowercased().hasPrefix("proxy-") })
            upstreamHead = Data(rewritten.joined(separator: "\r\n").utf8)
        }

        let allowed = lock.withLock { SandboxPolicy.allows(host, in: hosts) }
        guard allowed else {
            onBlocked(host)
            return respond(client, 403, "Nems sandbox: \(host) isn't on this workspace's network allowlist. Allow it from the banner in the pane.")
        }
        guard let upstream = Self.connect(host: host, port: port) else {
            return respond(client, 502, "Nems sandbox proxy: couldn't connect to \(host):\(port).")
        }
        defer { close(upstream) }
        if let upstreamHead {
            guard Self.writeAll(upstream, upstreamHead), Self.writeAll(upstream, rest) else { return }
        } else {
            guard Self.writeAll(client, Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)) else { return }
            if !rest.isEmpty, !Self.writeAll(upstream, rest) { return }
        }
        Self.relay(client, upstream)
    }

    /// The request head (up to the blank line) and whatever came after it.
    private func readHead(_ fd: Int32) -> (String, Data)? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let separator = Data("\r\n\r\n".utf8)
        while data.count < 64 * 1024 {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer[0..<count])
            if let range = data.range(of: separator) {
                let head = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                return (head, Data(data[range.upperBound...]))
            }
        }
        return nil
    }

    private func respond(_ fd: Int32, _ status: Int, _ message: String) {
        let reason = [400: "Bad Request", 403: "Forbidden", 502: "Bad Gateway"][status] ?? "Error"
        let body = message + "\n"
        let response = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        _ = Self.writeAll(fd, Data(response.utf8))
    }

    private static func split(hostPort: String, defaultPort: UInt16) -> (String, UInt16)? {
        // "[::1]:443", "host:443", "host"
        if hostPort.hasPrefix("["), let end = hostPort.firstIndex(of: "]") {
            let host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<end])
            let port = hostPort[end...].split(separator: ":").last.flatMap { UInt16($0) } ?? defaultPort
            return (host, port)
        }
        let parts = hostPort.split(separator: ":")
        guard let host = parts.first, !host.isEmpty else { return nil }
        return (String(host), parts.count > 1 ? UInt16(parts[1]) ?? defaultPort : defaultPort)
    }

    private static func connect(host: String, port: UInt16) -> Int32? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &results) == 0, let first = results else { return nil }
        defer { freeaddrinfo(results) }
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let info = entry {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var noSigPipe: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 { return fd }
                close(fd)
            }
            entry = info.pointee.ai_next
        }
        return nil
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    /// Copies bytes both ways until either side closes.
    private static func relay(_ a: Int32, _ b: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var fds = [pollfd(fd: a, events: Int16(POLLIN), revents: 0), pollfd(fd: b, events: Int16(POLLIN), revents: 0)]
        while true {
            guard poll(&fds, 2, -1) > 0 else {
                if errno == EINTR { continue }
                return
            }
            for (index, entry) in fds.enumerated() where entry.revents != 0 {
                let from = entry.fd
                let to = index == 0 ? b : a
                let count = read(from, &buffer, buffer.count)
                guard count > 0, writeAll(to, Data(buffer[0..<count])) else { return }
            }
        }
    }
}
