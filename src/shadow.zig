//! Window-shadow removal without yabai's scripting addition.
//!
//! The root helper (`kxdesk-shadow-helper`) injects a small arm64e stub into
//! Dock over debugserver/RSP and a Mach task port; the stub owns a unix socket and
//! sweeps layer-0 windows with the WindowServer no-shadow tag. This module is the
//! local CLI: install/uninstall the LaunchDaemon, toggle the stub's mode, and
//! report what it is doing. It never asks the kxdesk daemon for help.

const std = @import("std");

const platform = @import("platform.zig");

pub const label = "org.kdressler.kxdesk.shadow";
const plist_path = "/Library/LaunchDaemons/" ++ label ++ ".plist";
const stable_program = "/opt/homebrew/opt/kxdesk/bin/kxdesk-shadow-helper";
pub const log_path = "/opt/homebrew/var/log/kxdesk-shadow.log";
pub const protocol = "kxdesk-shadow/1";

const directory_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o700));

pub const Mode = enum {
    on,
    off,

    pub fn text(self: Mode) []const u8 {
        return @tagName(self);
    }
};

pub const Status = struct {
    mode: Mode,
    tagged: u32,
    windows: u32,
};

/// `kxdesk shadow ...`: `install`, `uninstall`, `status`, `on`, `off`.
pub fn shadow(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) ![]const u8 {
    const verb = if (args.len > 0) args[0] else "status";
    if (std.mem.eql(u8, verb, "install")) return install(arena, io);
    if (std.mem.eql(u8, verb, "uninstall")) return uninstall(arena, io);
    if (std.mem.eql(u8, verb, "status")) return status(arena, io);
    if (std.mem.eql(u8, verb, "on")) return setMode(arena, io, .on);
    if (std.mem.eql(u8, verb, "off")) return setMode(arena, io, .off);
    return error.UnknownArgument;
}

fn install(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (std.c.geteuid() != 0) return elevate(arena, io, "install");

    const program = try helperProgram(arena, io);
    std.debug.print("installing shadow helper {s}\n", .{label});

    var file = try std.Io.Dir.createFileAbsolute(io, plist_path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, try daemonPlist(arena, program));

    quiet(io, &.{ "/bin/launchctl", "bootout", "system/" ++ label });
    try run(io, &.{ "/bin/launchctl", "bootstrap", "system", plist_path });
    quiet(io, &.{ "/bin/launchctl", "kickstart", "-k", "system/" ++ label });

    const uid = targetUid();
    for (0..50) |_| {
        if (ping(arena, uid)) {
            return "installed: shadow helper is running and will remove shadows from standard windows";
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    }
    return error.ShadowUnavailable;
}

fn uninstall(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (std.c.geteuid() != 0) return elevate(arena, io, "uninstall");

    quiet(io, &.{ "/bin/launchctl", "bootout", "system/" ++ label });
    _ = exchange(arena, targetUid(), "QUIT\n") catch {};
    std.Io.Dir.deleteFileAbsolute(io, plist_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    return "removed the shadow helper; window shadows restored";
}

fn status(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const uid = targetUid();
    const reply = exchange(arena, uid, "STATUS\n") catch {
        if (exists(io, plist_path)) {
            return arena.print("shadow: installed, helper not answering  log: {s}", .{log_path});
        }
        return "shadow: not installed - run `sudo kxdesk shadow install`";
    };

    const current = parseStatus(reply) orelse return arena.print(
        "shadow: unexpected reply from helper: {s}  log: {s}",
        .{ std.mem.trim(u8, reply, " \t\r\n"), log_path },
    );
    const daemon = if (try launchdKnows(io)) "running" else "not loaded";
    return arena.print(
        "shadow: installed; helper {s}; mode {s} ({s}); tagged {d}/{d} windows; log: {s}",
        .{
            daemon,
            current.mode.text(),
            if (current.mode == .off) "shadows removed" else "normal shadows",
            current.tagged,
            current.windows,
            log_path,
        },
    );
}

fn setMode(arena: std.mem.Allocator, io: std.Io, mode: Mode) ![]const u8 {
    try writePreference(arena, io, mode);

    const request = switch (mode) {
        .off => "MODE off\n",
        .on => "MODE on\n",
    };
    const reply = exchange(arena, targetUid(), request) catch {
        return arena.print(
            "shadow: mode {s} saved; helper not answering - run `sudo kxdesk shadow install`",
            .{mode.text()},
        );
    };
    if (!std.mem.startsWith(u8, reply, "OK")) return error.MalformedReply;
    return arena.print(
        "shadow: {s} ({s})",
        .{ mode.text(), if (mode == .off) "shadows removed" else "normal shadows" },
    );
}

/// Parse the stub's one-line `STATUS` reply. Kept pure for the test suite.
pub fn parseStatus(reply: []const u8) ?Status {
    var tokens = std.mem.tokenizeAny(u8, reply, " \t\r\n");
    const first = tokens.next() orelse return null;
    if (!std.mem.eql(u8, first, "OK")) return null;

    var mode: ?Mode = null;
    var tagged: ?u32 = null;
    var windows: ?u32 = null;
    while (tokens.next()) |token| {
        if (std.mem.startsWith(u8, token, "mode=")) {
            mode = parseMode(token["mode=".len..]);
        } else if (std.mem.startsWith(u8, token, "tagged=")) {
            tagged = std.fmt.parseInt(u32, token["tagged=".len..], 10) catch null;
        } else if (std.mem.startsWith(u8, token, "windows=")) {
            windows = std.fmt.parseInt(u32, token["windows=".len..], 10) catch null;
        }
    }
    return .{
        .mode = mode orelse return null,
        .tagged = tagged orelse return null,
        .windows = windows orelse return null,
    };
}

fn parseMode(word: []const u8) ?Mode {
    if (std.mem.eql(u8, word, "on")) return .on;
    if (std.mem.eql(u8, word, "off")) return .off;
    return null;
}

fn ping(arena: std.mem.Allocator, uid: u32) bool {
    const reply = exchange(arena, uid, "PING\n") catch return false;
    return std.mem.eql(u8, std.mem.trim(u8, reply, " \t\r\n"), "OK " ++ protocol);
}

fn exchange(arena: std.mem.Allocator, uid: u32, request: []const u8) ![]const u8 {
    const path = try socketPath(arena, uid);
    var reply_buffer: [512]u8 = undefined;
    const received = platform.kx_socket_message(
        path.ptr,
        request.ptr,
        request.len,
        &reply_buffer,
        reply_buffer.len,
    );
    if (received <= 0) return error.ShadowUnavailable;
    return arena.dupe(u8, reply_buffer[0..@intCast(received)]);
}

fn socketPath(arena: std.mem.Allocator, uid: u32) ![:0]u8 {
    var buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, "/var/run/kxdesk-shadow/{d}/control.sock", .{uid});
    const out = try arena.allocSentinel(u8, path.len, 0);
    @memcpy(out, path);
    return out;
}

fn targetUid() u32 {
    if (std.c.geteuid() == 0) {
        var raw: [64]u8 = undefined;
        if (platform.kx_env("SUDO_UID", &raw, raw.len)) {
            const text = std.mem.sliceTo(&raw, 0);
            if (std.fmt.parseInt(u32, text, 10)) |uid| return uid else |_| {}
        }
        const console_uid = platform.kx_console_uid();
        if (console_uid != 0) return console_uid;
    }
    return platform.kx_uid();
}

fn helperProgram(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (exists(io, stable_program)) return stable_program;

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &path_buffer) catch return error.ShadowHelperMissing;
    const directory = std.fs.path.dirname(path_buffer[0..length]) orelse return error.ShadowHelperMissing;
    const sibling = try arena.print("{s}/kxdesk-shadow-helper", .{directory});
    if (exists(io, sibling)) return sibling;
    return error.ShadowHelperMissing;
}

fn preferencePath(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    _ = io;
    var raw: [std.fs.max_path_bytes]u8 = undefined;
    const home = if (platform.kx_env("HOME", &raw, raw.len))
        std.mem.sliceTo(&raw, 0)
    else
        "/tmp";
    return arena.print("{s}/Library/Application Support/kxdesk/shadow-mode", .{home});
}

fn writePreference(arena: std.mem.Allocator, io: std.Io, mode: Mode) !void {
    const path = try preferencePath(arena, io);
    if (std.fs.path.dirname(path)) |directory| {
        std.Io.Dir.createDirAbsolute(io, directory, directory_mode) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        std.Io.Dir.cwd().setFilePermissions(io, directory, directory_mode, .{}) catch {};
    }

    var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, if (mode == .on) "on\n" else "off\n");
    std.Io.Dir.cwd().setFilePermissions(io, path, @fromBackingInt(@intCast(0o600)), .{}) catch {};
}

fn elevate(arena: std.mem.Allocator, io: std.Io, verb: []const u8) ![]const u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try std.process.executablePath(io, &path_buffer);
    const self = path_buffer[0..length];
    _ = arena;
    try run(io, &.{ "/usr/bin/sudo", self, "shadow", verb });
    return "";
}

fn daemonPlist(arena: std.mem.Allocator, executable: []const u8) ![]const u8 {
    return arena.print(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>Label</key>
        \\    <string>{s}</string>
        \\    <key>ProgramArguments</key>
        \\    <array>
        \\        <string>{s}</string>
        \\    </array>
        \\    <key>RunAtLoad</key>
        \\    <true/>
        \\    <key>KeepAlive</key>
        \\    <true/>
        \\    <key>ThrottleInterval</key>
        \\    <integer>10</integer>
        \\    <key>StandardOutPath</key>
        \\    <string>{s}</string>
        \\    <key>StandardErrorPath</key>
        \\    <string>{s}</string>
        \\</dict>
        \\</plist>
        \\
    , .{ label, executable, log_path, log_path });
}

fn launchdKnows(io: std.Io) !bool {
    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/launchctl", "print", "system/" ++ label },
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    return (try child.wait(io)).success();
}

fn run(io: std.Io, argv: []const []const u8) !void {
    var child = try std.process.spawn(io, .{ .argv = argv });
    if (!(try child.wait(io)).success()) return error.CommandFailed;
}

fn quiet(io: std.Io, argv: []const []const u8) void {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}
