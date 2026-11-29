// macfan: fan control for Apple Silicon MacBooks.
//
// Safety model: manual speeds exist only while this process is alive. They are
// released on Ctrl-C / TERM / HUP / QUIT, on errors, and (through a small guard
// child) even if the process is killed with SIGKILL or crashes.
import Foundation

let lockPath = "/var/run/macfan.lock"
let tickSeconds = 2.0
let overheatCelsius = 95.0  // any manual speed is overridden to 100% above this

let usage = """
macfan - fan control for Apple Silicon MacBooks

  macfan [status]              fans and temperature (no sudo)
  sudo macfan max              full speed until Ctrl-C
  sudo macfan <0-100>          fixed percent of the fan range until Ctrl-C
  sudo macfan curve [LO HI]    follow temperature: LO C = min, HI C = max (default 50 80)
  sudo macfan test             15 s full-speed self test, then back to auto
  sudo macfan auto             stop a running macfan and return control to macOS

Options for max / <percent> / curve:
  --for <time>                 exit after e.g. 90s, 30m, 2h

0% is the hardware minimum RPM; fans are never forced off.
"""

func say(_ message: String) { print(message); fflush(stdout) }

func die(_ message: String, _ status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("macfan: \(message)\n".utf8))
    exit(status)
}

let smc: SMC = { if let s = SMC() { return s }; die("cannot open AppleSMC") }()

// MARK: - Hardware

struct Fan {
    let index: Int
    let minRPM: Double
    let maxRPM: Double

    func key(_ suffix: String) -> String { "F\(index)\(suffix)" }
    // M5 uses a lowercase mode key; earlier chips use uppercase.
    var modeKey: String { smc.read(key("md")) != nil ? key("md") : key("Md") }
    var actual: Double { smc.number(key("Ac")) ?? 0 }
    var target: Double { smc.number(key("Tg")) ?? 0 }
    var mode: Int { Int(smc.number(modeKey) ?? -1) }
    func rpm(percent: Double) -> Double { minRPM + (maxRPM - minRPM) * percent / 100 }
}

func discoverFans() -> [Fan] {
    let count = Int(smc.number("FNum") ?? 0)
    guard count > 0 else { die("no fans reported (fanless Mac?)") }
    return (0..<count).map { i in
        guard let low = smc.number("F\(i)Mn"), let high = smc.number("F\(i)Mx"),
              low >= 0, high > low, high < 20000
        else { die("fan \(i): implausible min/max RPM, refusing to continue") }
        return Fan(index: i, minRPM: low, maxRPM: high)
    }
}

// CPU (Tp/Te) and GPU (Tg) die sensors, discovered once at startup.
let temperatureKeys = smc.allKeys().filter { key in
    ["Tp", "Te", "Tg"].contains { key.hasPrefix($0) } && smc.read(key)?.type == "flt "
}

func hottest() -> Double? {
    temperatureKeys.compactMap { smc.number($0) }.filter { $0 > 10 && $0 < 130 }.max()
}

/// Puts one fan in manual mode at `rpm`. macOS may refuse briefly, so retry.
func force(_ fan: Fan, rpm: Double) -> Bool {
    for attempt in 0..<30 {
        if fan.mode != 1 {
            if !smc.write(fan.modeKey, 1) && attempt > 2 && smc.read("Ftst") != nil {
                smc.write("Ftst", 1)  // unlock needed on some M3/M4 models
            }
        }
        if fan.mode == 1 && smc.write(fan.key("Tg"), rpm) && abs(fan.target - rpm) < 50 { return true }
        usleep(100_000)
    }
    return false
}

/// Hands every fan back to macOS. Safe to call repeatedly.
@discardableResult
func restoreAuto(_ fans: [Fan]) -> Bool {
    var ok = true
    for fan in fans {
        var released = false
        for _ in 0..<30 {
            smc.write(fan.modeKey, 0)
            if fan.mode != 1 { released = true; break }
            usleep(100_000)
        }
        ok = ok && released
    }
    if smc.number("Ftst") == 1 { smc.write("Ftst", 0) }
    return ok
}

// MARK: - Control logic

enum Plan {
    case fixed(Double)
    case curve(low: Double, high: Double)

    /// Percent to apply now. Rises immediately, falls gently to avoid hunting.
    func percent(temperature: Double, previous: Double?) -> Double {
        if temperature >= overheatCelsius { return 100 }
        switch self {
        case .fixed(let value):
            return value
        case .curve(let low, let high):
            let wanted = max(0, min(100, (temperature - low) / (high - low) * 100))
            guard let previous, wanted < previous else { return wanted }
            return max(wanted, previous - 3)
        }
    }
}

// MARK: - Single instance and crash guard

/// Returns the PID holding the lock, or nil once we own it.
func takeLock() -> pid_t? {
    let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { die("cannot open \(lockPath)") }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        var buffer = [UInt8](repeating: 0, count: 16)
        let n = max(0, pread(fd, &buffer, buffer.count, 0))
        close(fd)
        return pid_t(String(decoding: buffer.prefix(n), as: UTF8.self)) ?? 0
    }
    ftruncate(fd, 0)
    let pid = "\(getpid())"
    _ = pid.withCString { pwrite(fd, $0, strlen($0), 0) }
    return nil  // fd stays open for the life of the process
}

var guardPipe: Pipe?
var guardProcess: Process?

/// A child that waits for our end of a pipe to close, then restores auto.
func startGuard() {
    var size: UInt32 = 4096
    var path = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&path, &size) == 0 else { die("cannot locate own executable") }
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: String(cString: path))
    process.arguments = ["_guard"]
    process.standardInput = pipe
    do { try process.run() } catch { die("cannot start safety guard: \(error)") }
    guardPipe = pipe
    guardProcess = process
}

func runGuard() -> Never {
    for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE] { signal(sig, SIG_IGN) }
    var byte: UInt8 = 0
    while true {
        let n = read(STDIN_FILENO, &byte, 1)
        if n == 0 || (n < 0 && errno != EINTR) { break }
    }
    exit(restoreAuto(discoverFans()) ? 0 : 1)
}

// MARK: - Commands

func showStatus() {
    for fan in discoverFans() {
        let mode = [0: "auto", 1: "manual", 3: "system"][fan.mode] ?? "mode \(fan.mode)"
        say(String(format: "fan %d: %5.0f rpm  target %5.0f  range %.0f-%.0f  %@",
                   fan.index, fan.actual, fan.target, fan.minRPM, fan.maxRPM, mode))
    }
    if let t = hottest() { say(String(format: "hottest CPU/GPU sensor: %.0f C", t)) }
    else { say("temperature: unavailable") }
}

func requireRoot() {
    if geteuid() != 0 { die("this command writes to the SMC; run it with sudo", 77) }
}

func runAuto() -> Never {
    requireRoot()
    if let pid = takeLock() {
        guard pid > 1, kill(pid, SIGTERM) == 0 else { die("another macfan is running; stop it first") }
        var free = false
        for _ in 0..<50 where !free { usleep(100_000); free = takeLock() == nil }
        if !free { die("macfan (pid \(pid)) did not exit") }
    }
    guard restoreAuto(discoverFans()) else { die("could not release fans; reboot to reset them") }
    say("fans returned to macOS automatic control")
    exit(0)
}

var signalSources: [DispatchSourceSignal] = []

func hold(_ plan: Plan, seconds: Double?, selfTest: Bool = false) -> Never {
    requireRoot()
    let fans = discoverFans()
    if let pid = takeLock() { die("already running (pid \(pid)); use: sudo macfan auto") }
    if hottest() == nil { die("no temperature sensors readable; refusing manual control") }

    var timer: DispatchSourceTimer?
    var percent: Double?
    var stalled = 0
    var ticks = 0

    func finish(_ status: Int32, _ reason: String) -> Never {
        timer?.cancel()
        let ok = restoreAuto(fans)
        say("\n\(reason) - " + (ok ? "fans back to macOS auto" : "WARNING: could not release fans, reboot to reset"))
        exit(ok ? status : 1)
    }

    for sig in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler { finish(0, "stopped") }
        source.resume()
        signalSources.append(source)
    }
    signal(SIGPIPE, SIG_IGN)
    startGuard()

    let deadline = seconds.map { Date().addingTimeInterval($0) }

    func tick() {
        if let deadline, Date() >= deadline {
            if selfTest {
                let passed = fans.allSatisfy { $0.actual > $0.maxRPM * 0.8 }
                showStatus()
                finish(passed ? 0 : 1, passed ? "self test PASSED" : "self test FAILED (fans below 80% of max)")
            }
            finish(0, "time is up")
        }
        if guardProcess?.isRunning != true { finish(1, "safety guard died") }
        guard let temperature = hottest() else { finish(1, "lost temperature sensors") }

        let next = plan.percent(temperature: temperature, previous: percent)
        percent = next
        // Re-applied every tick, which also recovers after sleep/wake.
        for fan in fans where !force(fan, rpm: fan.rpm(percent: next)) {
            finish(1, "fan \(fan.index) rejected the speed setting")
        }

        let slow = fans.contains { $0.actual < $0.rpm(percent: next) * 0.5 }
        stalled = slow ? stalled + 1 : 0
        if stalled * Int(tickSeconds) >= 20 { finish(1, "fan not responding") }

        if ticks % 5 == 0 {
            let speeds = fans.map { String(format: "%.0f", $0.actual) }.joined(separator: " / ")
            say(String(format: "%3.0f C  set %3.0f%%  rpm %@", temperature, next, speeds))
        }
        ticks += 1
    }

    say("holding fans; press Ctrl-C to return to auto")
    let source = DispatchSource.makeTimerSource(queue: .main)
    source.schedule(deadline: .now(), repeating: tickSeconds)
    source.setEventHandler { tick() }
    source.resume()
    timer = source
    dispatchMain()
}

// MARK: - Argument parsing

func duration(_ text: String) -> Double? {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600]
    guard let last = text.last, let unit = units[last], let n = Double(text.dropLast()),
          n > 0, n.isFinite else { return nil }
    return n * unit
}

var args = Array(CommandLine.arguments.dropFirst())
var limit: Double?
if let i = args.firstIndex(of: "--for") {
    guard i + 1 < args.count, let value = duration(args[i + 1]) else { die("--for needs e.g. 90s, 30m, 2h", 64) }
    limit = value
    args.removeSubrange(i...(i + 1))
}

let command = args.first ?? "status"
let rest = Array(args.dropFirst())
if command != "curve" && !rest.isEmpty { die("unexpected arguments: \(rest.joined(separator: " "))", 64) }

switch command {
case "status": showStatus()
case "help", "-h", "--help": say(usage)
case "_guard": runGuard()
case "auto": runAuto()
case "max", "full": hold(.fixed(100), seconds: limit)
case "test": hold(.fixed(100), seconds: 15, selfTest: true)
case "curve":
    let values = rest.compactMap(Double.init)
    guard rest.isEmpty || (rest.count == 2 && values.count == 2) else { die("usage: macfan curve [LO HI]", 64) }
    let low = values.first ?? 50, high = values.last ?? 80
    guard low >= 30, high <= 90, high - low >= 5 else { die("need 30 <= LO, HI <= 90, HI - LO >= 5", 64) }
    hold(.curve(low: low, high: high), seconds: limit)
default:
    guard let value = Int(command), (0...100).contains(value) else { die("unknown command '\(command)'\n\n\(usage)", 64) }
    hold(.fixed(Double(value)), seconds: limit)
}
