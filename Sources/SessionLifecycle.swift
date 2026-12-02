import Foundation
import Darwin

// How the app knows that the worker of a session is still the process it started, and
// how long it waits for a disconnect. Foundation and Darwin only, so that
// Tests/LifecycleCheck.swift can compile this file without the app.

/// When a process started, as the kernel records it.
struct ProcessStart: Equatable {
    let seconds: Int
    let microseconds: Int
}

enum SystemFacts {
    /// Identifies this boot of the Mac: `kern.bootsessionuuid`.
    static func bootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer)
        return value.isEmpty ? nil : value
    }

    /// When this Mac was started: `kern.boottime`.
    static func bootTime() -> Date? {
        var time = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0, time.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_usec) / 1_000_000)
    }

    /// The start time of a running process, or nil when there is none with this number
    /// (a process that exited and was not collected yet counts as gone). Unlike
    /// `kill(pid, 0)` this also answers for the processes of other users.
    static func processStart(_ pid: Int32) -> ProcessStart? {
        guard pid > 0 else { return nil }
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        guard info.kp_proc.p_pid == pid, Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        let started = info.kp_proc.p_starttime
        return ProcessStart(seconds: Int(started.tv_sec), microseconds: Int(started.tv_usec))
    }
}

/// Why the worker of a session is no longer there.
enum WorkerLoss: Equatable {
    /// The Mac was restarted since the session began.
    case restarted
    /// No process has the worker's number.
    case exited
    /// The number now belongs to another process.
    case replaced
}

enum WorkerState: Equatable {
    case running
    case gone(WorkerLoss)
}

/// What identifies the worker of a session. A process number alone is reused, within
/// one boot and certainly after a restart, so the app records this in the session
/// directory when it starts the worker and compares it before it trusts or signals
/// the process.
struct SessionIdentity: Equatable {
    /// The file of the session directory that holds it.
    static let fileName = "worker"

    let boot: String
    let pid: Int32
    let started: ProcessStart

    init(boot: String, pid: Int32, started: ProcessStart) {
        self.boot = boot
        self.pid = pid
        self.started = started
    }

    /// The identity of a process that is running now.
    static func current(pid: Int32) -> SessionIdentity? {
        guard let boot = SystemFacts.bootSession(), let started = SystemFacts.processStart(pid) else { return nil }
        return SessionIdentity(boot: boot, pid: pid, started: started)
    }

    /// One line: `boot<TAB>pid<TAB>seconds<TAB>microseconds`.
    var fileContent: String {
        "\(boot)\t\(pid)\t\(started.seconds)\t\(started.microseconds)\n"
    }

    init?(fileContent: String) {
        let line = fileContent.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? ""
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 4, !fields[0].isEmpty, let pid = Int32(fields[1]), pid > 1,
              let seconds = Int(fields[2]), let microseconds = Int(fields[3]) else { return nil }
        self.init(boot: fields[0], pid: pid, started: ProcessStart(seconds: seconds, microseconds: microseconds))
    }

    /// Whether the recorded worker still runs, given this boot and a way to ask when a
    /// process started. A boot that cannot be read is not taken for another one.
    func state(boot current: String?, startOf: (Int32) -> ProcessStart?) -> WorkerState {
        if let current, current != boot { return .gone(.restarted) }
        guard let running = startOf(pid) else { return .gone(.exited) }
        return running == started ? .running : .gone(.replaced)
    }

    /// The same question about this Mac as it is now.
    func state() -> WorkerState {
        state(boot: SystemFacts.bootSession(), startOf: SystemFacts.processStart)
    }
}

/// How long the app waits for a disconnect it asked for. A worker normally confirms
/// within a few seconds: vpn-launch sees the marker within one, and the VPN client
/// needs a few more to close the tunnel. The limits stay above the time the supervisor
/// itself allows a client to exit (`child_patience`, 20 s in Resources/tunnel.sh) plus
/// the polling in between: a slow but proper disconnect must not be reported as failed.
enum StopPatience {
    /// After this long without the end of the session the worker gets SIGTERM, which
    /// makes it stop vpn-launch and finish.
    static let signalAfter: TimeInterval = 25
    /// After this long the worker is killed and the session is declared over. Removing
    /// its directory is what makes vpn-launch, if it still runs, ask the service to stop.
    static let abandonAfter: TimeInterval = 30
    /// The longest a quit waits for the disconnect. The answer to a logout, a restart
    /// or a shutdown must not take longer; the service takes the tunnel down by itself
    /// once the app's processes are gone.
    static let quitAfter: TimeInterval = 8

    enum Step: Equatable {
        case wait
        case signal
        case abandon
    }

    static func step(waited: TimeInterval, signalled: Bool) -> Step {
        if waited >= abandonAfter { return .abandon }
        if waited >= signalAfter && !signalled { return .signal }
        return .wait
    }
}
