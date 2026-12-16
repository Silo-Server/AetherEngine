import Darwin
import Foundation
import os

enum FixtureServerError: Error, CustomStringConvertible, LocalizedError {
    case socketCreate(tag: String, errno: Int32), bind(tag: String, errno: Int32)
    case listen(tag: String, errno: Int32), getsockname(tag: String, errno: Int32)

    var description: String {
        switch self {
        case .socketCreate(let tag, let e): return "\(tag): socket() failed (errno=\(e))"
        case .bind(let tag, let e): return "\(tag): bind() failed (errno=\(e))"
        case .listen(let tag, let e): return "\(tag): listen() failed (errno=\(e))"
        case .getsockname(let tag, let e): return "\(tag): getsockname() failed (errno=\(e))"
        }
    }
    var errorDescription: String? { description }
}

struct FixtureHTTPRequest: Sendable { let path: String, headers: [String: String] }

/// Shared blocking BSD-socket loopback HTTP server for `HLSFixture` and `LiveFixture`.
final class FixtureHTTPServer: @unchecked Sendable {
    private struct State: Sendable {
        var listenFd: Int32 = -1, shouldStop = false, clientFds: Set<Int32> = [], port: UInt16 = 0
    }

    private let tag: String
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let acceptQueue: DispatchQueue
    let workQueue: DispatchQueue

    init(tag: String, queuePrefix: String) {
        self.tag = tag
        self.acceptQueue = DispatchQueue(label: "\(queuePrefix).accept", qos: .userInitiated)
        self.workQueue = DispatchQueue(label: "\(queuePrefix).work", qos: .userInitiated, attributes: .concurrent)
    }

    deinit { stop() }

    var port: UInt16 { state.withLock { $0.port } }
    var isStopping: Bool { state.withLock { $0.shouldStop } }

    func start(preferredPort: UInt16 = 0, fallbackToEphemeral: Bool = false,
               handler: @escaping @Sendable (Int32) -> Void) throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw FixtureServerError.socketCreate(tag: tag, errno: errno) }
        var on: Int32 = 1
        let intLen = socklen_t(MemoryLayout<Int32>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, intLen)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, intLen)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = preferredPort.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        func tryBind(_ a: inout sockaddr_in) -> Int32 {
            withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }}
        }
        if tryBind(&addr) != 0 {
            var ok = false
            if fallbackToEphemeral && preferredPort != 0 { addr.sin_port = 0; ok = tryBind(&addr) == 0 }
            if !ok { let e = errno; Darwin.close(fd); throw FixtureServerError.bind(tag: tag, errno: e) }
        }
        guard listen(fd, 16) == 0 else { let e = errno; Darwin.close(fd); throw FixtureServerError.listen(tag: tag, errno: e) }

        var actual = sockaddr_in(), actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &actualLen) } }
        guard rc == 0 else { let e = errno; Darwin.close(fd); throw FixtureServerError.getsockname(tag: tag, errno: e) }
        let assigned = UInt16(bigEndian: actual.sin_port)

        state.withLock { s -> Void in s.listenFd = fd; s.port = assigned; s.shouldStop = false }
        acceptQueue.async { [weak self] in self?.acceptLoop(handler: handler) }
        return assigned
    }

    func stop() {
        let (fd, clients) = state.withLock { s -> (Int32, Set<Int32>) in
            s.shouldStop = true
            let listen = s.listenFd, active = s.clientFds
            s.listenFd = -1; s.port = 0; s.clientFds.removeAll()
            return (listen, active)
        }
        if fd >= 0 { Darwin.close(fd) }
        for c in clients { Darwin.close(c) }
    }

    @discardableResult
    func claimAndClose(_ fd: Int32, sendRST: Bool = false) -> Bool {
        guard state.withLock({ $0.clientFds.remove(fd) != nil }) else { return false }
        if sendRST {
            var ling = Darwin.linger(); ling.l_onoff = 1; ling.l_linger = 0
            _ = setsockopt(fd, SOL_SOCKET, SO_LINGER, &ling, socklen_t(MemoryLayout<Darwin.linger>.size))
        }
        Darwin.close(fd)
        return true
    }

    private func acceptLoop(handler: @escaping @Sendable (Int32) -> Void) {
        while true {
            let (stopping, fd) = state.withLock { ($0.shouldStop, $0.listenFd) }
            if stopping || fd < 0 { return }
            var caddr = sockaddr_in(), clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &clen) } }
            if cfd < 0 {
                let e = errno
                if e == EBADF || e == EINVAL { return }
                if e == EINTR || e == EAGAIN { continue }
                print("[\(tag)] accept failed: errno=\(e); accept loop exiting"); return
            }
            var on: Int32 = 1
            _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let admitted = state.withLock { s -> Bool in
                guard !s.shouldStop else { return false }
                _ = s.clientFds.insert(cfd); return true
            }
            guard admitted else { Darwin.close(cfd); return }
            workQueue.async { [weak self] in
                defer { self?.claimAndClose(cfd) }
                handler(cfd)
            }
        }
    }

    // MARK: - HTTP I/O

    static func readRequest(_ fd: Int32, maxBytes: Int = 16384) -> FixtureHTTPRequest? {
        var buf = [UInt8](repeating: 0, count: 4096), received: [UInt8] = []
        received.reserveCapacity(1024)
        while true {
            let n = buf.withUnsafeMutableBufferPointer { recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { return nil }
            received.append(contentsOf: buf[0..<n])
            guard let endIdx = received.firstRange(of: [0x0D, 0x0A, 0x0D, 0x0A]) else {
                if received.count > maxBytes { return nil }; continue
            }
            var lines = (String(bytes: received[..<endIdx.lowerBound], encoding: .utf8) ?? "").components(separatedBy: "\r\n")
            guard !lines.isEmpty else { return nil }
            let parts = lines.removeFirst().split(separator: " ", maxSplits: 3)
            guard parts.count >= 2 else { return nil }
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                    line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            return FixtureHTTPRequest(path: String(parts[1]), headers: headers)
        }
    }

    static func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
        var written = 0, total = bytes.count
        guard total > 0 else { return true }
        return bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            while written < total {
                let r = send(fd, base.advanced(by: written), total - written, 0)
                if r < 0 { if errno == EINTR { continue }; return false }
                if r == 0 { return false }
                written += r
            }
            return true
        }
    }

    static func sendResponse(fd: Int32, status: Int, reason: String, headers: [String] = [], body: [UInt8] = []) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for h in headers { head += "\(h)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        _ = writeAll(fd: fd, bytes: [UInt8](head.utf8))
        if !body.isEmpty { _ = writeAll(fd: fd, bytes: body) }
    }

    static func send200(fd: Int32, contentType: String, body: [UInt8]) {
        sendResponse(fd: fd, status: 200, reason: "OK", headers: ["Content-Type: \(contentType)", "Cache-Control: no-cache, no-store"], body: body)
    }
    static func send200(fd: Int32, contentType: String, text: String) { send200(fd: fd, contentType: contentType, body: [UInt8](text.utf8)) }
    static func send404(fd: Int32) { sendResponse(fd: fd, status: 404, reason: "Not Found") }
    static func send302(fd: Int32, location: String) {
        sendResponse(fd: fd, status: 302, reason: "Found", headers: ["Location: \(location)", "Cache-Control: no-cache, no-store"])
    }
    static func sendDenied(fd: Int32, status: Int) {
        let reason = status == 401 ? "Unauthorized" : (status == 403 ? "Forbidden" : "Denied")
        sendResponse(fd: fd, status: status, reason: reason, headers: status == 401 ? ["WWW-Authenticate: Bearer realm=\"fixture\""] : [])
    }
}
