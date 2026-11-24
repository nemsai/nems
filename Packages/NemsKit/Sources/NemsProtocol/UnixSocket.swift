import Foundation
import Darwin

public enum UnixSocketError: Error, CustomStringConvertible {
    case pathTooLong(String)
    case system(String, Int32)

    public var description: String {
        switch self {
        case .pathTooLong(let path): "Socket path too long: \(path)"
        case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// Thin wrappers around the BSD socket calls for `AF_UNIX` stream sockets.
public enum UnixSocket {
    /// Connects to a listening socket. Returns a blocking fd with close-on-exec set.
    public static func connect(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocketError.system("socket", errno) }
        setCloseOnExec(fd)
        setNoSigPipe(fd)
        do {
            try withAddress(path) { address, length in
                if Darwin.connect(fd, address, length) != 0 {
                    throw UnixSocketError.system("connect", errno)
                }
            }
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    /// Binds and listens, replacing any stale socket file at `path`.
    public static func listen(path: String) throws -> Int32 {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocketError.system("socket", errno) }
        setCloseOnExec(fd)
        do {
            try withAddress(path) { address, length in
                if bind(fd, address, length) != 0 {
                    throw UnixSocketError.system("bind", errno)
                }
            }
            // Only the current user may talk to the server.
            chmod(path, 0o600)
            if Darwin.listen(fd, 64) != 0 {
                throw UnixSocketError.system("listen", errno)
            }
        } catch {
            close(fd)
            throw error
        }
        setNonBlocking(fd)
        return fd
    }

    public static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    public static func setCloseOnExec(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFD)
        _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
    }

    /// Writing to a closed peer returns EPIPE instead of raising SIGPIPE.
    public static func setNoSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func withAddress(
        _ path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Void
    ) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else { throw UnixSocketError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
