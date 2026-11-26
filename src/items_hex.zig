//! The Hex item's label: the language of the transcription model Hex has
//! selected, read from the running Hex over its owner-only local API.
//!
//! `hex status --json` answers in a few milliseconds and never starts Hex. Every
//! model or language switch rewrites Hex's settings file, so a watcher on that
//! file posts the same event the item's own clock posts, and the label follows
//! without waiting out the poll; the clock stays as the fallback for a watcher
//! that could not start.
//!
//! A machine without Hex has no settings file: `available` is false, `bar.zig`
//! declares no item, and no watcher or refresh is started for it. A settings file
//! that disappears later turns the item off once rather than being searched for
//! every tick.

const std = @import("std");

const control = @import("control.zig");
const exec = @import("exec.zig");
const log = @import("log.zig");
const platform = @import("platform.zig");
const Props = @import("props.zig").Props;
const sb = @import("sb.zig");
const style = @import("style.zig");
const theme = @import("theme.zig");

/// The item this refresh owns. `bar.zig` declares it and `dispatch.zig` routes
/// its events by this name; neither imports this file.
pub const item = "hex";

/// Hex's CLI inside its bundle. The app puts no `hex` on `PATH`, and the daemon
/// runs under launchd, whose `PATH` has no home directory in it anyway.
const cli_path = "/Applications/Hex.app/Contents/MacOS/hex";

/// Set when Hex is unusable here: no settings file, or no CLI. The item is
/// turned off once, and every later refresh - the clock's or the watcher's -
/// returns before running anything.
var off = std.atomic.Value(bool).init(false);

/// The part of `hex status --json` this reads: the selected model's language.
const Status = struct {
    model: ?Model = null,
};

const Model = struct {
    language: ?[]const u8 = null,
};

/// Reported once per distinct message: this runs every few seconds, so a Hex
/// that keeps answering the same surprise would otherwise fill the log.
var reported: log.Once = .{};

/// Whether this machine has Hex to show: a settings file and a CLI. Checked when
/// the bar is configured, so a machine without Hex declares no item at all.
pub fn available(io: std.Io) bool {
    if (off.load(.monotonic)) return false;

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const settings = settingsPath(&path_buffer) orelse return false;
    if (std.Io.Dir.accessAbsolute(io, settings, .{})) |_| {} else |_| return false;

    if (std.Io.Dir.accessAbsolute(io, cli_path, .{})) |_| return true else |_| {}
    var cli_buffer: [std.fs.max_path_bytes]u8 = undefined;
    return platform.kx_which("hex", &cli_buffer, cli_buffer.len);
}

/// Watch Hex's settings file for writes and renames. Called once at daemon
/// start; a machine without the file starts nothing and looks for nothing later.
pub fn watch(io: std.Io) void {
    if (!available(io)) return;

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const settings = settingsPath(&path_buffer) orelse return;
    if (!platform.kx_watch_file(settings.ptr, onSettingsChanged)) {
        log.warn("hex: its settings cannot be watched; the language falls back to the item's clock", .{});
    }
}

pub fn refresh(io: std.Io, gpa: std.mem.Allocator) anyerror!void {
    if (off.load(.monotonic)) return;

    var settings_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const settings = settingsPath(&settings_buffer) orelse
        return disable(gpa, "there is no home directory to find its settings in");
    if (std.Io.Dir.accessAbsolute(io, settings, .{})) |_| {} else |_| {
        return disable(gpa, "its settings file is gone");
    }

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cli = try binary(io, arena) orelse return disable(gpa, "its CLI is not installed");
    const language = try read(arena, gpa, io, cli);

    var client = sb.Client.init(gpa, sb.sketchybar_service);
    defer client.deinit();
    try client.connect();

    var props: Props = .{};
    try props.write(.{
        // Dim until Hex answers, like the Tern mark: an icon that is bright and
        // says nothing is worse than one that admits it is stale.
        .icon = .{ .color = try props.argb(if (language != null) theme.icon_color else style.dim) },
        .label = .{ .value = language orelse "" },
    });

    try client.set(item, props.slice());
    try client.commit();
}

/// Turn the item off for the rest of the process. Best effort: losing the bar
/// write costs the hidden item and nothing else, and `off` has already stopped
/// the retries either way.
fn disable(gpa: std.mem.Allocator, reason: []const u8) void {
    if (off.swap(true, .monotonic)) return;
    log.warn("hex: {s}; turning the item off", .{reason});

    var client = sb.Client.init(gpa, sb.sketchybar_service);
    defer client.deinit();
    client.connect() catch return;

    var props: Props = .{};
    props.write(.{ .drawing = false }) catch return;
    client.set(item, props.slice()) catch return;
    client.commit() catch return;
}

/// The settings file's path, built in the caller's buffer, or `null` without a
/// home directory.
fn settingsPath(buffer: []u8) ?[:0]const u8 {
    var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (!platform.kx_env("HOME", &home_buffer, home_buffer.len)) return null;
    const home = std.mem.sliceTo(&home_buffer, 0);
    return std.mem.printSentinel(
        buffer,
        "{s}/Library/Application Support/hex/settings.json",
        .{home},
        0,
    ) catch null;
}

/// The selected language, or `null` when Hex did not answer or named no model.
fn read(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, cli: [:0]const u8) !?[]const u8 {
    const status = try std.process.run(gpa, io, .{ .argv = &.{ cli, "status", "--json" } });
    defer gpa.free(status.stdout);
    defer gpa.free(status.stderr);

    switch (status.term) {
        // The CLI's own spelling of "Hex isn't running": not an error worth a log
        // line, and no language to show.
        .exited => |code| if (code == 3) return null,
        else => {},
    }
    if (!succeeded(status.term)) {
        report(status.stderr);
        return null;
    }

    return languageOf(arena, status.stdout) orelse {
        report(status.stdout);
        return null;
    };
}

/// The Hex CLI to run: a `hex` on `PATH` when there is one, otherwise the copy in
/// the application bundle.
fn binary(io: std.Io, arena: std.mem.Allocator) !?[:0]const u8 {
    if (exec.path(arena, "hex")) |path| return path else |err| switch (err) {
        error.NotInstalled => {},
        else => return err,
    }
    if (std.Io.Dir.accessAbsolute(io, cli_path, .{})) |_| return cli_path else |_| {}
    return null;
}

/// The language from one `hex status --json` body, or `null` when the answer does
/// not name one. Public because the test hands it a body, which is the only way
/// to see the mapping without a running Hex.
pub fn languageOf(arena: std.mem.Allocator, body: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(Status, arena, body, .{
        .ignore_unknown_fields = true,
        // The body is the CLI's stdout buffer, freed when `read` returns; the
        // label outlives it, so the strings are copied into the arena.
        .allocate = .alloc_always,
    }) catch return null;

    const model = parsed.model orelse return null;
    return model.language orelse return null;
}

/// Whether the run exited with a success status.
fn succeeded(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |status| status == 0,
        else => false,
    };
}

/// Report an answer this cannot use, once per distinct message.
fn report(message: []const u8) void {
    const trimmed = std.mem.trim(u8, message, " \t\r\n");
    if (trimmed.len > 0 and reported.changed(trimmed)) {
        log.warn("hex: {s}", .{trimmed});
    }
}

/// The settings watcher's callback: a write or rename means the language may have
/// moved. It only posts the event - the read runs off the receive loop, and the
/// item's slot serializes a burst of writes into one refresh after another.
fn onSettingsChanged() callconv(.c) void {
    _ = control.postEvent(&.{ "item", item });
}
