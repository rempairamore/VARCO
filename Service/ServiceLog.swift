import Foundation

/// The root-owned diagnostic log of the tunnel service. The tunnel supervisor appends to
/// the same file through its standard error.
///
/// Never write configuration contents, keys or credentials here: the file is readable
/// by every local user so that the app can show it.
final class ServiceLog {
    static let defaultPath = "/Library/Logs/VARCO/tunnel-service.log"

    let path: String
    /// Size at which the log is moved aside. One older file is kept (`path` + ".1").
    let limit: Int
    private var descriptor: Int32 = -1
    private var writes = 0
    private let queue = DispatchQueue(label: "local.varcovpn.tunnelservice.log")
    private let stamp: DateFormatter

    init(path: String = ServiceLog.defaultPath, limit: Int = 1_000_000) {
        self.path = path
        self.limit = limit
        stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss"
        queue.sync {
            openFile()
            trimIfNeeded()
        }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    /// Appends one line. Control characters are removed and long messages are cut.
    func write(_ message: String) {
        let clean = String(message.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 }.prefix(400))
        queue.sync {
            let line = stamp.string(from: Date()) + " service[" + String(getpid()) + "]: " + clean + "\n"
            append(Data(line.utf8))
            // Bound the file even if nothing but refused requests ever arrives.
            writes += 1
            if writes % 100 == 0 { trimIfNeeded() }
        }
    }

    /// A descriptor in append mode for the supervisor's standard error, or nil when the
    /// log could not be opened. The caller closes it.
    func descriptorForChild() -> FileHandle? {
        queue.sync { () -> FileHandle? in
            guard descriptor >= 0 else { return nil }
            let copy = dup(descriptor)
            return copy >= 0 ? FileHandle(fileDescriptor: copy, closeOnDealloc: true) : nil
        }
    }

    /// Keeps the log bounded while a long session writes to it. The file is emptied in
    /// place, so descriptors that are already open keep appending to it.
    func trim() {
        queue.sync { trimIfNeeded() }
    }

    private func openFile() {
        let directory = (path as NSString).deletingLastPathComponent
        mkdir(directory, 0o755)
        descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        if descriptor >= 0 { fchmod(descriptor, 0o644) }
    }

    private func append(_ data: Data) {
        guard descriptor >= 0 else { return }
        data.withUnsafeBytes { buffer in
            _ = Darwin.write(descriptor, buffer.baseAddress, buffer.count)
        }
    }

    private func trimIfNeeded() {
        guard descriptor >= 0 else { return }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_size > off_t(limit) else { return }
        // Keep the most recent part as the single older file, then start again.
        let older = path + ".1"
        if let handle = FileHandle(forReadingAtPath: path) {
            let start = UInt64(status.st_size) - UInt64(limit)
            handle.seek(toFileOffset: start)
            let tail = handle.readData(ofLength: limit)
            handle.closeFile()
            unlink(older)
            let copy = open(older, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            if copy >= 0 {
                tail.withUnsafeBytes { buffer in
                    _ = Darwin.write(copy, buffer.baseAddress, buffer.count)
                }
                close(copy)
            }
        }
        ftruncate(descriptor, 0)
    }
}
