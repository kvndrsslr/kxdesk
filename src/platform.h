// Platform layer for kxdesk: everything that needs C, Objective-C or Mach, so the
// Zig side stays pure logic. The thin mach transport wraps `vendor/sketchybar.h`
// (the upstream header from https://github.com/FelixKratz/SketchyBarHelper, whose
// `static inline` functions are compiled into this translation unit).
//
// `kx_server_register()` and `kx_server_serve()` split its `mach_server_begin()` in
// two, so the `mach_helper` property can be published after the service exists and
// before the loop starts; the server loop itself is rewritten around two names on
// one receive port.

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// Received block, valid only for the duration of the call: a NUL-separated
/// `key\0value\0...\0` event, a `CMD\0verb\0...` request, or SketchyBar's bare
/// `k` marker.
///
/// `reply_port` is where the sender expects an answer, and is 0 for SketchyBar's
/// one-way sends. The receive loop deallocates it as soon as the handler
/// returns, so a handler that answers from a worker task must first take a
/// reference with `kx_port_copy()`.
typedef void (*kx_handler)(const char* block, uint32_t reply_port);

/// Work the loop has to do on a clock rather than on a message, with the wait
/// that follows it: called before the loop blocks, and again after every wait
/// that elapses. Returns how many milliseconds the loop may block for - or 0 for
/// "nothing scheduled, block until a message arrives", which is what a daemon
/// with no timer running wants and what it costs when idle.
typedef uint32_t (*kx_timer)(void);

/// Resolve a bootstrap service to a send right, or 0. Each successful call
/// vends a new right: cache it and release it with `kx_port_release()`.
uint32_t kx_bootstrap_lookup(const char* name);

/// Release a right obtained from `kx_bootstrap_lookup()` or `kx_port_copy()`.
void kx_port_release(uint32_t port);

/// Register `name` in the bootstrap namespace. Returns the receive port or 0.
/// Must succeed before SketchyBar is told `mach_helper=<name>`.
uint32_t kx_server_register(const char* name);

/// Serve until the process ends: receive, dispatch to `handler`, repeat. Never
/// returns; `timer` is the only thing that ever makes the loop wake up on its own.
/// SketchyBar's `k` shutdown marker arrives as an ordinary block, and ending the
/// process on it is the handler's business rather than the loop's - by then the
/// bar is gone, but the daemon outlives it.
void kx_server_serve(uint32_t port, kx_handler handler, kx_timer timer);

/// Send a NUL-separated argument vector to a port, copying any response into
/// `out` (pass NULL to discard it). The buffer must end with two NUL bytes,
/// matching what the upstream header hands to SketchyBar.
///
/// Safe to call from several tasks at once: unlike the vendored header's
/// version, nothing here is shared between callers.
///
/// Returns the response length; -1 when the message could not be sent, and -2
/// when it was sent but nothing answered within `timeout_ms`.
int32_t kx_send(uint32_t port, const char* argv, size_t len, char* out, size_t cap,
                uint32_t timeout_ms);

/// Post a NUL-separated argument vector to a port without waiting for a reply.
/// This is how the daemon answers a request: SketchyBar's own sends work the
/// same way. `len` counts the trailing NUL bytes the receiver expects, and 0
/// is returned when the message was sent.
int32_t kx_post(uint32_t port, const char* argv, size_t len);

/// Take an extra reference to a send right, so that it outlives the mach
/// message that carried it: a request is answered from a worker task, long
/// after the receive loop destroyed the message whose `msgh_remote_port` names
/// the caller's response port. Release the reference with `kx_port_release()`.
/// Returns the port, or 0 when the reference could not be taken.
uint32_t kx_port_copy(uint32_t port);

/// Register an additional bootstrap name for a port that is already
/// registered, so that one receive port can serve two channels. Returns false
/// when the registration failed.
bool kx_server_publish(uint32_t port, const char* name);

/// Real user id of this process, for `launchctl` domain targets.
uint32_t kx_uid(void);

/// The uid of the console GUI session's user, or 0 when only loginwindow is
/// there. Used by root-side shadow commands that run outside a sudo invocation.
uint32_t kx_console_uid(void);

/// Copy this process's executable path into `out`, for the detached helper a
/// command starts from the same binary. Returns false when the path does not fit.
bool kx_self_path(char* out, size_t cap);

/// Run `argv` (NULL-terminated, `argv[0]` is a filesystem path) with stdout
/// captured into `out` and stderr discarded. Returns the total number of bytes
/// the child wrote - which may exceed `cap`, signalling truncation - or -1 if
/// the child could not be spawned. `out` is always NUL-terminated.
int64_t kx_exec_capture(const char* const argv[], char* out, size_t cap);

/// Run `argv` (NULL-terminated, `argv[0]` is a filesystem path) with its output
/// discarded and return its exit status. Returns -1 when the child could not be
/// spawned. Cheaper than capturing output for the many commands whose answer is
/// only their exit status.
int32_t kx_exec_status(const char* const argv[]);

/// Run `argv` (NULL-terminated, `argv[0]` is a filesystem path) detached from
/// this process: a session of its own, so launchd's process-group cleanup does
/// not reach it and it outlives the daemon that started it, and its standard
/// streams on `/dev/null`, since nobody is left to read them.
///
/// Returns the child's pid, or -1 when it could not be spawned. The child is
/// never waited for: this is for the helper daemons a command starts - the
/// ssh-agent of server mode - and not for commands.
int32_t kx_spawn_detached(const char* const argv[]);

/// Reap the detached child `pid` if it has exited, without waiting for one that
/// has not. Returns true when the child is gone: reaped now, or no longer this
/// process's child.
bool kx_reap(int32_t pid);

/// Resolve an executable name to an absolute path, searching `PATH` followed by
/// the usual Homebrew prefixes. Returns false when it cannot be found.
bool kx_which(const char* name, char* out, size_t cap);

/// Copy environment variable `name` into `out`. Returns false when the variable
/// is unset, empty, or longer than `cap`.
bool kx_env(const char* name, char* out, size_t cap);

/// Watch the file at `path` for writes and renames, calling `handler` on a
/// private queue. The path's directory is watched, so an atomic replacement is
/// reported as the file's own path. Returns false when the file or its directory
/// is missing, or no stream could be started; the watcher then lives for the
/// process and is never stopped.
bool kx_watch_file(const char* path, void (*handler)(void));

/// Send one message to a unix stream socket and read its reply.
///
/// `request_size` bytes of `request` are written in full, then the write side is
/// shut down; the reply is read until the peer closes, into `out`, which is
/// always NUL-terminated.
///
/// Returns the number of reply bytes, which is 0 for a peer that answers
/// nothing, or -1 when the socket could not be opened, connected, written to or
/// read. Exactly `cap` bytes means the reply did not fit, and is the caller's
/// signal to grow the buffer and ask again - the same convention the captured
/// output of a spawned process follows.
int64_t kx_socket_message(
    const char* path,
    const void* request,
    size_t request_size,
    char* out,
    size_t cap
);

/// Send one message to a unix stream socket and read the reply up to a
/// terminator, for a peer that answers and stays connected.
///
/// `request_size` bytes of `request` are written in full, then the reply is read
/// into `out` until the `terminator_size` bytes of `terminator` have arrived, or
/// `timeout_ms` has gone by, or the peer closed first. `out` is always
/// NUL-terminated. This is `kx_socket_message` above for the peer that does not
/// close after answering - kitty keeps its remote control connection open, so
/// waiting for end of file would wait for a close that never comes.
///
/// Returns the number of reply bytes, which is 0 for a peer that answered
/// nothing, or -1 when the socket could not be opened, connected, written to or
/// read, or when nothing arrived before the timeout. Exactly `cap` bytes means
/// the reply did not fit and was cut, which is a reply this cannot use.
int64_t kx_unix_reply(
    const char* path,
    const void* request,
    size_t request_size,
    const void* terminator,
    size_t terminator_size,
    char* out,
    size_t cap,
    uint32_t timeout_ms
);


/// Whether this process holds the Accessibility grant an event tap needs, as the
/// engine asks it. False for a build whose grant was stored against a different
/// code identity - a rebuild with an ad-hoc signature is exactly that.
bool kx_ax_trusted(void);

/// Secure Event Input: the session-wide state that withholds every key event from
/// event taps while any process holds it, so a tap with both grants can still see
/// nothing. Answers whether it is on, and writes into `pid` the process the session
/// records as holding it - 0 when the session names none.
bool kx_secure_input(uint32_t* pid);

/// One event the native window observers report. `kind` is "title" (a window's
/// title moved, and `window_id` names it), "created" (a window appeared, and
/// `app_name` names its application) or "changed" (anything else). `window_id` is 0
/// and `app_name` the empty string where the event names neither. Called on the
/// main run-loop thread: the handler must only post and return.
typedef void (*kx_wm_handler)(const char* kind, uint32_t window_id, const char* app_name);

/// Report what windows, spaces and displays do, from the sources yabai itself reads:
/// an accessibility observer per running application and the workspace's own
/// notifications. This replaces the action each yabai signal used to run, so nothing
/// spawns per event. A space created, destroyed or focused is not among them - the
/// window server's own notifications for that are private SPI whose numbering moves
/// between macOS versions - and comes from comparing `kx_space_signature` instead.
///
/// The registrations are made on the main run loop and this returns before the
/// first of them - a thread that owns no run loop can call it, but the main thread
/// must then run one, or nothing is ever delivered. Idempotent, and the handler is
/// the one live reference the callbacks report through. False when `handler` is
/// NULL, and when the pipe was already started for a different one.
bool kx_wm_events_start(kx_wm_handler handler);

/// Ask for the Accessibility grant the observers need, showing the system's own
/// prompt when it is missing - the one click no process can make for the user.
/// Returns whether the grant is already held, which is also why it never blocks:
/// the answer to the prompt arrives later, as `kx_ax_trusted()` turning true.
bool kx_ax_request(void);

/// Run the main run loop of this thread, forever. Every notification the pipe
/// registers is serviced from it.
void kx_run_loop_run(void);

/// Write a compact signature of the desk's spaces into `out` - the focused space,
/// then every display's spaces in order - and report whether it fit. A space created,
/// destroyed or focused changes it, and nothing else does, so comparing two of these
/// is how those events are heard: the window server's own notifications for them are
/// private SPI whose numbering moves between macOS versions. One Mach call, no fork.
bool kx_space_signature(char* out, size_t cap);

/// Filesystem path of the installed sketchybar-app-font, resolved through
/// CoreText so it is the same file the bar renders with. Returns false when the
/// font is not installed.
bool kx_app_font_path(char* out, size_t cap);

/// Internal battery percentage and whether the machine is drawing from AC.
/// Returns false when there is no battery (desktop) or it cannot be read.
bool kx_battery(int32_t* percent, bool* charging);

/// Today's date icon (`%a %d. %b`) and the wall clock label (`%H:%M`),
/// formatted with the user's locale.
void kx_clock(char* icon, size_t icon_cap, char* label, size_t label_cap);

/// The share of CPU time that was not idle since the previous call, as a
/// fraction of one. The first call has nothing to compare against and answers
/// zero.
double kx_cpu_load(void);

/// The share of the GPU the accelerator reports as busy, as a fraction of one -
/// zero when there is no accelerator to ask, as on a machine without one.
double kx_gpu_load(void);

/// The CPU's and the GPU's die temperature in degrees Celsius, read from the SMC
/// sensors the system's own tools use. Returns false, without touching the outputs,
/// until both have been read at least once - a machine with no SMC, or a chip whose
/// sensor keys are absent. A read that comes back as one of the SMC's placeholders
/// keeps the last real reading instead of replacing it.
bool kx_temperatures(double* cpu_celsius, double* gpu_celsius);

/// Where the audio tap got to.
enum {
  /// Never asked for, or torn down after a failure.
  KX_AUDIO_OFF = 0,
  /// Asked for; the system has not answered yet.
  KX_AUDIO_STARTING = 1,
  /// Delivering the machine's output audio.
  KX_AUDIO_RUNNING = 2,
  /// The last attempt did not produce a tap.
  KX_AUDIO_FAILED = 3,
};

/// Start tapping the audio the machine is playing - every process's output,
/// mixed down to one stream - for the bar's spectrum.
///
/// This is the call that blocks: the first time a process asks, the system puts
/// up its System Audio Recording permission prompt and this waits for the
/// answer, which is why the caller must be a task of its own and never the
/// receive loop. `kx_audio_status()` says where it got to.
///
/// Idempotent: a running tap is left alone, and one that failed is built again
/// from nothing. Returns whether the tap is running when it returns.
bool kx_audio_start(void);

/// `KX_AUDIO_*` for the tap.
uint8_t kx_audio_status(void);

/// The rate the tap delivers at, in Hz - 0 while it is not running. The tap
/// follows the machine's output device, so this changes with it, which is what
/// makes the spectrum's own frequency axis move with it too.
double kx_audio_rate(void);

/// Copy the newest `count` mono samples of the tapped stream into `out`, oldest
/// first. Returns false when the tap is not running; a window the tap has not
/// filled yet is zeroes, so the frames before it has started are silence rather
/// than a jump in the spectrum.
bool kx_audio_window(float* out, size_t count);

/// Cumulative bytes the machine's links have received and transmitted, summed
/// over the interfaces that carry the user's traffic: loopback, the tunnels and
/// bridges that run over an already-counted link, and the radio's peer-to-peer
/// interfaces are left out, so that nothing is counted twice - and `awdl0` in
/// particular reports bursts that never left the machine.
///
/// The counters are cumulative, so they only mean anything as a difference
/// between two readings. Returns false when the interface list could not be
/// read.
bool kx_net_bytes(uint64_t* received, uint64_t* sent);

/// The link the machine is on, for the bar's link icon.
enum {
  /// No primary interface: nothing is connected.
  KX_NET_LINK_DISCONNECTED = 0,
  KX_NET_LINK_WIFI = 1,
  KX_NET_LINK_WIRED = 2,
};

/// Which of those the machine is on, from the system's own record of the primary
/// interface and the kernel's record of its media. No packet is sent and no
/// permission is asked for.
uint8_t kx_net_link(void);

/// Whether the system appearance is dark, read from the preference the system
/// records it in. Needs no Apple Event, so it needs no permission.
bool kx_dark_mode(void);

/// Open a URL with the user's default handler.
bool kx_open_url(const char* url);

/// Raise the default browser, launching it when it is not running. The handler
/// is the system's default browser for an `https` URL, so it follows whichever
/// browser the user last chose; Zen stands in when no handler can be read. An
/// application already in front is left alone. Returns false when no browser
/// could be started.
bool kx_browser_open(void);

/// Step the keyboard's backlight by `steps` sixteenths - the step the system's own
/// illumination keys move in - and show the same HUD they do. A step is one of
/// those key presses, posted: no private framework is involved, so the system's
/// auto-brightness rule keeps applying. False only when the event could not be
/// built or posted.
bool kx_backlight_step(int32_t steps);

/// Put `text` on the general pasteboard, replacing what was on it. Returns
/// false when the pasteboard could not be written - which is a pasteboard
/// problem, not a text one: the caller's text is already UTF-8 and NUL
/// terminated.
bool kx_clipboard_set(const char* text);

/// Copy the name the system gives the display with this `CGDirectDisplayID` into
/// `out`. Returns false when no display of that id is attached, or when the name
/// does not fit in `cap`.
///
/// This is the name kitty knows a display by: the panel kitten's
/// `--output-name list` prints exactly these strings, in the same order, and a
/// panel's `output_name` takes one of them. Naming a display is therefore what
/// brings a quick access terminal to it - the remote control protocol has no
/// command that moves a panel to the monitor the user is at.
bool kx_display_name(uint32_t display_id, char* out, size_t cap);

/// Copy the name of the attached display at `index` of the system's own list into
/// `out`, answering false when there are no more displays. The list is the one
/// `kx_display_name` reads by id, so this is the way a caller that only has a
/// display id can ask for every name a panel might take - the fallback of a move
/// whose name did not land.
bool kx_display_name_at(size_t index, char* out, size_t cap);

/// Whether the process of this pid has a window on screen right now.
///
/// A hidden window is not one: kitty takes a quick access terminal's panel off
/// screen without ending the process, so this is what tells the two states of a
/// panel apart - and whether bringing it to another display is a move the user
/// would see.
bool kx_has_onscreen_window(int32_t pid);

/// The `CGDirectDisplayID` of the display the panel window of `pid` is on, or -1
/// when it has no window with an area. The panel window is the largest one the
/// process owns: a quick access terminal's other windows are its own small or
/// empty helpers.
///
/// This is the only word on whether a panel was moved: kitty answers ok to an
/// `output_name` its start-up picture of the desk does not have, and then moves
/// nothing.
int32_t kx_panel_display(int32_t pid);

/// Ask the blackout helper listening on `socket_path` to stop, if one is up.
/// True when a helper answered. The helper exits by itself, so this does not
/// wait for it.
bool kx_blackout_stop(const char* socket_path);

/// Draw the blackout on every display but `display_id`, and run until the
/// frontmost application changes, that application terminates, or another
/// `kx_blackout_stop` reaches the socket. `socket_path` is the address a second
/// press uses to turn the overlay off; a stale socket file is replaced.
///
/// Blocks: this is the whole of the helper process `wm blackout` starts. False
/// when the socket could not be bound or no screen carries that display id.
bool kx_blackout_run(uint32_t display_id, const char* socket_path);

/// Ask the window server whether Input Monitoring has been granted to the app at
/// `bundle_path`. Not possible from here - TCC keys the grant to a code identity,
/// so only the process that wants to seize can ask - which is why the answer
/// travels in the grabber's own reply and is probed from a socket instead.

/// Show the panel that walks the user through the one privacy grant kxdesk cannot
/// install: `instruction` is its one line, `pane_url` the System Settings pane it
/// opens, `bundle_path` the `.app` to drag into that pane's list (NULL for a panel
/// with no tile), and `install_script` a file a button opens in Terminal (NULL for
/// no button).
///
/// `done`, when given, is polled off the main thread and closes the panel when it
/// answers true - how a panel beside the pane ends by itself once the grant lands.
/// It must be safe to call from a thread that is not the main one.
///
/// The panel does not activate, join the Dock or take the keyboard: it sits in the
/// corner of the System Settings window, and the user drags from it into the list.
/// Blocks until it closes; returns whether `done` was what closed it.
bool kx_guide_run(const char* bundle_path, const char* instruction, const char* pane_url,
                  const char* install_script, bool (*done)(void));
