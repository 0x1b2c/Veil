import Foundation
import Testing
import VeilCore

struct WorkspaceServerStartupTests {
    private func start(_ script: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try TestSubprocess.run(process)
        return process
    }

    private func cleanup(_ process: Process) {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    @Test func serverThatNeverAnswersIsEnded() throws {
        let process = try start("exec /bin/sleep 60")
        defer { cleanup(process) }

        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 0.15, interval: 0.05, answers: { false })

        #expect(!ready)
        #expect(!process.isRunning)
    }

    @Test func serverIgnoringTerminationIsEndedAnyway() throws {
        // An nvim wedged in its startup scripts may never act on SIGTERM.
        let process = try start("trap '' TERM; exec /bin/sleep 60")
        defer { cleanup(process) }

        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 0.5, interval: 0.1, answers: { false })

        #expect(!ready)
        #expect(!process.isRunning)
    }

    @Test func slowProbesDoNotStretchTheWaitPastItsTimeout() throws {
        // Each probe of a server that accepts connections while still
        // starting can take until its own timeout; the wait ends on the
        // clock, not after a fixed number of probes.
        let process = try start("exec /bin/sleep 60")
        defer { cleanup(process) }
        let began = Date()

        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 0.5, interval: 0.05,
            answers: {
                Thread.sleep(forTimeInterval: 0.3)
                return false
            })

        #expect(!ready)
        #expect(Date().timeIntervalSince(began) < 1.5)
        #expect(!process.isRunning)
    }

    @Test func aServerThatExitsEndsTheWaitAtOnce() throws {
        // nvim exits right away when it cannot listen on the address.
        let process = try start("exit 1")
        let began = Date()

        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 5, interval: 0.05, answers: { false })

        #expect(!ready)
        #expect(Date().timeIntervalSince(began) < 1)
    }

    @Test func serverThatAnswersIsLeftRunning() throws {
        let process = try start("exec /bin/sleep 60")
        defer { cleanup(process) }
        var probes = 0

        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 0.25, interval: 0.05,
            answers: {
                probes += 1
                return probes == 2
            })

        #expect(ready)
        #expect(process.isRunning)
    }
}

/// The guard is driven by real signals sent to the test process itself;
/// while it is armed they reach its handler instead of ending the process.
@Suite(.serialized)
struct WorkspaceServerInterruptTests {
    private func startSleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try TestSubprocess.run(process)
        return process
    }

    private func cleanup(_ process: Process) {
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    @Test func interruptingVeilWhileTheServerStartsEndsTheServer() throws {
        let process = try startSleeper()
        defer { cleanup(process) }
        let interrupted = DispatchSemaphore(value: 0)
        let received = ReceivedSignal()

        let guarded = WorkspaceServerStartup.InterruptGuard(ending: process) { signal in
            received.value = signal
            interrupted.signal()
        }
        defer { guarded.disarm() }
        kill(getpid(), SIGINT)

        #expect(interrupted.wait(timeout: .now() + 5) == .success)
        #expect(received.value == SIGINT)
        #expect(!process.isRunning)
    }

    @Test func aDisarmedGuardLeavesTheServerRunning() throws {
        let process = try startSleeper()
        defer { cleanup(process) }

        let guarded = WorkspaceServerStartup.InterruptGuard(ending: process) { _ in }
        var committed = false
        let disarmed = guarded.disarm {
            committed = true
        }

        #expect(disarmed)
        #expect(committed)
        #expect(!guarded.isInterrupted)
        #expect(process.isRunning)
    }

    @Test func interruptedGuardRunsExitOnceAndSkipsCommit() throws {
        let process = try startSleeper()
        defer { cleanup(process) }
        let interrupted = DispatchSemaphore(value: 0)
        let received = ReceivedSignals()

        let guarded = WorkspaceServerStartup.InterruptGuard(
            ending: process, signals: [SIGINT, SIGTERM]
        ) { signal in
            received.record(signal)
            // Send a second watched signal while handlers are still suppressed;
            // it must not invoke this callback a second time.
            kill(getpid(), SIGTERM)
            interrupted.signal()
        }
        kill(getpid(), SIGINT)

        #expect(interrupted.wait(timeout: .now() + 5) == .success)
        var committed = false
        let disarmed = guarded.disarm {
            committed = true
        }
        #expect(!disarmed)
        #expect(!committed)
        #expect(guarded.isInterrupted)
        #expect(received.all == [SIGINT])
        #expect(!process.isRunning)
    }

    @Test func awaitReadyStopsWhenInterruptedByGuard() throws {
        let process = try startSleeper()
        defer { cleanup(process) }
        let received = ReceivedSignals()
        let guarded = WorkspaceServerStartup.InterruptGuard(ending: process, signals: [SIGINT]) {
            signal in
            received.record(signal)
        }
        defer { guarded.disarm() }

        var sent = false
        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 5, interval: 0.05, interruptGuard: guarded
        ) {
            if !sent {
                sent = true
                kill(getpid(), SIGINT)
            }
            return false
        }

        #expect(!ready)
        #expect(guarded.isInterrupted)
        #expect(received.all == [SIGINT])
        #expect(!process.isRunning)
    }

    @Test func awaitReadyWaitsForInterruptTeardownEvenWhenProbeAnswers() throws {
        let process = try startSleeper()
        defer { cleanup(process) }
        let enteredExit = DispatchSemaphore(value: 0)
        let teardownFinished = ReceivedFlag()
        let guarded = WorkspaceServerStartup.InterruptGuard(ending: process, signals: [SIGINT]) {
            _ in
            enteredExit.signal()
            Thread.sleep(forTimeInterval: 0.15)
            teardownFinished.set()
        }
        defer { guarded.disarm() }

        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 5, interval: 0.05, interruptGuard: guarded
        ) {
            kill(getpid(), SIGINT)
            _ = enteredExit.wait(timeout: .now() + 5)
            return true
        }

        #expect(!ready)
        #expect(guarded.isInterrupted)
        #expect(teardownFinished.value)
        #expect(!process.isRunning)
    }
}

private final class ReceivedSignal: @unchecked Sendable {
    var value: Int32?
}

private final class ReceivedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private final class ReceivedSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int32] = []

    func record(_ signal: Int32) {
        lock.lock()
        values.append(signal)
        lock.unlock()
    }

    var all: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
