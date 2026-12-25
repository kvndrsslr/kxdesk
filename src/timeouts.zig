//! Time budgets for inter-process waits, in one place: the daemon answering a
//! control request, a replaced daemon reappearing, a freshly started daemon
//! publishing its bootstrap name, and a quick access terminal answering on its
//! socket. Buffer sizes do not live here; each is sized beside its user -
//! `control.max_reply`, `omniwm.max_response`.

/// How long a client waits for the daemon to answer. A multi-step command
/// such as `wm refresh-rules` walks every window over OmniWM IPC, so this is
/// generous; it only elapses when the daemon is wedged.
pub const reply_timeout_ms: u32 = 30_000;

/// How long one OmniWM IPC request waits for its response line. OmniWM answers
/// on a local socket in milliseconds; this only elapses when it is wedged.
pub const omniwm_timeout_ms: u32 = 1_000;

/// How long a client that reached a daemon which then went away waits before
/// asking again.
pub const retry_delay_ms: u32 = 250;

/// How long to wait for a freshly started process to publish its bootstrap
/// name, and how often to look. Covers a restart, but short enough that a
/// command on a machine with nothing listening still fails quickly.
pub const start_timeout_ms: u32 = 2_000;
pub const start_poll_ms: u32 = 50;

/// How long to wait for a quick access terminal to publish the socket it is
/// toggled over. It is a whole kitty process that has to come up and bind, so
/// this is the same order of wait as a bootstrap name and is looked for at the
/// same interval; it only elapses when a terminal never comes up at all.
pub const terminal_timeout_ms: u32 = 2_000;

/// How long to wait for one answer on a socket that is already there. kitty
/// answers a remote control command at once, so this only elapses when it is
/// wedged - and a key press must not wait on that.
pub const socket_reply_timeout_ms: u32 = 1_000;

/// How long to wait for a panel that was asked to move to a display to be seen
/// there. kitty applies the move on its own thread and the window server has the
/// new frame within a few milliseconds (measured); this bound is what a process
/// whose picture of the desk is stale is found out by, and is short enough that
/// the replacement it costs is not a pause the user sits through.
pub const move_timeout_ms: u32 = 300;
