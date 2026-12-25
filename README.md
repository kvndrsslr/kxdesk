# kxdesk

A personal desktop daemon for macOS. It serves a command channel over one mach
port, owns the keyboard through an embedded skhd engine, and owns shared state
in one SQLite database. Window management is delegated to OmniWM over its native
Unix-socket IPC (protocol 25).

## The command line

```sh
kxdesk --help              # every command, one line each
kxdesk help <command>      # one command in full
kxdesk <command> --help    # the same, without running it
```

Remaining commands:

- `status` — pid, uptime and state-store status.
- `hotkey status|inject|reload|grant` — inspect or exercise the key bindings.
- `guide` — open the privacy pane / grabber install panel.
- `app open <app>` — open `code`, `kitty` or `browser`.
- `backlight up|down` — step the keyboard backlight.
- `wm …` — window, workspace and display verbs over OmniWM.
- `state get|set|unset|list` — read and write the SQLite state store.
- `term toggle <terminal>` — show or hide a kitty quick-access terminal.
- `grabber install|uninstall|status` — manage the root tap-hold grabber.
- `shadow install|uninstall|status|on|off` — manage the window-shadow helper.
- `server-mode enter|exit|toggle|status|refresh` — remote coding server mode.
- `help`, `completions`, `version` — generated locally.

`state get` offers keys actually present in the store, and `wm switch-workspace`
offers workspace labels OmniWM is carrying (`kxdesk wm space-labels`). Those
come from the running daemon and are absent when it is not running.

## The key bindings: the embedded engine

The bindings live in `~/.config/kxdesk/skhdrc`, in skhd's grammar, and this daemon
runs them itself: upstream [skhd.zig](https://github.com/jackielii/skhd.zig) is
compiled in as a module. A line that starts with `! ` runs a `kxdesk` command in
process through the same registry and validation as the CLI:

```
hyper - t : ! term toggle btop
```

Anything without the `! ` prefix is upstream's shell command. Saving the config
reloads it; `kxdesk hotkey reload` forces the same reload. `.remap` tap-hold
rules need the root grabber (`kxdesk grabber install`); without it the ordinary
bindings still work.

```sh
kxdesk hotkey status
kxdesk hotkey inject 'wm window-swap west'
kxdesk hotkey grant
```

## Window management: `kxdesk wm`

Every verb maps to OmniWM's IPC. `kxdesk wm --help` lists the full vocabulary:
workspace and display cycling, switch/move/focus, layout selection, window
movement, resize/fill, balance, rotate, floating toggles, blackout overlay,
rules refresh, and copying OmniWM's window list to the clipboard.

Useful direct commands:

```sh
kxdesk wm space-labels
kxdesk wm switch-workspace 1,2
kxdesk wm apply-settings
kxdesk wm refresh-rules
```

## Quick-access terminals

`kxdesk term toggle <name>` shows or hides a kitty quick-access terminal defined
in `~/.config/kitty/quick-access-terminals/<name>.conf` (merged over
`quick-access-terminal-base.conf`). Only a non-running terminal costs a
`kitten quick_access_terminal` launch; it is started hidden, moved to OmniWM's
focused display, then shown.

## State

`kxdesk state` reads and writes one SQLite database at
`~/Library/Application Support/kxdesk/state.db`:

```sh
kxdesk state get <key>
kxdesk state set <key> <value> [--int|--real|--null]
kxdesk state unset <key>
kxdesk state list [prefix]
```

## Server mode

`kxdesk server-mode enter|exit|toggle|status|refresh` enables the remote coding
server: it materializes the personal 1Password account's SSH keys, starts one
persistent ssh-agent on a socket of its own, rewires ssh and git signing, and
keeps the machine awake on AC power. It runs in the client rather than the
daemon because 1Password's app integration grants access to the calling shell
session. All state and snapshots live under
`~/Library/Application Support/kxdesk/server-mode`; `exit` restores ssh and git
config and wipes the materialized keys.

## Window shadows

`kxdesk shadow on|off` toggles native window shadows through a root helper that
injects an embedded arm64e stub into the console user's Dock via debugserver/RSP.
`install`/`uninstall` manage the LaunchDaemon. Requires debugging SIP while the
helper is in use; full SIP stops injections.

## Grabber and guides

`kxdesk grabber install|uninstall|status` manages the root driver extension and
grabber daemon used by `.remap` tap-hold rules. `kxdesk guide` opens the relevant
Privacy & Security panel; the daemon can also show that panel automatically when
a required grant is missing.

## Native window observer

The daemon keeps a native accessibility observer active while Accessibility is
granted. Its one remaining job is Telegram placement: a newly created Telegram
window is moved after 1.5 s to the visible workspace on OmniWM's main display and
focused.

## Building and running

```sh
zig build                  # fast (optimized), into zig-out/bin/kxdesk
./zig-out/bin/kxdesk daemon
```

The daemon registers the single bootstrap name
`org.kdressler.kxdesk.control` for `kxdesk <command>` clients. A checkout daemon
can run beside the installed service with its own base:

```sh
KXDESK_BOOTSTRAP=org.kdressler.kxdesk.probe KXDESK_STATE=/tmp/probe.db \
  ./zig-out/bin/kxdesk daemon
KXDESK_BOOTSTRAP=org.kdressler.kxdesk.probe ./zig-out/bin/kxdesk status
```

The daemon is a launchd agent; `brew services stop|restart kxdesk` manages it.
`./deploy.sh` pushes, rebuilds the Homebrew HEAD install, and restarts the
service. The tests are compiled from `src/tests.zig` alone; some modules are
covered only once imported there.

## Switch back to releases

The installed service runs a Homebrew HEAD build. The tap formula is pinned
stale at v0.1.23; switching to the released version is a manual Homebrew
operation (`brew install kxdesk`), after which omit `--fetch-HEAD` in
`./deploy.sh` until a new tap release exists.
