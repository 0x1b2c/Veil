import Foundation

/// `registry.json` in veil's state directory (see `WorkspaceRegistry` for
/// its schema). A run reads the table, probes and perhaps spawns a server,
/// then writes the table back; two runs doing that at once would each
/// write back a table without the other's entry. Holding `lock()` across
/// the whole cycle serializes them.
public struct WorkspaceRegistryFile: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var url: URL { directory.appendingPathComponent("registry.json") }

    /// Never deleted: a run that removed it while another waited on it
    /// would let a third lock a fresh file alongside them.
    private var lockURL: URL { directory.appendingPathComponent("registry.lock") }

    public func load() -> WorkspaceRegistry.Table {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return WorkspaceRegistry.decode(data)
    }

    /// Where veil keeps workspace registry, lock, and log files. Honors
    /// `XDG_STATE_HOME` only when it is an absolute path, as required by the
    /// XDG Base Directory Specification.
    public static func stateDirectory(environment: [String: String], home: URL) -> URL {
        let base: URL
        if let xdg = environment["XDG_STATE_HOME"], xdg.hasPrefix("/") {
            base = URL(fileURLWithPath: xdg)
        } else {
            base = home.appendingPathComponent(".local/state")
        }
        return base.appendingPathComponent("veil")
    }

    /// Atomic replace (temp file + rename), so a reader that does not
    /// take the lock, such as `veil --veil-workspaces`, never observes a
    /// half-written registry. Files are created owner-only (`0600`) inside
    /// an owner-only (`0700`) directory.
    public func save(_ table: WorkspaceRegistry.Table) throws {
        try ensureDirectory()
        let data = try WorkspaceRegistry.encode(table)
        let tmp = directory.appendingPathComponent("registry.json.\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            // POSIX rename replaces atomically with the 0600 temp inode;
            // FileManager.replaceItemAt copies permissions from an existing
            // target and would revert an upgraded 0644 registry back to 0644.
            guard rename(tmp.path, url.path) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// Blocks until this caller holds the registry exclusively. The lock
    /// is an `flock` on its own open file, so it also excludes other
    /// callers in the same process, and the system releases it if the
    /// process dies holding it.
    public func lock() throws -> Lock {
        try ensureDirectory()
        let descriptor = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        _ = fchmod(descriptor, 0o600)
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                let code = errno
                close(descriptor)
                throw POSIXError(.init(rawValue: code) ?? .EIO)
            }
        }
        return Lock(descriptor: descriptor)
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        _ = chmod(directory.path, 0o700)
    }

    public final class Lock {
        private var descriptor: Int32

        fileprivate init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        /// Closing the descriptor drops the `flock`.
        public func unlock() {
            guard descriptor >= 0 else { return }
            close(descriptor)
            descriptor = -1
        }

        deinit { unlock() }
    }
}
