import Foundation

/// The wait between spawning a workspace server and handing it files.
public enum WorkspaceServerStartup {
    /// Polls `answers` until the freshly spawned server responds, for at
    /// most `timeout` seconds by the clock, however long each probe takes.
    /// When it never does, the process is ended before returning false:
    /// veil started it moments ago and has sent it none of the user's
    /// files, so nothing can be lost, whereas leaving it would leave a
    /// server no registry entry tracks and `veil --veil-workspaces` never
    /// shows. A process that exits on its own (an nvim that cannot listen
    /// on the address) ends the wait at once.
    public static func awaitReady(
        _ process: Process, timeout: TimeInterval, interval: TimeInterval,
        interruptGuard: InterruptGuard? = nil, answers: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if interruptGuard?.isInterrupted == true { break }
            if answers() {
                if interruptGuard?.isInterrupted == true { break }
                return true
            }
            if interruptGuard?.isInterrupted == true { break }
            if Date().addingTimeInterval(interval) >= deadline { break }
            Thread.sleep(forTimeInterval: interval)
        }
        if let interruptGuard {
            // Only end the process here when this thread wins the disarm race;
            // if a signal already claimed teardown, disarm() waits for it and
            // returns false so end(process) never runs twice concurrently.
            if interruptGuard.disarm() {
                end(process)
            }
        } else {
            end(process)
        }
        return false
    }

    /// SIGTERM first, so nvim can stop the jobs its startup scripts began;
    /// SIGKILL once `grace` has passed, for an nvim too wedged to act on it.
    ///
    /// Polls `process.isRunning` instead of calling `process.waitUntilExit()`:
    /// `end` runs on a GCD worker thread inside `InterruptGuard`, where
    /// `NSConcreteTask.waitUntilExit()` can livelock in `CFRunLoopRunSpecific`
    /// even after the child has exited.
    fileprivate static func end(_ process: Process, grace: TimeInterval = 2) {
        // One that already exited has been reaped; its pid may name another
        // process by now.
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(grace)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            let killDeadline = Date().addingTimeInterval(grace)
            while process.isRunning, Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    /// Ends a server that is still starting when `veil` is interrupted
    /// (Ctrl-C, the pane closing, a plain `kill`), then lets `veil` exit.
    ///
    /// Foundation's `Process` puts the server in its own process group, so a
    /// signal sent to `veil` does not reach it; and it is registered only
    /// once it answers. An interrupted wait would otherwise leave a server
    /// that no registry entry tracks and the next run spawns a second one
    /// beside it. Like a server that never becomes ready, it has none of the
    /// user's files yet. Disarm the guard through `disarm(after:)` while
    /// registering the server so signal teardown and registration never race.
    public final class InterruptGuard: @unchecked Sendable {
        private enum State {
            case armed
            case disarmed
            case interrupted(Int32)
        }

        private static let queueKey = DispatchSpecificKey<Bool>()

        private let queue: DispatchQueue
        private let lock = NSLock()
        private let teardownGroup = DispatchGroup()
        private var state: State = .armed
        private let signals: [Int32]
        private var sources: [DispatchSourceSignal] = []
        private var previous: [Int32: sig_t?] = [:]

        /// Whether a watched signal has already claimed teardown.
        public var isInterrupted: Bool {
            lock.lock()
            defer { lock.unlock() }
            if case .interrupted = state { return true }
            return false
        }

        /// - Parameter exit: called with the signal after the server has
        ///   been ended; it should end `veil`.
        public init(
            ending process: Process, signals: [Int32] = [SIGINT, SIGTERM, SIGHUP],
            then exit: @escaping @Sendable (Int32) -> Void
        ) {
            self.signals = signals
            let queue = DispatchQueue(label: "org.1b2c.Veil.workspace-server-interrupt")
            queue.setSpecific(key: Self.queueKey, value: true)
            self.queue = queue
            let registered = DispatchGroup()
            for signo in signals {
                // A dispatch source sees a signal only once its default
                // action, ending the process, is off.
                previous[signo] = signal(signo, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: signo, queue: queue)
                registered.enter()
                source.setRegistrationHandler {
                    registered.leave()
                }
                source.setEventHandler {
                    self.handleSignal(signo, process: process, exit: exit)
                }
                source.resume()
                sources.append(source)
            }
            // Wait until libdispatch has installed every EVFILT_SIGNAL kevent
            // in the kernel so a signal arriving right after init returns
            // cannot be dropped into SIG_IGN.
            registered.wait()
        }

        private func handleSignal(
            _ signo: Int32, process: Process, exit: @escaping @Sendable (Int32) -> Void
        ) {
            lock.lock()
            guard case .armed = state else {
                lock.unlock()
                return
            }
            state = .interrupted(signo)
            teardownGroup.enter()
            let activeSources = sources
            let savedHandlers = previous
            sources = []
            previous = [:]
            lock.unlock()

            activeSources.forEach { $0.cancel() }
            defer {
                restoreHandlers(savedHandlers)
                teardownGroup.leave()
            }
            WorkspaceServerStartup.end(process)
            exit(signo)
        }

        /// Stops watching and restores what each signal did before.
        ///
        /// Returns true when this call disarmed the guard (or it was already
        /// disarmed); returns false when a signal already claimed teardown,
        /// waiting for teardown to complete when called off the signal queue.
        @discardableResult
        public func disarm() -> Bool {
            disarm(after: {})
        }

        /// Stops watching and restores what each signal did before, running
        /// `commit` while watched signals remain ignored so a signal can
        /// neither kill an already-registered server nor terminate `veil`
        /// before the registration finishes.
        ///
        /// Returns true when this call disarmed the guard (or it was already
        /// disarmed); returns false when a signal already claimed teardown,
        /// skipping `commit` and waiting for teardown to complete when called
        /// off the signal queue.
        @discardableResult
        public func disarm(after commit: () throws -> Void) rethrows -> Bool {
            lock.lock()
            switch state {
            case .armed:
                state = .disarmed
                let activeSources = sources
                let savedHandlers = previous
                sources = []
                previous = [:]
                lock.unlock()
                activeSources.forEach { $0.cancel() }
                defer { restoreHandlers(savedHandlers) }
                try commit()
                return true
            case .disarmed:
                lock.unlock()
                return true
            case .interrupted:
                lock.unlock()
                if DispatchQueue.getSpecific(key: Self.queueKey) == nil {
                    teardownGroup.wait()
                }
                return false
            }
        }

        private func restoreHandlers(_ saved: [Int32: sig_t?]) {
            for signo in signals {
                if let handler = saved[signo] {
                    signal(signo, handler)
                }
            }
        }
    }
}
