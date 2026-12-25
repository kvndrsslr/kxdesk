//! Unit tests for the platform-free logic that remains: the store and the
//! `KXDESK_STATE` seam, CLI validation, server mode, and shadow status parsing.

const std = @import("std");

const cli = @import("cli.zig");
const log = @import("log.zig");
const server_mode = @import("server_mode.zig");
const shadow = @import("shadow.zig");
const store = @import("store.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

test "store get/set roundtrip" {
    const io = std.testing.io;
    const path = "/tmp/kxdesk-tests-store.db";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        std.Io.Dir.deleteFileAbsolute(io, path ++ "-wal") catch {};
        std.Io.Dir.deleteFileAbsolute(io, path ++ "-shm") catch {};
    }

    var db = store.Store.open(io, path);
    defer db.close();
    try std.testing.expect(db.enabled());

    try db.setText(io, "greeting", "hello");
    var out: [64]u8 = undefined;
    const got = try db.getText(io, "greeting", &out);
    try std.testing.expect(got != null);
    try std.testing.expectEqualStrings("hello", got.?);
}

test "server mode is off when the store says so, and only an explicit false says otherwise" {
    const io = std.testing.io;
    const path = "/tmp/kxdesk-tests-server-mode.db";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        std.Io.Dir.deleteFileAbsolute(io, path ++ "-wal") catch {};
        std.Io.Dir.deleteFileAbsolute(io, path ++ "-shm") catch {};
    }

    var db = store.Store.open(io, path);
    defer db.close();

    try std.testing.expect(!server_mode.disabled(io, &db));

    for ([_][]const u8{ "1", "true", "yes", "off?", "disable", " server " }) |value| {
        try db.setText(io, server_mode.disabled_key, value);
        try std.testing.expect(server_mode.disabled(io, &db));
    }

    for ([_][]const u8{ "0", "false", "FALSE", "no", "OFF", " " }) |value| {
        try db.setText(io, server_mode.disabled_key, value);
        try std.testing.expect(!server_mode.disabled(io, &db));
    }

    try db.setText(io, server_mode.disabled_key, "1");
    try db.unset(io, server_mode.disabled_key);
    try std.testing.expect(!server_mode.disabled(io, &db));
}

test "disabled fails closed when the state database exists but is unreadable" {
    const io = std.testing.io;
    const path = "/tmp/kxdesk-tests-corrupt.db";
    const bytes = "this is not a sqlite database\n";
    {
        var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
    }
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var corrupt = store.Store.openForReading(path);
    defer corrupt.close();
    try std.testing.expect(server_mode.disabled(io, &corrupt));

    // Absent database is the ordinary not-configured state.
    const absent_path = "/tmp/kxdesk-tests-absent-server-mode.db";
    std.Io.Dir.deleteFileAbsolute(io, absent_path) catch {};
    var absent = store.Store.openForReading(absent_path);
    defer absent.close();
    try std.testing.expect(!server_mode.disabled(io, &absent));

    // The root kill switch only disables when root-owned, regular and not
    // group/world writable.
    try std.testing.expect(server_mode.killSwitchDisables(0o100644, 0));
    try std.testing.expect(!server_mode.killSwitchDisables(0o100644, 501));
    try std.testing.expect(!server_mode.killSwitchDisables(0o100664, 0));
    try std.testing.expect(!server_mode.killSwitchDisables(0o100666, 0));
    try std.testing.expect(!server_mode.killSwitchDisables(0o040755, 0));
}

test "KXDESK_STATE seam" {
    const seam = "/tmp/kxdesk-tests-seam.db";
    try std.testing.expectEqual(@as(c_int, 0), setenv("KXDESK_STATE", seam, 1));
    defer _ = setenv("KXDESK_STATE", "", 1);

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(seam, store.Store.defaultPath(&buffer));
}

test "cli.validate rejects malformed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const command = cli.find("state") orelse return error.TestUnexpectedResult;
    const unknown = try cli.validate(arena.allocator(), std.testing.io, command, &.{"bogus-sub"});
    try std.testing.expect(unknown != null);

    const missing = try cli.validate(arena.allocator(), std.testing.io, command, &.{"get"});
    try std.testing.expect(missing != null);
}

test "cli.validate server-mode accepts recover and status --json, rejects malformed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const command = cli.find("server-mode") orelse return error.TestUnexpectedResult;

    try std.testing.expect((try cli.validate(a, std.testing.io, command, &.{"recover"})) == null);
    try std.testing.expect((try cli.validate(a, std.testing.io, command, &.{ "status", "--json" })) == null);
    try std.testing.expect((try cli.validate(a, std.testing.io, command, &.{"status"})) == null);

    try std.testing.expect((try cli.validate(a, std.testing.io, command, &.{"bogus"})) != null);
    try std.testing.expect((try cli.validate(a, std.testing.io, command, &.{ "status", "--bogus" })) != null);
    try std.testing.expect((try cli.validate(a, std.testing.io, command, &.{ "recover", "extra" })) != null);
    try std.testing.expect((try cli.validate(a, std.testing.io, command, &.{ "enter", "extra" })) != null);
}

test "shadow status parses the stub's mode and counts" {
    const parsed = shadow.parseStatus("OK mode=off tagged=12 windows=34\n").?;
    try std.testing.expectEqual(shadow.Mode.off, parsed.mode);
    try std.testing.expectEqual(@as(u32, 12), parsed.tagged);
    try std.testing.expectEqual(@as(u32, 34), parsed.windows);

    const restored = shadow.parseStatus("OK mode=on tagged=0 windows=7").?;
    try std.testing.expectEqual(shadow.Mode.on, restored.mode);
    try std.testing.expect(shadow.parseStatus("ERR unknown\n") == null);
    try std.testing.expect(shadow.parseStatus("OK mode=half tagged=1 windows=2") == null);
}
