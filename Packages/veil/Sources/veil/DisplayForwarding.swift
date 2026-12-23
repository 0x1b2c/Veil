import Foundation
import VeilCore

/// The half of display forwarding that runs on the machine holding the
/// files. When the human behind this command sits on another machine (per
/// wezterm's client metadata), the CLI does not open a local window: it
/// keeps one headless
/// `nvim --headless --listen` per workspace root (git root, or cwd outside
/// a repository; tracked in the registry), sends the requested files and
/// the nvim arguments that still apply to a running nvim into it, and
/// broadcasts a user var telling the viewer's machine to attach a Veil
/// window via `veil --veil-connect`.
enum DisplayForwarding {
    // MARK: - Viewer detection

    /// Normalized hostname of the remote machine whose keyboard issued
    /// this command, or nil when the viewer is local or undeterminable
    /// (not in a wezterm pane, `wezterm cli` failed, unparseable output).
    /// nil means: behave exactly as before this feature existed.
    static func remoteViewerHost() -> String? {
        guard ProcessInfo.processInfo.environment["WEZTERM_UNIX_SOCKET"] != nil else {
            return nil
        }
        let result = runCapture("/usr/bin/env", WorkspaceViewer.listClientsArguments, timeout: 2)
        return WorkspaceViewer.remoteViewer(
            ofFreshestClientIn: result?.status == 0 ? result?.stdout : nil,
            localHostname: WorkspaceViewer.localHostname())
    }

    // MARK: - Main flows

    static func forward(nvimArgs: [String], to viewer: String) -> Bool {
        // Translate before touching any server: a refused argument must not
        // leave a freshly spawned workspace behind.
        let cwd = FileManager.default.currentDirectoryPath
        let openExpression: String?
        do {
            openExpression = try WorkspaceNvimArguments.remoteExpression(
                for: nvimArgs, cwd: cwd)
        } catch {
            fputs("veil: \(error.message)\n", stderr)
            return false
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let root = resolveWorkspaceRoot(cwd: cwd)
        let name = WorkspaceRoot.name(of: root, home: home)
        let currentHost: String?
        switch resolveListenHost() {
        case .host(let resolved):
            currentHost = resolved
        case .unavailable:
            currentHost = nil
        case .invalidConfig(let reason):
            fputs("veil: \(reason)\n", stderr)
            return false
        }
        guard let prepared = prepareServer(root: root, name: name, currentHost: currentHost)
        else { return false }

        guard applyArguments(openExpression, on: prepared.addr) else {
            return false
        }
        let payload = WorkspaceUserVar.payload(
            for: prepared.entry, currentHost: prepared.host, workspace: name, viewer: viewer)
        guard let sequence = WorkspaceUserVar.sequence(for: payload),
            let data = sequence.data(using: .utf8)
        else {
            fputs("veil: failed to encode workspace user var\n", stderr)
            return false
        }
        guard
            let terminal = WorkspaceUserVar.terminal(
                stdoutIsTerminal: isatty(STDOUT_FILENO) == 1,
                openControllingTerminal: { FileHandle(forWritingAtPath: "/dev/tty") })
        else {
            fputs(
                "veil: workspace '\(name)' is ready, but no window can be "
                    + "requested: stdout is not a terminal and there is no controlling "
                    + "terminal to tell wezterm through\n", stderr)
            return false
        }
        terminal.write(data)
        return true
    }

    static func printWorkspaces() -> Bool {
        let table = registryFile.load()
        // Listing needs a current host only for entries that never recorded
        // theirs, so its absence or an unreadable config is reported, not fatal.
        let host: String?
        switch resolveListenHost() {
        case .host(let resolved):
            host = resolved
        case .unavailable:
            host = nil
            fputs(
                "veil: no address to serve workspaces on right now (Tailscale is unavailable "
                    + "and workspace_host is not set), so workspaces registered without a "
                    + "host whose server is not running show as unknown; set workspace_host in "
                    + "\(configPath.path) to probe them\n", stderr)
        case .invalidConfig(let reason):
            host = nil
            fputs("veil: \(reason)\n", stderr)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var deadEntries: [String: WorkspaceRegistry.Entry] = [:]
        for (root, recorded) in table.sorted(by: { $0.key < $1.key }) {
            let entry = withListenHost(recorded)
            let status = WorkspaceRegistry.listedStatus(of: entry, currentHost: host) {
                serverState(of: entry, addr: $0)
            }
            if status == WorkspaceRegistry.ServerState.dead.rawValue {
                deadEntries[root] = recorded
                continue
            }
            let name = WorkspaceRoot.name(of: root, home: home)
            let listedHost = WorkspaceRegistry.listedHost(of: entry, currentHost: host)
            print(
                status.padded(to: 12) + name.padded(to: 24) + listedHost.padded(to: 18)
                    + "\(entry.port)".padded(to: 6) + root)
        }
        if !deadEntries.isEmpty {
            let lock = lockRegistry()
            defer { lock?.unlock() }
            let latest = registryFile.load()
            let (pruned, removedRoots) = WorkspaceRegistry.pruningDeadEntries(
                from: latest, deadEntries: deadEntries)
            if !removedRoots.isEmpty {
                do {
                    try registryFile.save(pruned)
                    if let summary = WorkspaceRegistry.prunedSummary(
                        forRemovedRoots: removedRoots, home: home)
                    {
                        fputs("veil: \(summary)\n", stderr)
                    }
                } catch {
                    fputs(
                        "veil: failed to write workspace registry: "
                            + "\(error.localizedDescription)\n", stderr)
                }
            }
        }
        return true
    }

    // MARK: - Workspace identity

    /// Workspace root = git root when inside a repository, or the current
    /// directory itself outside one so unrelated non-git directories open
    /// in separate workspaces instead of sharing `$HOME`.
    private static func resolveWorkspaceRoot(cwd: String) -> String {
        let gitTopLevel: String?
        if let result = runCapture(
            "/usr/bin/env", ["git", "rev-parse", "--show-toplevel"], timeout: 3),
            result.status == 0
        {
            gitTopLevel = String(data: result.stdout, encoding: .utf8)
        } else {
            gitTopLevel = nil
        }
        return WorkspaceRoot.resolve(gitTopLevel: gitTopLevel, cwd: cwd)
    }

    private static var configPath: URL {
        VeilConfigFile.path(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private static func resolveListenHost() -> WorkspaceListenHost.Resolution {
        WorkspaceListenHost.resolve(
            configured: configuredWorkspaceHost(in: configPath),
            tailscaleStatus: {
                let result = runCapture(
                    "/usr/bin/env", ["tailscale", "status", "--json"], timeout: 3)
                return result?.status == 0 ? result?.stdout : nil
            })
    }

    /// Reads and validates `workspace_host` from `configPath`. An unreadable
    /// config file or an invalid host fails closed rather than silently
    /// falling back to Tailscale.
    private static func configuredWorkspaceHost(in configPath: URL)
        -> WorkspaceListenHost.ConfiguredHost
    {
        do {
            guard let host = try VeilConfigFile.workspaceHost(inFileAt: configPath) else {
                return .unset
            }
            if let problem = WorkspaceListenHost.problem(withConfiguredHost: host) {
                return .invalid(
                    reason:
                        "invalid workspace_host '\(host)' in \(configPath.path): \(problem)")
            }
            return .valid(host)
        } catch {
            return .invalid(
                reason:
                    "cannot read \(configPath.path): \(error.message)")
        }
    }

    // MARK: - Server lifecycle

    /// The server for `root`: the registered one when it answers, else a
    /// freshly spawned and registered one. nil, reported on stderr, when
    /// the registered one is busy or unreachable, or no new one could be
    /// started. Existing entries with a recorded host are inspected even when
    /// `currentHost` is nil (e.g. Tailscale stopped), so a still-running LAN
    /// server is reused and a departed Tailscale server is reported as
    /// unreachable instead of complaining about a missing listen host.
    /// The registry stays locked throughout, so a concurrent run for the same
    /// root waits, then finds this server instead of spawning another.
    private static func prepareServer(
        root: String, name: String, currentHost: String?
    ) -> (entry: WorkspaceRegistry.Entry, host: String, addr: String)? {
        let lock = lockRegistry()
        defer { lock?.unlock() }
        var table = registryFile.load()

        // Each server is looked for where it was started, which need not be
        // where this run would start one.
        if let recorded = table[root] {
            let entry = withListenHost(recorded)
            if entry != recorded {
                table[root] = entry
                saveRegistry(table)
            }
            if let serverHost = entry.host ?? currentHost {
                let addr = "\(serverHost):\(entry.port)"
                let state = serverState(of: entry, addr: addr)
                switch WorkspaceRegistry.decision(for: state) {
                case .reuse:
                    return (entry, serverHost, addr)
                case .leaveAlone:
                    let refusal = WorkspaceRegistry.refusal(
                        for: state, workspace: name, entry: entry, addr: addr)
                    fputs("veil: \(refusal ?? "workspace '\(name)' was left untouched")\n", stderr)
                    return nil
                case .forgetAndSpawn, .spawn:
                    // Gone, or its pid now runs something else: forget the entry
                    // without signaling anything, and on disk at once, so a spawn
                    // that fails below does not leave the stale entry behind.
                    table[root] = nil
                    saveRegistry(table)
                }
            }
        }
        guard let host = currentHost else {
            fputs(
                "veil: no address to serve the workspace on: Tailscale is unavailable and "
                    + "workspace_host is not set; set it in \(configPath.path)\n", stderr)
            return nil
        }
        guard let picked = pickPort(host: host, table: table) else {
            fputs("veil: no free workspace port in \(portRange)\n", stderr)
            return nil
        }
        guard let spawned = spawnServer(root: root, name: name, addr: "\(host):\(picked)") else {
            return nil
        }
        let server = WorkspaceRegistry.Entry(host: host, port: picked, pid: spawned.pid)
        let committed = spawned.interruptGuard.disarm {
            table[root] = server
            saveRegistry(table)
        }
        guard committed else { return nil }
        return (server, host, "\(host):\(picked)")
    }

    /// `entry` with the host its server listens on filled in from the
    /// server's command line, for an entry that never recorded one (see
    /// `WorkspaceRegistry.Entry.adoptingListenHost`).
    private static func withListenHost(_ entry: WorkspaceRegistry.Entry) -> WorkspaceRegistry.Entry
    {
        guard entry.host == nil else { return entry }
        return entry.adoptingListenHost(fromCommandLine: commandLine(ofPid: entry.pid))
    }

    private static func probe(_ addr: String) -> WorkspaceRegistry.ProbeResult {
        let result = runCapture(
            "/usr/bin/env", ["nvim", "--server", addr, "--remote-expr", "1"], timeout: 3)
        return .init(exitStatus: result?.status, timedOut: result?.timedOut ?? false)
    }

    /// Classifies a registry entry by its pid's command line as well as
    /// the socket, so a server that is merely blocked is never mistaken for
    /// a dead one, and a dead entry whose port was later taken by another
    /// nvim is never mistaken for alive (see `WorkspaceRegistry.serverState`).
    private static func serverState(
        of entry: WorkspaceRegistry.Entry, addr: String
    ) -> WorkspaceRegistry.ServerState {
        let cmd = commandLine(ofPid: entry.pid)
        guard let cmd, WorkspaceRegistry.isServerCommand(cmd, listeningOn: addr) else {
            return .dead
        }
        let result = WorkspaceRegistry.ProbeResult(
            addr: addr, isOnThisMachine: LocalAddresses.isOnThisMachine,
            rpcProbe: { probe(addr) })
        return WorkspaceRegistry.serverState(probe: result, commandLine: cmd, addr: addr)
    }

    /// nil when no such process exists. A non-positive pid is never looked
    /// up: `ps -p 0` would describe the kernel, not a workspace server.
    private static func commandLine(ofPid pid: Int32) -> String? {
        guard pid > 0,
            let result = runCapture("/bin/ps", ["-p", "\(pid)", "-o", "command="], timeout: 3),
            result.status == 0
        else { return nil }
        return String(data: result.stdout, encoding: .utf8)
    }

    private static let portRange = 6700...6899

    private static func pickPort(host: String, table: WorkspaceRegistry.Table) -> Int? {
        let registered = Set(table.values.map(\.port))
        for _ in 0..<20 {
            let port = Int.random(in: portRange)
            if registered.contains(port) { continue }
            if LocalAddresses.isTCPPortInUse(host: host, port: port) { continue }
            if probe("\(host):\(port)") == .answered { continue }
            return port
        }
        return nil
    }

    /// Spawns the headless server detached from this terminal session:
    /// Foundation's `Process` puts it in its own process group, stdio is
    /// redirected, and once the CLI exits the server sits outside the
    /// shell's job table, so closing the pane cannot reach it (`nohup`
    /// remains in place for environments that still deliver SIGHUP).
    /// Returns the server's pid and the guard that ends it if `veil` is
    /// interrupted before it is registered; the caller disarms the guard
    /// through `disarm(after:)` while writing the registry.
    private static func spawnServer(
        root: String, name: String, addr: String
    ) -> (pid: Int32, interruptGuard: WorkspaceServerStartup.InterruptGuard)? {
        let log = logsDir.appendingPathComponent(WorkspaceRoot.logFileName(of: root))
        guard let logHandle = appendHandle(for: log) else {
            fputs("veil: cannot open log file \(log.path)\n", stderr)
            return nil
        }
        defer { try? logHandle.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["nohup", "nvim", "--headless", "--listen", addr]
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle
        do {
            try process.run()
        } catch {
            fputs("veil: failed to spawn workspace server: \(error.localizedDescription)\n", stderr)
            return nil
        }

        let interruptGuard = WorkspaceServerStartup.InterruptGuard(ending: process) { signal in
            fputs("veil: interrupted; stopped the workspace server that was starting\n", stderr)
            fflush(stderr)
            exit(128 + signal)
        }
        let ready = WorkspaceServerStartup.awaitReady(
            process, timeout: 10, interval: 0.2, interruptGuard: interruptGuard,
            answers: { probe(addr) == .answered })
        guard ready else {
            if !interruptGuard.isInterrupted {
                fputs(
                    "veil: server for '\(name)' did not become ready on \(addr) "
                        + "and was stopped (see \(log.path))\n", stderr)
            }
            return nil
        }
        return (process.processIdentifier, interruptGuard)
    }

    /// Evaluates the translated arguments (see `WorkspaceNvimArguments`)
    /// on the server. `--remote-expr`, unlike `--remote`, fails at once
    /// when the server is unreachable instead of editing locally. Only a
    /// failure to open the files is fatal; a `+cmd` that fails afterwards
    /// is reported and the window still opens, as a local nvim would. So
    /// does a file left with a swap file, opened read-only with a note.
    private static func applyArguments(_ openExpression: String?, on addr: String) -> Bool {
        guard let openExpression else { return true }
        let result = runCapture(
            "/usr/bin/env", ["nvim", "--server", addr, "--remote-expr", openExpression],
            timeout: 10)
        guard let result, result.status == 0 else {
            fputs("veil: failed to open files in workspace server at \(addr)\n", stderr)
            // nvim's own words are the only record of why; pass them on as is.
            // Terminate the line when nvim did not, so the shell prompt
            // never joins it.
            if let result, !result.stderr.isEmpty {
                FileHandle.standardError.write(result.stderr)
                if result.stderr.last != UInt8(ascii: "\n") {
                    FileHandle.standardError.write(Data("\n".utf8))
                }
            }
            return false
        }
        let reply = String(decoding: result.stdout, as: UTF8.self)
        for failure in WorkspaceNvimArguments.commandFailures(inReply: reply) {
            fputs("veil: \(failure)\n", stderr)
        }
        return true
    }

    // MARK: - Registry persistence

    private static var stateDir: URL {
        WorkspaceRegistryFile.stateDirectory(
            environment: ProcessInfo.processInfo.environment,
            home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private static var registryFile: WorkspaceRegistryFile { .init(directory: stateDir) }
    private static var logsDir: URL { stateDir.appendingPathComponent("logs") }

    /// Failing to lock is not fatal, any more than failing to save: the
    /// run goes ahead as it did before the registry had a lock.
    private static func lockRegistry() -> WorkspaceRegistryFile.Lock? {
        do {
            return try registryFile.lock()
        } catch {
            fputs(
                "veil: proceeding without locking the workspace registry: "
                    + "\(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    /// Failure to persist is not fatal: the server is already running and
    /// reachable; the entry is merely forgotten.
    private static func saveRegistry(_ table: WorkspaceRegistry.Table) {
        do {
            try registryFile.save(table)
        } catch {
            fputs(
                "veil: failed to write workspace registry: \(error.localizedDescription)\n", stderr)
        }
    }

    private static func appendHandle(for log: URL) -> FileHandle? {
        do {
            try FileManager.default.createDirectory(
                at: stateDir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            _ = chmod(stateDir.path, 0o700)
            try FileManager.default.createDirectory(
                at: logsDir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            _ = chmod(logsDir.path, 0o700)
        } catch {
            return nil
        }
        let fd = open(log.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        _ = fchmod(fd, 0o600)
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // MARK: - Subprocess plumbing

    /// Runs a subprocess, captures stdout and stderr, and enforces a
    /// wall-clock timeout by SIGKILLing the pid from a detached work item;
    /// `timedOut` tells that kill apart from an ordinary exit. Returns nil
    /// when the process cannot be started at all.
    private static func runCapture(
        _ executable: String, _ arguments: [String], timeout: TimeInterval
    ) -> (status: Int32, stdout: Data, stderr: Data, timedOut: Bool)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errorPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }

        let pid = process.processIdentifier
        let watchdog = DispatchWorkItem { kill(pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        // Drain stderr concurrently: reading the two pipes one after the
        // other deadlocks once the child fills the unread one.
        let errorOutput = DrainedOutput()
        let stderrDrained = DispatchGroup()
        DispatchQueue.global().async(group: stderrDrained) {
            errorOutput.data = errorPipe.fileHandleForReading.readDataToEndOfFile()
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        stderrDrained.wait()
        process.waitUntilExit()
        watchdog.cancel()
        let timedOut =
            process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL
        return (process.terminationStatus, output, errorOutput.data, timedOut)
    }
}

/// Holds what a background reader drained from a pipe. Written once by
/// that reader and read only after `DispatchGroup.wait()` returns, which
/// orders the two accesses, so no lock is needed.
private final class DrainedOutput: @unchecked Sendable {
    var data = Data()
}

extension String {
    fileprivate func padded(to width: Int) -> String {
        count >= width ? self + " " : padding(toLength: width, withPad: " ", startingAt: 0)
    }
}
