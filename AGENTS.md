# AGENTS.md

kxdesk is a small local Zig CLI for the two desktop pieces that remain outside
OmniWM: the root window-shadow helper and server mode. Everything related to
keyboard bindings, OmniWM window management, quick-access terminals and app
launching was removed; those bindings now live as an OmniWM style recipe in
`~/.config/omniwm/shell/sketchybar/recipes/keymap/`.

## Architecture

- `src/main.zig` — local command dispatch only. No daemon, mach channel, event
  tap, or window observer.
- `src/commands.zig` — command descriptions for `state`, `shadow`,
  `server-mode`; `stateCommand` implementation.
- `src/cli.zig` — help, completion, and argument validation over `commands.zig`.
- `src/store.zig` — SQLite durable state at
  `~/Library/Application Support/kxdesk/state.db` (`KXDESK_STATE` override).
  `server-mode.disabled` disables server mode; an existing unreadable database
  fails closed. `server-mode.ttl-seconds` sets an optional key lifetime.
- `src/server_mode.zig` — local `enter|exit|toggle|status|refresh|recover` for
  the remote coding server. Uses tagged (`server-mode`) SSH Key items from
  `my.1password.com` via `op`, a fresh `ssh-agent` per enter, atomic JSON
  session state with crash recovery, managed ssh `Include` fragment verified
  with `ssh -G`, git signing through an agent wrapper, and the kxdesk-owned
  `local.kxdesk.server-mode.caffeinate` / `.cleanup` LaunchAgents.
- `src/shadow.zig` — local `install|uninstall|status|on|off` for the root shadow
  helper; socket `/var/run/kxdesk-shadow/<uid>/control.sock`; persisted mode at
  `~/Library/Application Support/kxdesk/shadow-mode`.
- `src/shadow_helper.c`, `src/shadow_rsp.c`, `src/shadow_stub.c`,
  `src/shadow_helper.zig` — root helper: injects arm64e Dock stub through
  debugserver/RSP and keeps it alive; stub sweeps windows through SkyLight.
- `src/platform.m` / `platform.h` / `platform.zig` — minimal C seam (uid, env,
  executable path, posix_spawn, which, unix socket message, lstat/chmod-nofollow,
  directory fsync, boot id, process start/path matching, live-socket probe).
- `src/exec.zig` — `PATH` resolution for external commands (`op`, `git`, ...).
- `src/log.zig` — stderr warnings.
- `build.zig` / `build.zig.zon` — builds `kxdesk` (CLI) and
  `kxdesk-shadow-helper`; no external Zig dependencies.
- `sign.sh` — local identity signing for the bundle; `service.sh`/`deploy.sh`
  are legacy service/deploy helpers from the daemon era.

## Build and verify

```sh
zig build
zig build test
zig fmt --check src build.zig
git diff --check

./zig-out/bin/kxdesk --help
./zig-out/bin/kxdesk shadow status
./zig-out/bin/kxdesk server-mode status
KXDESK_STATE=/tmp/probe.db ./zig-out/bin/kxdesk state set probe 42
```

## Conventions

- Commands must work without a daemon; all logic is local and validated by
  `cli.validate`.
- Keep state keys explicit; secrets/tokens are not stored here.
- Shadow helper installation requires `sudo`; `shadow` elevates by re-execing
  itself with `sudo`.
- Server mode refuses root and is gated by `server-mode.disabled`, the
  root-owned kill switch, and fail-closed store reads. State/config files are
  written atomically with symlink refusal; private keys are deleted once loaded.
- The plain `server-mode status` output must keep `server mode: active` /
  `server mode: inactive` for the OmniWM widget; `status --json` is additive.
- Do not reintroduce skhd/hotkeys or OmniWM IPC into kxdesk.
