import AppKit
import EarqCore
import Foundation

// earqd: menubar daemon (or `--headless` for tests/smoke runs; `--simulate` swaps Core Audio for a simulator).
let argv = Array(CommandLine.arguments.dropFirst())
if argv.contains("--help") || argv.contains("-h") { print(DaemonOptions.usage); exit(0) }
if argv.contains("--version") {
    print("earqd \(EarqdDaemon.version) (dsp \(String(cString: earq_dsp_version())))"); exit(0)
}

let options: DaemonOptions
do { options = try DaemonOptions.parse(argv) } catch let e as EarqError {
    FileHandle.standardError.write(Data("earqd: \(e.message)\n".utf8)); exit(2)
}

let daemon = EarqdDaemon(options: options)
if options.simulate {
    daemon.smAppServiceStatus = { .notFound }
} else {
    // SMAppService queries are XPC round-trips; cache briefly.
    let lock = NSLock()
    var cached: (LoginItemStatus, TimeInterval)?
    daemon.smAppServiceStatus = {
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if let c = cached, now - c.1 < 5 { return c.0 }
        let s = LoginItem.status()
        cached = (s, now)
        return s
    }
    daemon.launchAtLoginChanged = { on in DispatchQueue.main.async { LoginItem.sync(enabled: on) } }
}

do { try daemon.start() } catch {
    let msg = (error as? EarqError)?.message ?? "\(error)"
    FileHandle.standardError.write(Data("earqd: \(msg)\n".utf8))
    exit((error as? EarqError)?.code == "already_running" ? 3 : 1)
}

// Quitting (or SIGTERM/SIGINT) detaches: tap and aggregate are released, socket removed.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler {
        daemon.shutdown(); exit(0)
    }
    s.resume()
    signalSources.append(s)
}

if options.headless {
    RunLoop.main.run()  // services the main queue and NSWorkspace sleep/wake notifications
} else {
    MainActor.assumeIsolated {
        let app = MenubarApp(daemon: daemon)
        withExtendedLifetime(app) { app.run() }
    }
}
