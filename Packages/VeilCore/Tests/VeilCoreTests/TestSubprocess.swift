import Foundation

/// Serializes fd creation + `FD_CLOEXEC` marking against `Process.run()`
/// across parallel Swift Testing suites. macOS lacks `SOCK_CLOEXEC` and
/// `pipe2(O_CLOEXEC)`, and `Foundation.Process` does not close unrelated
/// descriptors in children; without this guard, a parallel test's
/// long-lived child (`nvim --headless` or `sleep`) can inherit a sibling
/// test's pipe write-end or listening socket and deadlock
/// `readDataToEndOfFile()` or keep a closed port `EADDRINUSE`.
enum TestSubprocess {
    private static let fdTableLock = NSLock()

    static func run(_ process: Process) throws {
        fdTableLock.lock()
        defer { fdTableLock.unlock() }
        try process.run()
    }

    static func cloexecPipe() -> Pipe {
        fdTableLock.lock()
        defer { fdTableLock.unlock() }
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        return pipe
    }

    static func cloexecTCPSocket() -> Int32 {
        fdTableLock.lock()
        defer { fdTableLock.unlock() }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd >= 0 {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        return fd
    }
}
