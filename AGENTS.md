# Repository Guidelines

## Project Overview

Swiss-army knife for desktop productivity on macOS, in Zig. One daemon serves `kxdesk <command>` clients over one mach port, owns the key bindings through an embedded skhd engine, and owns shared state in one SQLite DB. Window management is delegated to OmniWM over its native Unix-socket IPC.

## Architecture & Data Flow

Single binary, single long-lived process (`src/main.zig:Daemon`).

- Transport: `src/platform.m` (`kx_server_serve`) blocks a receive thread → `onBlock` in `src/main.zig`. One bootstrap name, `org.kdressler.kxdesk.control` (`src/bootstrap.zig`). `KXDESK_BOOTSTRAP` replaces the base, which is how a checkout daemon runs beside the service: a daemon started that way is a probe and leaves the live bindings and grabber to the installed one.
- Framing: control requests are `CMD\0<verb>\0<args>…` (`src/control.zig`). Replies are `OK\0<payload>` / `ERR\0<message>` to the request reply port. Internal posted events use `EVT\0key\0value…` and are tagged with `control.postEvent`.
- Routing: `control.isRequest` → client command; `control.isEvent` → native window-observer event (Telegram placement only).
- Commands: run as worker tasks on `commands.Context` (own arena freed on return, shared `omniwm.Client`, `store.Store`). One `background.Slot` per command in `Daemon.slots` — never run twice, never block the loop.
- One vocabulary for window management: every window/workspace/display verb is a subcommand of `kxdesk wm` (`src/omniwm_ops.zig:wm_verbs`) over OmniWM's native IPC (`src/omniwm.zig`), and a key binding names that same argv line minus the binary name — `src/hotkey.zig:dispatch` looks it up in the registry and runs it through `cli.validate`, the check a client's request gets.
- Key bindings: upstream skhd.zig, pinned in `build.zig.zon` and compiled in as a module (`build.zig:engine_delta` is the whole patch: two hooks). `src/hotkey.zig` hosts it — `~/.config/kxdesk/skhdrc` is the config, an action line starting with `! ` is a `kxdesk` argv line run in-process, anything else is a shell command as upstream would run it. The engine's run loop owns the process main thread (`main.zig` hands the mach receive loop to a thread), and its hooks only enqueue: one worker thread runs the actions in order. A grabber that is not reachable at start is not fatal; the engine's own reconnect timer retries.
- Quick access terminals: `kxdesk term toggle <name>` (`src/kitty.zig`) — the terminal is `<kitty config dir>/quick-access-terminals/<name>.conf` merged over the shared `quick-access-terminal-base.conf`, and the toggle is a kitty remote control message on `/tmp/kxdesk-qat-<uid>/<name>-<pid>`. Only a terminal that is not running costs a `kitten quick_access_terminal` process, started hidden, moved to OmniWM's focused monitor, then shown.
- Window shadows: `kxdesk shadow ...` (`src/shadow.zig`) is a local command like `grabber`: `install`/`uninstall` write a root LaunchDaemon running `kxdesk-shadow-helper` (`src/shadow_helper.zig`, `src/shadow_helper.c`, `src/shadow_rsp.c`), which injects an embedded arm64e stub (`src/shadow_stub.c`, built with xcrun clang in `build.zig`) into the console user's Dock via debugserver/RSP and `task_for_pid`. The stub sweeps layer-0 windows and toggles `kCGSDisableShadowTagBit` through SkyLight, serving `PING`/`STATUS`/`MODE`/`SWEEP`/`RESTORE`/`QUIT` on `/var/run/kxdesk-shadow/<uid>/control.sock`; mode persists at `~/Library/Application Support/kxdesk/shadow-mode`.
- Native window observer: `src/platform.zig:kx_wm_events_start` → `platform.m` reports created windows; `main.zig:onWmEvent` posts an internal event when a Telegram window is created, and `telegramToDisplay` moves it to the main display's visible OmniWM workspace and focuses it.
- Exception: `server-mode` runs in the client, not daemon — drives `op`/1Password, whose app integration macOS grants to a shell and refuses to a child of the daemon or of a launchd job's binary (`src/server_mode.zig`, `src/main.zig:runLocally`). Changes serialize on a lock in its state dir.
- Platform seam: all Mach/ObjC/libc contact through `src/platform.zig` (`extern "c"`) → `src/platform.m`/`src/platform.h`. Everything else is platform-free logic.
- State: `src/store.zig:Store` wraps one SQLite file; shared under `std.Io.Mutex`. Best-effort: open failure → `error.Unavailable`, daemon still runs.

## Key Directories

- `src/`: all logic (`*.zig` + `platform.m`/`.h`).
- OmniWM integration: `src/omniwm.zig` (native Unix-socket IPC client, queries/commands), `src/omniwm_ops.zig` (the `wm` verb table).
- `vendor/`: `sqlite.h` (1-line translate-C shim).
- `zig-out/`, `.zig-cache/`: build output (gitignored). Nothing else generated.

## Development Commands

```sh
zig build                  # ReleaseFast default → zig-out/bin/kxdesk
zig build -Doptimize=Debug # debugging
zig build test             # the unit tests in src/tests.zig
./zig-out/bin/kxdesk daemon
KXDESK_BOOTSTRAP=org.kdressler.kxdesk.probe ./zig-out/bin/kxdesk daemon  # probe, beside the service
brew services stop kxdesk  # only for a daemon on the installed bootstrap names
kxdesk --help              # all commands (works with no daemon)
kxdesk help <command>      # one command in full
kxdesk <command> --help    # same, without running
KXDESK_STATE=/tmp/x.db ./zig-out/bin/kxdesk …  # sandbox state DB for probes
zig fmt                    # canonical formatter (no config file)
./deploy.sh                # push, move the brew HEAD build onto that commit, restart the service
```

Install is a HEAD build, which is what `./deploy.sh` does end to end; the tap formula is pinned stale at v0.1.23 — see `README.md` "Switch back to releases".

## Committing & Deploying

Every change is committed by the agent that made it, in the same session as the
change itself. Review happens in `git log`, not in a working tree: an uncommitted
edit is work nobody else can see, and `./deploy.sh` will not ship it.

`./deploy.sh` is the whole of what reaches this machine — it pushes `main`, moves
the brew HEAD build onto that commit, and restarts the service. The build comes
from GitHub rather than from this checkout, which is why the script refuses to run
with modified tracked files.

The service's restart is the one expected gap in the bindings: a stopped daemon
is a keyboard with no tap, and `brew upgrade` cycles the service a couple of
times on its own. That is why probes run on `KXDESK_BOOTSTRAP`/`KXDESK_STATE`
instead of a stopped service, and why the engine's first grabber forward is
non-fatal — the grabber restart an upgrade triggers must not add a second gap.

## Code Conventions & Common Patterns

- Every file opens with a `//!` module doc: one purpose sentence plus the facts that hold module-wide. A `///` states the caller-facing contract; an inline `//` carries only what the code cannot (a measured constant, a fork quirk, a wire format, an ordering requirement). No narration, no history, no restating code or an assert, no section banners.
- Single source of truth, never restated: commands in `src/commands.zig` (help/completions/validation derive via `src/cli.zig`); version in `build.zig.zon` (injected as `build_options` in `build.zig`).
- No-alloc hot paths are bounded fixed buffers; per-command allocations come from `Context.arena` and are freed wholesale on return; no individual frees.
- Concurrency: receive-loop handlers run one at a time; background/command tasks use `background.Slot` and their own arenas. Shared mutable state is guarded by mutexes.
- Error handling: named errors (`error.NotInstalled`, `error.OnePasswordUnavailable`, `error.Unavailable`); failures log through `src/log.zig` (`log.warn`; `log.Once` reports a repeating failure once) and never take the loop down.
- External tools resolved to absolute paths via `src/exec.zig:path` — launchd `PATH` lacks Homebrew; never shell out by bare name, never use a shell. `exec.openApp`/`exec.spawn` launch detached applications, never waited for.
- Store rules (`src/store.zig`): never take daemon down; corrupt DB renamed to `state.db.corrupt-<timestamp>` and replaced, never repaired in place; `schema_version` bump + `migrate` step together.

## Important Files

- Entry: `src/main.zig` (`Daemon`, receive loop, client dispatch, local commands).
- CLI surface: `src/commands.zig` (registry + every `run`), `src/cli.zig` (help/completions/validation).
- Transport: `src/bootstrap.zig` (the control name), `src/control.zig` (CMD/OK/ERR, internal events), `src/platform.zig`/`.m`/`.h`.
- Subsystems: `src/store.zig` (SQLite), `src/omniwm.zig` + `src/omniwm_ops.zig` (native OmniWM IPC client and the `wm` verb table), `src/server_mode.zig`, `src/kitty.zig` (quick access terminals), `src/shadow.zig` + `src/shadow_helper.c` + `src/shadow_stub.c` + `src/shadow.h` (window-shadow helper and Dock stub), `src/background.zig`, `src/exec.zig`, `src/grabber.zig`, `src/hotkey.zig`.
- Build/version/docs: `build.zig`, `build.zig.zon` (version `0.1.24`), `deploy.sh` (push → HEAD build → service restart), `README.md` (only doc), `.gitignore` (only `zig-out/`, `.zig-cache/`).

## Runtime/Tooling Preferences

- Zig `>=0.17.0` (`build.zig.zon:minimum_zig_version`) — only toolchain. No Node/Bun/Python, no package manager, no Makefile/just/Docker/Nix/CI.
- macOS-only (arm64): `link_libc`, system `sqlite3` (translate-C of `vendor/sqlite.h`), frameworks AppKit/CoreFoundation/CoreText/Foundation/IOKit; `platform.m` compiled `-fobjc-arc -Wall -Wextra -Wno-unused-parameter`.
- Default `optimize=fast`; override `-Doptimize=Debug` for debugging.
- Secrets/tokens live in state DB (`kxdesk state set ...`), not env — daemon runs under launchd.

## Testing & QA

Tests live in `src/tests.zig` and run with `zig build test`: the `test` step in `build.zig` compiles that file alone, so a module's tests are reached only once it is imported there. There is no CI, coverage or fixtures.

- Verify by building + exercising the live binary: `zig build`, then `kxdesk --help`, `kxdesk <command> --help`, `kxdesk state …`, or a checkout `daemon`. `KXDESK_BOOTSTRAP` and `KXDESK_STATE` are what make the last one safe.
- New tests only for genuinely uncertain edges; platform-free modules are designed testable. Fish completions intentionally unsupported.
