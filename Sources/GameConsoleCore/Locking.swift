import Foundation
import Darwin

/// Create a directory (and intermediates) if it does not exist. Best effort.
func ensureDirectory(_ url: URL) {
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

/// Exclusive advisory lock over flock(2). All users are separate processes, so the lock is
/// also released automatically if the holder dies.
final class FileLock {
    /// Result of probing a lock file: `.error` means the file exists but cannot be opened
    /// (permissions, directory, ...). Callers must treat `.error` as unsafe, never as free.
    enum State {
        case free
        case busy
        case error
    }
    private var fd: Int32
    private let path: URL
    init?(path: URL) {
        let opened = Self.openState(path: path)
        guard opened.fd >= 0 else { return nil }
        self.fd = opened.fd
        self.path = path
    }
    init(fd: Int32, path: URL) {
        self.fd = fd
        self.path = path
    }
    /// Opens (creating if needed) a lock file and returns its descriptor plus errno on failure.
    static func openState(path: URL) -> (fd: Int32, errno: Int32) {
        ensureDirectory(path.deletingLastPathComponent())
        let f = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        return f >= 0 ? (f, 0) : (-1, errno)
    }
    /// Opens a lock file as a ready `FileLock`, reporting the errno when the path cannot be
    /// opened (directory, permission denied, ...). Callers use this to distinguish a transient
    /// busy lock from a permanent open error instead of retrying forever.
    static func openLockState(path: URL) -> (lock: FileLock?, errno: Int32) {
        let opened = openState(path: path)
        guard opened.fd >= 0 else { return (nil, opened.errno) }
        return (FileLock(fd: opened.fd, path: path), 0)
    }
    deinit { release() }
    /// Poll for the exclusive lock every 50 ms until `timeout` seconds elapse.
    func lockExclusive(timeout: TimeInterval) -> Bool {
        guard fd >= 0 else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
            if errno != EWOULDBLOCK && errno != EAGAIN && errno != EINTR { return false }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    /// Outcome of a single non-blocking lock attempt: `.busy` is a transient wait
    /// (EWOULDBLOCK/EAGAIN/EINTR); `.error` is a permanent failure (bad fd, ...).
    enum Attempt: Equatable {
        case acquired
        case busy
        case error
    }
    /// Try once to take the exclusive lock.
    func lockNonBlocking() -> Bool {
        lockNonBlockingState() == .acquired
    }
    func lockNonBlockingState() -> Attempt {
        guard fd >= 0 else { return .error }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return .acquired }
        let err = errno
        return (err == EWOULDBLOCK || err == EAGAIN || err == EINTR) ? .busy : .error
    }
    // Test-only fault injection points for the pid file writer. Never set in production code.
    static var testTruncate: ((Int32) -> Int32)?
    static var testSeek: ((Int32, off_t, Int32) -> off_t)?
    static var testWrite: ((Int32, UnsafeRawPointer, Int) -> Int)?
    /// Replace the file contents with `text` (used for pid files). Returns false and releases the
    /// lock when truncation, positioning or any part of the write fails, so a caller can never
    /// keep working with a truncated/garbage pid record (or a lock it thinks it still owns).
    @discardableResult
    func writePID(_ text: String) -> Bool {
        guard fd >= 0 else { return false }
        let truncated = Self.testTruncate?(fd) ?? ftruncate(fd, 0)
        let sought = Self.testSeek?(fd, 0, SEEK_SET) ?? lseek(fd, 0, SEEK_SET)
        guard truncated == 0, sought == 0 else {
            release()
            return false
        }
        let bytes = Array((text + "\n").utf8)
        let ok = Self.writeAll(bytes) { pointer, count in
            if let injected = Self.testWrite { return injected(fd, pointer, count) }
            return write(fd, pointer, count)
        }
        if !ok {
            release()
            return false
        }
        return true
    }
    /// Write all bytes even when the underlying descriptor accepts only part of a buffer.
    @discardableResult
    static func writeAll(_ bytes: [UInt8], writeChunk: (UnsafeRawPointer, Int) -> Int) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return bytes.isEmpty }
            var offset = 0
            while offset < raw.count {
                let written = writeChunk(base.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
    func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        _ = close(fd)
        fd = -1
    }
    /// Non-creating probe of a lock file: `.free` when absent or not currently held, `.busy`
    /// when another process holds the flock, `.error` when the path exists but is not a readable
    /// regular file (or flock fails for another reason). Never creates the file.
    static func probeState(path: URL) -> State {
        let fd = open(path.path, O_RDWR | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .free : .error
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return .error }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return .free
        }
        let err = errno
        return (err == EWOULDBLOCK || err == EAGAIN) ? .busy : .error
    }
}

/// Minimal thread-safe array for collecting concurrent results.
final class LockedArray<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T]
    init(repeating value: T, count: Int) {
        storage = Array(repeating: value, count: count)
    }
    func set(_ index: Int, _ value: T) {
        lock.lock()
        if storage.indices.contains(index) { storage[index] = value }
        lock.unlock()
    }
    var values: [T] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Run `body` for every (index, item) with at most `maxConcurrency` in flight and wait for all.
func concurrentForEach<T>(_ items: [(Int, T)], maxConcurrency: Int = 4, _ body: @escaping (Int, T) -> Void) {
    guard !items.isEmpty else { return }
    let group = DispatchGroup()
    let sem = DispatchSemaphore(value: max(1, maxConcurrency))
    let queue = DispatchQueue.global(qos: .userInitiated)
    for (index, item) in items {
        sem.wait()
        group.enter()
        queue.async {
            body(index, item)
            sem.signal()
            group.leave()
        }
    }
    group.wait()
}
