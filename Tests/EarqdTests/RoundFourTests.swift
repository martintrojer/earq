import Darwin
import Foundation
import Testing

@testable import EarqCore

// Regression tests for the fourth review round (daemon, IPC and training records).

/// A raw client socket connected to the daemon (no request sent).
func rawConnect(_ d: Daemon) throws -> Int32 {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (i, byte) in d.paths.socketURL.path.utf8.enumerated() { buf[i] = byte }
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(fd >= 0)
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if rc != 0 { close(fd) }
    try #require(rc == 0)
    return fd
}

/// Room for a few hundred sockets in this process even under a 256-descriptor default.
private func raiseFileLimit() {
    var r = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &r) == 0 else { return }
    let want = min(r.rlim_max, 4096)
    if r.rlim_cur < want { r.rlim_cur = want; _ = setrlimit(RLIMIT_NOFILE, &r) }
}

/// Runs the `earq` CLI on its own thread; `result()` blocks until it exits.
final class BackgroundCLI: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var value: (exit: Int32, stdout: String)?
    init(_ d: Daemon, _ args: [String]) {
        let env = CLIEnv(paths: d.paths, appSearchPaths: [])
        DispatchQueue.global().async {
            let r = runCLI(args, env: env)
            self.value = (r.exit, r.stdout)
            self.done.signal()
        }
    }
    func result(timeout: TimeInterval = 10) throws -> (exit: Int32, json: JSONValue) {
        guard done.wait(timeout: .now() + timeout) == .success, let v = value else {
            throw EarqError("cli_hung", "earq did not return")
        }
        return (v.exit, try JSONDecoder().decode(JSONValue.self, from: Data(v.stdout.utf8)))
    }
}

private func running(_ d: Daemon) -> Bool {
    eventually { (try? d.call("tone.status"))?["status"].string == "running" }
}

@Suite("canceled route teardown")
struct CanceledTeardownTests {
    /// Stop succeeds but the IOProc can't be destroyed; switching back to the old UID cancels the
    /// teardown. The confirmed-stopped IOProc that was kept must resume.
    @Test(arguments: [false, true]) func switchingBackResumesTheRetainedIOProc(useA: Bool) throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.call("debug.app", ["bundle_id": .string("com.apple.Music"), "running_output": .bool(true)])
        #expect(try d.status()["io"]["running"].bool == true)
        try d.call("debug.iofail", ["destroy": .bool(true)])
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        var s = try d.status()
        #expect(s["io"]["running"].bool == false)
        #expect(s["io"]["error"].string?.contains("AudioDeviceDestroyIOProcID") == true)
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try d.call("debug.iofail", ["destroy": .bool(false)])
        if useA { try d.call("use", ["state": .string("a")]) }
        #expect(eventually(5) { (try? d.status())?["io"]["running"].bool == true })
        s = try d.status()
        #expect(s["io"]["error"].isNull && s["effective_state"].string == "a")
        #expect(s["tone"]["route"].string == "sim-dac" && s["io"]["sample_rate"].number == 48000)
    }
}
