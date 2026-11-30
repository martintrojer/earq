import Darwin
import EarqCore
import Foundation

// MARK: - Unix socket server

/// Per-request state shared by the socket queue and the handler thread: wait admission and
/// cancellation when the client disconnects.
final class IPCRequestContext: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    fileprivate var admit: () -> Bool = { false }

    init() {}

    /// The client went away: a handler blocked in `--wait` can return (its run keeps playing).
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    fileprivate func cancel() { lock.lock(); cancelled = true; lock.unlock() }

    /// Takes the server's single `--wait` slot for this request (until it returns or the client
    /// disconnects). Call only after validating the request, so usage errors are never masked.
    func admitWait() -> Bool { admit() }
}

/// Newline-delimited JSON over `earqd.sock`: one `IPCRequest` per line, one `IPCResponse` per line.
/// Socket I/O is nonblocking on a serial queue. Only complete requests use workers, never idle
/// sockets, and a waiting tone cannot consume the workers needed by Stop and Status.
final class IPCServer {
    let path: String
    private let handler: (IPCRequest, IPCRequestContext) -> IPCResponse
    private let acceptQueue = DispatchQueue(label: "earqd.ipc.accept")
    private let connQueue = DispatchQueue(label: "earqd.ipc.conn", attributes: .concurrent)
    private var source: DispatchSourceRead?
    private var idleTimer: DispatchSourceTimer?
    private var connections: [Int32: Connection] = [:]
    /// The connection holding the single `--wait` slot.
    private var waitOwner: Connection?
    private static let maxConnections = 192

    private final class Connection {
        let fd: Int32
        let readSource: DispatchSourceRead
        var writeSource: DispatchSourceWrite?
        var input = Data()
        var output = Data()
        var sent = 0
        var eof = false
        /// A request is being handled or its response written.
        var busy = false
        var readsSuspended = false
        /// Set while the handler runs.
        var context: IPCRequestContext?
        var activity = DispatchTime.now()

        init(_ fd: Int32, queue: DispatchQueue) {
            self.fd = fd
            readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            readSource.setCancelHandler { close(fd) }
        }
    }
    private var fd: Int32 = -1
    static let maxLine = 1 << 20

    init(path: String, handler: @escaping (IPCRequest, IPCRequestContext) -> IPCResponse) {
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
        guard listen(fd, SOMAXCONN) == 0 else { close(fd); fd = -1; throw EarqError("ipc_error", "listen() failed") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        let lfd = fd
        src.setEventHandler { [weak self] in self?.acceptAll(lfd) }
        src.setCancelHandler { close(lfd) }
        source = src
        let timer = DispatchSource.makeTimerSource(queue: acceptQueue)
        timer.schedule(deadline: .now() + 30, repeating: .seconds(30))
        timer.setEventHandler { [weak self] in self?.expireIdleConnections() }
        idleTimer = timer
        timer.resume()
        src.resume()
    }

    func stop() {
        acceptQueue.sync {
            source?.cancel(); source = nil
            idleTimer?.cancel(); idleTimer = nil
            for c in connections.values { disconnect(c) }
            if fd >= 0 { unlink(path); fd = -1 }
        }
    }

    private func acceptAll(_ lfd: Int32) {
        for _ in 0..<32 {
            let fd = accept(lfd, nil, nil)
            if fd < 0 { return }
            // Only the owning user may drive the daemon.
            var uid: uid_t = 0, gid: gid_t = 0, one: Int32 = 1
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { close(fd); continue }
            // At the cap, make room by closing the longest-idle connection that is not inside a
            // request (or wait); refuse only when every connection is busy.
            if connections.count >= Self.maxConnections {
                guard let idle = connections.values.filter({ !$0.busy }).min(by: { $0.activity < $1.activity })
                else {
                    let data = encode(.failure(id: nil, code: "ipc_busy", message: "too many IPC connections"))
                    _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
                    close(fd)
                    continue
                }
                disconnect(idle)
            }
            let c = Connection(fd, queue: acceptQueue)
            connections[fd] = c
            c.readSource.setEventHandler { [weak self, weak c] in
                guard let c else { return }
                self?.readReady(c)
            }
            c.readSource.resume()
        }
    }

    private func expireIdleConnections() {
        let now = DispatchTime.now().uptimeNanoseconds
        for c in connections.values where !c.busy || c.writeSource != nil {
            if now - c.activity.uptimeNanoseconds >= 300_000_000_000 { disconnect(c) }
        }
    }

    private func suspendReads(_ c: Connection) {
        guard !c.readsSuspended else { return }
        c.readsSuspended = true; c.readSource.suspend()
    }

    private func resumeReads(_ c: Connection) {
        guard c.readsSuspended else { return }
        c.readsSuspended = false; c.readSource.resume()
    }

    private func disconnect(_ c: Connection) {
        connections[c.fd] = nil
        if waitOwner === c { waitOwner = nil }
        c.context?.cancel(); c.context = nil
        c.writeSource?.cancel(); c.writeSource = nil
        c.readSource.cancel()
        resumeReads(c)  // cancellation needs a resumed source
    }

    /// A full close (not a half-close after the request) leaves the socket unconnected.
    private static func peerConnected(_ fd: Int32) -> Bool {
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        return withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &len) == 0 }
        }
    }

    private func readReady(_ c: Connection) {
        guard connections[c.fd] === c, !c.readsSuspended else { return }
        var chunk = [UInt8](repeating: 0, count: 8192)
        let n = read(c.fd, &chunk, chunk.count)
        if n < 0 {
            if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { disconnect(c) }
            return
        }
        if n == 0 { c.eof = true } else { c.input.append(contentsOf: chunk[..<n]) }
        if c.busy {
            // Reads stay on while the handler runs, only to notice the client leaving.
            if n == 0 {
                if Self.peerConnected(c.fd) { suspendReads(c) } else { disconnect(c) }
            } else if c.input.count > Self.maxLine {
                suspendReads(c)  // pipelined bytes wait for this response
            }
            return
        }
        c.activity = .now()
        nextLine(c)
    }

    private func nextLine(_ c: Connection) {
        while !c.input.isEmpty {
            let nl = c.input.firstIndex(of: 0x0A)
            let end = nl ?? c.input.endIndex
            if end - c.input.startIndex > Self.maxLine {
                c.eof = true; c.input = Data()
                respond(c, .failure(id: nil, code: "bad_request", message: "request line too long"))
                return
            }
            guard nl != nil || c.eof else { break }
            let line = c.input.prefix(upTo: end)
            c.input = nl.map { Data(c.input.suffix(from: c.input.index(after: $0))) } ?? Data()
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) { continue }
            guard let req = try? JSONDecoder().decode(IPCRequest.self, from: line) else {
                respond(
                    c,
                    .failure(
                        id: nil, code: "bad_request", message: "malformed IPC request (expected {id, method, params})"))
                return
            }
            dispatch(req, on: c)
            return
        }
        if c.eof { disconnect(c) } else { resumeReads(c) }
    }

    private func dispatch(_ req: IPCRequest, on c: Connection) {
        let ctx = IPCRequestContext()
        ctx.admit = { [weak self, weak c] in
            guard let self else { return false }
            return self.acceptQueue.sync {
                guard let c, self.connections[c.fd] === c, self.waitOwner == nil else { return false }
                self.waitOwner = c
                return true
            }
        }
        c.busy = true; c.context = ctx
        if c.eof { suspendReads(c) } else { resumeReads(c) }
        connQueue.async { [weak self, weak c] in
            guard let self, let c else { return }
            let result = self.handler(req, ctx)
            self.acceptQueue.async {
                if self.waitOwner === c { self.waitOwner = nil }
                guard self.connections[c.fd] === c else { return }
                c.context = nil
                self.respond(c, result)
            }
        }
    }

    private func respond(_ c: Connection, _ response: IPCResponse) {
        c.busy = true
        suspendReads(c)
        c.output = encode(response); c.sent = 0; c.activity = .now()
        flush(c)
    }

    private func flush(_ c: Connection) {
        while c.sent < c.output.count {
            let n = c.output.withUnsafeBytes { Darwin.write(c.fd, $0.baseAddress! + c.sent, $0.count - c.sent) }
            if n > 0 { c.sent += n; c.activity = .now(); continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if c.writeSource == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: c.fd, queue: acceptQueue)
                    source.setEventHandler { [weak self, weak c] in
                        guard let self, let c, self.connections[c.fd] === c else { return }
                        self.flush(c)
                    }
                    c.writeSource = source
                    source.resume()
                }
                return
            }
            disconnect(c)
            return
        }
        c.writeSource?.cancel(); c.writeSource = nil
        c.output = Data()
        c.busy = false
        // Process buffered pipelined lines before reading any more bytes, without recursion.
        if !c.input.isEmpty || c.eof {
            acceptQueue.async { [weak self, weak c] in
                guard let self, let c, self.connections[c.fd] === c, !c.busy else { return }
                self.nextLine(c)
            }
        } else {
            resumeReads(c)
        }
    }

    private func encode(_ r: IPCResponse) -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var d =
            (try? e.encode(r))
            ?? Data(#"{"id":"","ok":false,"error":{"code":"internal","message":"encode failed"}}"#.utf8)
        d.append(0x0A)
        return d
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
