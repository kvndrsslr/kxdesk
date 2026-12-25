//! kxdesk - personal desktop daemon.
//!
//! One process serves the command channel `kxdesk <command> [arguments...]` over
//! one mach port. It owns the key bindings through the embedded skhd engine, the
//! shared state database, and the native window observer that places Telegram
//! windows on the main display. `help`, `completions`, `version`, `server-mode`,
//! `grabber`, and `shadow` are answered by the binary itself; the rest is
//! described once in `commands.zig`.

const std = @import("std");

const background = @import("background.zig");
const bootstrap = @import("bootstrap.zig");
const build_options = @import("build_options");
const cli = @import("cli.zig");
const commands = @import("commands.zig");
const context = @import("context.zig");
const control = @import("control.zig");
const exec = @import("exec.zig");
const grabber = @import("grabber.zig");
const hotkey = @import("hotkey.zig");
const log = @import("log.zig");
const omniwm = @import("omniwm.zig");
const platform = @import("platform.zig");
const server_mode = @import("server_mode.zig");
const shadow = @import("shadow.zig");
const state = @import("store.zig");

/// The serve loop is a C callback with no context pointer, so the daemon is
/// reached through this single live reference.
var active_daemon: ?*Daemon = null;

/// Everything the receive loop and the commands share.
const Daemon = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    omniwm_client: *omniwm.Client,
    /// Durable state, shared with the commands.
    store: *state.Store,
    started: std.Io.Timestamp,
    /// At most one Telegram placement task in flight.
    telegram: background.Slot = .{},

    /// One in-flight-task slot per registered command, so a command never runs
    /// twice at once and the receive loop never waits for a task to finish.
    slots: [commands.all.len]background.Slot = @splat(.{}),

    fn commandContext(self: *Daemon, arena: std.mem.Allocator) context.Context {
        return .{
            .arena = arena,
            .io = self.io,
            .omniwm = self.omniwm_client,
            .store = self.store,
            .started = self.started,
        };
    }

    /// Route a native observer event; only Telegram placement remains.
    fn handleEvent(self: *Daemon, block: [*:0]const u8) !void {
        const window_id = std.fmt.parseInt(u32, envValue(block, "window"), 10) catch return;
        if (window_id == 0) return;
        self.telegram.request(self.io, telegramToDisplay, .{ self.io, self.gpa, self.omniwm_client, window_id });
    }

    /// Run a request from a client and answer it. Owns `arena_state`, which holds
    /// the verb, the arguments and the copied reply-port reference.
    fn runCommand(
        self: *Daemon,
        arena_state: *std.heap.ArenaAllocator,
        verb: []const u8,
        args: []const []const u8,
        reply_port: u32,
    ) anyerror!void {
        defer {
            platform.kx_port_release(reply_port);
            arena_state.deinit();
            self.gpa.destroy(arena_state);
        }

        const index = commands.find(verb) orelse
            return control.postReply(reply_port, .{ .err = "unknown command" });

        // Checked against its own description first: this is the authority, since
        // any client can be older than the daemon.
        if (try cli.validate(arena_state.allocator(), self.io, commands.all[index], args)) |problem| {
            return control.postReply(reply_port, .{ .err = problem });
        }

        // A command the client answers has no daemon side; a client old enough to
        // ask anyway is told so rather than dereferenced.
        const run = commands.all[index].run orelse
            return control.postReply(reply_port, .{ .err = "this command runs in the client" });

        var command_context = self.commandContext(arena_state.allocator());
        if (run(&command_context, args)) |payload| {
            control.postReply(reply_port, .{ .ok = payload });
        } else |err| {
            log.warn("command {s} failed: {s}", .{ verb, @errorName(err) });
            control.postReply(reply_port, .{ .err = @errorName(err) });
        }
    }

    /// Hand a request to the worker pool. The block belongs to the mach message,
    /// which the receive loop destroys as soon as this returns, so the task gets
    /// its own copy of the block and of the reply port.
    fn startCommand(self: *Daemon, block: [*:0]const u8, reply_port: u32) void {
        const answer_port = platform.kx_port_copy(reply_port);

        const request = control.parse(block) orelse
            return reject(answer_port, "malformed request");
        const index = commands.find(request.verb) orelse
            return reject(answer_port, "unknown command");

        const arena_state = self.gpa.create(std.heap.ArenaAllocator) catch
            return reject(answer_port, "no memory for the request");
        arena_state.* = std.heap.ArenaAllocator.init(self.gpa);
        const arena = arena_state.allocator();

        const verb = arena.dupe(u8, request.verb) catch
            return self.abandon(arena_state, answer_port);
        const args = arena.alloc([]const u8, request.count) catch
            return self.abandon(arena_state, answer_port);
        for (request.args(), 0..) |argument, position| {
            args[position] = arena.dupe(u8, argument) catch
                return self.abandon(arena_state, answer_port);
        }

        self.slots[index].request(self.io, Daemon.runCommand, .{
            self, arena_state, verb, args, answer_port,
        });
    }

    /// Answer a request whose arguments could not be copied.
    fn abandon(self: *Daemon, arena_state: *std.heap.ArenaAllocator, answer_port: u32) void {
        arena_state.deinit();
        self.gpa.destroy(arena_state);
        reject(answer_port, "no memory for the request");
    }
};

/// Answer a request that cannot be run.
fn reject(answer_port: u32, message: []const u8) void {
    control.postReply(answer_port, .{ .err = message });
    platform.kx_port_release(answer_port);
}

fn onBlock(block: [*:0]const u8, reply_port: u32) callconv(.c) void {
    const daemon = active_daemon orelse return;

    if (control.isRequest(block)) return daemon.startCommand(block, reply_port);
    if (control.isEvent(block)) {
        daemon.handleEvent(control.eventPayload(block)) catch |err| {
            log.warn("event failed: {s}", .{@errorName(err)});
        };
        return;
    }
}

/// A native window observer reported a created Telegram window: find its
/// OmniWM handle, move it to the main display's visible workspace and focus it.
fn telegramToDisplay(
    io: std.Io,
    gpa: std.mem.Allocator,
    omniwm_client: *omniwm.Client,
    window_id: u32,
) background.Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1500), .awake) catch {};

    const windows = try omniwm_client.queryWindows(arena);
    var opaque_id: ?[]const u8 = null;
    for (windows) |window| {
        if (window.windowId == null or window.windowId.? != window_id) continue;
        opaque_id = window.id;
        break;
    }
    const id = opaque_id orelse return;
    const workspaces = try omniwm_client.queryWorkspaces(arena);
    var target_raw: ?[]const u8 = null;
    for (workspaces) |workspace| {
        if (workspace.isVisible orelse false) {
            const display = workspace.display orelse continue;
            if (display.isMain) {
                target_raw = workspace.rawName;
                break;
            }
        }
    }
    const raw_name = target_raw orelse return;
    try omniwm_client.windowMoveToWorkspace(arena, id, raw_name);
    omniwm_client.windowFocus(arena, id) catch {};
}

/// Read one key from a NUL-separated `key\0value\0...` block.
fn envValue(block: [*:0]const u8, key: []const u8) []const u8 {
    const base: [*]const u8 = @ptrCast(block);
    var caret: usize = 0;
    while (base[caret] != 0) {
        const field = std.mem.span(@as([*:0]const u8, @ptrCast(base + caret)));
        caret += field.len + 1;
        const value = std.mem.span(@as([*:0]const u8, @ptrCast(base + caret)));
        if (std.mem.eql(u8, field, key)) return value;
        if (value.len == 0) break;
        caret += value.len + 1;
    }
    return "";
}

/// The native window observers' sink, as the pipe's C handler. It runs on the main
/// run-loop thread, which also owns the hotkey engine's tap, so it posts and
/// returns: the placement task runs on the receive loop.
fn onWmEvent(kind: [*:0]const u8, window_id: u32, app_name: [*:0]const u8) callconv(.c) void {
    const name = std.mem.span(kind);
    if (!std.mem.eql(u8, name, "created")) return;
    if (!std.mem.eql(u8, std.mem.sliceTo(app_name, 0), "Telegram")) return;
    var id_buf: [10]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "{d}", .{window_id}) catch return;
    _ = control.postEvent(&.{ "window", id });
}

/// The serve loop's clock, as a C callback: reap exited helpers and say how long
/// the loop may block next.
fn onTimer() callconv(.c) u32 {
    const daemon = active_daemon orelse return 0;
    exec.reap(daemon.io);
    return 1000;
}

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const arena = init.arena.allocator();
    const io = init.io;

    // Before anything registers or looks a name up: `KXDESK_BOOTSTRAP` is the
    // pair a probe daemon and the client talking to it use, instead of the
    // installed service's.
    bootstrap.resolve();

    if (arguments.len < 2) {
        // No command at all: say what there is, on stderr, the way a usage error
        // does.
        emit(io, .stderr, try cli.overview(arena));
        std.process.exit(1);
    }

    // `--version` is the flag spelling of the `version` command, which the
    // registry describes like any other. Both are answered here rather than by
    // the daemon: this binary's version is the version of the daemon it starts,
    // and it is worth asking when nothing is answering - which is exactly when a
    // client command cannot be used.
    const mode = if (std.mem.eql(u8, arguments[1], "--version")) "version" else arguments[1];
    if (std.mem.eql(u8, mode, "daemon")) return runDaemon(init);
    if (std.mem.eql(u8, mode, "--help") or std.mem.eql(u8, mode, "-h")) {
        emit(io, .stdout, try cli.overview(arena));
        return;
    }
    if (std.mem.eql(u8, mode, "__complete")) return runCompletions(init, arguments[2..]);
    if (std.mem.eql(u8, mode, "__blackout")) return runBlackout(init, arguments[2..]);
    if (std.mem.eql(u8, mode, "__guide")) return runGuide(init, arguments[2..]);

    // `kxdesk <command> --help`: answered here so it works with no daemon
    // listening, and before the local commands below, which would refuse a
    // `--help` as the wrong kind of argument.
    for (arguments[2..]) |argument| {
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
            return describe(init, mode);
        }
    }

    // The commands this binary answers itself; see the module comment.
    if (std.mem.eql(u8, mode, "help") or
        std.mem.eql(u8, mode, "completions") or
        std.mem.eql(u8, mode, "version") or
        std.mem.eql(u8, mode, "server-mode") or
        std.mem.eql(u8, mode, "grabber") or
        std.mem.eql(u8, mode, "shadow"))
    {
        return runLocally(init, mode, arguments[2..]);
    }

    return runClient(init, mode, arguments[2..]);
}

/// The process `wm blackout` starts: draw the overlay on every display but the
/// focused window's, and return when it ends. The display id and the socket the
/// running overlay listens on are the two arguments the command hands over.
fn runBlackout(init: std.process.Init, args: []const []const u8) !void {
    if (args.len < 2) std.process.exit(1);
    const display_id = std.fmt.parseInt(u32, args[0], 10) catch std.process.exit(1);
    const arena = init.arena.allocator();
    const socket = try arena.dupeSentinel(u8, args[1], 0);
    if (!platform.kx_blackout_run(display_id, socket.ptr)) std.process.exit(1);
}

/// The process `guide` starts: the panel beside the privacy pane the missing grant is
/// given in.
///
/// Three modes, and the command that spawns this picks one by what is missing, never
/// by what it hopes: `drag <bundle>` for the Input Monitoring tile, `install <script>`
/// for the button that runs a root install in a terminal, and `accessibility` for the
/// grant the window observers need, which has no tile and no script - the panel is one
/// line and a Close.
fn runGuide(init: std.process.Init, args: []const []const u8) !void {
    if (args.len < 2) std.process.exit(1);
    const arena = init.arena.allocator();

    if (std.mem.eql(u8, args[0], "accessibility")) {
        const instruction = try arena.dupeSentinel(u8, commands.accessibility_instruction, 0);
        const pane = try arena.dupeSentinel(u8, commands.accessibility_pane, 0);
        _ = platform.kx_guide_run(null, instruction.ptr, pane.ptr, null, &guideDoneAccessibility);
        return;
    }

    const drag = std.mem.eql(u8, args[0], "drag");
    const bundle = try arena.dupeSentinel(u8, if (drag) args[1] else "", 0);
    const script = try arena.dupeSentinel(u8, if (drag) "" else args[1], 0);
    const instruction = try arena.dupeSentinel(
        u8,
        if (drag) grabber.drag_instruction else grabber.install_instruction,
        0,
    );
    const pane = try arena.dupeSentinel(u8, grabber.pane_url, 0);

    guide_io = init.io;
    _ = platform.kx_guide_run(
        if (drag) bundle.ptr else null,
        instruction.ptr,
        pane.ptr,
        if (drag) null else script.ptr,
        &guideDone,
    );
}

/// The guide's polling loop has no context of its own, and `state` needs an io.
var guide_io: ?std.Io = null;

/// Whether the panel has nothing left to ask for: the same "green" the daemon
/// waits for, not merely "approved" - a panel opened for an unapproved grabber
/// must not close on a grant a stale process reports, and one opened for a stale
/// grabber must not close on the grant the stale process already carries.
///
/// Its own arena each time: this runs for as long as the panel is open, and a
/// shared one would grow half a second at a time.
fn guideDone() callconv(.c) bool {
    const io = guide_io orelse return false;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    return switch (grabber.state(scratch.allocator(), io)) {
        .green => true,
        else => false,
    };
}

/// Whether the Accessibility grant the panel was shown for has landed. The helper is
/// the daemon's own binary, so this is the daemon's grant that is being read - the
/// identity that has to be in the list.
fn guideDoneAccessibility() callconv(.c) bool {
    return platform.kx_ax_trusted();
}

/// The commands this binary answers itself, each checked against its own
/// description so a wrong shell or an unknown name is refused like a daemon
/// command would be.
fn runLocally(init: std.process.Init, mode: []const u8, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const command = cli.find(mode) orelse return;

    if (try cli.validate(arena, init.io, command, args)) |problem| {
        emit(init.io, .stderr, problem);
        std.process.exit(1);
    }

    if (std.mem.eql(u8, mode, "help")) {
        if (args.len == 0) {
            emit(init.io, .stdout, try cli.overview(arena));
            return;
        }
        return describe(init, args[0]);
    }

    if (std.mem.eql(u8, mode, "version")) {
        emit(init.io, .stdout, build_options.version);
        return;
    }

    if (std.mem.eql(u8, mode, "grabber")) {
        const payload = grabber.grabber(arena, init.io, args) catch |err| return fail(init.io, err);
        if (payload.len > 0) emit(init.io, .stdout, payload);
        return;
    }

    if (std.mem.eql(u8, mode, "shadow")) {
        const payload = shadow.shadow(arena, init.io, args) catch |err| return fail(init.io, err);
        if (payload.len > 0) emit(init.io, .stdout, payload);
        return;
    }

    if (std.mem.eql(u8, mode, "server-mode")) {
        const payload = server_mode.serverMode(arena, init.io, args) catch |err| return fail(init.io, err);
        if (payload.len > 0) emit(init.io, .stdout, payload);
        return;
    }

    writeText(init.io, .stdout, cli.script(args[0]) orelse return);
}

/// Describe one command, or say there is no such command.
fn describe(init: std.process.Init, name: []const u8) !void {
    const command = cli.find(name) orelse {
        const message = try init.arena.allocator().print(
            "kxdesk: no such command: {s}",
            .{name},
        );
        emit(init.io, .stderr, message);
        std.process.exit(1);
    };
    emit(init.io, .stdout, try cli.describe(init.arena.allocator(), command));
}

/// The completion protocol the generated shell functions call: optionally
/// `--describe`, then the index of the word being completed, then the words after
/// the program name. Hidden, because `completions` is the interface.
///
/// `--describe` is what asks for the tab and the explanation; without it the
/// words alone come back, which is what a script older than the binary expects.
fn runCompletions(init: std.process.Init, args: []const []const u8) !void {
    var rest = args;
    var described = false;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "--describe")) {
        described = true;
        rest = rest[1..];
    }
    if (rest.len == 0) return;

    const cword = std.fmt.parseInt(usize, rest[0], 10) catch return;
    const text = try cli.complete(init.arena.allocator(), init.io, described, cword, rest[1..]);
    if (text.len > 0) writeText(init.io, .stdout, text);
}

/// The daemon: register the service, then serve until the process is killed.
fn runDaemon(init: std.process.Init) !void {
    const gpa = init.gpa;
    // A daemon started on another bootstrap base is a probe, and the machine it
    // runs on already has the installed daemon: the key bindings and the grabber
    // are that one's, and a probe that touched them would run every binding
    // twice. Probes serve their control channel and nothing else.
    const probe = bootstrap.overridden;

    const server_port = platform.kx_server_register(bootstrap.control);
    if (server_port == 0) return error.BootstrapRegistrationFailed;
    if (probe) log.warn(
        "probe daemon: {s}; the bindings and the grabber stay the installed daemon's",
        .{bootstrap.control},
    );

    var omniwm_client = try omniwm.Client.init(gpa, init.io);
    defer omniwm_client.deinit();

    // Durable state, never a reason to fail: a store that cannot be opened says so
    // once and answers `error.Unavailable`.
    var state_path: [std.fs.max_path_bytes]u8 = undefined;
    var store = state.Store.open(init.io, state.Store.defaultPath(&state_path));
    defer store.close();

    var daemon = Daemon{
        .gpa = gpa,
        .io = init.io,
        .omniwm_client = &omniwm_client,
        .store = &store,
        .started = std.Io.Timestamp.now(init.io, .awake),
    };
    active_daemon = &daemon;

    // The key bindings, set up last and in two parts, because the engine's tap has
    // to be on this thread while the receive loop needs one of its own: the engine
    // is parsed and its hooks installed here, the loop is handed to a thread, and
    // this thread then runs the engine's run loop. Losing the bindings costs them
    // and nothing else, so a failure is said once and the daemon keeps serving.
    const bindings = if (probe) false else blk: {
        hotkey.init(gpa, .{
            .io = init.io,
            .store = &store,
            .omniwm_client = &omniwm_client,
            .started = daemon.started,
        }) catch |err| {
            log.warn("hotkey engine not started: {s}", .{@errorName(err)});
            break :blk false;
        };
        break :blk true;
    };

    // A tap built before Input Monitoring was granted is created and then sees no
    // key events at all - no error, no log line of its own - so say which command
    // asks for the grant while the rest of the daemon is fine.
    if (bindings and platform.inputMonitoring() != .granted) {
        log.warn(
            "input monitoring {s}: key events may not reach the tap; run `kxdesk hotkey grant`",
            .{@tagName(platform.inputMonitoring())},
        );
    }

    // The receive loop never returns: the process ends when launchd or a signal
    // ends it. Every handler it runs is thread-agnostic - commands run on their
    // own workers - so a thread of its own costs nothing and leaves this one to
    // the engine.
    const server = std.Thread.spawn(.{}, receiveLoop, .{server_port}) catch |err| {
        log.warn("receive loop not started: {s}", .{@errorName(err)});
        return err;
    };

    // The grabber the bindings need, checked and driven to green off this thread:
    // the one below it becomes the engine's run loop and never comes back. A probe
    // never touches it - asking the installed daemon's grabber to restart is how a
    // probe would break the user's own tap-hold rules.
    if (!probe) {
        if (std.Thread.spawn(.{}, convergeGrabber, .{&daemon})) |thread| {
            thread.detach();
        } else |err| {
            log.warn("the grabber check not started: {s}", .{@errorName(err)});
        }
    }

    // The Accessibility grant the window observers need, asked for and waited on
    // off this thread, for the reason above. A probe asks for nothing: the grant
    // and the observers belong to the installed daemon.
    if (!probe) {
        if (std.Thread.spawn(.{}, convergeAxAccess, .{&daemon})) |thread| {
            thread.detach();
        } else |err| {
            log.warn("the accessibility check not started: {s}", .{@errorName(err)});
        }
    }

    // This thread ends up inside a run loop either way: the engine's while it runs,
    // and the one the window observers and the workspace's notifications are
    // serviced from afterwards - or instead, when the engine never started. Nothing
    // they report is delivered while this thread blocks anywhere else.
    if (bindings) {
        hotkey.serve() catch |err| {
            log.warn("hotkey engine stopped: {s}", .{@errorName(err)});
        };
        // The engine's run loop only ends with the engine, and its tap belongs to
        // this thread: a daemon whose bindings are gone cannot bring them back.
        // Exiting is what the engine's own failure path asks for - launchd starts
        // the process over, engine included.
        log.warn("bindings stopped with the engine; exiting so the service restarts", .{});
        std.process.exit(0);
    }
    platform.kx_run_loop_run();
    server.join();
}

/// Ask for the Accessibility grant the native window observers need, then start
/// them.
///
/// The observers are the daemon's own: without the grant they register nothing, so
/// the one thing this can do is ask, and wait for the answer. The system's prompt
/// is one click; the panel beside the Accessibility list is what says which row
/// it is. Once the
/// deadline passes nothing asks again: a daemon left alone is not a daemon that
/// keeps opening panes.
fn convergeAxAccess(daemon: *Daemon) void {
    const io = daemon.io;
    if (platform.kx_ax_request()) return startWmEvents();

    var scratch = std.heap.ArenaAllocator.init(daemon.gpa);
    defer scratch.deinit();

    var guided = false;
    var waited: u32 = 0;
    while (waited < converge_deadline_ms) {
        if (platform.kx_ax_trusted()) return startWmEvents();
        if (!guided) {
            guided = true;
            // The panel, never the command: a missing grabber must not put its own
            // install panel in front of this grant.
            var context_value = daemon.commandContext(scratch.allocator());
            _ = commands.guideAccessibility(&context_value, &.{}) catch |err| {
                log.warn("the accessibility guide could not be shown: {s}", .{@errorName(err)});
            };
        }
        waited += sleepMs(io, 2000);
    }
    log.warn("window events are off: the Accessibility grant is missing", .{});
}

/// Start the native window observer pipe.
fn startWmEvents() void {
    if (!platform.kx_wm_events_start(&onWmEvent)) {
        log.warn("native window events unavailable", .{});
    }
}

/// How long the loop keeps looking: long enough for a person to read a panel and
/// drag one row, short enough that a daemon left alone stops asking.
const converge_deadline_ms: u32 = 600_000;

/// Long enough for launchd to bring the grabber back after it exits for an
/// upgrade: its job carries a ten-second `ThrottleInterval`.
const restart_settle_ms: u32 = 12_000;

/// The grabber, driven to green on every start.
///
/// A daemon that owns the key bindings is the only thing placed to notice that the
/// half they need is missing, stale or unapproved: `brew upgrade` replaces the
/// grabber's file without restarting the process that holds the old image, a grant
/// is given by a drag nobody is told about, and neither shows up as an error
/// anywhere. So it probes and acts - asks a stale process to exit, so launchd
/// starts the binary on disk; shows the panel that installs a missing one; shows
/// the panel that carries the drag for an unapproved one - and stops as soon as
/// the grabber says it may seize.
///
/// A thread of its own, because the main thread becomes the engine's run loop and
/// this waits on a person rather than on a socket.
fn convergeGrabber(daemon: *Daemon) void {
    const io = daemon.io;
    var scratch = std.heap.ArenaAllocator.init(daemon.gpa);
    defer scratch.deinit();
    if (!hotkey.configWantsTapHold(io, scratch.allocator())) return;

    var waited: u32 = 0;
    var restarted = false;
    var guided = false;
    while (waited < converge_deadline_ms) {
        // A probe of its own each time: this loop can run for ten minutes, and the
        // reply it parses is dead the moment the answer is read.
        var call = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer call.deinit();

        switch (grabber.state(call.allocator(), io)) {
            // Green: the engine's own reconnect asks the grabber to seize after
            // the fact, within two seconds of it coming back, and a reload here
            // would only reset the hotkey engine's mode.
            .green => return,
            // Older than the binary on disk. Nothing but the job itself can
            // replace it, so ask it to exit and give launchd its throttle
            // interval to bring the file up.
            .stale => {
                if (!restarted) {
                    restarted = grabber.restart();
                    if (!restarted and !guided) {
                        guided = true;
                        showGuide(daemon, scratch.allocator());
                    }
                    waited += sleepMs(io, restart_settle_ms);
                    continue;
                }
                if (!guided) {
                    guided = true;
                    showGuide(daemon, scratch.allocator());
                }
                waited += sleepMs(io, 2000);
                continue;
            },
            // Answering, and TCC has not let it seize: the drag is the only fix.
            .unapproved => {
                if (!guided) {
                    guided = true;
                    showGuide(daemon, scratch.allocator());
                }
                waited += sleepMs(io, 2000);
                continue;
            },
            // Not installed, or launchd has it down. Both are install's work.
            .absent => {
                if (!guided) {
                    guided = true;
                    showGuide(daemon, scratch.allocator());
                }
                waited += sleepMs(io, 3000);
                continue;
            },
        }
    }
}

/// The panel, asked for the way a client asks: the same command, the same choice
/// between the drag and the install.
fn showGuide(daemon: *Daemon, arena: std.mem.Allocator) void {
    var context_value = daemon.commandContext(arena);
    _ = commands.guide(&context_value, &.{}) catch |err| {
        log.warn("the grabber guide could not be shown: {s}", .{@errorName(err)});
    };
}

/// Sleep, and answer how long was waited: the loop's own clock, so that a probe
/// failing instantly cannot turn it into a spin.
fn sleepMs(io: std.Io, milliseconds: u32) u32 {
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(milliseconds), .awake) catch {};
    return milliseconds;
}

/// The receive loop, on the thread the engine does not own.
fn receiveLoop(port: u32) void {
    platform.kx_server_serve(port, onBlock, onTimer);
}

/// Every other mode: ask the daemon to run one of its commands. The request is
/// checked against the command's own description first, so a misspelled verb is
/// answered without a daemon being started.
fn runClient(init: std.process.Init, verb: []const u8, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const command = cli.find(verb) orelse {
        const message = try arena.print(
            "kxdesk: no such command: {s}\n`kxdesk --help` lists them.",
            .{verb},
        );
        emit(init.io, .stderr, message);
        std.process.exit(1);
    };
    if (try cli.validate(arena, init.io, command, args)) |problem| {
        emit(init.io, .stderr, problem);
        std.process.exit(1);
    }

    var response: [8 * 1024]u8 = undefined;
    const reply = control.submit(init.gpa, init.io, verb, args, &response) catch |err| {
        return fail(init.io, err);
    };

    switch (control.decode(reply) orelse return fail(init.io, error.MalformedReply)) {
        .ok => |payload| if (payload.len > 0) emit(init.io, .stdout, payload),
        .err => |message| {
            emit(init.io, .stderr, message);
            std.process.exit(1);
        },
    }
}

const Stream = enum { stdout, stderr };

/// Write text, tolerating a closed pipe: a key binding's terminal is long gone by
/// the time the daemon answers.
fn writeText(io: std.Io, stream: Stream, text: []const u8) void {
    const file = switch (stream) {
        .stdout => std.Io.File.stdout(),
        .stderr => std.Io.File.stderr(),
    };
    file.writeStreamingAll(io, text) catch {};
}

/// Write one line.
fn emit(io: std.Io, stream: Stream, text: []const u8) void {
    writeText(io, stream, text);
    writeText(io, stream, "\n");
}

fn fail(io: std.Io, err: anyerror) noreturn {
    emit(io, .stderr, switch (err) {
        // Either nothing is listening, or the daemon that was listening while
        // the request was sent went away without answering it. Both are fixed
        // the same way, and a client cannot tell them apart from a distance.
        error.DaemonUnavailable => "kxdesk: no daemon answered - brew services start kxdesk",
        error.MalformedReply => "kxdesk: daemon sent a malformed reply",
        // The store switch that takes server mode off a machine wholesale; see
        // `server_mode.disabled`. Naming the key is the whole answer, since the
        // person running this is the one who set it.
        error.ServerModeDisabled => "kxdesk: server mode is disabled on this machine (state: server-mode.disabled)",
        // The mode is the session's: 1Password answers the logged-in user, and
        // `op` refuses a config directory owned by another one.
        error.ServerModeNeedsUser => "kxdesk: server mode runs as you - run it without sudo",
        error.ShadowHelperMissing => "kxdesk: kxdesk-shadow-helper is not installed beside this binary (run `zig build` or reinstall kxdesk)",
        error.ShadowUnavailable => "kxdesk: shadow helper did not answer - see " ++ shadow.log_path,
        else => @errorName(err),
    });
    std.process.exit(1);
}
