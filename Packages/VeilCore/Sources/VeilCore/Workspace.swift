import Foundation

/// Decides where the human who issued the current command is sitting.
///
/// A wezterm mux pane is client-agnostic: the same shell can be viewed from
/// several attached GUI clients at once, so no environment variable can say
/// who is watching. What the mux does know is which client's keyboard was
/// used last: the client whose `idle_time` is smallest at the moment the
/// command runs is the one that just typed it.
public enum WorkspaceViewer {
    public struct Client: Decodable, Equatable {
        public struct Idle: Decodable, Equatable {
            public var secs: UInt64
            public var nanos: UInt32

            public init(secs: UInt64, nanos: UInt32) {
                self.secs = secs
                self.nanos = nanos
            }
        }

        public var hostname: String
        public var idleTime: Idle

        enum CodingKeys: String, CodingKey {
            case hostname
            case idleTime = "idle_time"
        }

        public init(hostname: String, idleTime: Idle) {
            self.hostname = hostname
            self.idleTime = idleTime
        }
    }

    public enum Location: Equatable {
        case local
        case remote(host: String)
    }

    /// The keystroke that launched this command is itself client input, so
    /// in any genuine invocation the winning client's idle time is near
    /// zero. A stale winner means nobody just typed this (say, a script in
    /// a pane firing long after the last human input), and the detection
    /// result cannot be trusted.
    static let maxTrustedRemoteIdleSecs: UInt64 = 5

    /// The command, run through `env`, that lists wezterm's attached
    /// clients with their hostnames and idle times. `--no-auto-start`
    /// keeps a stale `WEZTERM_UNIX_SOCKET` (a shell that outlived its
    /// wezterm) from starting a background mux server and then retrying the
    /// dead socket until the caller's timeout.
    public static let listClientsArguments = [
        "wezterm", "cli", "--no-auto-start", "list-clients", "--format", "json",
    ]

    /// wezterm decorates non-local client hostnames ("A2.local (via proxy
    /// pid 13754)") and the same machine may report itself as "2B",
    /// "2B.local", or an FQDN like "2b.tail1234.ts.net" depending on the
    /// API. Compare first labels only: cut at the first space, "(", or ".",
    /// then lowercase.
    public static func normalize(hostname: String) -> String {
        var core = hostname
        if let cut = core.firstIndex(where: { $0 == " " || $0 == "(" || $0 == "." }) {
            core = String(core[..<cut])
        }
        return core.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// This machine's name as `gethostname()` reports it, which is the
    /// same source wezterm reads for the client metadata compared above.
    ///
    /// Deliberately not `ProcessInfo.hostName`: that one comes from
    /// SystemConfiguration's LocalHostName, a different name that a Mac
    /// with a customized computer name sets independently. A host whose
    /// `gethostname()` is "2B" can report "example-mac.local" there,
    /// and the comparison then never matches, so the machine the user is
    /// sitting at looks remote to itself.
    ///
    /// nil when the call fails, which callers must read as "cannot tell"
    /// rather than "not this machine".
    public static func localHostname() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return nil }
        buffer[buffer.count - 1] = 0
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let name = String(decoding: bytes, as: UTF8.self)
        return name.isEmpty ? nil : name
    }

    /// Where the freshest-input client of `wezterm cli list-clients
    /// --format json` sits relative to this machine. Returns nil when the
    /// answer cannot be determined (unparseable or empty client list, or a
    /// remote winner whose idle time exceeds the trust threshold); callers
    /// must then fall back to plain local behavior. A local winner needs no
    /// threshold; falling back would mean the same thing.
    public static func location(
        ofFreshestClientIn json: Data, localHostname: String
    ) -> Location? {
        guard let clients = try? JSONDecoder().decode([Client].self, from: json),
            let freshest = clients.min(by: {
                ($0.idleTime.secs, $0.idleTime.nanos) < ($1.idleTime.secs, $1.idleTime.nanos)
            })
        else { return nil }
        let host = normalize(hostname: freshest.hostname)
        guard !host.isEmpty else { return nil }
        if host == normalize(hostname: localHostname) { return .local }
        guard freshest.idleTime.secs < maxTrustedRemoteIdleSecs else { return nil }
        return .remote(host: host)
    }

    /// The normalized hostname of the remote machine whose keyboard issued
    /// this command, given the output of `listClientsArguments` (nil when
    /// that failed) and this machine's hostname. nil means the keyboard is
    /// here or its place cannot be told, and `veil` behaves as it would
    /// without workspaces: a local window, no server, no broadcast. Only a
    /// remote viewer diverts the command to a workspace.
    public static func remoteViewer(
        ofFreshestClientIn json: Data?, localHostname: String?
    ) -> String? {
        guard let json, let localHostname,
            case .remote(let host) = location(
                ofFreshestClientIn: json, localHostname: localHostname)
        else { return nil }
        return host
    }
}

/// Schema of `~/.local/state/veil/registry.json`, the per-host table of
/// headless workspace servers: `{ "<project root>": {host, port, pid} }`.
///
/// Liveness is the pid, not the socket: an nvim blocked in `system()`, `:!cmd`
/// or a long Lua loop stops answering RPC while still holding the user's
/// unsaved buffers, so a silent socket only means "cannot take a command
/// right now". A server is gone only when its pid no longer runs our nvim
/// for that address, either because the process exited or because the pid
/// was reused; only then may its entry be dropped. See `serverState`.
public enum WorkspaceRegistry {
    public struct Entry: Codable, Equatable {
        /// The host the server was spawned to listen on. The listen host is
        /// recomputed on every run and can drift (Tailscale down, then back),
        /// so the server is found only where it was started. Optional because
        /// registries written before it was recorded lack it, and a missing
        /// required field would fail `decode` for the whole table.
        public var host: String?
        public var port: Int
        public var pid: Int32

        public init(host: String? = nil, port: Int, pid: Int32) {
            self.host = host
            self.port = port
            self.pid = pid
        }

        /// Where the server listens; an entry without a recorded host
        /// assumes the host this run would listen on.
        public func address(currentHost: String) -> String {
            "\(host ?? currentHost):\(port)"
        }

        /// This entry with the host its server listens on, as the server's
        /// command line (`ps -o command=` of `pid`) states it, when no host
        /// was recorded. A registry written before hosts were recorded
        /// would otherwise assume the current host, miss a server started
        /// on another one, and drop it as dead. A recorded host, a command
        /// line of another program, or one listening on another port leaves
        /// the entry as it is.
        public func adoptingListenHost(fromCommandLine commandLine: String?) -> Entry {
            guard host == nil, let commandLine,
                let listen = WorkspaceRegistry.listenAddress(ofServerCommand: commandLine),
                let (listenHost, listenPort) = RemoteAddress.parse(listen),
                Int(listenPort) == port
            else { return self }
            var adopted = self
            adopted.host = listenHost
            return adopted
        }
    }

    public typealias Table = [String: Entry]

    /// A corrupt or empty registry heals to an empty table; every entry is
    /// re-creatable by spawning a fresh server.
    public static func decode(_ data: Data) -> Table {
        (try? JSONDecoder().decode(Table.self, from: data)) ?? [:]
    }

    public static func encode(_ table: Table) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(table)
    }

    /// How `nvim --server <addr> --remote-expr 1` ended.
    public enum ProbeResult: Equatable {
        /// It answered.
        case answered
        /// No reply before the timeout, which is what a server blocked on a
        /// long-running command does: it accepts the connection and never
        /// replies.
        case timedOut
        /// It gave up before the timeout: the host does not resolve or the
        /// connection is refused. Also when the probe could not run at all,
        /// and when the address is on no interface of this machine.
        case failed

        /// - Parameters:
        ///   - exitStatus: the probe's exit status, nil when it could not
        ///     be started.
        ///   - timedOut: whether the probe was killed at its timeout.
        public init(exitStatus: Int32?, timedOut: Bool) {
            if timedOut {
                self = .timedOut
            } else {
                self = exitStatus == 0 ? .answered : .failed
            }
        }

        /// The probe of a server this machine runs at `addr`. An address
        /// no interface of this machine carries anymore cannot be reached
        /// (see `LocalAddresses`), so it fails without `rpcProbe`, which
        /// could only hang there and so read as busy.
        /// - Parameters:
        ///   - isOnThisMachine: whether a host belongs to this machine.
        ///   - rpcProbe: the RPC probe at `addr`.
        public init(
            addr: String, isOnThisMachine: (String) -> Bool, rpcProbe: () -> ProbeResult
        ) {
            guard let (host, _) = RemoteAddress.parse(addr), isOnThisMachine(host) else {
                self = .failed
                return
            }
            self = rpcProbe()
        }
    }

    /// Where a registered server stands. The raw value is the label
    /// `veil --veil-workspaces` prints.
    public enum ServerState: String, Equatable {
        /// Answers RPC; files can be sent to it.
        case alive
        /// Still running but not answering, typically blocked on a
        /// long-running command. Must be left alone: it may hold unsaved work.
        case busy
        /// Still running, but the address it listens on cannot be reached
        /// right now: the address is no longer on this machine, the name no
        /// longer resolves, or the connection is refused, as when the
        /// network it was started on is gone.
        /// Left alone like a busy one; it answers again once the network
        /// it was started on is back.
        case unreachable
        /// The recorded pid is gone or now belongs to another program.
        case dead
    }

    /// - Parameters:
    ///   - probe: how an RPC probe at `addr` ended.
    ///   - commandLine: `ps -o command=` of the entry's pid, nil when no
    ///     such process exists.
    ///   - addr: the `host:port` the server was spawned to listen on.
    public static func serverState(
        probe: ProbeResult, commandLine: String?, addr: String
    ) -> ServerState {
        // Verify process identity even when the socket answers, so a dead
        // workspace whose port was later taken by another nvim is treated as
        // dead instead of sending files to the wrong server.
        guard let commandLine, isServerCommand(commandLine, listeningOn: addr) else {
            return .dead
        }
        switch probe {
        case .answered: return .alive
        case .timedOut: return .busy
        case .failed: return .unreachable
        }
    }

    /// What a run does about the server registered for its project.
    public enum ServerDecision: Equatable {
        /// None is registered: start one.
        case spawn
        /// The registered one answers: send the files to it.
        case reuse
        /// The registered one is busy or unreachable and may hold unsaved
        /// work: send it nothing, signal nothing, keep its entry, and
        /// tell the user (see `refusal`).
        case leaveAlone
        /// The registered one is gone: drop its entry, signaling nothing,
        /// and start a new one.
        case forgetAndSpawn
    }

    /// - Parameter state: the registered server's state; nil when none is
    ///   registered for the project.
    public static func decision(for state: ServerState?) -> ServerDecision {
        switch state {
        case nil: .spawn
        case .alive: .reuse
        case .busy, .unreachable: .leaveAlone
        case .dead: .forgetAndSpawn
        }
    }

    /// What `veil` tells the user when it leaves the server of `workspace`
    /// alone; nil for a state it does not leave alone.
    public static func refusal(
        for state: ServerState, workspace: String, entry: Entry, addr: String
    ) -> String? {
        switch state {
        case .busy:
            "workspace '\(workspace)' is busy: its nvim (pid \(entry.pid), \(addr)) is running "
                + "but not answering, probably blocked on a long command. "
                + "Left it untouched; try again once it finishes."
        case .unreachable:
            "workspace '\(workspace)' cannot be reached: its nvim (pid \(entry.pid)) is "
                + "still running, but \(addr), the address it listens on, is no longer on "
                + "this machine, does not resolve, or refuses connections right now. Left it "
                + "untouched; try again once the network it was started on is back."
        case .alive, .dead:
            nil
        }
    }

    /// The label `veil --veil-workspaces` prints for `entry`. An entry with a
    /// recorded host is probed where it was started, so listing it needs no
    /// current host; one without (an older registry) needs `currentHost`, and
    /// without that its state cannot be told: `unknown`, with no probe made.
    /// - Parameter state: probes the given `host:port` and classifies it.
    public static func listedStatus(
        of entry: Entry, currentHost: String?, state: (String) -> ServerState
    ) -> String {
        guard let host = entry.host ?? currentHost else { return "unknown" }
        return state("\(host):\(entry.port)").rawValue
    }

    /// The host column `veil --veil-workspaces` prints for `entry`: the
    /// host its server was started on, so a server still listening on an
    /// address this machine no longer serves on (a LAN `workspace_host`
    /// that was since removed) stays visible. An entry that never recorded
    /// one shows the host this run assumes for it in parentheses, or `-`
    /// when there is none.
    public static func listedHost(of entry: Entry, currentHost: String?) -> String {
        if let host = entry.host { return host }
        return currentHost.map { "(\($0))" } ?? "-"
    }

    /// Removes entries confirmed `dead` when `latest` still holds the exact
    /// entry that was inspected, so a server freshly spawned for the same
    /// root while listing ran is never dropped. Non-dead entries (`alive`,
    /// `busy`, `unreachable`, `unknown`) are left untouched.
    public static func pruningDeadEntries(
        from latest: Table, deadEntries: [String: Entry]
    ) -> (table: Table, removedRoots: [String]) {
        var updated = latest
        var removed: [String] = []
        for root in deadEntries.keys.sorted() {
            if let dead = deadEntries[root], updated[root] == dead {
                updated[root] = nil
                removed.append(root)
            }
        }
        return (updated, removed)
    }

    /// One-line summary naming the dead workspaces removed during listing,
    /// or nil when none were removed.
    public static func prunedSummary(forRemovedRoots roots: [String], home: String) -> String? {
        guard !roots.isEmpty else { return nil }
        let names = roots.map { WorkspaceRoot.name(of: $0, home: home) }
        let noun = names.count == 1 ? "workspace" : "workspaces"
        return "removed dead \(noun): " + names.joined(separator: ", ")
    }

    /// Whether `commandLine` is an nvim listening on exactly `addr`. argv[0]
    /// shows as a full path (`/opt/homebrew/bin/nvim`) even though the
    /// server is spawned as bare `nvim`, so only its last component counts.
    public static func isServerCommand(_ commandLine: String, listeningOn addr: String) -> Bool {
        listenAddress(ofServerCommand: commandLine) == addr
    }

    /// The `--listen` address of an nvim command line; nil for another
    /// program or an nvim without one. Locates `--listen` as a standalone
    /// token first so spaces inside the nvim executable path (such as
    /// `/Applications/My Tools/nvim`) do not break program recognition.
    fileprivate static func listenAddress(ofServerCommand commandLine: String) -> String? {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var searchStart = trimmed.startIndex
        var listenRange: Range<String.Index>?
        while let range = trimmed.range(of: "--listen", range: searchStart..<trimmed.endIndex) {
            let beforeOK =
                range.lowerBound > trimmed.startIndex
                && trimmed[trimmed.index(before: range.lowerBound)].isWhitespace
            let afterOK =
                range.upperBound < trimmed.endIndex
                && trimmed[range.upperBound].isWhitespace
            if beforeOK && afterOK {
                listenRange = range
                break
            }
            searchStart = range.upperBound
        }
        guard let listenRange else { return nil }
        let beforeListen = trimmed[..<listenRange.lowerBound]
            .trimmingCharacters(in: .whitespaces)
        let program = executablePrefix(beforeFlagIn: beforeListen)
        guard !program.isEmpty,
            !program.contains(" /"), !program.contains("\t/"),
            program == "nvim"
                || (program.hasPrefix("/") && program.hasSuffix("/nvim"))
                || ((program.hasPrefix("./") || program.hasPrefix("../"))
                    && program.hasSuffix("/nvim"))
        else { return nil }
        let afterListen = trimmed[listenRange.upperBound...].drop(while: \.isWhitespace)
        let addr = afterListen.prefix(while: { !$0.isWhitespace })
        return addr.isEmpty ? nil : String(addr)
    }

    /// Everything before the first option token (`whitespace + "-" + non-whitespace`),
    /// which isolates the executable path even when directory names contain spaces.
    private static func executablePrefix(beforeFlagIn text: String) -> String {
        var index = text.startIndex
        while index < text.endIndex {
            if text[index].isWhitespace {
                let next = text.index(after: index)
                if next < text.endIndex, text[next] == "-" {
                    let afterDash = text.index(after: next)
                    if afterDash == text.endIndex || !text[afterDash].isWhitespace {
                        return text[..<index].trimmingCharacters(in: .whitespaces)
                    }
                }
            }
            index = text.index(after: index)
        }
        return text
    }
}

/// The OSC 1337 user var a workspace host emits after preparing a server.
/// wezterm's mux protocol broadcasts it to every attached GUI client; the
/// `user-var-changed` handler on the machine named by `viewer` reacts by
/// running `veil --veil-connect <host>:<port> --veil-workspace <workspace>`.
public enum WorkspaceUserVar {
    public static let name = "veil-edit"

    public struct Payload: Codable, Equatable {
        public var host: String
        public var port: Int
        public var workspace: String
        /// Normalized hostname of the machine whose keyboard issued the
        /// command; handlers on other machines ignore the broadcast.
        public var viewer: String

        public init(host: String, port: Int, workspace: String, viewer: String) {
            self.host = host
            self.port = port
            self.workspace = workspace
            self.viewer = viewer
        }
    }

    /// The payload that sends the viewer to `server`: at the host the
    /// server was started on when recorded, else at `currentHost`.
    public static func payload(
        for server: WorkspaceRegistry.Entry, currentHost: String, workspace: String,
        viewer: String
    ) -> Payload {
        Payload(
            host: server.host ?? currentHost, port: server.port, workspace: workspace,
            viewer: viewer)
    }

    public static func sequence(for payload: Payload) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let json = try? encoder.encode(payload) else { return nil }
        return "\u{1B}]1337;SetUserVar=\(name)=\(json.base64EncodedString())\u{07}"
    }

    /// Where to write the sequence so wezterm sees it: stdout when that is
    /// the pane's terminal; otherwise, with stdout redirected or piped, the
    /// controlling terminal (`/dev/tty`), which is the same pane. nil when
    /// there is neither, and nothing can reach wezterm.
    public static func terminal(
        stdoutIsTerminal: Bool, openControllingTerminal: () -> FileHandle?
    ) -> FileHandle? {
        stdoutIsTerminal ? .standardOutput : openControllingTerminal()
    }
}
