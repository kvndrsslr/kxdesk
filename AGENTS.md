# Repository Guidelines

## Project Overview

Swiss-army knife for desktop productivity on macOS, in Zig. One daemon serves SketchyBar item events and `kxdesk <command>` clients over one mach port, and owns shared state in one SQLite DB.

## Architecture & Data Flow

Single binary, single long-lived process (`src/main.zig:Daemon`).

- Transport: `src/platform.m` (`kx_server_serve`) blocks main thread → `onBlock` in `src/main.zig`. Two bootstrap names, one receive port: `org.kdressler.kxdesk` (bar item events via `mach_helper=`) and `org.kdressler.kxdesk.control` (CLI clients). `KXDESK_BOOTSTRAP` replaces the base both derive from (`src/bootstrap.zig`), which is how a checkout daemon runs beside the service: a daemon started that way is a probe and leaves the live bar, the key bindings and the grabber to the installed one.
- Framing: bar events are NUL-separated `key\0value\0…`; control requests are `CMD\0<verb>\0<args>…` (`src/control.zig`). Replies `OK\0<payload>` / `ERR\0<message>` to request reply port; bar sends are one-way.
- Routing: `isRequest` → control path, else `src/dispatch.zig:Dispatcher` looks up `NAME`/`SENDER` (names mirror `mach_helper` items declared in `src/bar.zig`). No forks on this path; clicks are events.
- Commands: run as worker tasks on `commands.Context` (own arena freed on return, own `sb.Client`, shared `yabai.Client`, `pomodoro.Timer`, `store.Store`). One `background.Slot` per command in `Daemon.slots` — never run twice, never block loop.
- One vocabulary for window management: every window/space/display verb and yabai's provisioning is a subcommand of `kxdesk wm` (`src/yabai_ops.zig:wm_verbs`), and a key binding names that same argv line minus the binary name — `src/hotkey.zig:dispatch` looks it up in the registry and runs it through `cli.validate`, the check a client's request gets.
- Key bindings: upstream skhd.zig, pinned in `build.zig.zon` and compiled in as a module (`build.zig:engine_delta` is the whole patch: two hooks). `src/hotkey.zig` hosts it — `~/.config/kxdesk/skhdrc` is the config, an action line starting with `! ` is a `kxdesk` argv line run in-process, anything else is a shell command as upstream would run it. The engine's run loop owns the process main thread (`main.zig` hands the mach receive loop to a thread), and its hooks only enqueue: one worker thread runs the actions in order. A grabber that is not reachable at start is not fatal — the delta logs `skhd-grabber not reachable … starting without tap-hold rules, retrying` and arms the same 2 s reconnect timer a lost connection uses, so an upgrade's grabber restart costs the tap-hold rules for a moment and never the bindings; upstream's alternative was to exit and let launchd respawn the whole daemon, tap included. Razor: never call the engine's `reloadConfig` — signal `SIGUSR1` instead, or a reload frees the mappings under the tap. Tap-hold rules (`.remap … { tap, hold }`, for the internal keyboard's home-row mods) need root: pqrs's virtual-HID driver plus upstream's grabber daemon, both installed by `sudo kxdesk grabber install`, the grabber as a signed `.app` because the seize needs an Input Monitoring grant that only a bundle can be given — a drag nothing can do for the user, so `install` ends by asking the daemon to show the guide panel (`kxdesk guide`, the tile beside the pane, `commands.zig:guide` → `main.zig:runGuide` → `platform.m:kx_guide_run`) and waits for the grant in the grabber's own hello reply, which `build.zig:ipc_delta` adds because TCC answers `IOHIDCheckAccess` only for the asking process. The same delta gives the grabber a `restart` verb that exits it: a LaunchDaemon keeps the image it started with, so the daemon (`main.zig:convergeGrabber`, on a thread, every start) asks a stale grabber to leave rather than needing root, and only an install that has never happened needs a password. The grant is client-side like `server-mode` because `sudo`/`installer` need the terminal; the panel is not, because a root process must not open panes. Nothing root-owned is brew's: `sudo brew services` was tried and left a keg brew could not remove.
- Quick access terminals: `kxdesk term toggle <name>` (`src/kitty.zig`) — the terminal is `<kitty config dir>/quick-access-terminals/<name>.conf` merged over the shared `quick-access-terminal-base.conf`, and the toggle is a kitty remote control message to the socket the terminal was started with (`/tmp/kxdesk-qat-<uid>/<name>-<pid>`, which is why the sockets are looked for rather than remembered). Only a terminal that is not running costs a `kitten quick_access_terminal` process, and it is started hidden, brought to the display the focused window is on, and then shown — the move is the panel's `output_name` set to that display's name (`yabai.focusedDisplay`, then `platform.kx_display_name`), since no remote control command moves a panel, and it is skipped when `kx_has_onscreen_window` says the window is already up. Two clicks run the same path as background tasks (`dispatch.zig:load_terminal`, `github_terminal`): the load graphs toggle `btop`, the GitHub bell `ghr`. The base unbinds the tab/window/split shortcuts, so a terminal is one window.
- Window shadows: `kxdesk shadow ...` (`src/shadow.zig`) is a local command like `grabber`: `install`/`uninstall` write a root LaunchDaemon running `kxdesk-shadow-helper` (`src/shadow_helper.zig`, `src/shadow_helper.c`, `src/shadow_rsp.c`), which injects an embedded arm64e stub (`src/shadow_stub.c`, built with xcrun clang in `build.zig`) into the console user's Dock via debugserver/RSP and `task_for_pid`. The stub sweeps layer-0 windows and toggles `kCGSDisableShadowTagBit` through SkyLight, serving `PING`/`STATUS`/`MODE`/`SWEEP`/`RESTORE`/`QUIT` on `/var/run/kxdesk-shadow/<uid>/control.sock`; mode persists at `~/Library/Application Support/kxdesk/shadow-mode` (`off` = remove shadows, the default when absent). Requires debugging SIP (`csrutil enable --without debug`) and Apple `debugserver`; independent of yabai and of the kxdesk daemon.
- Window, space and display events arrive natively: accessibility observers per application and the workspace's notifications, registered by `src/platform.zig:kx_wm_events_start` → `platform.m`, plus a space signature compared on the receive loop's clock (`kx_space_signature`; the window server's own notifications for those deliver nothing on this macOS), all sinking into the same coalesced refresh the bar's `display_change` drives. yabai is provisioned with settings and rules only and runs no kxdesk action per event.
- Slow refreshes (`brew`, `gh`, `tern inspect`, usage APIs): `background.Slot.request` → `std.Io.async` pool; task awaits prior `Future` off-loop, applies own bar updates on finish (`src/background.zig:Slot`, `src/dispatch.zig`, `src/items_github.zig`, `src/items_tern.zig`, `src/items_usage.zig`).
- Bar writes: batched `--set` via `sb.Client`; `bar.zig` emits whole config in one batch (single redraw). Commands calling bar use `Context.ensureBar` with reconnect+retry (`src/context.zig:ensureBar`).
- Platform seam: all Mach/ObjC/libc contact through `src/platform.zig` (`extern "c"`) → `src/platform.m`/`src/platform.h`. Everything else is platform-free logic.
- State: `src/store.zig:Store` wraps one SQLite file; shared under `std.Io.Mutex`. Best-effort: open failure → `error.Unavailable`, daemon still runs.
- Exception: `server-mode` runs in the client, not daemon — drives `op`/1Password, whose app integration macOS grants to a shell and refuses to a child of the daemon, of the bar, or of a launchd job's binary (`src/server_mode.zig:1-10`, `src/main.zig:runLocally`). Its bar item (`server`, `src/bar.zig`) carries the only `click_script` on the bar (`server_mode.clickScript`): a toggle whose `exit` needs no `op` and works, whose `enter` does not — so entering stays a shell command. The client renders that item and serializes changes on a lock in its state dir; the daemon only restores it on `apply` (`commands.restoreState`).

## Key Directories

- `src/`: all logic (~30 `.zig` + `platform.m`/`.h`). No `src/` subdirs; `items_*.zig` per bar-item family.
- `vendor/`: `sketchybar.h` (upstream mach wire format, do not hand-edit), `sqlite.h` (1-line translate-C shim).
- `zig-out/`, `.zig-cache/`: build output (gitignored). Nothing else generated.
- No `tests/`, `scripts/`, `docs/`, `.github/`.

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
with modified tracked files. Two things it leaves to the caller, because they are
not wanted every time: restarting `kxsketchybar` when the configuration retired
an item, a subscription or a registered event (a bar process keeps all three for
as long as it lives), and `kxdesk wm apply-settings` once after an upgrade that
retires yabai provisioning, which is where the sweep of the retired signals runs.

The service's restart is the one expected gap in the bindings: a stopped daemon
is a keyboard with no tap, and `brew upgrade` cycles the service a couple of
times on its own. That is why probes run on `KXDESK_BOOTSTRAP`/`KXDESK_STATE`
instead of a stopped service, and why the engine's first grabber forward is
non-fatal — the grabber restart an upgrade triggers must not add a second gap.

## Code Conventions & Common Patterns

- Every file opens with a `//!` module doc: one purpose sentence plus the facts that hold module-wide. A `///` states the caller-facing contract; an inline `//` carries only what the code cannot (a measured constant, a fork quirk, a wire format, an ordering requirement). No narration, no history, no restating code or an assert, no section banners.
- SketchyBar assembly goes through `src/config.zig` (`config.declare`/`add`/`subscribe`/`move`/`remove`, and `config.node` for comptime property literals), `src/props.zig:Props.write` for values only known at runtime, and `src/style.zig` for anything an item draws with. Never hand-spell `key=value` property strings or `--add`/`--subscribe` boilerplate. Inside a node a nested plain struct is a node and a leaf named `value` collapses to its parent's key — so a two-level key whose last segment is `value` is written as a field literally named `"ring.value"`.
- Single source of truth, never restated: commands in `src/commands.zig` (help/completions/validation derive via `src/cli.zig`); version in `build.zig.zon` (injected as `build_options` in `build.zig:26-28`).
- No-alloc hot paths: `src/props.zig:Props` (4 KiB scratch + 64 items, `std.debug.assert` on overflow), fixed `[max_path_bytes]` buffers, `bufPrint` into caller buffers. Do not introduce allocators there.
- Per-command arena: everything a command allocates comes from `Context.arena`; freed wholesale on return — no individual frees.
- Concurrency: receive-loop handlers run one at a time and share `Daemon.bar`; background/command tasks build their own `sb.Client`. Shared mutable item state (e.g. github URL registry) under mutex.
- Error handling: named errors (`error.NotInstalled`, `error.OnePasswordUnavailable`, `error.Unavailable`); failures log through `src/log.zig` (`log.warn`; `log.Once` reports a repeating failure once) and never take the loop down.
- Bounded static sizes: `control.max_arguments = 8`, `Props` 64 items, `path` buffers. Overflow = bug, assert it.
- External tools resolved to absolute paths via `src/exec.zig:path` — launchd `PATH` lacks Homebrew; never shell out by bare name, never use a shell. `exec.openApp`/`exec.spawn` launch detached applications (`kxdesk app open`), never waited for.
- Store rules (`src/store.zig`): never take daemon down; corrupt DB renamed to `state.db.corrupt-<timestamp>` and replaced, never repaired in place; `schema_version` bump + `migrate` step together.
- Bar reload leaks: `Script.apply` clears `script=`/`click_script=` on every item it configures, so only `drawing` is restated by an item's own props; retiring an item = removing it + listing it in `retired_items` (`src/bar.zig:21`).

## Important Files

- Entry: `src/main.zig` (`Daemon`, receive loop, client dispatch).
- CLI surface: `src/commands.zig` (registry + every `run`), `src/cli.zig` (help/completions/validation).
- Transport: `src/bootstrap.zig` (the two names a daemon registers and a client looks up), `src/control.zig` (CMD/OK/ERR), `src/platform.zig`/`.m`/`.h`, `src/sb.zig` (bar client).
- Config/render: `src/config.zig` (the SketchyBar command layer), `src/style.zig` (shared fonts, chips, ring/graph look and geometry), `src/props.zig` (runtime property bridge), `src/log.zig`, `src/bar.zig`, `src/theme.zig`, `src/items_yabai.zig`, `src/items_system.zig`, `src/items_usage.zig`, `src/items_github.zig`, `src/items_brew.zig`, `src/items_tern.zig`.
- Subsystems: `src/store.zig` (SQLite), `src/yabai.zig` + `src/yabai_ops.zig` (yabai queries, and the `wm` verb table), `src/pomodoro.zig`, `src/zen.zig`, `src/mode_indicator.zig`, `src/server_mode.zig`, `src/kitty.zig` (the quick access terminals), `src/shadow.zig` + `src/shadow_helper.c` + `src/shadow_stub.c` + `src/shadow.h` (window-shadow helper and Dock stub), `src/background.zig`, `src/exec.zig`, `src/app_icons.zig`.
- Build/version/docs: `build.zig`, `build.zig.zon` (version `0.1.24`), `deploy.sh` (push → HEAD build → service restart), `README.md` (only doc), `.gitignore` (only `zig-out/`, `.zig-cache/`).

## Runtime/Tooling Preferences

- Zig `>=0.17.0` (`build.zig.zon:minimum_zig_version`) — only toolchain. No Node/Bun/Python, no package manager, no Makefile/just/Docker/Nix/CI.
- macOS-only (arm64): `link_libc`, system `sqlite3` (translate-C of `vendor/sqlite.h`), frameworks AppKit/CoreFoundation/CoreText/Foundation/IOKit; `platform.m` compiled `-fobjc-arc -Wall -Wextra -Wno-unused-parameter`.
- Default `optimize=fast` (bar event path); override `-Doptimize=Debug` for debugging.
- Secrets/tokens live in state DB (`kxdesk state set neuralwatt.token …`), not env — daemon runs under launchd.

## Testing & QA

Tests live in `src/tests.zig` and run with `zig build test`: the `test` step in `build.zig` compiles that file alone, so a module's tests are reached only once it is imported there. There is still no CI, no coverage and no fixtures.

- Verify by building + exercising the live binary: `zig build`, then `kxdesk --help`, `kxdesk <command> --help`, `kxdesk state …`, or a checkout `daemon`. `KXDESK_BOOTSTRAP` and `KXDESK_STATE` are what make the last one safe: a stopped service is a keyboard with no tap, so never stop it to run a probe.
- `KXDESK_STATE` (`src/store.zig:51`) is the intended sandbox seam for probes/tests, and the suite sets it to keep off the real store. `KXDESK_BOOTSTRAP` is the other half: with both set, a checkout daemon and its client run beside the service and cannot touch the live bar, bindings or grabber.
- New tests only for genuinely uncertain edges, per repo note that platform-free modules are designed testable (`src/tests.zig:1-5`); Fish completions intentionally unsupported (ships untested otherwise).
