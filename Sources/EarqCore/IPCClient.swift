import Foundation

#if canImport(Darwin)
    import Darwin
#endif

/// Newline-delimited JSON over the earqd Unix socket: one `IPCRequest` line, one `IPCResponse` line.
public struct IPCClient {
    public var socketPath: String
    public var timeout: TimeInterval
    public init(socketPath: String, timeout: TimeInterval = 10) { self.socketPath = socketPath; self.timeout = timeout }

    func notRunning() -> EarqError {
        EarqError("daemon_not_running", "earqd is not running (cannot connect to \(socketPath))")
    }

    public func send(_ req: IPCRequest, timeout override: TimeInterval? = nil) throws -> IPCResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw EarqError("ipc_error", "socket(): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw EarqError("ipc_error", "socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in bytes.enumerated() { p[i] = b }
            p[bytes.count] = 0
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { throw notRunning() }

        let t = override ?? timeout
        var tv = timeval(tv_sec: Int(t), tv_usec: Int32((t - floor(t)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var payload = try JSONEncoder().encode(req); payload.append(0x0A)
        var sent = 0
        try payload.withUnsafeBytes { buf in
            while sent < buf.count {
                let n = write(fd, buf.baseAddress! + sent, buf.count - sent)
                if n <= 0 { throw EarqError("ipc_error", "write failed: \(String(cString: strerror(errno)))") }
                sent += n
            }
        }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !data.contains(0x0A) {
            let n = read(fd, &chunk, chunk.count)
            if n < 0 { throw EarqError("ipc_timeout", "no response from earqd within \(Int(t))s") }
            if n == 0 { break }
            data.append(contentsOf: chunk[0..<n])
        }
        if let nl = data.firstIndex(of: 0x0A) { data = data.prefix(upTo: nl) }
        guard !data.isEmpty else { throw EarqError("ipc_error", "empty response from earqd") }
        do { return try JSONDecoder().decode(IPCResponse.self, from: data) } catch {
            throw EarqError("ipc_error", "malformed response from earqd: \(error)")
        }
    }

    /// Sends and unwraps: daemon-side errors become `EarqError(code, message)`.
    public func call(_ method: String, _ params: [String: JSONValue] = [:], timeout: TimeInterval? = nil) throws
        -> JSONValue
    {
        let r = try send(IPCRequest(method: method, params: params), timeout: timeout)
        if r.ok { return r.result ?? .null }
        throw EarqError(r.error?.code ?? "daemon_error", r.error?.message ?? "unknown daemon error")
    }
}
