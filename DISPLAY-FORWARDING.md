# Display Forwarding

Edit files on a remote Mac in a native Veil window on the Mac in front of you, without syncing files or setting up SSH tunnels by hand.

Throughout this guide:

- **Machine A** (local): the Mac you are typing on, where Veil opens the window.
- **Machine B** (remote): the Mac holding the files, where you run `veil` in a WezTerm mux shell.

When you run `veil foo.txt` on **B** from **A**, `nvim` stays on **B** (keeping your files, plugins, LSPs, and remote environment where the files live), while the Veil window opens natively on **A**. Like `ssh -X`, it is transparent: the same `veil` command opens a local window on **B** when you sit at **B**, and forwards the window to **A** when you type from **A**.

## Contents

- [Setup](#setup)
- [Usage](#usage)
- [How it works](#how-it-works)
- [Security](#security)

## Setup

Display forwarding currently requires WezTerm on both **A** and **B** (WezTerm tells Veil which machine typed the command and carries the window request back to **A**):

1. **WezTerm on A and B**: on **B**, run your shell inside a WezTerm mux server; on **A**, attach to **B**'s mux from WezTerm.
2. **Network reachability from A to B**: run Tailscale on both **A** and **B**, or set `workspace_host` in `~/.config/veil/veil.toml` (or `$VEIL_CONFIG`) on **B** to an address **A** can reach (see [Security](#security)).
3. **WezTerm config on A** (and on **B** too if you also forward in the reverse direction): add one line to WezTerm's config file (`~/.config/wezterm/wezterm.lua`):

   ```lua
   dofile("/Applications/Veil.app/Contents/Resources/veil-wezterm.lua")
   ```

   If Veil is installed in `~/Applications`, use that path instead. Because WezTerm's Lua runtime omits the `debug` library (so a `dofile` script cannot inspect its own path) and GUI apps typically do not inherit Homebrew's `PATH`, the handler looks for the `veil` CLI in `/Applications/Veil.app` and then `~/Applications/Veil.app`, logging an error to WezTerm's debug overlay if neither is found.

## Usage

- **One persistent workspace per git root or directory**: on **B**, `veil` keeps one headless `nvim` per workspace: the enclosing git root when inside a repository, or the current directory when outside one. Running `veil` again in the same workspace opens the new file as a tab in the existing window on **A**.
- **Closing a window vs. quitting a workspace**: closing the Veil window on **A** only disconnects; the headless `nvim` on **B** stays alive with your open buffers and unsaved changes. To end the remote `nvim`, run `:qa` or press `Cmd+Ctrl+Shift+W` (Quit Workspace).
- **Supported Neovim flags**: `+cmd`, `-R`, and `-d` (so `gvimdiff` too) carry over into the workspace. A failing `+cmd` reports its error while still opening the file, and a file with an existing swap file opens read-only with a note pointing to `:recover`. Startup-only flags such as `-u` or `--clean` are refused with an error.
- **Force opening locally on B**: run `veil --veil-local foo.txt` to skip viewer detection and always open the window on **B**.
- **Listing workspaces**: run `veil --veil-workspaces` on **B** to list registered workspaces, the host and port each server listens on (a host in parentheses was registered by an older version without a recorded host and is assumed from the current host), and each server's state:

| State | Meaning |
| --- | --- |
| `alive` | Running and answering RPC requests. |
| `busy` | Running, but currently not answering RPC (for example, while `nvim` waits on `:!cmd`). |
| `unreachable` | Running, but the address it listens on is no longer on **B**, no longer resolves, or refuses connections (for example, after the network it started on went away). |
| `unknown` | Registered by an older version without a recorded host, not running locally, and **B** currently has no listen address to probe; set `workspace_host` to probe it. |

Entries whose server has already exited (`dead`) are removed from the registry automatically and reported on stderr. A `busy` or `unreachable` workspace is never killed or replaced: `veil` reports its state on stderr and exits with an error so you can retry once the command finishes or the network returns.

## How it works

1. On **B**, `veil` asks WezTerm which attached client had the most recent keyboard input. Seeing **A** (a remote client), `veil` starts or reuses the headless `nvim` for that workspace on **B** (tracked in `~/.local/state/veil/registry.json`), opens the requested files in it over RPC, and emits a `veil-edit` OSC 1337 user variable into the mux pane.
2. WezTerm broadcasts that user variable to every client attached to **B**'s mux. The payload is JSON, for example:

   ```json
   {"host": "100.101.102.103", "port": 7001, "viewer": "a", "workspace": "proj"}
   ```

   `host` and `port` are where **B**'s headless `nvim` listens, `workspace` names the window, and `viewer` is **A**'s hostname reduced to its first label and lowercased.
3. Each client's WezTerm handler reduces its own hostname the same way and compares it against `viewer`. Only **A** matches, so only **A** runs `veil --veil-connect host:port --veil-workspace name`, opening or focusing the Veil window connected to **B**'s headless `nvim`. Other machines attached to **B**'s mux ignore the broadcast.
4. The handler only acts on requests raised in a pane of an attached mux domain. Output printed in a local pane (such as `cat` on a file), a plain SSH session (`multiplexing = "None"` or the `SSH:` prefix), or an exec/WSL domain is logged and ignored, as are malformed hosts or ports outside `1..65535`. WezTerm evaluates its config in a fresh Lua state on every reload, so reloading never leaves duplicate handlers behind.

## Security

- **Tailscale by default**: the headless `nvim` on **B** listens on **B**'s Tailscale IPv4 address rather than its MagicDNS name, because a local DNS proxy in fake-IP mode can resolve that name to an address **B** does not own. Since Neovim RPC has no authentication, display forwarding treats your tailnet as a trusted network, which holds when your tailnet contains only your own devices or Tailscale ACLs restrict access to those ports. This is a deliberate trade-off: direct connections avoid opening, keeping alive, and tearing down a separate SSH tunnel for every workspace.
- **Custom `workspace_host`**: to listen on another address, set `workspace_host` in `~/.config/veil/veil.toml` (or `$VEIL_CONFIG`) on **B** to one IPv4 address or hostname without a port. An invalid value (such as a wildcard, IPv6 address, path, or host with a port) or an unreadable config file causes `veil` to report the error and exit rather than fall back to Tailscale. If neither Tailscale nor `workspace_host` is available (including when Tailscale is stopped or logged out), `veil` exits with an error asking for `workspace_host`. Setting a LAN address exposes unauthenticated Neovim RPC to every machine on that network.
