import Darwin
import Foundation
import Synchronization

/// Reads a local file with positional reads, so several threads can read it at once.
///
/// Security-scoped URLs (from the system file picker) are handled: access is started when the source is
/// created and stopped when it is closed or released, so keep the source alive while the file is in use.
public final class FileByteSource: ByteSource {
    public let length: Int64?
    private let descriptor: Int32
    private let scopedURL: URL?

    private struct Use {
        /// Reads that are under way.
        var reads = 0
        var isClosed = false
        /// The file was let go: once, by `close()`, by the last read after it, or with the source.
        var isReleased = false

        /// Whether the caller must let the file go now: the source is closed and nothing reads any more.
        mutating func takesRelease() -> Bool {
            guard isClosed, reads == 0, !isReleased else { return false }
            isReleased = true
            return true
        }
    }
    private let use = Mutex(Use())

    public init(url: URL) throws {
        guard url.isFileURL else { throw MediaError.unreadable(detail: "not a file URL") }
        let scoped = url.startAccessingSecurityScopedResource()
        let fd = Darwin.open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw MediaError.unreadable(detail: "open failed: \(reason)")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw MediaError.unreadable(detail: "not a regular file")
        }
        self.descriptor = fd
        self.length = Int64(info.st_size)
        self.scopedURL = scoped ? url : nil
    }

    deinit {
        guard !use.withLock({ $0.isReleased }) else { return }
        Self.release(descriptor, scopedURL)
    }

    /// Lets the file go now and not with the last reference, which can be late: a drive cannot be ejected while a file on it is open. Reads
    /// that are under way end first (another file could get the same descriptor); reads after this fail with ``MediaError/cancelled``.
    public func close() {
        let isUnused = use.withLock { use in
            use.isClosed = true
            return use.takesRelease()
        }
        if isUnused { releaseAside() }
    }

    private func beginRead() throws {
        try use.withLock { use in
            guard !use.isClosed else { throw MediaError.cancelled }
            use.reads += 1
        }
    }

    private func endRead() {
        let isLast = use.withLock { use in
            use.reads -= 1
            return use.takesRelease()
        }
        if isLast { releaseAside() }
    }

    /// Not on the caller's thread, which can be the main one: closing a file of a drive or server that stopped answering waits for it.
    private func releaseAside() {
        DispatchQueue.global(qos: .utility).async { [descriptor, scopedURL] in Self.release(descriptor, scopedURL) }
    }

    private static func release(_ descriptor: Int32, _ scopedURL: URL?) {
        Darwin.close(descriptor)
        scopedURL?.stopAccessingSecurityScopedResource()
    }

    public func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard offset >= 0 else { throw MediaError.unreadable(detail: "negative offset") }
        guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }
        try beginRead()
        defer { endRead() }
        while true {
            let count = pread(descriptor, base, buffer.count, off_t(offset))
            if count >= 0 { return count }
            if errno == EINTR { continue }
            throw MediaError.unreadable(detail: "read failed: \(String(cString: strerror(errno)))")
        }
    }
}
