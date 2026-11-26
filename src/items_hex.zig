//! The Hex item's label: the language of the transcription model Hex has
//! selected, read from the running Hex over its owner-only local API.
//!
//! `hex status --json` answers in a few milliseconds and never starts Hex, so the
//! item's own clock drives this like the Tern mark's. Hex exits 3 when it is not
//! running; the mark dims and the label clears rather than keeping a language
//! that may no longer be selected.

const std = @import("std");

const exec = @import("exec.zig");
const log = @import("log.zig");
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

pub fn refresh(io: std.Io, gpa: std.mem.Allocator) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const language = try read(arena_state.allocator(), gpa, io);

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

/// The selected language, or `null` when Hex did not answer or named no model.
fn read(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io) !?[]const u8 {
    const cli = try binary(io, arena) orelse return null;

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
