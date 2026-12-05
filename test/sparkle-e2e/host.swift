// The stand-in app for the local end-to-end update test (test/sparkle-e2e/run.sh).
//
// LOCAL ONLY: run.sh signs it with a Developer ID and Sparkle shows real windows, so it
// needs a logged-in GUI session. It is not run in CI.
//
// run.sh compiles this file, as main.swift, together with AnywayConnect/Updater.swift and
// nothing else, into AnywayE2E.app (bundle id me.kairyu.anywayconnect.e2e). So the code
// under test is the app's real updater configuration (UpdaterPolicy, AppUpdater's rc
// filter, relaunch postponement), while nothing here can read the app's config, talk to
// its privileged daemon or touch its tunnel: none of that code is compiled in.
//
// The host reads /tmp/anyway-scratch/e2e/control (key=value lines written by run.sh) and
// appends what happens to /tmp/anyway-scratch/e2e/result, one key=value per line.
//
// As the old version it optionally starts a detached sentinel the way VPNRunner starts
// openconnect, asks Sparkle to check, and drives Sparkle's own windows by clicking their
// buttons: "Install Update", then "Install and Relaunch". It never calls NSApp.activate.
// As the new version (relaunched by Sparkle through LaunchServices, so without run.sh's
// environment) it records its version, whether the sentinel survived and whether the old
// process was gone, stops the sentinel and quits.

import AppKit
import Foundation
import Sparkle

let e2eDir = "/tmp/anyway-scratch/e2e"
let resultPath = e2eDir + "/result"

func stamp() -> String { String(format: "%.3f", Date().timeIntervalSince1970) }

/// One `key=value` line, appended. Newlines in the value are flattened so a line stays
/// one record.
func record(_ key: String, _ value: String) {
    let flat = value.replacingOccurrences(of: "\n", with: " ")
    let data = Data("\(key)=\(flat)\n".utf8)
    if let h = FileHandle(forWritingAtPath: resultPath) {
        h.seekToEndOfFile()
        h.write(data)
        h.closeFile()
    } else {
        FileManager.default.createFile(atPath: resultPath, contents: data)
    }
}

let control: [String: String] = {
    guard let s = try? String(contentsOfFile: e2eDir + "/control", encoding: .utf8) else { return [:] }
    var d: [String: String] = [:]
    for line in s.split(separator: "\n") {
        guard let eq = line.firstIndex(of: "=") else { continue }
        d[String(line[..<eq])] = String(line[line.index(after: eq)...])
    }
    return d
}()

func run(_ path: String, _ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

/// This user's `/bin/sleep 300` processes.
func sentinelPids() -> Set<Int32> {
    let out = run("/usr/bin/pgrep", ["-U", String(getuid()), "-f", "^/bin/sleep 300$"])
    return Set(out.split(whereSeparator: \.isNewline).compactMap { Int32($0) })
}

func commandLine(of pid: Int32) -> String {
    run("/bin/ps", ["-o", "command=", "-p", String(pid)])
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Sparkle's subclass hook: records what Sparkle reports, and nothing else. Everything
/// the app does (the rc filter, the busy postponement) comes from AppUpdater unchanged.
final class RecordingUpdater: AppUpdater {
    weak var host: Host?

    @objc(updater:didFindValidUpdate:)
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        record("found", item.versionString)
    }

    @objc(updaterDidNotFindUpdate:error:)
    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        let reason = (error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber
        record("not_found", "reason=\(reason?.intValue ?? -1)")
        host?.terminalEvent()
    }

    @objc(updater:didAbortWithError:)
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let e = error as NSError
        record("abort", "domain=\(e.domain) code=\(e.code) \(e.localizedDescription)")
        host?.terminalEvent()
    }

    override func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                          untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let postponed = super.updater(updater, shouldPostponeRelaunchForUpdate: item, untilInvokingBlock: {
            record("relaunch_released", stamp())
            installHandler()
        })
        record("postponed", postponed ? "yes" : "no")
        record("postpone_asked", stamp())
        return postponed
    }
}

final class Host: NSObject, NSApplicationDelegate {
    let scenario = control["scenario"] ?? "unknown"
    /// install: click through to Install and Relaunch. dismiss: note the offer, then
    /// "Remind Me Later". Disabled builds just wait (idle_seconds) and quit.
    let mode = control["mode"] ?? "install"
    var updater: RecordingUpdater?
    var busyUntil = Date.distantPast
    var timer: Timer?
    var firstSeen: [String: Date] = [:]
    var handled: Set<String> = []
    var exitAt: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        if version == control["new_version"] {
            runAsNewVersion(version)
            return
        }
        record("a_started", stamp())
        record("a_pid", String(getpid()))
        record("a_version", version)
        try? "\(getpid())\n".write(toFile: e2eDir + "/host.pid", atomically: true, encoding: .utf8)
        if control["sentinel"] == "1" { startSentinel() }

        let u = RecordingUpdater(isBusy: { [weak self] in (self?.busyUntil ?? .distantPast) > Date() })
        u.host = self
        updater = u
        switch u.decision {
        case .enabled:
            record("decision", "enabled")
        case .disabled(let reason):
            record("decision", "disabled: \(reason)")
            // Must do nothing: a disabled build has no Sparkle controller at all.
            u.checkForUpdates()
            let idle = Double(control["idle_seconds"] ?? "15") ?? 15
            DispatchQueue.main.asyncAfter(deadline: .now() + idle) {
                record("idle_done", stamp())
                exit(0)
            }
            return
        }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        // Common modes: Sparkle's error alerts run modally.
        RunLoop.main.add(t, forMode: .common)
        timer = t
        checkWhenReady(attempt: 0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        record("a_terminating", stamp())
    }

    func checkWhenReady(attempt: Int) {
        guard let u = updater else { return }
        if u.canCheckForUpdates {
            record("check", stamp())
            u.checkForUpdates()
        } else if attempt < 50 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.checkWhenReady(attempt: attempt + 1) }
        } else {
            record("error", "the updater never became able to check")
            exit(2)
        }
    }

    /// A check ended without an install: give Sparkle's alert time to appear, then quit.
    func terminalEvent() {
        schedule(exitAfter: 6)
    }

    func schedule(exitAfter seconds: TimeInterval) {
        let at = Date().addingTimeInterval(seconds)
        if exitAt == nil || at < exitAt! { exitAt = at }
    }

    func tick() {
        if let (w, b) = ready("Install Update") {
            record("prompt_shown", stamp())
            record("prompt_text", texts(in: w))
            screenshot(w, "shot-\(scenario)-prompt")
            if mode == "install" {
                record("clicked", "Install Update")
                b.performClick(nil)
            } else {
                if let (_, later) = find("Remind Me Later") {
                    record("clicked", "Remind Me Later")
                    later.performClick(nil)
                }
                schedule(exitAfter: 1)
            }
        }
        if let (w, b) = ready("Install and Relaunch") {
            screenshot(w, "shot-\(scenario)-ready")
            if let s = Double(control["busy_seconds"] ?? "0"), s > 0 {
                // Stands in for a connect or disconnect still running when the user
                // chooses to relaunch.
                busyUntil = Date().addingTimeInterval(s)
                record("busy_seconds", String(s))
            }
            record("install_clicked", stamp())
            b.performClick(nil)
        }
        // Sparkle's "You're up to date!" and error alerts. An error alert runs modally
        // and Sparkle reports the abort only once it is dismissed, so it is handled
        // here whether or not a callback has arrived yet.
        // ("Cancel Update" is the error alert's only button.)
        for title in ["OK", "Cancel Update"] {
            guard let (w, b) = ready(title) else { continue }
            record("alert_text", texts(in: w))
            screenshot(w, "shot-\(scenario)-alert")
            record("clicked", title)
            b.performClick(nil)
            terminalEvent()
            schedule(exitAfter: 1)
        }
        if let at = exitAt, Date() >= at {
            record("a_exit", stamp())
            exit(0)
        }
    }

    /// The button, once it has been on screen for 0.8 s (so a capture shows it drawn),
    /// and only the first time.
    func ready(_ title: String) -> (NSWindow, NSButton)? {
        guard !handled.contains(title), let found = find(title) else { return nil }
        let seen = firstSeen[title] ?? Date()
        firstSeen[title] = seen
        guard Date().timeIntervalSince(seen) >= 0.8 else { return nil }
        handled.insert(title)
        return found
    }

    func find(_ title: String) -> (NSWindow, NSButton)? {
        for w in NSApp.windows where w.isVisible {
            guard let v = w.contentView else { continue }
            if let b = buttons(in: v).first(where: { $0.title == title && $0.isEnabled }) { return (w, b) }
        }
        return nil
    }

    func buttons(in view: NSView) -> [NSButton] {
        var out: [NSButton] = []
        if let b = view as? NSButton { out.append(b) }
        for s in view.subviews { out += buttons(in: s) }
        return out
    }

    func texts(in w: NSWindow) -> String {
        func walk(_ v: NSView) -> [String] {
            var out: [String] = []
            if let f = v as? NSTextField, !f.stringValue.isEmpty { out.append(f.stringValue) }
            for s in v.subviews { out += walk(s) }
            return out
        }
        return ([w.title] + (w.contentView.map(walk) ?? [])).joined(separator: " | ")
    }

    /// The window as the window server shows it, plus its content view rendered by AppKit
    /// (`-view.png`): screencapture records an NSAlert's window as blank white on this
    /// macOS, and Sparkle's error alerts are NSAlerts.
    func screenshot(_ w: NSWindow, _ name: String) {
        _ = run("/usr/sbin/screencapture", ["-x", "-o", "-l\(w.windowNumber)", "\(e2eDir)/\(name).png"])
        guard let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: "\(e2eDir)/\(name)-view.png"))
    }

    /// Detached exactly like VPNRunner starts openconnect: a backgrounded subshell, so the
    /// sentinel is reparented to launchd and outlives this process.
    func startSentinel() {
        let before = sentinelPids()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "( /bin/sleep 300 ) </dev/null >/dev/null 2>&1 &"]
        try? p.run()
        p.waitUntilExit()
        var new: Set<Int32> = []
        for _ in 0..<30 {
            new = sentinelPids().subtracting(before)
            if !new.isEmpty { break }
            usleep(100_000)
        }
        guard new.count == 1, let pid = new.first else {
            record("error", "could not identify the sentinel (\(new.count) candidates)")
            return
        }
        try? "\(pid) \(getpid())\n".write(toFile: e2eDir + "/sentinel.pid", atomically: true, encoding: .utf8)
        record("sentinel_pid", String(pid))
    }

    func runAsNewVersion(_ version: String) {
        record("b_started", stamp())
        record("b_pid", String(getpid()))
        record("b_version", version)
        record("b_path", Bundle.main.bundlePath)
        if let s = try? String(contentsOfFile: e2eDir + "/sentinel.pid", encoding: .utf8) {
            let parts = s.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Int32($0) }
            if parts.count == 2 {
                let (sentinel, old) = (parts[0], parts[1])
                let alive = kill(sentinel, 0) == 0 && commandLine(of: sentinel) == "/bin/sleep 300"
                record("sentinel_alive", alive ? "1" : "0")
                let gone = kill(old, 0) == -1 && errno == ESRCH
                record("old_pid_gone", gone ? "1" : "0")
                if alive {
                    kill(sentinel, SIGTERM)
                    record("sentinel_stopped", "1")
                }
            }
        } else {
            record("sentinel", "none")
        }
        record("b_done", stamp())
        exit(0)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let host = Host()
app.delegate = host
// Off the main queue, so a modal alert cannot hold it back.
DispatchQueue.global().asyncAfter(deadline: .now() + 90) {
    record("watchdog", stamp())
    // What was left on screen, so a stuck run says why.
    DispatchQueue.main.async {
        for w in NSApp.windows where w.isVisible {
            let titles = w.contentView.map { host.buttons(in: $0).map(\.title) } ?? []
            record("left_open", "\(host.texts(in: w)) buttons=\(titles)")
        }
        exit(3)
    }
    sleep(2)
    exit(3)
}
app.run()
