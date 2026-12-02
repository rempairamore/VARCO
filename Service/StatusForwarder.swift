import Foundation

/// Copies the supervisor's status lines to the descriptor supplied by the client.
///
/// The supervisor used to write to the client's descriptor itself, so a reader that
/// stopped reading eventually blocked the supervisor in `echo` and it never saw the
/// stop marker. Now the supervisor writes to a pipe that the service always drains,
/// and the service forwards whole lines only when the client's descriptor can take
/// them. A status line that does not fit is dropped: the next one replaces it anyway.
/// Lines the session depends on get a short bounded wait instead.
final class StatusForwarder {
    /// Writes of at most PIPE_BUF bytes to a pipe are atomic and do not block once
    /// poll(2) reports the pipe writable. Longer lines are cut to this size.
    static let maximumLine = Int(PIPE_BUF) - 1

    /// How long a line the session depends on may wait for a slow reader.
    static let patienceMilliseconds: Int32 = 2_000

    private let source: Int32
    private let destination: Int32
    private var clientGone = false
    private let lock = NSLock()
    private var deadline: Date?
    /// Lines that could not be delivered. Read it after `run()` returns.
    private(set) var dropped = 0

    /// Takes ownership of both descriptors and closes them when `run()` returns.
    init(source: Int32, destination: Int32) {
        self.source = source
        self.destination = destination
    }

    /// Forwards until the supervisor closes its end. Call it on a thread of its own.
    func run() {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var state = pollfd(fd: source, events: Int16(POLLIN), revents: 0)
            if poll(&state, 1, 250) <= 0 {
                if expired() { break }
                continue
            }
            let count = read(source, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { break }
            pending.append(contentsOf: buffer[0..<count])
            while let newline = pending.firstIndex(of: 10) {
                deliver(Data(pending[pending.startIndex..<newline]))
                pending = Data(pending[pending.index(after: newline)...])
            }
            // A line that never ends is not a status line.
            if pending.count > 4 * StatusForwarder.maximumLine { pending.removeAll() }
        }
        if !pending.isEmpty { deliver(pending) }
        close(source)
        close(destination)
    }

    /// Call when the supervisor has exited. Its end of the pipe normally closes with it;
    /// the limit covers a stray descendant that inherited the pipe and keeps it open.
    func finish(within seconds: TimeInterval) {
        lock.lock()
        deadline = Date().addingTimeInterval(seconds)
        lock.unlock()
    }

    /// Closes the descriptors of a forwarder whose supervisor never started.
    func abandon() {
        close(source)
        close(destination)
    }

    private func expired() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let deadline else { return false }
        return Date() >= deadline
    }

    /// The error that ends the session must not be lost to a reader that is merely slow.
    static func isEssential(_ line: Data) -> Bool {
        line.starts(with: Data(failedStatusPrefix.utf8))
    }

    private func deliver(_ line: Data) {
        guard !clientGone else {
            dropped += 1
            return
        }
        var bytes = [UInt8](line.prefix(StatusForwarder.maximumLine))
        bytes.append(10)
        let patience = StatusForwarder.isEssential(line) ? StatusForwarder.patienceMilliseconds : 0
        var state = pollfd(fd: destination, events: Int16(POLLOUT), revents: 0)
        guard poll(&state, 1, patience) > 0, state.revents & Int16(POLLOUT) != 0 else {
            if state.revents & Int16(POLLNVAL | POLLERR | POLLHUP) != 0 { clientGone = true }
            dropped += 1
            return
        }
        // The service ignores SIGPIPE, so a reader that went away shows up as EPIPE.
        if write(destination, bytes, bytes.count) < 0 {
            if errno == EPIPE { clientGone = true }
            dropped += 1
        }
    }
}
