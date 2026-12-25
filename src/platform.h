// Platform layer for kxdesk: everything that needs C, Objective-C or Mach, so the
// Zig side stays pure logic. The Mach transport carries NUL-separated request and
// event blocks in one out-of-line descriptor.

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/// Received block, valid only for the duration of the call: a NUL-separated
/// `key\0value\0...\0` event or a `CMD\0verb\0...` request.
///
/// `reply_port` is where the sender expects an answer, and is 0 for one-way
/// sends. The receive loop deallocates it as soon as the handler returns, so a
/// handler that answers from a worker task must first take a reference with
/// `kx_port_copy()`.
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
uint32_t kx_server_register(const char* name);

/// Serve until the process ends: receive, dispatch to `handler`, repeat. Never
/// returns; `timer` is the only thing that ever makes the loop wake up on its own.
void kx_server_serve(uint32_t port, kx_handler handler, kx_timer timer);

/// Send a NUL-separated argument vector to a port, copying any response into
/// `out` (pass NULL to discard it). The buffer must end with two NUL bytes.
///
/// Safe to call from several tasks at once: nothing here is shared between
/// callers.
///
/// Returns the response length; -1 when the message could not be sent, and -2
/// when it was sent but nothing answered within `timeout_ms`.
int32_t kx_send(uint32_t port, const char* argv, size_t len, char* out, size_t cap,
                uint32_t timeout_ms);

/// Post a NUL-separated argument vector to a port without waiting for a reply.
/// This is how the daemon answers a request. `len` counts the trailing NUL
/// bytes the receiver expects, and 0 is returned when the message was sent.
int32_t kx_post(uint32_t port, const char* argv, size_t len);

/// Take an extra reference to a send right, so that it outlives the mach
/// message that carried it: a request is answered from a worker task, long
/// after the receive loop destroyed the message whose `msgh_remote_port` names
/// the caller's response port. Release the reference with `kx_port_release()`.
/// Returns the port, or 0 when the reference could not be taken.
uint32_t kx_port_copy(uint32_t port);

/// Real user id of this process, for `launchctl` domain targets.
uint32_t kx_uid(void);

/// The uid of the console GUI session's user, or 0 when only loginwindow is
/// there. Used by root-side shadow commands that run outside a sudo invocation.
uint32_t kx_console_uid(void);

/// Copy this process's executable path into `out`, for the detached helper a
/// command starts from the same binary. Returns false when the path does not fit.
bool kx_self_path(char* out, size_t cap);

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

/// Open a streaming connection to `path`, send `request` whole, and keep the
/// descriptor open. Each read is bounded by `timeout_ms`; returns -1 on failure.
int kx_unix_stream_open(const char* path, const void* request, size_t request_size,
                        uint32_t timeout_ms);

/// Read from a stream opened by `kx_unix_stream_open`. Returns bytes read (> 0),
/// 0 on end of stream, -2 on a read timeout with no data, and -1 on failure.
int64_t kx_unix_stream_read(int fd, char* out, size_t cap);

/// Close a stream returned by `kx_unix_stream_open`.
void kx_unix_stream_close(int fd);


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

/// Report created windows from an accessibility observer per running application
/// and the workspace's own notifications.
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

/// Copy the name of the attached display at `index` of the system's own list into
/// `out`, answering false when there are no more displays. This is the way a
/// caller that only has a display id can ask for every name a panel might take -
/// the fallback of a move whose name did not land.
bool kx_display_name_at(size_t index, char* out, size_t cap);

/// The `CGDirectDisplayID` of the attached display named `name`, matching the
/// system's localized name; false when no attached display carries that name.
bool kx_display_id_by_name(const char* name, uint32_t* out);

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
