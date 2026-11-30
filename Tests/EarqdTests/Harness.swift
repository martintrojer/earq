import Foundation
import Testing

@testable import EarqCore

// The EarqdTests target links EarqCore only, so these tests drive the real `earqd` binary
// (`--headless --simulate`) over its Unix socket with EarqCore's IPCClient: the same wire
// protocol the `earq` CLI uses. `debug.*` IPC methods (simulate-only) inject hot-plug,
// sleep/wake, IOProc stalls, Music playback and local arming.

extension JSONValue {
    subscript(_ k: String) -> JSONValue {
        if case .object(let o) = self { return o[k] ?? .null }
        return .null
    }
    var string: String? { if case .string(let s) = self { return s }; return nil }
    var number: Double? { if case .number(let d) = self { return d }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var array: [JSONValue] { if case .array(let a) = self { return a }; return [] }
    var isNull: Bool { self == .null }
}

enum Bin {
    static func earqd() throws -> URL {
        let fm = FileManager.default
        if let p = ProcessInfo.processInfo.environment["EARQD_BIN"], fm.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        for b in Bundle.allBundles + Bundle.allFrameworks where b.bundleURL.pathExtension == "xctest" {
            let u = b.bundleURL.deletingLastPathComponent().appendingPathComponent("earqd")
            if fm.isExecutableFile(atPath: u.path) { return u }
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        for c in [
            ".build/debug/earqd", ".build/arm64-apple-macosx/debug/earqd", ".build/x86_64-apple-macosx/debug/earqd",
        ] {
            let u = root.appendingPathComponent(c)
            if fm.isExecutableFile(atPath: u.path) { return u }
        }
        throw EarqError("no_binary", "earqd binary not found; run `swift build` first or set EARQD_BIN")
    }
}

/// Polls `cond` until true or timeout (monotonic clock).
func eventually(_ timeout: TimeInterval = 5, _ cond: () throws -> Bool) rethrows -> Bool {
    let end = ProcessInfo.processInfo.systemUptime + timeout
    repeat {
        if try cond() { return true }
        usleep(25_000)
    } while ProcessInfo.processInfo.systemUptime < end
    return try cond()
}

final class Daemon {
    static let fastWatchdog = ["EARQD_WATCHDOG_MS": "500"]

    let dir: URL
    let paths: EarqPaths
    let client: IPCClient
    private(set) var proc = Process()
    let logURL: URL
    private var env: [String: String] = [:]

    init(env extra: [String: String] = [:], config: String? = nil) throws {
        var tmpl = Array("/tmp/eqd-XXXXXX".utf8CString)
        guard let p = mkdtemp(&tmpl) else { throw EarqError("tmp", "mkdtemp failed") }
        dir = URL(fileURLWithPath: String(cString: p))
        paths = EarqPaths(supportDir: dir)
        client = IPCClient(socketPath: paths.socketURL.path, timeout: 10)
        logURL = dir.appendingPathComponent("earqd.log")
        if let config { try config.write(to: paths.configURL, atomically: true, encoding: .utf8) }
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        var env = ProcessInfo.processInfo.environment
        env["EARQ_SUPPORT_DIR"] = dir.path
        // Dozens of daemons run in parallel: a short watchdog would trip on scheduler pauses.
        // Tests of the watchdog itself pass Daemon.fastWatchdog.
        env["EARQD_WATCHDOG_MS"] = "2000"
        env["EARQD_TCC_ZERO_MS"] = "600"
        for (k, v) in extra { env[k] = v }
        self.env = env
        try launch()
    }

    private func launch() throws {
        proc.executableURL = try Bin.earqd()
        proc.arguments = ["--headless", "--simulate"]
        proc.environment = env
        let h = try FileHandle(forWritingTo: logURL)
        h.seekToEndOfFile()
        proc.standardError = h
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        let up = eventually(10) { (try? client.call("ping", timeout: 1)) != nil }
        guard up else { throw EarqError("daemon_start", "earqd did not come up: \(log)") }
    }

    /// Stops this earqd and starts a fresh one on the same support directory.
    func restart() throws {
        proc.terminate(); proc.waitUntilExit()
        proc = Process()
        try launch()
    }

    deinit {
        if proc.isRunning { proc.terminate(); proc.waitUntilExit() }
        try? FileManager.default.removeItem(at: dir)
    }

    var log: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }

    @discardableResult
    func call(_ m: String, _ p: [String: JSONValue] = [:]) throws -> JSONValue { try client.call(m, p) }

    /// The daemon-side error code for a failing call.
    func error(_ m: String, _ p: [String: JSONValue] = [:]) -> String? {
        do { _ = try client.call(m, p); return nil } catch let e as EarqError { return e.code } catch {
            return "\(error)"
        }
    }

    func status() throws -> JSONValue { try call("status") }

    var store: ProfileStore { ProfileStore(dir: paths.supportDir.appendingPathComponent("profiles")) }

    /// Writes a profile through EarqCore (atomic) and returns its rev.
    @discardableResult
    func profile(_ name: String, gain: Double = -3, fc: Double = 1000) throws -> String {
        let json = #"{"preamp_db": -4, "bands": [{"type": "peak", "fc_hz": \#(fc), "gain_db": \#(gain), "q": 2}]}"#
        return try store.apply(name: name, json: Data(json.utf8)).profile.rev
    }

    /// Output selected, profile in slot A, state A: the common "playing EQ" setup.
    func setUpPresetA(_ name: String = "p1") throws {
        try profile(name)
        try call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try call("slots", ["a": .string(name)])
        try call("use", ["state": .string("a")])
    }

    /// Short sweeps keep tests fast.
    func fastSweeps(_ ops: Double = 1.0) throws {
        try call("config", ["key": .string("sweep.octaves_per_second"), "value": .number(ops)])
    }

    func arm() throws { try call("debug.arm", ["armed": .bool(true)]) }

    /// Runs the `earq` CLI in-process against this daemon. Stdout must be one JSON value and the
    /// exit code must be `exit` (0 ok, 1 error, 2 usage); either failing is recorded as an issue.
    @discardableResult
    func cli(_ args: [String], exit: Int32 = 0, sourceLocation: SourceLocation = #_sourceLocation) -> JSONValue {
        let r = runCLI(args, env: CLIEnv(paths: paths, appSearchPaths: []))
        #expect(r.exit == exit, "earq \(args.joined(separator: " ")): \(r.stdout)", sourceLocation: sourceLocation)
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: Data(r.stdout.utf8)) else {
            Issue.record(
                "earq \(args.joined(separator: " ")) printed non-JSON: \(r.stdout)", sourceLocation: sourceLocation)
            return .null
        }
        return v
    }
}
