# Display Forwarding

Edit files on a remote Mac in a local native Veil window, without syncing files or setting up SSH tunnels by hand.

Throughout this guide:

- **Machine A** (local): the Mac you are typing on, where Veil opens the window.
- **Machine B** (remote): the Mac holding the files, where you run `veil` in a WezTerm mux shell.

`nvim` stays on **B** with your files, plugins, LSPs, and shell environment. You do not need a separate command or flag: running `veil` on **B** always opens the window on whichever Mac you are typing on (on **A** when connected from **A**, or directly on **B** when sitting at **B**), like magic.

## Contents

- [Setup](#setup)
- [Usage](#usage)
- [How it works](#how-it-works)
- [Security](#security)

## Setup

Display forwarding requires Veil and WezTerm on both **A** and **B**:

1. **WezTerm mux**: on **B**, run your shell inside a WezTerm mux server; on **A**, attach to **B**'s mux from WezTerm.
2. **Network reachability**: run Tailscale on both **A** and **B**, or set `workspace_host` in `veil.toml` on **B** to an address **A** can reach (see [Security](#security)).
3. **WezTerm config on A** (and on **B** too if you also forward in the reverse direction): add one line to WezTerm's config file (`~/.config/wezterm/wezterm.lua`):

   ```lua
   dofile("/Applications/Veil.app/Contents/Resources/veil-wezterm.lua")
   ```

   If Veil is installed in `~/Applications`, use that path instead (`Veil.app` must live in `/Applications` or `~/Applications`).

> [!NOTE]
> Upstream WezTerm works out of the box. If you spend a lot of time in WezTerm's mux over SSH, I also maintain a [fork of WezTerm](https://github.com/0x1b2c/wezterm) with a stack of patches for mux freezes, lag, and high-latency input (prebuilt releases and a Homebrew tap included).

## Usage

- **Open files from B**: run `veil foo.txt` (or `gvimdiff a b`, `veil +42 foo.txt`, `veil -R foo.txt`) in your mux shell on **B**. Files inside the same git repository share one window on **A**; outside a git repository, each directory gets its own window. Startup-only flags such as `-u` or `--clean` are not supported.
- **Disconnect vs. quit**: closing the Veil window on **A** (`Cmd+W` or `Cmd+Shift+W`) only disconnects; the remote `nvim` on **B** keeps running so your buffers and unsaved changes stay intact. To stop it, run `:qa` or press `Cmd+Ctrl+Shift+W` (Quit Workspace).
- **Force opening on B while typing from A**: run `veil --veil-local foo.txt` if you are working from **A** but want the window to open on **B** anyway. (When you are sitting at **B**, plain `veil foo.txt` already opens on **B** without any flag.)
- **List active workspaces**: run `veil --veil-workspaces` on **B** to see running workspaces and their addresses (finished ones are cleaned up automatically).

## How it works

1. **Detect where you are typing**: on **B**, `veil` checks WezTerm to see which connected machine just typed the command.
2. **Start or reuse a workspace on B**: seeing **A**, `veil` opens your files in a background `nvim` on **B** (one per git repository or directory) and sends a window request back through WezTerm.
3. **Open the window only on A**: WezTerm broadcasts that request to every machine attached to **B**'s mux, and only **A** matches and opens (or focuses) a Veil window connected to **B**'s `nvim`.

## Security

- **Direct Tailscale connection (instead of SSH tunnels)**: Neovim's remote protocol has no authentication. Because each workspace runs its own background `nvim` on **B**, Veil connects directly over Tailscale rather than managing a separate SSH tunnel per workspace. Use this only when your tailnet contains your own devices, or when Tailscale ACLs restrict access.
- **Trusted mux hosts**: Veil's WezTerm handler ignores local tabs and plain `ssh` sessions and validates the host and port, acting only on attached WezTerm mux panes. Only attach WezTerm mux to hosts you trust.
- **Custom `workspace_host`**: if you do not use Tailscale, set `workspace_host` as a top-level key in `veil.toml` on **B** (before any `[section]` header such as `[keyboard]`) to an IPv4 address or hostname (without a port) that **A** can reach. If the config cannot be read or the value is invalid, `veil` exits with an error rather than silently falling back to Tailscale.

> [!WARNING]
> Setting a LAN address exposes unauthenticated Neovim RPC to every machine on that network (anyone on the LAN can connect and run commands inside `nvim` on **B**).
