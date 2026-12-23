import Foundation

/// The host a workspace server listens on, which is also the address the
/// viewer's machine connects to, so other machines must reach it and this
/// one must be able to bind it.
public enum WorkspaceListenHost {
    /// Result of reading and validating `workspace_host` from `veil.toml`.
    public enum ConfiguredHost: Equatable {
        /// Config file does not exist or `workspace_host` is absent / empty.
        case unset
        /// Config specifies a valid listen host.
        case valid(String)
        /// Config could not be parsed or `workspace_host` failed validation.
        case invalid(reason: String)
    }

    /// Outcome of choosing where a new workspace server listens.
    public enum Resolution: Equatable {
        case host(String)
        case unavailable
        /// Fail closed: do not silently fall back to Tailscale when the user's
        /// config file is unreadable or explicitly sets an invalid host.
        case invalidConfig(reason: String)
    }

    /// In order: `workspace_host` from veil.toml, then this node's Tailscale
    /// IPv4 address. `.unavailable` when neither is available; `.invalidConfig`
    /// when the config file is unreadable or sets an invalid host (never
    /// falls back to Tailscale in that case). There is deliberately no
    /// fallback to a LAN name: nvim takes commands on its listen address
    /// without authentication, so how widely it is exposed is the user's
    /// call, made by writing that address in veil.toml.
    ///
    /// The Tailscale address is used rather than the node's MagicDNS name
    /// because a local DNS proxy in fake-IP mode answers that name with an
    /// address this Mac does not own, which nvim cannot bind and which
    /// routes the viewer's connection into the proxy.
    public static func resolve(
        configured: ConfiguredHost, tailscaleStatus: () -> Data?
    ) -> Resolution {
        switch configured {
        case .valid(let host):
            return .host(host)
        case .invalid(let reason):
            return .invalidConfig(reason: reason)
        case .unset:
            if let ip = tailscaleIPv4Address(inTailscaleStatus: tailscaleStatus()) {
                return .host(ip)
            }
            return .unavailable
        }
    }

    /// Convenience overload for callers with an optional raw host string.
    public static func resolve(
        configured: String?, tailscaleStatus: () -> Data?
    ) -> String? {
        let state: ConfiguredHost
        if let configured, !configured.isEmpty {
            state = .valid(configured)
        } else {
            state = .unset
        }
        if case .host(let host) = resolve(configured: state, tailscaleStatus: tailscaleStatus) {
            return host
        }
        return nil
    }

    /// Why `workspace_host` cannot be used as written, or nil when it can.
    /// The value is both the address nvim binds and the one the viewer
    /// connects to, so it has to name one specific TCP IPv4 address or host
    /// name: a wildcard binds every interface and gives the viewer nothing to
    /// connect to; an IPv6 address does not survive the `host:port` form; a
    /// port is chosen per workspace; a path separator makes nvim bind a Unix
    /// socket; whitespace or URL delimiters break command-line and address
    /// parsing.
    public static func problem(withConfiguredHost host: String) -> String? {
        if host.contains(where: \.isWhitespace) {
            return "host must not contain whitespace; set a single IPv4 address or hostname"
        }
        if host.contains("/") {
            return "host must be a TCP IPv4 address or hostname, not a filesystem path"
        }
        let bare =
            host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if ["0.0.0.0", "::", "*"].contains(bare) {
            return "it would listen on every interface and give the viewer no address to "
                + "connect to; set the one address other machines should reach"
        }
        var parsed6 = in6_addr()
        if inet_pton(AF_INET6, bare, &parsed6) == 1 || bare.filter({ $0 == ":" }).count >= 2 {
            return "IPv6 addresses are not supported; set an IPv4 address or a name"
        }
        if host.contains(":") {
            return "set a host without a port; each workspace picks its own port"
        }
        // macOS `getaddrinfo`/`inet_aton` accepts shortened numeric IPv4 forms
        // such as "0", "0.0", "0.0.0", or "0x0" and resolves them to INADDR_ANY.
        var parsedAton = in_addr()
        if inet_aton(host, &parsedAton) == 1, parsedAton.s_addr == 0 {
            return "it would listen on every interface and give the viewer no address to "
                + "connect to; set the one address other machines should reach"
        }
        guard !host.isEmpty,
            host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
            }),
            host.unicodeScalars.allSatisfy({ scalar in
                (scalar >= "A" && scalar <= "Z") || (scalar >= "a" && scalar <= "z")
                    || (scalar >= "0" && scalar <= "9") || scalar == "." || scalar == "-"
            })
        else {
            return "set a single IPv4 address or hostname without brackets or URL delimiters"
        }
        return nil
    }

    /// The first IPv4 entry of `Self.TailscaleIPs`, provided the backend is
    /// running: the report is not guaranteed to fail or to drop the node's
    /// addresses while Tailscale is stopped, so the state is checked
    /// explicitly. IPv6 addresses are skipped: a bare IPv6 address does not
    /// survive the `host:port` form the address travels in.
    private static func tailscaleIPv4Address(inTailscaleStatus json: Data?) -> String? {
        guard let json,
            let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
            object["BackendState"] as? String == "Running",
            let selfNode = object["Self"] as? [String: Any],
            let addresses = selfNode["TailscaleIPs"] as? [String]
        else { return nil }
        return addresses.first(where: isIPv4Address)
    }

    private static func isIPv4Address(_ address: String) -> Bool {
        var parsed = in_addr()
        return inet_pton(AF_INET, address, &parsed) == 1
    }
}
