//! The kitty quick access terminals: the configurations they live in, the socket
//! they are toggled over, and the one process a terminal that is not running
//! costs.
//!
//! A terminal is two files under the kitty configuration directory: the base that
//! every one of them inherits, and its own, which is named by the word a key
//! binding spells. Hiding and showing one that is already running is a kitty
//! remote control command to the socket this gives it on start-up - the interface
//! kitty documents for controlling a panel from outside, and one this daemon
//! names itself - so a key press costs a message rather than a process. Only a
//! terminal that is not running needs one, and then it is kitty's own
//! `kitten quick_access_terminal` that draws the window.
//!
//! A panel lives on one display. kitty's own toggle moves it to the monitor the
//! mouse is on (`--move-to-active-monitor`, macOS only), which is a flag of the
//! panel process and not a field of any remote control command - so this moves it
//! itself, by naming the display the focused window is on as the panel's
//! `output_name`, before the toggle that shows it.
//!
//! `showText` is the same window with none of the user's configuration: one the
//! daemon names itself, whose text it writes itself and whose window prints that
//! text and hands over a login shell. That is what a command with something long
//! to show - a failed command's output - opens, and the terminal can scroll.

const std = @import("std");

const Context = @import("context.zig").Context;
const exec = @import("exec.zig");
const log = @import("log.zig");
const platform = @import("platform.zig");
const timeouts = @import("timeouts.zig");
const omniwm = @import("omniwm.zig");

/// The shared base every terminal inherits, and the directory the terminals' own
/// configurations live in: both beside `kitty.conf`, in the kitty configuration
/// directory.
const base_file = "quick-access-terminal-base.conf";
const terminal_directory = "quick-access-terminals";
const terminal_suffix = ".conf";

/// Where a terminal's control socket is made: one directory per user under the
/// temporary directory, named the way yabai's own socket is, so that a second
/// user's daemon cannot collide with this one's. The directory is the owner's
/// alone, because a remote control command is accepted from the socket in it and
/// from nothing else.
const socket_root = "/tmp/kxdesk-qat";
const socket_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o700));

/// kitty appends the process id to a socket path it reads from configuration
/// rather than from the command line, and the socket a terminal is given is an
/// override - so what a terminal's socket is called is not what it was named, and
/// finding a running terminal means looking for one rather than remembering one.
/// Nothing else is appended, which is what keeps two names apart: the socket of a
/// terminal called `bt` is `bt-<pid>`, and never one of `btop`'s.
const pid_separator = '-';

/// The two commands this asks for, framed in kitty's remote control protocol: one
/// JSON object between two escape sequences, and the same framing around the
/// answer. They are the two the panel kitten's own `--toggle-visibility` ends up
/// asking for, over the whole instance, as that path does - a quick access
/// terminal is one instance per name, so there is one OS window to act on.
///
/// The version is claimed as the release that added the panel and the
/// `resize-os-window` command: kitty refuses a client that claims to be newer
/// than it is, and claiming the floor is what keeps this working against every
/// kitty new enough to have a quick access terminal at all.
///
/// A terminal that has just been started is shown rather than toggled: its window
/// is drawn before it is seen, and "is it up yet" cannot be answered by hiding it.
const toggle_request =
    "\x1bP@kitty-cmd{\"cmd\":\"resize-os-window\",\"version\":[0,42,0]," ++
    "\"payload\":{\"match\":\"all\",\"action\":\"toggle-visibility\"}}\x1b\\";
const show_request =
    "\x1bP@kitty-cmd{\"cmd\":\"resize-os-window\",\"version\":[0,42,0]," ++
    "\"payload\":{\"match\":\"all\",\"action\":\"show\"}}\x1b\\";

/// The third command: the one the window's own close button runs. A window
/// prints its text once, and kitty answers a second start of an instance group
/// that is already running by showing the window that is there - so a terminal
/// with newer text to show has to close the older one first.
const close_request =
    "\x1bP@kitty-cmd{\"cmd\":\"close-window\",\"version\":[0,42,0]," ++
    "\"payload\":{\"match\":\"all\"}}\x1b\\";

/// Largest display name this spells into a request: the system's own name for a
/// display, a handful of words at most.
pub const max_display_name = 128;

/// A display a panel can be brought to: the id the window server gives it, which
/// is what says whether a move happened, and the name kitty's panel takes, which
/// is what the move is asked by.
pub const Display = struct { id: u32, name: []const u8 };

/// Largest request this builds - the move below with a name of that length in it.
const max_request = 512;

/// The move that brings a panel to a display.
///
/// A panel's `output_name` is one of its layer shell settings, and setting it is
/// what puts the window on another display: `resize-os-window` has no action that
/// moves a panel, and this is the same setting the panel kitten takes as
/// `--output-name`, spelled without the dashes the way the action's own settings
/// are.
const move_prefix =
    "\x1bP@kitty-cmd{\"cmd\":\"resize-os-window\",\"version\":[0,42,0]," ++
    "\"payload\":{\"match\":\"all\",\"action\":\"os-panel\",\"incremental\":true," ++
    "\"os_panel\":[\"output-name=";
const move_suffix = "\"]}}\x1b\\";

/// The reply prefix and terminator every remote control message is framed in.
const reply_prefix = "\x1bP@kitty-cmd";
const reply_terminator = "\x1b\\";

/// The suffix of the file one terminal's text is written to, beside its socket,
/// in the directory that is already the owner's alone.
const text_suffix = ".txt";

/// What a text terminal's window runs, with the file to print in `$1`: the text,
/// and then the user's own login shell. The shell is what keeps the window up -
/// a command that exits leaves a panel of finished output - and it is the shell
/// the configuration would otherwise start, so the window behaves like any other
/// terminal once the text has been read.
const print_then_shell = "cat \"$1\"; exec \"${SHELL:-/bin/zsh}\" -l";

/// An answer is a small object, and anything longer than this is not one: the
/// bound is what keeps a socket belonging to something else from making this
/// daemon allocate.
const reply_bytes = 1024;

/// The move request for `display`, spelled into `buffer`, or null when the name
/// will not go into one: a quote or a backslash in it would end the JSON string
/// it is written into, and no display the system names has either.
fn moveRequest(buffer: []u8, display: []const u8) ?[]const u8 {
    for (display) |character| {
        if (character == '"' or character == '\\' or std.ascii.isControl(character)) return null;
    }
    return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ move_prefix, display, move_suffix }) catch null;
}

/// The display a terminal should be brought to: the one OmniWM's interaction
/// monitor is on, as the id the window server names it by and the name kitty's
/// panel takes. Null when nothing can say - OmniWM unreachable, no focused
/// monitor, or a display kitty has no name for - which leaves the panel where it
/// is rather than refusing the toggle over it.
pub fn focusedDisplay(
    client: *omniwm.Client,
    scratch: std.mem.Allocator,
    buffer: *[max_display_name]u8,
) ?Display {
    const monitor = client.queryFocusedMonitor(scratch) catch return null;
    const display = monitor.display orelse return null;
    if (display.name.len == 0) return null;
    const terminated = std.fmt.bufPrintSentinel(buffer, "{s}", .{display.name}, 0) catch return null;
    var display_id: u32 = 0;
    if (!platform.kx_display_id_by_name(terminated.ptr, &display_id)) return null;
    return .{ .id = display_id, .name = std.mem.sliceTo(buffer, 0) };
}

/// Show or hide the named terminal: what the `term toggle` command runs, and what
/// the load graphs' click runs. `target` is the display to bring it to, or null to
/// leave it where it is.
pub fn toggleNamed(
    io: std.Io,
    arena: std.mem.Allocator,
    name: []const u8,
    target: ?Display,
) !void {
    // Checked here as well as by `cli.validate`, which is what a client's word
    // and a binding's word are refused by: a terminal this would start is a
    // window with a configuration of its own, and one without is a window
    // nothing configured.
    if (!configured(io, name)) return error.NotConfigured;

    // A terminal that is running is either on screen - where a toggle hides it,
    // and a move first would be a window the user watches cross the desk - or
    // hidden, where the move belongs before the toggle that shows it. The window
    // server is the only one that knows which, and `ask` is where the socket that
    // says the terminal is up comes from.
    if (panelPid(io, name)) |pid| {
        if (target) |wanted| {
            if (bringTo(io, arena, name, pid, wanted)) {
                if (try ask(io, arena, name, toggle_request)) return;
            } else {
                // The panel keeps its process even when it would not move: the
                // command in its window is the user's session - a player mid-track
                // - and ending the panel to repair its placement would cost that
                // session to run the command again. So a hidden panel that did not
                // reach the display is shown where the last move left it.
                log.warn("quick access terminal {s} did not move; showing it rather than replacing it", .{name});
                if (try ask(io, arena, name, show_request)) return;
            }
        } else if (try ask(io, arena, name, toggle_request)) return;
    }

    var terminal_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const terminal = terminalFile(&terminal_buffer, name) orelse return error.NotConfigured;
    try start(io, arena, name, .{ .config = terminal });
    return showWhenReady(io, arena, name, target);
}

/// Show the named terminal without toggling it, answering whether one was there
/// to ask. What a window that already holds something - a failed run's output -
/// is revealed with: hiding it is not what a click that asks for it means.
pub fn showNamed(
    io: std.Io,
    arena: std.mem.Allocator,
    name: []const u8,
    target: ?Display,
) !bool {
    const pid = panelPid(io, name) orelse return false;
    if (target) |wanted| _ = bringTo(io, arena, name, pid, wanted);
    return ask(io, arena, name, show_request);
}

/// Bring a hidden panel to `display`, answering whether it got there.
///
/// A panel that is on screen is left where it is: the toggle that follows hides
/// it, and a move first would be a window the user watches cross the desk. A
/// hidden one is moved by name and then looked for, because kitty answers ok for
/// a name its process's picture of the desk does not have and moves nothing - the
/// window server, not the reply, is what says a panel changed display.
///
/// The name comes from this daemon's own picture of the desk, which no longer has
/// to match the panel's: a display that was hotplugged, or two sharing a model
/// whose "(1)" and "(2)" the system renumbered, leaves the two naming different
/// monitors the same. So a move that does not land is followed by every name the
/// system reports now - a permuted picture finds its display on the next one -
/// before the panel is given up on. Nothing here ends a process: the window is the
/// user's session, and a placement is not worth it.
fn bringTo(
    io: std.Io,
    arena: std.mem.Allocator,
    name: []const u8,
    pid: i32,
    display: Display,
) bool {
    if (platform.kx_has_onscreen_window(pid)) return true;
    if (platform.kx_panel_display(pid) == display.id) return true;

    var request_buffer: [max_request]u8 = undefined;
    const first = tryMove(io, arena, name, pid, display.id, &request_buffer, display.name);
    if (first != Movement.ignored) return first == Movement.landed;

    var name_buffer: [max_display_name]u8 = undefined;
    var index: usize = 0;
    while (platform.kx_display_name_at(index, &name_buffer, name_buffer.len)) : (index += 1) {
        const candidate = std.mem.sliceTo(&name_buffer, 0);
        if (std.mem.eql(u8, candidate, display.name)) continue;
        const movement = tryMove(io, arena, name, pid, display.id, &request_buffer, candidate);
        if (movement != Movement.ignored) return movement == Movement.landed;
    }
    return false;
}

/// What one move attempt came to.
const Movement = enum {
    /// The window server has the panel on the display that was asked for.
    landed,
    /// The command was answered and the panel did not go there: kitty accepts an
    /// `output_name` its picture of the desk does not have and then moves nothing,
    /// so another name is worth trying.
    ignored,
    /// Nothing on the socket answered, so there is no panel to ask again.
    unanswered,
};

/// Ask a panel to move to `display_id` by the name `display_name`, answering what
/// came of it. A name that will not go into a request is not asked at all: what it
/// spells would end the JSON string it is written into.
fn tryMove(
    io: std.Io,
    arena: std.mem.Allocator,
    name: []const u8,
    pid: i32,
    display_id: u32,
    buffer: *[max_request]u8,
    display_name: []const u8,
) Movement {
    const request = moveRequest(buffer, display_name) orelse return .ignored;
    const answered = ask(io, arena, name, request) catch false;

    var waited: u32 = 0;
    while (waited < timeouts.move_timeout_ms) : (waited += timeouts.start_poll_ms) {
        if (platform.kx_panel_display(pid) == display_id) return .landed;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(timeouts.start_poll_ms), .awake) catch {};
    }

    // A move that did not land is only worth another name when the panel answered:
    // with nothing on the socket there is no second question to ask.
    return if (answered) Movement.ignored else Movement.unanswered;
}

/// Close a running terminal's window and wait for its socket to go: how a
/// terminal whose window is to print other text than the text it holds is
/// replaced. A refusal, or a socket that lingers a moment too long, is the next
/// start's problem rather than this call's.
fn closePanel(io: std.Io, arena: std.mem.Allocator, name: []const u8) void {
    _ = ask(io, arena, name, close_request) catch |err| log.warn(
        "quick access terminal {s} did not close: {s}",
        .{ name, @errorName(err) },
    );
    awaitClosed(io, name);
}

/// Show `text` in a terminal of the given name: the text is written to a file
/// beside the sockets, the window prints it, and a login shell is handed over on
/// top of it. Nothing of the user's is involved - the name is the daemon's, and
/// so is the file - which is what lets the daemon open a terminal that is not one
/// of the configured ones.
///
/// A terminal of the same name that is already up is closed first: the window
/// keeps what it printed, and the text of this call is not the older one.
pub fn showText(io: std.Io, arena: std.mem.Allocator, name: []const u8, text: []const u8) !void {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = try socketDirectoryPath(io, &directory_buffer);

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}" ++ text_suffix, .{ directory, name }) catch
        return error.PathTooLong;
    {
        // Closed before the terminal is started, so that what the window prints
        // is the whole text rather than the prefix of it that was written.
        var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, text);
    }

    // A panel that refuses to close is the next start's problem rather than this
    // call's: the log line says why, and the wait gives it its moment to go
    // whether it answered or not.
    closePanel(io, arena, name);

    try start(io, arena, name, .{
        .command = &.{ "/bin/sh", "-c", print_then_shell, name, path },
    });
    return showWhenReady(io, arena, name, null);
}

/// Ask the terminal to show itself until it answers. A terminal is started hidden
/// and its window is drawn before it is seen, so the ask that follows is what
/// shows it rather than a toggle: "is it up yet" cannot be answered by hiding it.
///
/// `target` is the display it is to appear on, and the move is made on every
/// round rather than once: a terminal that has bound its socket has not
/// necessarily drawn its window, and a move the panel refuses for having none
/// would be a window shown on the monitor it started on. The move has to land
/// before the show does - it is a hidden window being given a display, and the
/// show that follows is the first frame it is drawn in.
///
/// A refusal is not the end of the wait: a terminal that has bound its socket but
/// has not drawn its window yet answers exactly that, and the next ask - a moment
/// later - is answered by the window that is there by then. The reason is in the
/// log either way, and a terminal that never comes up ends the wait below.
fn showWhenReady(
    io: std.Io,
    arena: std.mem.Allocator,
    name: []const u8,
    target: ?Display,
) !void {
    // Placed once, as soon as there is a window to place: a move the panel refuses
    // for having none is not one to ask again, and a placement that could not be
    // made is still a window the key asked for.
    var placed = false;
    var waited: u32 = 0;
    while (waited < timeouts.terminal_timeout_ms) : (waited += timeouts.start_poll_ms) {
        if (!placed) {
            if (target) |wanted| {
                if (panelPid(io, name)) |pid| {
                    if (platform.kx_panel_display(pid) > 0) {
                        _ = bringTo(io, arena, name, pid, wanted);
                        placed = true;
                    }
                }
            }
        }
        if (ask(io, arena, name, show_request) catch false) return;
        std.Io.sleep(
            io,
            std.Io.Duration.fromMilliseconds(timeouts.start_poll_ms),
            .awake,
        ) catch {};
    }

    log.warn("quick access terminal {s} did not answer on its socket", .{name});
    return error.TerminalNotStarted;
}

/// Whether a terminal of this name has a socket yet: the lookup `ask` makes,
/// without asking anything. A socket left behind by a terminal that is gone is
/// still a socket here; `ask` is what tells the two apart.
pub fn running(io: std.Io, name: []const u8) bool {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = socketDirectory(&directory_buffer) orelse return false;

    var opened = std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true }) catch
        return false;
    defer opened.close(io);

    var entries = opened.iterate();
    while (entries.next(io) catch return false) |entry| {
        if (isSocketOf(entry.name, name)) return true;
    }
    return false;
}

/// Wait for a terminal that was asked to close to be gone. The panel stops a
/// moment after it answers, and its socket outlives it by that moment: starting
/// the next one while it is still there would reach a window on its way out,
/// since kitty answers a second start of a running instance group by showing the
/// window it already has.
fn awaitClosed(io: std.Io, name: []const u8) void {
    var waited: u32 = 0;
    while (waited < timeouts.terminal_timeout_ms) : (waited += timeouts.start_poll_ms) {
        if (!running(io, name)) return;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(timeouts.start_poll_ms), .awake) catch {};
    }
}

/// The `term toggle` command: the word names the terminal, and the toggle itself
/// is `toggleNamed`. It answers with nothing, like every other action.
///
/// The display is looked up here rather than inside the toggle, because OmniWM
/// is what knows where the user is: a machine whose query fails toggles the
/// terminal where it is, which is where it was.
pub fn toggle(context: *Context, args: []const []const u8) ![]const u8 {
    const name = if (args.len > 1) args[1] else return error.MissingArgument;

    var buffer: [max_display_name]u8 = undefined;
    const display = focusedDisplay(context.omniwm, context.arena, &buffer);
    try toggleNamed(context.io, context.arena, name, display);
    return "";
}

/// Whether a terminal is configured: the word is one a terminal can be named and
/// its own configuration is there. This is what a typo is refused by, so that a
/// binding that names nothing is a line in the log rather than a key that starts
/// an unconfigured window.
pub fn configured(io: std.Io, name: []const u8) bool {
    if (!isTerminalName(name)) return false;

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = terminalFile(&buffer, name) orelse return false;
    return isFile(io, path);
}

/// The name of every terminal configured, sorted: the `.conf` files in the
/// terminals directory, without their suffix. A directory that is not there is a
/// machine with no terminals yet, which is a completion with nothing to offer
/// rather than a failure.
pub fn names(io: std.Io, arena: std.mem.Allocator) []const []const u8 {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = terminalDirectory(&directory_buffer) orelse return &.{};

    var opened = std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true }) catch return &.{};
    defer opened.close(io);

    var list = std.ArrayList([]const u8).empty;
    var entries = opened.iterate();
    while (entries.next(io) catch return list.items) |entry| {
        if (entry.kind == .directory) continue;
        list.append(arena, terminalName(entry.name) orelse continue) catch return list.items;
    }

    std.mem.sort([]const u8, list.items, {}, lessThan);
    return list.items;
}

/// Whether a directory entry is the socket of the named terminal: kitty appends
/// the process id and nothing else, so an entry is `<name>-<digits>`.
pub fn isSocketOf(entry: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, entry, name)) return false;

    const rest = entry[name.len..];
    if (rest.len < 2 or rest[0] != pid_separator) return false;
    for (rest[1..]) |character| {
        if (!std.ascii.isDigit(character)) return false;
    }
    return true;
}

/// The process id out of a socket's name, or null when the entry is not this
/// terminal's socket, or the id in it is not one this can hold.
///
/// The pid is what says whether the panel's window is on screen, and the socket's
/// name is the only record of it: the process that started the terminal may be
/// long gone, and a daemon that was restarted never knew it.
pub fn socketPid(entry: []const u8, name: []const u8) ?i32 {
    if (!isSocketOf(entry, name)) return null;
    return std.fmt.parseInt(i32, entry[name.len + 1 ..], 10) catch null;
}

/// The process id of the terminal that is running, or null when none is.
fn panelPid(io: std.Io, name: []const u8) ?i32 {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = socketDirectory(&directory_buffer) orelse return null;

    var opened = std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true }) catch
        return null;
    defer opened.close(io);

    var entries = opened.iterate();
    while (entries.next(io) catch return null) |entry| {
        if (socketPid(entry.name, name)) |pid| return pid;
    }
    return null;
}

/// The JSON of one answer, out of the escape sequences kitty frames it in, or
/// null when what arrived is not an answer at all.
pub fn replyPayload(reply: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, reply, reply_prefix)) return null;
    if (!std.mem.endsWith(u8, reply, reply_terminator)) return null;
    return reply[reply_prefix.len .. reply.len - reply_terminator.len];
}

/// Ask the terminal that is running to hide or show itself, answering whether one
/// was there to ask. A terminal that is not running is not a failure: it is the
/// answer that says to start one.
fn ask(io: std.Io, arena: std.mem.Allocator, name: []const u8, request: []const u8) !bool {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = socketDirectory(&directory_buffer) orelse return false;

    // A directory that is not there is a machine whose terminals have never been
    // started, which is the same answer as no socket inside it.
    var opened = std.Io.Dir.openDirAbsolute(io, directory, .{ .iterate = true }) catch
        return false;
    defer opened.close(io);

    var entries = opened.iterate();
    while (entries.next(io) catch return false) |entry| {
        if (!isSocketOf(entry.name, name)) continue;

        // The sockets are looked for rather than remembered, because this daemon
        // may well not be the one that started the window - a restarted daemon,
        // or a terminal started before this code was, are the ordinary cases -
        // and a socket left behind by a terminal that is gone is skipped by
        // failing to connect to it.
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.mem.printSentinel(&path_buffer, "{s}/{s}", .{ directory, entry.name }, 0) catch
            continue;

        const reply = send(arena, path, request) orelse continue;
        if (reply.ok) return true;

        log.warn("quick access terminal {s} refused: {s}", .{
            name, reply.@"error" orelse "no reason given",
        });
        return error.TerminalRefused;
    }
    return false;
}

/// One remote control command to a socket, answering what came back: null when
/// nothing did, which is a socket left behind rather than a failure.
fn send(arena: std.mem.Allocator, path: [:0]const u8, request: []const u8) ?Reply {
    var response: [reply_bytes]u8 = undefined;
    const size = platform.kx_unix_reply(
        path.ptr,
        request.ptr,
        request.len,
        reply_terminator.ptr,
        reply_terminator.len,
        &response,
        response.len,
        timeouts.socket_reply_timeout_ms,
    );
    if (size < 0) return null;

    const payload = replyPayload(response[0..@intCast(size)]) orelse return null;
    return std.json.parseFromSliceLeaky(Reply, arena, payload, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch null;
}

/// How a terminal is started: the configuration of its own to merge over the
/// base, when it has one, and what its window runs, when that is not the shell
/// the configuration names.
const Launch = struct {
    config: ?[]const u8 = null,
    command: []const []const u8 = &.{},
};

/// Start a terminal without showing it: a terminal whose command is the daemon's
/// own work, started for a click that wants the work done rather than a window
/// to look at. The base configuration's hidden start is what keeps it unseen
/// until `showNamed` is asked for it.
pub fn startHidden(
    io: std.Io,
    arena: std.mem.Allocator,
    name: []const u8,
    command: []const []const u8,
) !void {
    if (!isTerminalName(name)) return error.NotConfigured;
    return start(io, arena, name, .{ .command = command });
}

/// Start a terminal: the QAT kitten, which is the only thing that can make the
/// window, with this terminal's configurations and the socket the next key press
/// reaches it on.
fn start(io: std.Io, arena: std.mem.Allocator, name: []const u8, launch: Launch) !void {
    // The kitten binary, not `kitty +kitten`: the quick access terminal is a Go
    // kitten, and only `kitten` dispatches to it - the `+kitten` route reaches
    // the Python modules, where this one is a stub that says to use the other.
    const kitten = try exec.path(arena, "kitten");

    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = try socketDirectoryPath(io, &directory_buffer);

    var listen_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const listen = std.fmt.bufPrint(
        &listen_buffer,
        "kitty_override=listen_on=unix:{s}/{s}",
        .{ directory, name },
    ) catch return error.PathTooLong;

    var arguments = std.ArrayList([]const u8).empty;
    try arguments.appendSlice(arena, &.{
        kitten,
        "quick_access_terminal",
        // One instance per terminal, named by the word a binding spells: it is
        // what keeps two terminals' windows, and their sockets, apart.
        "--instance-group",
        name,
        // The socket is named here rather than in a configuration, so that it is
        // this daemon's to find rather than the user's to keep in step. kitty
        // takes a kitty option through the terminal's configuration, which is
        // where these two go, and they are passed last so that they stand
        // whatever a terminal's own configuration says. Remote control is scoped
        // to the socket alone.
        "-o",
        listen,
        "-o",
        "kitty_override=allow_remote_control=socket-only",
    });

    // The base is passed first, so that the terminal's own file wins wherever the
    // two disagree. A machine without one is a terminal that stands on the
    // built-in defaults, which is not worth refusing a toggle over.
    var base_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (baseFile(&base_buffer)) |base| {
        if (isFile(io, base)) try arguments.appendSlice(arena, &.{ "-c", base });
    }

    if (launch.config) |config| try arguments.appendSlice(arena, &.{ "-c", config });
    try arguments.appendSlice(arena, launch.command);

    try exec.spawn(io, arena, arguments.items);
}

/// The socket directory, making it when it is not there, in `buffer`: kitty binds
/// into the directory and does not make it, and nothing else makes it either. A
/// directory that is already there is this daemon's own earlier terminal, or
/// another terminal's.
fn socketDirectoryPath(io: std.Io, buffer: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const directory = socketDirectory(buffer) orelse return error.PathTooLong;
    std.Io.Dir.createDirAbsolute(io, directory, socket_mode) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    return directory;
}

/// A file in the owner-only directory the terminals' sockets live in, made when
/// it is not there: the daemon's own scratch, named by the daemon rather than by
/// the user, and beside the sockets so it shares their permissions.
pub fn scratchPath(
    io: std.Io,
    buffer: *[std.fs.max_path_bytes]u8,
    name: []const u8,
    suffix: []const u8,
) ![]const u8 {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = try socketDirectoryPath(io, &directory_buffer);
    return std.fmt.bufPrint(buffer, "{s}/{s}{s}", .{ directory, name, suffix }) catch
        return error.PathTooLong;
}

/// The kitty configuration directory: `KITTY_CONFIG_DIRECTORY`, kitty's own
/// escape hatch, when it is set, and `~/.config/kitty` otherwise.
fn configDirectory(buffer: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    var environment: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.kx_env("KITTY_CONFIG_DIRECTORY", &environment, environment.len)) {
        const value = std.mem.sliceTo(&environment, 0);
        if (value.len > 0) return std.fmt.bufPrint(buffer, "{s}", .{value}) catch null;
    }
    if (platform.kx_env("HOME", &environment, environment.len)) {
        const home = std.mem.sliceTo(&environment, 0);
        if (home.len > 0) {
            return std.fmt.bufPrint(buffer, "{s}/.config/kitty", .{home}) catch null;
        }
    }
    return null;
}

/// The path of the shared base configuration, in `buffer`.
fn baseFile(buffer: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = configDirectory(&directory_buffer) orelse return null;
    return std.fmt.bufPrint(buffer, "{s}/" ++ base_file, .{directory}) catch null;
}

/// The directory the terminals' own configurations live in, in `buffer`.
fn terminalDirectory(buffer: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = configDirectory(&directory_buffer) orelse return null;
    return std.fmt.bufPrint(buffer, "{s}/" ++ terminal_directory, .{directory}) catch null;
}

/// The path of a terminal's own configuration, in `buffer`.
fn terminalFile(buffer: *[std.fs.max_path_bytes]u8, name: []const u8) ?[]const u8 {
    var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = terminalDirectory(&directory_buffer) orelse return null;
    return std.fmt.bufPrint(buffer, "{s}/{s}" ++ terminal_suffix, .{ directory, name }) catch null;
}

/// The directory the terminals' sockets are made in, in `buffer`.
fn socketDirectory(buffer: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}-{d}", .{ socket_root, platform.kx_uid() }) catch null;
}

/// The terminal a file in the terminals directory configures, or null when it is
/// not a terminal's configuration at all: a terminal's name is its file's name.
fn terminalName(entry: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, entry, terminal_suffix)) return null;

    const name = entry[0 .. entry.len - terminal_suffix.len];
    return if (isTerminalName(name)) name else null;
}

/// Whether a word can be a terminal's name: a file's name, and one a socket can
/// be made for. Both halves matter - a name with a separator in it names no file
/// in the terminals directory, and a socket is what the toggle is made of.
fn isTerminalName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |character| {
        // A control character would be read as the end of the configuration line
        // the socket is spelled into, and would break the line-based completion
        // protocol this name is offered through.
        if (character == '/' or character == '\\' or std.ascii.isControl(character)) return false;
    }
    return true;
}

/// Whether a path is a file. A directory that happens to be named like one is
/// not a configuration, and neither is a path this cannot look at.
fn isFile(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

fn lessThan(_: void, first: []const u8, second: []const u8) bool {
    return std.mem.lessThan(u8, first, second);
}

/// What kitty answered, under the names the answer uses on the wire.
const Reply = struct {
    ok: bool = false,
    @"error": ?[]const u8 = null,
};
