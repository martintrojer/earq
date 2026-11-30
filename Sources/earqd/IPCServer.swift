import Darwin
import EarqCore
import Foundation

// MARK: - Unix socket server

/// Newline-delimited JSON over `earqd.sock`: one `IPCRequest` per line, one `IPCResponse` per line.
/// Accepting runs on a dedicated serial queue and connections on a concurrent queue; neither ever
/// touches the main run loop, so AppKit menu tracking cannot stall IPC.
final class IPCServer {
    let path: String
    private let handler: (IPCRequest) -> IPCResponse
    private let acceptQueue = DispatchQueue(label: "earqd.ipc.accept")
    private let connQueue = DispatchQueue(label: "earqd.ipc.conn", attributes: .concurrent)
    private var source: DispatchSourceRead?
    private var fd: Int32 = -1
    static let maxLine = 1 << 20

    init(path: String, handler: @escaping (IPCRequest) -> IPCResponse) {
        self.path = path; self.handler = handler
    }

    private static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw EarqError("ipc_error", "socket path too long (\(bytes.count) bytes): \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            for (i, b) in bytes.enumerated() { p[i] = b }
            p[bytes.count] = 0
        }
        return addr
    }

    /// True when another process is accepting on `path`.
    static func isLive(_ path: String) -> Bool {
        guard var addr = try? address(path) else { return false }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { close(s) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }

    func start() throws {
        if Self.isLive(path) { throw EarqError("already_running", "another earqd is listening on \(path)") }
        unlink(path)
        var addr = try Self.address(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw EarqError("ipc_error", "socket(): \(String(cString: strerror(errno)))") }
        let oldMask = umask(0o077)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard rc == 0 else {
            let e = String(cString: strerror(errno)); close(fd); fd = -1
            throw EarqError("ipc_error", "bind(\(path)): \(e)")
        }
        chmod(path, 0o600)
        guard listen(fd, 32) == 0 else { close(fd); fd = -1; throw EarqError("ipc_error", "listen() failed") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        let lfd = fd
        src.setEventHandler { [weak self] in self?.acceptAll(lfd) }
        src.setCancelHandler { close(lfd) }
        source = src
        src.resume()
    }

    func stop() {
        source?.cancel(); source = nil
        if fd >= 0 { unlink(path); fd = -1 }
    }

    private func acceptAll(_ lfd: Int32) {
        while true {
            let c = accept(lfd, nil, nil)
            if c < 0 { return }
            // only the owning user may drive the daemon
            var uid: uid_t = 0, gid: gid_t = 0
            if getpeereid(c, &uid, &gid) != 0 || uid != getuid() { close(c); continue }
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) & ~O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 300, tv_usec: 0)
            setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            connQueue.async { [weak self] in self?.serve(c) }
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            while let nl = buf.firstIndex(of: 0x0A) {
                let line = buf.prefix(upTo: nl)
                buf = Data(buf.suffix(from: buf.index(after: nl)))
                if line.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) { continue }
                guard write(c, respond(Data(line))) else { return }
            }
            if buf.count > Self.maxLine {
                _ = write(c, encode(.failure(id: nil, code: "bad_request", message: "request line too long"))); return
            }
            let n = read(c, &chunk, chunk.count)
            if n <= 0 {
                if !buf.isEmpty { _ = write(c, respond(buf)) }  // tolerate a final unterminated line
                return
            }
            buf.append(contentsOf: chunk[0..<n])
        }
    }

    private func respond(_ line: Data) -> Data {
        guard let req = try? JSONDecoder().decode(IPCRequest.self, from: line) else {
            return encode(
                .failure(id: nil, code: "bad_request", message: "malformed IPC request (expected {id, method, params})")
            )
        }
        return encode(handler(req))
    }

    private func encode(_ r: IPCResponse) -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var d =
            (try? e.encode(r))
            ?? Data(#"{"id":"","ok":false,"error":{"code":"internal","message":"encode failed"}}"#.utf8)
        d.append(0x0A)
        return d
    }

    private func write(_ c: Int32, _ d: Data) -> Bool {
        d.withUnsafeBytes { p in
            var sent = 0
            while sent < p.count {
                let n = Darwin.write(c, p.baseAddress! + sent, p.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }
}

// MARK: - Atomic config writer (earqd is the single writer of config.json)

enum AtomicFile {
    /// write temp file in the same directory, fsync, rename over the target.
    static func write(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(
            ".\(url.lastPathComponent).tmp-\(getpid())-\(UInt32.random(in: 0...UInt32.max))")
        let fd = open(tmp.path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw EarqError("write_failed", "cannot create \(tmp.path): \(String(cString: strerror(errno)))")
        }
        let ok = data.withUnsafeBytes { p -> Bool in
            var off = 0
            while off < p.count {
                let n = Darwin.write(fd, p.baseAddress! + off, p.count - off)
                if n <= 0 { return false }
                off += n
            }
            return fsync(fd) == 0
        }
        close(fd)
        guard ok, rename(tmp.path, url.path) == 0 else {
            unlink(tmp.path)
            throw EarqError("write_failed", "atomic write of \(url.path) failed: \(String(cString: strerror(errno)))")
        }
    }
}

// MARK: - Directory watcher

/// Watches a *directory* (not file descriptors, which go stale on atomic rename) and fires a
/// debounced callback. Reopens itself when the directory is deleted, renamed or created later.
final class DirectoryWatcher {
    let path: String
    private let queue: DispatchQueue
    private let debounce: DispatchTimeInterval
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var stopped = false

    init(
        path: String, queue: DispatchQueue = DispatchQueue(label: "earqd.watch"),
        debounce: DispatchTimeInterval = .milliseconds(150), onChange: @escaping () -> Void
    ) {
        self.path = path; self.queue = queue; self.debounce = debounce; self.onChange = onChange
    }

    func start() { queue.async { self.open_() } }

    func stop() {
        queue.sync {
            stopped = true
            pending?.cancel(); pending = nil
            source?.cancel(); source = nil
        }
    }

    private func open_() {
        guard !stopped, source == nil else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else {
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.open_() }  // not there yet
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .link, .extend, .attrib],
            queue: queue)
        s.setEventHandler { [weak self, weak s] in
            guard let self, let s else { return }
            let ev = s.data
            if ev.contains(.delete) || ev.contains(.rename) {
                s.cancel(); self.source = nil
                self.queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.open_() }
            }
            self.schedule()
        }
        s.setCancelHandler { close(fd) }
        source = s
        s.resume()
        schedule()  // pick up anything that happened while we were not watching
    }

    private func schedule() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pending = w
        queue.asyncAfter(deadline: .now() + debounce, execute: w)
    }
}

// MARK: - Route-bound local tone arming

/// A tone may only play on a route the user armed locally (menubar). Any route change — a new
/// `output.device`, the device vanishing/reappearing, sleep or a restart — disarms and bumps
/// `generation`, so a confirmation shown for one route instance can never arm another.
struct RouteArming: Equatable {
    /// What the user was shown when asked to confirm.
    struct Token: Equatable { var route: String; var generation: UInt64 }

    private(set) var armedRoute: String?
    private(set) var currentRoute: String?
    /// Backend route instance (aggregate) behind `currentRoute`; a rebuild under the same UID is a new route.
    private(set) var currentInstance: Int?
    private(set) var generation: UInt64 = 0

    var isArmed: Bool { armedRoute != nil && armedRoute == currentRoute }
    var token: Token? { currentRoute.map { Token(route: $0, generation: generation) } }

    /// Arms only if the confirmed token still names the current route instance.
    @discardableResult
    mutating func arm(confirmed t: Token) -> Bool {
        guard t == token else { return false }
        armedRoute = t.route
        return true
    }
    mutating func disarm() { armedRoute = nil }

    /// Returns true when the route (UID or backend instance) changed; the caller aborts any tone.
    mutating func update(route: String?, instance: Int? = nil) -> Bool {
        let inst = route == nil ? nil : instance
        guard route != currentRoute || inst != currentInstance else { return false }
        currentRoute = route; currentInstance = inst
        generation &+= 1
        armedRoute = nil
        return true
    }
}
