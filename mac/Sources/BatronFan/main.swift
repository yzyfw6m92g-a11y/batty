import Darwin
import FanCore
import Foundation

// batron-fan: the one part of Batron that runs as root, because only root may set fan speeds.
//
//   batron-fan auto                                 hand the fans back to macOS
//   batron-fan hold <app pid> constant <rpm>
//   batron-fan hold <app pid> max
//   batron-fan hold <app pid> sensor <processor|graphics|battery> <start °C> <full °C>
//   batron-fan status                               print the fans (needs no root)
//
// "hold" starts a keeper in the background and returns. The keeper holds the speed (and follows
// the sensor), and hands the fans back to macOS the moment the Batron app that asked is gone, the
// Mac gets too hot, or it is told to stop. There is only ever one keeper.

let pidFile = "/var/run/batron-fan.pid"
/// Which sensors this Mac has. Finding them takes about half a second, so it's done once per boot.
let sensorCache = "/var/run/batron-fan.sensors"
nonisolated(unsafe) var stopRequested: sig_atomic_t = 0

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func keeperPid() -> pid_t? {
    guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
          let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1, kill(pid, 0) == 0 else { return nil }
    // The number may have been reused by some other program since: only a batron-fan counts.
    var name = [CChar](repeating: 0, count: 256)
    guard proc_name(pid, &name, UInt32(name.count)) > 0, String(cString: name) == "batron-fan" else { return nil }
    return pid
}

/// Stops a running keeper and waits for it to go. With `release` it hands the fans back to macOS
/// as it exits; without, it just stops, leaving the fans as they are for whoever takes over (so a
/// change of mode never drops the fans to automatic in between).
func stopKeeper(release: Bool) {
    guard let pid = keeperPid(), pid != getpid() else { return }
    kill(pid, release ? SIGTERM : SIGUSR2)
    for _ in 0..<400 where kill(pid, 0) == 0 { usleep(5_000) }
    if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
}

func apply(_ mode: FanMode, hardware: FanHardware, last: inout [Int: Double], curve: inout SteadyCurve?) -> Bool {
    var temperature: Double?
    if case .sensor(let sensor, let start, let full) = mode {
        guard let reading = hardware.temperature(sensor) else { return false }
        // Not the reading itself: a few fixed speeds, changed rarely (see SteadyCurve).
        if curve == nil { curve = SteadyCurve(start: start, full: full, averagingSeconds: sensor.averagingSeconds) }
        let step = curve!.step(temperature: reading, now: ProcessInfo.processInfo.systemUptime)
        temperature = curve!.temperature(forStep: step)
    }
    for fan in hardware.fans() {
        guard let wanted = FanRules.target(for: mode, fan: fan, temperature: temperature) else { return false }
        let current = last[fan.index]
        if !fan.forced || current == nil || FanRules.worthChanging(from: current!, to: wanted, fan: fan) {
            guard hardware.force(fan, rpm: wanted) else { return false }
            last[fan.index] = wanted
        }
    }
    return true
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { fail("usage: batron-fan auto | hold <pid> <mode…> | status") }

if command == "version" {
    print("4")   // PrivilegedHelper.fanHelperVersion: raise both when the commands change
    exit(0)
}

if command == "status" {
    guard let hardware = FanHardware() else { fail("no fans") }
    hardware.sensorCache = sensorCache
    for fan in hardware.fans() {
        print("fan \(fan.index): \(Int(fan.rpm)) rpm (\(Int(fan.minimum))-\(Int(fan.maximum))), target \(Int(fan.target)), \(fan.forced ? "forced" : "auto")")
    }
    for sensor in FanSensor.allCases {
        print("\(sensor.rawValue): \(hardware.temperature(sensor).map { String(format: "%.0f \(sensor == .power ? "W" : "°C")", $0) } ?? "none")")
    }
    exit(0)
}

guard getuid() == 0 else { fail("batron-fan must run as root") }
guard let hardware = FanHardware() else { fail("this Mac has no fans to control") }
hardware.sensorCache = sensorCache

switch command {
case "auto":
    guard arguments.count == 1 else { fail("usage: batron-fan auto") }
    stopKeeper(release: true)
    exit(hardware.releaseAll() ? 0 : 1)

case "hold":
    guard arguments.count >= 3, let owner = pid_t(arguments[1]), owner > 1, kill(owner, 0) == 0 || errno == EPERM,
          let mode = FanMode(arguments: Array(arguments.dropFirst(2))), mode != .auto else { fail("bad arguments") }
    stopKeeper(release: false)
    // Try it once here, so a refusal is reported to the app instead of lost in the background.
    var last: [Int: Double] = [:], curve: SteadyCurve?
    guard apply(mode, hardware: hardware, last: &last, curve: &curve) else {
        hardware.releaseAll()
        fail("the fans didn't accept the speed")
    }
    let keeper = Process()
    keeper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    keeper.arguments = ["keep"] + arguments.dropFirst()
    keeper.standardInput = FileHandle.nullDevice
    keeper.standardOutput = FileHandle.nullDevice
    keeper.standardError = FileHandle.nullDevice
    do { try keeper.run() } catch {
        hardware.releaseAll()
        fail("couldn't start the keeper")
    }
    exit(0)

case "keep":
    guard arguments.count >= 3, let owner = pid_t(arguments[1]), owner > 1,
          let mode = FanMode(arguments: Array(arguments.dropFirst(2))), mode != .auto else { fail("bad arguments") }
    try? "\(getpid())\n".write(toFile: pidFile, atomically: true, encoding: .utf8)
    // Told to stop (or the Mac is shutting down): the loop below sees the flag, hands the fans back
    // and exits. (A signal handler itself may do next to nothing safely; it also cuts the sleep short.)
    for sig in [SIGTERM, SIGINT, SIGHUP] { signal(sig) { _ in stopRequested = 1 } }
    signal(SIGUSR2) { _ in stopRequested = 2 }   // a new mode is taking over: stop, but leave the fans
    // A fixed speed only needs watching over; a sensor is followed every second.
    let pause: UInt32
    if case .sensor = mode { pause = 1 } else { pause = 2 }
    func finish() -> Never {
        hardware.releaseAll()
        if keeperPid() == getpid() { unlink(pidFile) }
        exit(0)
    }
    var last: [Int: Double] = [:], curve: SteadyCurve?
    var failures = 0
    while true {
        if stopRequested == 2 { exit(0) }
        if stopRequested != 0 { finish() }
        // The app that asked is gone (quit, crashed, updated): its wish goes with it.
        if kill(owner, 0) != 0 && errno == ESRCH { finish() }
        // Another keeper has taken over.
        if let current = keeperPid(), current != getpid() { exit(0) }
        // Too hot: macOS takes it from here.
        if let hottest = hardware.temperature(.processor), hottest >= FanRules.failsafeDegrees, mode != .fullBlast { finish() }
        if apply(mode, hardware: hardware, last: &last, curve: &curve) {
            failures = 0
        } else {
            failures += 1
            if failures >= 5 { finish() }   // a sensor that stopped reading, or fans that stopped listening
        }
        if stopRequested == 0 { sleep(pause) }
    }

default:
    fail("usage: batron-fan auto | hold <pid> <mode…> | status")
}
