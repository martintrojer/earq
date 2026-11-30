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
    // A slow runner may not drain the listen backlog as fast as we connect: retry briefly.
    let end = ProcessInfo.processInfo.systemUptime + 5
    while true {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if rc == 0 { return fd }
        close(fd)
        try #require(ProcessInfo.processInfo.systemUptime < end, "connect kept failing: errno \(errno)")
        usleep(10_000)
    }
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
        Thread.detachNewThread {  // dedicated thread, see BackgroundWait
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

@Suite("IPC admission (round four)")
struct IPCAdmissionTests {
    @Test func shortControlsWorkWithTheConnectionCapFullOfIdleClients() throws {
        raiseFileLimit()
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let w = BackgroundWait(
            d, "tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "octaves_per_second": .number(0.01)])
        #expect(running(d))
        var clients: [Int32] = []
        defer { for fd in clients { close(fd) } }
        for _ in 0..<200 { clients.append(try rawConnect(d)) }
        #expect(try d.client.call("status", timeout: 5)["tone"]["status"].string == "running")
        #expect(try d.client.call("ping", timeout: 5)["pong"].bool == true)
        let r = d.cli(["tone", "stop"])
        #expect(r["stopped"].bool == true)
        // the waiting connection is inside a request and is never evicted
        #expect(try w.result()["status"].string == "stopped")
    }

    @Test func aDisconnectedWaiterReleasesTheWaitSlotWithoutStoppingTheRun() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let fd = try rawConnect(d)
        let req = IPCRequest(
            method: "tone.sweep",
            params: [
                "from_hz": .number(1000), "to_hz": .number(2000), "octaves_per_second": .number(0.01),
                "wait": .bool(true),
            ])
        var line = try JSONEncoder().encode(req)
        line.append(0x0A)
        #expect(line.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) } == line.count)
        #expect(running(d))
        let id = try d.call("tone.status")["run_id"]
        close(fd)
        #expect(eventually(5) { d.log.contains("client disconnected") })
        #expect(try d.call("tone.status")["run_id"] == id)
        #expect(try d.call("tone.status")["status"].string == "running")  // a disconnect is not a stop
        let r = try d.client.call(
            "tone.sweep",
            [
                "from_hz": .number(1000), "to_hz": .number(1010), "octaves_per_second": .number(20),
                "wait": .bool(true),
            ], timeout: 10)
        #expect(r["status"].string == "completed")
    }

    /// A client may half-close after its request: that is not a disconnect, and it gets its answer.
    @Test func aHalfClosedWaiterStillGetsItsResponse() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let fd = try rawConnect(d)
        defer { close(fd) }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let req = IPCRequest(
            method: "tone.sweep",
            params: [
                "from_hz": .number(1000), "to_hz": .number(1100), "octaves_per_second": .number(0.5),
                "wait": .bool(true),
            ])
        var line = try JSONEncoder().encode(req)
        line.append(0x0A)
        #expect(line.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) } == line.count)
        #expect(running(d))
        shutdown(fd, SHUT_WR)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !data.contains(0x0A) {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            data.append(contentsOf: chunk[0..<n])
        }
        let r = try JSONDecoder().decode(IPCResponse.self, from: data.prefix { $0 != 0x0A })
        #expect(r.ok && r.result?["status"].string == "completed")
    }

    @Test func usageErrorsAreReportedBeforeWaitAdmission() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let w = BackgroundWait(
            d, "tone.sweep", ["from_hz": .number(1000), "to_hz": .number(2000), "octaves_per_second": .number(0.01)])
        #expect(running(d))
        let id = try d.call("tone.status")["run_id"]
        #expect(
            d.cli(["tone", "audition", "--at", "1000", "--burst", "0.1", "--wait"], exit: 2)["error"].string == "usage")
        #expect(
            d.error("tone.sweep", ["from_hz": .number(-1), "to_hz": .number(2000), "wait": .bool(true)]) == "usage")
        // a valid second wait is still refused, and nothing replaced the first run
        #expect(
            d.error("tone.audition", ["at_hz": .number(1000), "burst_seconds": .number(0.5), "wait": .bool(true)])
                == "ipc_busy")
        #expect(try d.call("tone.status")["run_id"] == id)
        try d.call("tone.stop")
        #expect(try w.result()["status"].string == "stopped")
    }
}

@Suite("run IDs and listener history")
struct RunIDHistoryTests {
    @Test func corruptHistoryWithAValidCounterDoesNotBlockPlainTones() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.arm()
        let params: [String: JSONValue] = ["at_hz": .number(1000)]
        #expect(try d.call("tone.audition", params)["run_id"].string == "run-1")
        try Data("{".utf8).write(to: d.paths.listenerURL)
        try d.restart()
        try d.arm()
        #expect(try d.call("tone.audition", params)["run_id"].string == "run-2")
        // training would lose its record: that is reported on its own
        let training: [String: JSONValue] = [
            "from_hz": .number(1000), "to_hz": .number(2000), "trial": .object(["kind": .string("none")]),
        ]
        #expect(d.error("tone.sweep", training) == "listener_invalid")
        try FileManager.default.removeItem(at: d.paths.listenerURL)
        #expect(try d.call("tone.sweep", training)["run_id"].string == "run-3")
        try d.call("tone.stop")
    }

    /// Without a counter, listener history is the only record of issued IDs: unreadable, no ID is safe.
    @Test func corruptHistoryWithoutACounterStillFailsClosed() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try Data("{".utf8).write(to: d.paths.listenerURL)
        try d.restart()
        try d.arm()
        #expect(d.error("tone.audition", ["at_hz": .number(1000)]) == "run_counter_invalid")
    }
}

@Suite("training records (round four)")
struct TrainingRecordTests {
    func setUp(_ d: Daemon) throws {
        try d.setUpPresetA()
        try d.profile("ar5000/main", gain: 0)
        try d.arm()
        try d.call("debug.render", ["manual": .bool(true)])  // nothing renders unless the test asks
    }

    func notRecorded(_ d: Daemon, _ id: String) {
        #expect(d.cli(["train", "result", id], exit: 1)["error"].string == "trial_not_found")
        #expect(d.cli(["train", "answer", id, "dip"], exit: 1)["error"].string == "trial_not_found")
        #expect(d.cli(["listener"])["quiz"]["answered"].number == 0)
        #expect(d.cli(["listener"])["trials"].number == 0)
    }

    func routeChange(_ d: Daemon) throws {
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-speakers")])
        try d.call("config", ["key": .string("output.device"), "value": .string("sim-dac")])
        try d.arm()
    }

    @Test func anAbortedWaitedQuizIsNotGradable() throws {
        let d = try Daemon()
        try setUp(d)
        let q = BackgroundCLI(d, ["train", "quiz", "ar5000/main", "--kind", "dip", "--burst", "0.5", "--wait"])
        #expect(running(d))
        try routeChange(d)
        let r = try q.result()
        #expect(r.exit == 0 && r.json["status"].string == "aborted: route_change")
        notRecorded(d, try #require(r.json["run_id"].string))
    }

    @Test func aReplacedWaitedQuizIsNotGradable() throws {
        let d = try Daemon()
        try setUp(d)
        let q = BackgroundCLI(d, ["train", "quiz", "ar5000/main", "--kind", "dip", "--burst", "0.5", "--wait"])
        #expect(running(d))
        try d.call("tone.audition", ["at_hz": .number(1000)])
        let r = try q.result()
        #expect(r.exit == 0 && r.json["status"].string == "replaced")
        try d.call("tone.stop")
        notRecorded(d, try #require(r.json["run_id"].string))
    }

    @Test func anUnwaitedQuizAbortedBeforeItFinishesIsNotRecorded() throws {
        let d = try Daemon()
        try setUp(d)
        let q = d.cli(["train", "quiz", "ar5000/main", "--kind", "peak", "--burst", "0.5"])
        #expect(q["status"].string == "running")
        try routeChange(d)
        notRecorded(d, try #require(q["run_id"].string))
    }

    @Test func anAbortedWaitedHuntIsNotRecorded() throws {
        let d = try Daemon()
        try setUp(d)
        let t = BackgroundCLI(d, ["train", "trial", "ar5000/main", "--kind", "peak", "--wait"])
        #expect(running(d))
        try routeChange(d)
        let r = try t.result()
        #expect(r.exit == 0 && r.json["status"].string == "aborted: route_change")
        notRecorded(d, try #require(r.json["run_id"].string))
    }
}

@Suite("waited responses")
struct WaitedResponseTests {
    /// The emitted `train next` commands, run against the simulator: the waited response keeps the
    /// planned duration, and finished rounds are gradable.
    @Test func recommendedCommandsKeepTheirPlannedDuration() throws {
        let d = try Daemon()
        try d.setUpPresetA()
        try d.profile("ar5000/main", gain: 0)
        try d.arm()
        try d.call("debug.render", ["manual": .bool(true)])
        let rate = try #require(try d.status()["io"]["sample_rate"].number)
        func emitted() throws -> [String] {
            let cmd = try #require(d.cli(["train", "next", "ar5000/main"])["command"].string)
            #expect(cmd.hasSuffix(" --wait"))
            return Array(cmd.split(separator: " ").map(String.init).dropFirst())
        }
        // quiz: render the whole round
        let quiz = BackgroundCLI(d, try emitted())
        #expect(running(d))
        let planned = try #require(try d.call("tone.status")["run"]["duration_s"].number)
        try d.call("debug.render", ["frames": .number((planned * rate).rounded(.up) + 512)])
        let q = try quiz.result()
        #expect(q.exit == 0 && q.json["status"].string == "completed")
        #expect(q.json["duration_s"].number == planned)
        let qid = try #require(q.json["run_id"].string)
        #expect(d.cli(["train", "result", qid])["result"].string == "awaiting_answer")
        #expect(d.cli(["train", "answer", qid, "peak"])["mode"].string == "quiz")
        #expect(d.cli(["listener"])["quiz"]["answered"].number == 1)
        // hunt: a stopped round is graded
        try ListenerStore(url: d.paths.listenerURL).update { $0.trials = quizDone() }
        let hunt = BackgroundCLI(d, try emitted())
        #expect(running(d))
        let huntPlanned = try #require(try d.call("tone.status")["run"]["duration_s"].number)
        try d.call("debug.render", ["frames": .number(rate)])
        try d.call("tone.stop")
        let h = try hunt.result()
        #expect(h.exit == 0 && h.json["status"].string == "stopped")
        #expect(h.json["duration_s"].number == huntPlanned)
        let hid = try #require(h.json["run_id"].string)
        #expect(d.cli(["train", "result", hid])["mode"].string == "hunt")
    }
}

@Test func tournamentRunsBlindRoundsAndAppliesItsWinnerOverIPC() throws {
    let d = try Daemon()
    try d.setUpPresetA()
    try d.call("debug.render", ["manual": .bool(true)])
    let rate = try #require(try d.status()["io"]["sample_rate"].number)
    let base = ["train", "tournament"]
    let plan = d.cli(base + ["start", "--signals", "sine", "--trials", "2"])
    #expect(plan["size"].number == 3)
    let first = try #require(d.cli(base + ["next"])["command"].string)
    #expect(!first.contains("--kind"))
    let firstArgs = first.split(separator: " ").dropFirst().map(String.init)
    #expect(d.cli(firstArgs, exit: 1)["error"].string == "not_armed")
    let inc = d.cli(base + ["result", "--apply"], exit: 1)
    #expect(inc["error"].string == "tournament_incomplete", "\(inc)")
    try d.arm()
    for i in 0..<3 {
        let cmd = try #require(d.cli(base + ["next"])["command"].string)
        let round = BackgroundCLI(d, cmd.split(separator: " ").dropFirst().map(String.init))
        try #require(running(d))
        let during = d.cli(base + ["status"])
        #expect(during["finished"].number == Double(i))
        #expect(during["signals"].array.first?["trials"].number == (i == 0 ? nil : Double(i)))
        if i == 0 {
            try d.call("debug.render", ["frames": .number(rate)])
            try d.call("tone.stop")
        } else {
            let duration = try #require(try d.call("tone.status")["run"]["duration_s"].number)
            try d.call("debug.render", ["frames": .number((duration * rate).rounded(.up) + 512)])
        }
        let report = try round.result()
        #expect(report.exit == 0 && report.json["status"].string == (i == 0 ? "stopped" : "completed"))
        #expect(report.json["kind"].isNull && report.json["gain_db"].isNull && report.json["fc_hz"].isNull)
        let id = try #require(report.json["run_id"].string)
        if i == 0 {
            let beforeAnswer = d.cli(base + ["status"])
            #expect(beforeAnswer["finished"].number == 1 && beforeAnswer["scored"].number == 0)
            #expect(beforeAnswer["signals"].array.isEmpty)
            #expect(d.cli(["train", "answer", id, "none"])["mode"].string == "hunt")
        } else {
            #expect(d.cli(["train", "result", id])["mode"].string == "hunt")
        }
    }
    #expect(d.cli(base + ["next"])["done"].bool == true)
    let result = d.cli(base + ["result", "--apply"])
    let score = try #require(result["signals"].array.first)
    #expect(score["trials"].number == 3 && score["catch_trials"].number == 1 && score["hit_rate"].number == 0)
    #expect(result["recommended_signal"].string == "sine")
    #expect(result["applied"]["sweep.signal"].string == "sine")
    #expect(try d.call("config", ["key": .string("sweep.signal")])["value"].string == "sine")
    #expect(d.cli(base + ["abort"])["aborted"].bool == true)
    #expect(d.cli(["listener", "show"])["trials"].number == 3)
}

@Test func simplifyReloadsAnActiveProfileButPreviewDoesNot() throws {
    let d = try Daemon()
    try d.setUpPresetA()
    let body =
        #"{"bands":[{"type":"peak","fc_hz":7000,"gain_db":-3,"q":4},{"type":"peak","fc_hz":8400,"gain_db":-3,"q":4}]}"#
    let initial = d.cli(["profile", "apply", "p1", body])
    let preview = d.cli(["profile", "simplify", "p1", "--dry-run"])
    #expect(preview["saved"].bool == false && preview["merges"].array.count == 1)
    #expect(try d.store.load("p1").rev == initial["rev"].string)
    let saved = d.cli(["profile", "simplify", "p1"])
    #expect(saved["active"].bool == true)
    #expect(saved["rev"].string == preview["rev"].string)
    #expect(saved["rev"].string == (try d.store.load("p1")).rev)
}

/// Quiz rounds that complete the quiz phase (both kinds passed at the bottom rung).
private func quizDone() -> [Trial] {
    [1.0, 1.0].enumerated().flatMap { i, g in
        [FaultKind.peak, .dip].map { k in
            Trial(
                runId: "q\(i)\(k)", date: "", headphone: nil, profile: nil, signal: .pinkOct, pulse: false, ops: 0,
                fault: .band(fcHz: 1260, gainDb: k == .dip ? -g : g, q: 2), fromHz: 1260, toHz: 1260,
                detected: false, stopHz: nil, reactionMs: nil, answer: k, mode: .quiz)
        }
    }
}

@Suite("listener apply on the live daemon")
struct ListenerApplyLiveTests {
    @Test func everyAppliedSettingReadsBackThroughIPC() throws {
        let d = try Daemon()
        // three precise sine hits at 0.06 oct/s, stopped 0.7 s after the onset
        let trials = (0..<3).map { i -> Trial in
            let onset = 2000 / pow(2, Trial.spreadOctaves(signal: .sine, q: 8))
            return Trial(
                runId: "s\(i)", date: "", headphone: nil, profile: nil, signal: .sine, pulse: true, ops: 0.06,
                fault: .band(fcHz: 2000, gainDb: 9, q: 8), fromHz: 1000, toHz: 4000, detected: true,
                stopHz: onset * pow(2, 0.06 * 0.7), reactionMs: nil)
        }
        try ListenerStore(url: d.paths.listenerURL).update { $0.trials = trials }
        let applied = d.cli(["listener", "apply"])["applied"]
        let want: [String: JSONValue] = [
            "sweep.reaction_ms": .number(700), "sweep.signal": .string("sine"), "sweep.pulse": .bool(true),
            "sweep.octaves_per_second": .number(0.06),
        ]
        #expect(applied == .object(want))
        for (k, v) in want {
            #expect(try d.call("config", ["key": .string(k)])["value"] == v, "\(k)")
        }
        try d.restart()  // persisted, not just held in memory
        for (k, v) in want {
            #expect(try d.call("config", ["key": .string(k)])["value"] == v, "\(k)")
        }
    }
}
