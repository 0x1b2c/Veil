# Display Forwarding

Edit files on a remote Mac in a native Veil window on the Mac in front of you, without syncing files or setting up SSH tunnels by hand.

Throughout this guide:

- **Machine A** (local): the Mac you are typing on, where Veil opens the window.
- **Machine B** (remote): the Mac holding the files, where you run `veil` in a WezTerm mux shell.

When you are connected to **B** from **A** and run `veil foo.txt`, `nvim` stays on **B** (keeping your files, plugins, LSPs, and shell environment there), while Veil opens a native window on **A**. You do not need a separate command or flag: running `veil` on **B** always opens the window on whichever Mac you are typing on (on **A** when you are connected from **A**, or directly on **B** when you are sitting at **B**), like magic.

## Contents

- [Setup](#setup)
- [Usage](#usage)
- [How it works](#how-it-works)
- [Security](#security)

## Setup

Display forwarding requires Veil and WezTerm on both **A** and **B** (WezTerm tells Veil which machine typed the command and carries the window request back to **A**):

1. **WezTerm mux**: on **B**, run your shell inside a WezTerm mux server; on **A**, attach to **B**'s mux from WezTerm.
2. **Network reachability from A to B**: run Tailscale on both **A** and **B**, or set `workspace_host` in `~/.config/veil/veil.toml` (or `$VEIL_CONFIG`) on **B** to an address **A** can reach (see [Security](#security)).
3. **WezTerm config on A** (and on **B** too if you also forward in the reverse direction): add one line to WezTerm's config file (`~/.config/wezterm/wezterm.lua`):

   ```lua
   dofile("/Applications/Veil.app/Contents/Resources/veil-wezterm.lua")
   ```

   If Veil is installed in `~/Applications`, use that path instead. Note that the handler only looks for the `veil` CLI in `/Applications/Veil.app` and `~/Applications/Veil.app` (WezTerm's Lua sandbox does not expose a `dofile` script's own path, and GUI apps usually lack Homebrew's `PATH`); if Veil lives elsewhere, check WezTerm's debug overlay for the error.

## Usage

- **Open files from B**: run `veil foo.txt` (or `gvimdiff a b`, `veil +42 foo.txt`, `veil -R foo.txt`) in your mux shell on **B**. Files inside the same git repository share one window on **A**; outside a git repository, each directory gets its own window. Startup-only flags (`-u`, `--clean`) are refused because the remote `nvim` is already running or reused across calls.
- **Disconnect vs. quit**: closing the Veil window on **A** (`Cmd+W` or `Cmd+Shift+W`) only disconnects; the remote `nvim` on **B** keeps running so your buffers and unsaved changes stay intact. To stop it, run `:qa` or press `Cmd+Ctrl+Shift+W` (Quit Workspace).
- **Open directly on B**: run `veil --veil-local foo.txt` to ignore **A** and open the window on **B** instead.
- **List active workspaces**: run `veil --veil-workspaces` on **B** to see running workspaces, their addresses, and states: `alive` (ready), `busy` (running a blocking command such as `:!cmd`), or `unreachable` (its network address went away). Entries for already-exited `nvim` processes (`dead`) are cleaned up automatically. Veil never kills or replaces a `busy` or `unreachable` workspace, so unsaved work is not lost.

## How it works

1. **Detect where you are typing**: when you run `veil foo.txt` on **B**, `veil` asks WezTerm which attached client had the most recent keyboard input. Seeing **A**, it starts or reuses the workspace's headless `nvim` on **B** (tracked in `~/.local/state/veil/registry.json`), opens `foo.txt` in it over RPC, and emits a `veil-edit` user variable into the mux pane.
2. **Broadcast through WezTerm**: WezTerm broadcasts that user variable to every client attached to **B**'s mux as a JSON payload, for example:

   ```json
   {"host": "100.101.102.103", "port": 7001, "viewer": "a", "workspace": "proj"}
   ```

   Hostnames are reduced to their first label and lowercased, so `A.local` and `a.tail1234.ts.net` both match `a`.
3. **Open the window only on A**: each attached client's WezTerm handler compares `viewer` against its own hostname. Only **A** matches, so only **A** runs `veil --veil-connect host:port --veil-workspace name`, opening or focusing the Veil window connected to **B**'s `nvim`. Any other machine attached to **B**'s mux ignores the broadcast.

## Security

- **Direct Tailscale connection (instead of SSH tunnels)**: Neovim's RPC protocol has no authentication. Because each workspace runs its own headless `nvim` on its own port on **B**, tunneling over SSH would require opening, keeping alive, and tearing down a separate port forward for every workspace. Display forwarding deliberately trades that complexity for a direct TCP connection over **B**'s Tailscale IPv4 address (IPv4 rather than MagicDNS, so local fake-IP DNS proxies cannot break binding). Use this only when your tailnet contains your own devices, or when Tailscale ACLs restrict access to those ports.
- **Custom `workspace_host`**: to listen on another address instead of Tailscale, set `workspace_host` in `~/.config/veil/veil.toml` (or `$VEIL_CONFIG`) on **B** to a single IPv4 address or hostname without a port. If the config file cannot be read or `workspace_host` is invalid (such as a wildcard, IPv6 address, path, or host with a port), `veil` exits with an error instead of falling back to Tailscale. If neither Tailscale nor `workspace_host` is available (including when Tailscale is stopped or logged out), `veil` exits with an error. Setting a LAN address exposes unauthenticated Neovim RPC to every machine on that network.
- **Only attached WezTerm mux panes are trusted**: on **A**, the WezTerm handler ignores `veil-edit` signals from local panes or plain `ssh` sessions (so printing an untrusted file with `cat` in a normal terminal cannot trick Veil into connecting somewhere) and rejects malformed hosts or invalid ports.
