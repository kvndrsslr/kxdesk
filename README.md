# kxdesk

A small macOS command line for the two pieces of the personal desktop that do
not live in OmniWM or its shell style:

- **`kxdesk shadow`** — window-shadow control through the root
  `kxdesk-shadow-helper` LaunchDaemon (Dock-resident stub; debugging SIP only).
- **`kxdesk server-mode`** — materialize the personal 1Password SSH keys, serve
  them through a dedicated agent, and wire ssh and git signing until `exit`.
- **`kxdesk state`** — read and write the small SQLite store used by those
  features.

There is no daemon, no key-binding engine, and no window-manager client. App
launching, the btop quick-access terminal, keyboard backlight and the bar toggle
live in the OmniWM style at
`~/.config/omniwm/shell/sketchybar/recipes/keymap/`.

## Commands

```sh
kxdesk --help              # every command, one line each
kxdesk help <command>      # one command in full
kxdesk <command> --help    # the same, without running it
```

### `state`

```sh
kxdesk state get <key>
kxdesk state set <key> <value> [--int|--real|--null]
kxdesk state unset <key>
kxdesk state list [prefix]
```

Stored at `~/Library/Application Support/kxdesk/state.db`; `KXDESK_STATE`
overrides the path for tests. One key takes server mode off a machine
wholesale: `server-mode.disabled` (explicit false values leave it available;
an unreadable existing database is treated as disabled). A root-owned,
non-group/world-writable file at
`/Library/Application Support/kxdesk/server-mode.disabled` also disables the
mode. `server-mode.ttl-seconds` optionally limits how long added keys live.

### `server-mode`

```sh
kxdesk server-mode enter|exit|toggle|status|refresh|recover
kxdesk server-mode status --json
```

Runs as the logged-in user, because `op`'s unlock belongs to the desktop
session. Only SSH Key items tagged `server-mode` in `my.1password.com` are
materialized. Private key files are deleted as soon as `ssh-add` has loaded
them; git signing goes through a small wrapper that talks to the dedicated
agent. State lives in `~/Library/Application Support/kxdesk/server-mode` as
transactional JSON (`state.json`); `exit` restores ssh and git configuration
atomically and wipes key, public-key and wrapper files. `recover` restores a
stale, expired or interrupted session (also run at login by the cleanup
LaunchAgent). SSH wiring uses a managed `Include` fragment and is verified
with `ssh -G` before the mode reports active. The plain `status` output keeps
`server mode: active` / `server mode: inactive` for the OmniWM widget.

### `shadow`

```sh
kxdesk shadow install|uninstall|status|on|off
```

`install`/`uninstall` need root. The helper runs as the LaunchDaemon
`org.kdressler.kxdesk.shadow` and persists its mode at
`~/Library/Application Support/kxdesk/shadow-mode`.

## Build and verification

Requires Zig 0.17.x and Xcode Command Line Tools (for the arm64e shadow stub).

```sh
zig build                 # fast optimized build into zig-out/bin/kxdesk
zig build test            # store, server-mode, CLI validation, shadow parsing
zig fmt --check src build.zig
git diff --check

./zig-out/bin/kxdesk --help
./zig-out/bin/kxdesk shadow status
./zig-out/bin/kxdesk server-mode status
./zig-out/bin/kxdesk server-mode status --json
```

`KXDESK_STATE=/tmp/probe.db` and
`KXDESK_SERVER_MODE_STATE=/tmp/probe-state` are the sandbox seams for
state/server-mode probes.
`sign.sh` signs the bundle with the local stable identity so shadow-helper and
other TCC grants survive rebuilds.
