//! kxdesk - shadow helper and server mode.
//!
//! Only local CLI commands remain: `shadow` manages the root shadow helper,
//! `server-mode` drives the remote coding server workflow, and `state` reads or
//! writes the small SQLite store those features share. The keyboard engine,
//! window-manager verbs and daemon have been removed.

const std = @import("std");

const build_options = @import("build_options");
const cli = @import("cli.zig");
const commands = @import("commands.zig");
const context = @import("context.zig");
const server_mode = @import("server_mode.zig");
const shadow = @import("shadow.zig");
const state = @import("store.zig");

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const arena = init.arena.allocator();
    const io = init.io;

    if (arguments.len < 2) {
        emit(io, .stderr, try cli.overview(arena));
        std.process.exit(1);
    }

    const mode = if (std.mem.eql(u8, arguments[1], "--version")) "version" else arguments[1];
    if (std.mem.eql(u8, mode, "--help") or std.mem.eql(u8, mode, "-h")) {
        emit(io, .stdout, try cli.overview(arena));
        return;
    }
    if (std.mem.eql(u8, mode, "__complete")) return runCompletions(init, arguments[2..]);

    // `kxdesk <command> --help` works without anything else running.
    for (arguments[2..]) |argument| {
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
            return describe(init, mode);
        }
    }

    if (std.mem.eql(u8, mode, "help") or
        std.mem.eql(u8, mode, "completions") or
        std.mem.eql(u8, mode, "version") or
        std.mem.eql(u8, mode, "shadow") or
        std.mem.eql(u8, mode, "server-mode") or
        std.mem.eql(u8, mode, "state"))
    {
        return runLocally(init, mode, arguments[2..]);
    }

    const message = try arena.print(
        "kxdesk: no such command: {s}\n`kxdesk --help` lists them.",
        .{mode},
    );
    emit(io, .stderr, message);
    std.process.exit(1);
}

/// The commands this binary answers itself, each checked against its own
/// description so a wrong shell or an unknown name is refused the same way.
fn runLocally(init: std.process.Init, mode: []const u8, args: []const []const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const command = cli.find(mode) orelse return;

    if (try cli.validate(arena, io, command, args)) |problem| {
        emit(io, .stderr, problem);
        std.process.exit(1);
    }

    if (std.mem.eql(u8, mode, "help")) {
        if (args.len == 0) {
            emit(io, .stdout, try cli.overview(arena));
            return;
        }
        return describe(init, args[0]);
    }

    if (std.mem.eql(u8, mode, "version")) {
        emit(io, .stdout, build_options.version);
        return;
    }

    if (std.mem.eql(u8, mode, "shadow")) {
        const payload = shadow.shadow(arena, io, args) catch |err| return fail(io, err);
        if (payload.len > 0) emit(io, .stdout, payload);
        return;
    }

    if (std.mem.eql(u8, mode, "server-mode")) {
        const payload = server_mode.serverMode(arena, io, args) catch |err| return fail(io, err);
        if (payload.len > 0) emit(io, .stdout, payload);
        return;
    }

    if (std.mem.eql(u8, mode, "state")) {
        var state_path: [std.fs.max_path_bytes]u8 = undefined;
        var store = state.Store.open(io, state.Store.defaultPath(&state_path));
        defer store.close();
        var command_context = context.Context{
            .arena = arena,
            .io = io,
            .store = &store,
        };
        const payload = commands.stateCommand(&command_context, args) catch |err| return fail(io, err);
        if (payload.len > 0) emit(io, .stdout, payload);
        return;
    }

    writeText(io, .stdout, cli.script(args[0]) orelse return);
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

/// The completion protocol the generated shell functions call.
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

const Stream = enum { stdout, stderr };

/// Write text, tolerating a closed pipe.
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
        error.ServerModeDisabled => "kxdesk: server mode is disabled on this machine (state: server-mode.disabled or root kill switch)",
        error.ServerModeNeedsUser => "kxdesk: server mode runs as you - run it without sudo",
        error.HomeUnset => "kxdesk: HOME is not set; server mode will not fall back to /tmp",
        error.NoSshKeys => "kxdesk: no 1Password SSH Key items tagged server-mode were found",
        error.OnePasswordUnavailable => "kxdesk: 1Password could not hand over the selected keys",
        error.InvalidOnePasswordResponse => "kxdesk: 1Password returned an unexpected item listing",
        error.AgentSocketOccupied => "kxdesk: an unknown live process occupies the server-mode agent socket; refusing to kill it",
        error.ServerModeUnsafePath => "kxdesk: server mode refused an unsafe path (symlink, wrong owner or wrong file type)",
        error.SshWiringUnverified => "kxdesk: ssh does not see the server-mode agent; configuration was rolled back",
        error.GitConfigFailed => "kxdesk: git configuration could not be updated or restored",
        error.ServerModeRecoveryIncomplete => "kxdesk: server mode cleanup incomplete; backups and error state kept - run `kxdesk server-mode status` and retry `kxdesk server-mode recover`",
        error.ShadowHelperMissing => "kxdesk: kxdesk-shadow-helper is not installed beside this binary (run `zig build` or reinstall kxdesk)",
        error.ShadowUnavailable => "kxdesk: shadow helper did not answer - see " ++ shadow.log_path,
        else => @errorName(err),
    });
    std.process.exit(1);
}
