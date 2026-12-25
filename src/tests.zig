//! Unit tests for the platform-free logic: the store and the `KXDESK_STATE`
//! seam, cli validation, server mode, the OmniWM verb table, and the quick
//! access terminals' names and socket answers. A dedicated root rather than
//! `main.zig`, which pulls in `build_options` and the daemon; the platform seam
//! is linked in, and the tests stay off it apart from `store`'s file I/O.

const std = @import("std");

const bootstrap = @import("bootstrap.zig");
const cli = @import("cli.zig");
const hotkey = @import("hotkey.zig");
const grabber = @import("grabber.zig");
const kitty = @import("kitty.zig");
const log = @import("log.zig");
const platform = @import("platform.zig");
const skhd = @import("skhd");
const server_mode = @import("server_mode.zig");
const shadow = @import("shadow.zig");
const store = @import("store.zig");
const omniwm_ops = @import("omniwm_ops.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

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

    // No key at all: the machine may serve, which is every machine but one that
    // asked not to.
    try std.testing.expect(!server_mode.disabled(io, &db));

    // Any value a person writes takes the mode away, a typo included: the
    // failure this key exists to prevent is a machine that serves because the
    // value was not the one a parser expected.
    for ([_][]const u8{ "1", "true", "yes", "off?", "disable", " server " }) |value| {
        try db.setText(io, server_mode.disabled_key, value);
        try std.testing.expect(server_mode.disabled(io, &db));
    }

    // The explicit falses, whitespace and case aside, leave it available; an
    // empty value is a key that was cleared, not one that was set.
    for ([_][]const u8{ "0", "false", "FALSE", "no", "OFF", " " }) |value| {
        try db.setText(io, server_mode.disabled_key, value);
        try std.testing.expect(!server_mode.disabled(io, &db));
    }

    try db.setText(io, server_mode.disabled_key, "1");
    try db.unset(io, server_mode.disabled_key);
    try std.testing.expect(!server_mode.disabled(io, &db));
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

/// Compare the NUL-separated `args` of a compiled config against the flat
/// `key=value` list, tolerating the trailing NUL that terminates each arg (it
/// is the wire layout, but it shows up as a final empty chunk when split).
fn expectArgs(args: []const u8, expected: []const []const u8) !void {
    var it = std.mem.splitScalar(u8, args, 0);
    var index: usize = 0;
    while (it.next()) |arg| {
        if (arg.len == 0) continue;
        if (index >= expected.len) return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(expected[index], arg);
        index += 1;
    }
    try std.testing.expectEqual(expected.len, index);
}

test "wm is validated by the registry's own description of it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const wm = cli.find("wm") orelse return error.TestUnexpectedResult;

    // A verb with its argument, a verb with a number argument, and a flag: each
    // is what the subcommand's own entry says it takes.
    try std.testing.expect((try cli.validate(arena, std.testing.io, wm, &.{ "window-swap", "west" })) == null);
    try std.testing.expect((try cli.validate(arena, std.testing.io, wm, &.{ "display-focus", "4" })) == null);
    try std.testing.expect((try cli.validate(arena, std.testing.io, wm, &.{ "cycle-displays", "--reverse" })) == null);

    // The argument left out, one outside the words the verb takes, a flag no
    // verb declares, and no verb at all. Each names what was expected, which is
    // what the bound-in-`skhdrc` spelling is refused with.
    const missing = (try cli.validate(arena, std.testing.io, wm, &.{"window-swap"})).?;
    try std.testing.expect(std.mem.indexOf(u8, missing, "missing <direction>") != null);

    const sideways = (try cli.validate(arena, std.testing.io, wm, &.{ "window-swap", "sideways" })).?;
    try std.testing.expect(std.mem.indexOf(
        u8,
        sideways,
        "<direction> is not one of: west, south, north, east",
    ) != null);

    const fifth = (try cli.validate(arena, std.testing.io, wm, &.{ "display-focus", "5" })).?;
    try std.testing.expect(std.mem.indexOf(u8, fifth, "<display> is not one of: 1, 2, 3, 4") != null);

    const unknown = (try cli.validate(arena, std.testing.io, wm, &.{ "cycle-displays", "--sideways" })).?;
    try std.testing.expect(std.mem.indexOf(u8, unknown, "unknown flag '--sideways'") != null);

    const bare = (try cli.validate(arena, std.testing.io, wm, &.{})).?;
    try std.testing.expect(std.mem.indexOf(u8, bare, "a subcommand is required") != null);
}

test "app open takes the applications the bindings open, and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const app = cli.find("app") orelse return error.TestUnexpectedResult;
    try std.testing.expect((try cli.validate(arena, std.testing.io, app, &.{ "open", "browser" })) == null);

    const chrome = (try cli.validate(arena, std.testing.io, app, &.{ "open", "chrome" })).?;
    try std.testing.expect(std.mem.indexOf(u8, chrome, "<app> is not one of: code, kitty, browser") != null);
}

// `KXDESK_BOOTSTRAP` is what lets a checkout daemon and the client talking to it
// run beside the installed service. Empty or past what the buffer holds, the
// installed name stays - a truncated name is one nothing answers.
test "an environment base renames the bootstrap service" {
    defer {
        _ = unsetenv("KXDESK_BOOTSTRAP");
        bootstrap.resolve();
    }

    bootstrap.resolve();
    try std.testing.expectEqualStrings("org.kdressler.kxdesk.control", bootstrap.control);
    try std.testing.expect(!bootstrap.overridden);

    _ = setenv("KXDESK_BOOTSTRAP", "org.kdressler.kxdesk.probe", 1);
    bootstrap.resolve();
    try std.testing.expectEqualStrings("org.kdressler.kxdesk.probe.control", bootstrap.control);
    try std.testing.expect(bootstrap.overridden);

    // 201 bytes, one past the longest base the buffer holds.
    var long: [201:0]u8 = @splat('x');
    _ = setenv("KXDESK_BOOTSTRAP", &long, 1);
    bootstrap.resolve();
    try std.testing.expectEqualStrings("org.kdressler.kxdesk.control", bootstrap.control);
    try std.testing.expect(!bootstrap.overridden);

    _ = setenv("KXDESK_BOOTSTRAP", "", 1);
    bootstrap.resolve();
    try std.testing.expectEqualStrings("org.kdressler.kxdesk.control", bootstrap.control);
    try std.testing.expect(!bootstrap.overridden);
}

test "a CLI word names its enum tag whichever way it is spelled" {
    // The tags that carry an underscore are reached by the hyphenated word the
    // CLI spells, and the ones that carry none by themselves.
    try std.testing.expectEqual(
        omniwm_ops.WindowToggle.float_sticky_topmost,
        omniwm_ops.wordToEnum(omniwm_ops.WindowToggle, "float-sticky-topmost").?,
    );
    try std.testing.expectEqual(
        omniwm_ops.WindowToggle.expose,
        omniwm_ops.wordToEnum(omniwm_ops.WindowToggle, "expose").?,
    );
    try std.testing.expectEqual(
        omniwm_ops.FocusTarget.same_app,
        omniwm_ops.wordToEnum(omniwm_ops.FocusTarget, "same-app").?,
    );
    try std.testing.expectEqual(
        omniwm_ops.Direction.west,
        omniwm_ops.wordToEnum(omniwm_ops.Direction, "west").?,
    );

    // A word that names no tag is nobody's tag, however close it looks.
    try std.testing.expect(omniwm_ops.wordToEnum(omniwm_ops.WindowToggle, "sideways") == null);
    try std.testing.expect(omniwm_ops.wordToEnum(omniwm_ops.Direction, "south-west") == null);
    try std.testing.expect(omniwm_ops.wordToEnum(omniwm_ops.WindowToggle, "exposed") == null);
}

test "the wm verb table and the registry's subcommands are the same list" {
    // The names exist twice - `Sub` carries no run function - so this is what
    // fails if either list gains, loses or renames an entry.
    const wm = cli.find("wm") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(omniwm_ops.wm_verbs.len, wm.subcommands.len);

    for (wm.subcommands) |sub| {
        var found = false;
        for (omniwm_ops.wm_verbs) |verb| {
            if (std.mem.eql(u8, verb.name, sub.name)) found = true;
        }
        try std.testing.expect(found);
    }
    for (omniwm_ops.wm_verbs) |verb| {
        var found = false;
        for (wm.subcommands) |sub| {
            if (std.mem.eql(u8, verb.name, sub.name)) found = true;
        }
        try std.testing.expect(found);
    }
}

test "a `!` line is an in-process action, and every other spelling is a shell command" {
    // The one rule of the form kxdesk adds to upstream's grammar: the prefix is
    // the two bytes `! ` at the start. A missing space, a bare `!`, or an
    // ordinary line is upstream's shell command, which is what keeps a config
    // written for stock skhd behaving as it did.
    const kxdesk = [_]struct { line: []const u8, argv: []const u8 }{
        .{ .line = "! wm window-swap west", .argv = "wm window-swap west" },
        .{ .line = "! term toggle music", .argv = "term toggle music" },
        .{ .line = "! !nested arg", .argv = "!nested arg" },
    };
    for (kxdesk) |case| {
        try std.testing.expectEqualStrings(case.argv, hotkey.route(case.line).kxdesk);
    }

    const shell = [_][]const u8{
        "wm window-swap west",
        "!wm window-swap west",
        "!",
        "notify-send ! hi",
    };
    for (shell) |line| try std.testing.expect(hotkey.route(line) == .shell);
}

// `log.Once.changed` is true only for a message that differs within the 160
// bytes it remembers.
test "log.Once reports only a changed message, remembering 160 bytes" {
    var once = log.Once{};

    try std.testing.expect(once.changed("yabai unreachable"));
    try std.testing.expect(!once.changed("yabai unreachable"));
    try std.testing.expect(once.changed("yabai refused"));

    once.clear();
    try std.testing.expect(once.changed("yabai refused"));

    var first: [200]u8 = undefined;
    @memset(&first, 'a');
    var again: [200]u8 = undefined;
    @memset(&again, 'a');
    var differs_late: [200]u8 = undefined;
    @memset(&differs_late, 'a');
    differs_late[170] = 'z';

    // The first 160 bytes are all that is remembered, so a repeat of an
    // over-long message is not a change, and neither is one that differs only
    // past byte 160.
    try std.testing.expect(once.changed(&first));
    try std.testing.expect(!once.changed(&again));
    try std.testing.expect(!once.changed(&differs_late));
}

// The readout room a graph pair keeps on its right is sized from the widest
// reading the pair can print, and the two halves of the pair are told apart by
// the reading's offset alone.
// An empty message is nothing to report, and it does not disturb what the guard
// remembers.
test "log.Once never reports an empty message" {
    var once = log.Once{};

    try std.testing.expect(!once.changed(""));
    try std.testing.expect(once.changed("kanata refused the message"));
    try std.testing.expect(!once.changed(""));
    try std.testing.expect(!once.changed("kanata refused the message"));
}

/// One level of directory, for a test that is the only thing making it: a
/// second run of it finds the first run's still there.
fn makeTestDir(io: std.Io, path: []const u8) !void {
    std.Io.Dir.createDirAbsolute(io, path, @fromBackingInt(@intCast(0o700))) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

// kitty appends the process id to the socket path it is given, so a terminal's
// socket is its name and that suffix - and a name that is a prefix of another's
// must not answer for it, or a key bound to `bt` would toggle `btop`.
test "a terminal's socket is its name and kitty's process id, and nobody else's" {
    try std.testing.expect(kitty.isSocketOf("btop-1234", "btop"));
    try std.testing.expect(kitty.isSocketOf("my term-42", "my term"));

    // A socket with no process id, or with anything after the digits, is not one
    // kitty made.
    try std.testing.expect(!kitty.isSocketOf("btop", "btop"));
    try std.testing.expect(!kitty.isSocketOf("btop-", "btop"));
    try std.testing.expect(!kitty.isSocketOf("btop-12a", "btop"));
    try std.testing.expect(!kitty.isSocketOf("btop-1234.bak", "btop"));

    try std.testing.expect(!kitty.isSocketOf("btop-1234", "bt"));
    try std.testing.expect(!kitty.isSocketOf("bt-1234", "btop"));
    try std.testing.expect(!kitty.isSocketOf("my term-42", "my"));
}

// The pid out of that name is what a move is decided by - whether the panel is on
// screen is asked of the process that owns the window - so an entry that is not a
// socket, or one whose id is past what a pid holds, has to answer nothing rather
// than a number to ask about.
test "the process id in a socket's name is read, and only out of a socket" {
    try std.testing.expectEqual(@as(?i32, 1234), kitty.socketPid("btop-1234", "btop"));
    try std.testing.expectEqual(@as(?i32, 42), kitty.socketPid("my term-42", "my term"));

    try std.testing.expectEqual(@as(?i32, null), kitty.socketPid("btop", "btop"));
    try std.testing.expectEqual(@as(?i32, null), kitty.socketPid("btop-", "btop"));
    try std.testing.expectEqual(@as(?i32, null), kitty.socketPid("btop-12a", "btop"));
    try std.testing.expectEqual(@as(?i32, null), kitty.socketPid("btop-1234", "bt"));
    try std.testing.expectEqual(@as(?i32, null), kitty.socketPid("btop-9999999999", "btop"));
}

// An answer arrives between the two escape sequences kitty frames it in, and
// anything else is not an answer at all - which is how a socket belonging to
// something other than a terminal is told apart from one.
test "a reply is unwrapped from its framing and the rest is not a reply" {
    try std.testing.expectEqualStrings(
        "{\"ok\": true}",
        kitty.replyPayload("\x1bP@kitty-cmd{\"ok\": true}\x1b\\").?,
    );

    // The framing around nothing is an empty payload rather than a missing one;
    // parsing it is what refuses it, and that is the caller's step.
    try std.testing.expectEqualStrings("", kitty.replyPayload("\x1bP@kitty-cmd\x1b\\").?);

    for ([_][]const u8{
        "{\"ok\": true}",
        "\x1bP@kitty-cmd{\"ok\": true}",
        "{\"ok\": true}\x1b\\",
        "hello",
        "",
    }) |not_an_answer| {
        try std.testing.expect(kitty.replyPayload(not_an_answer) == null);
    }
}

// The terminals directory is read the same way by the completion that offers the
// names and by the check that refuses a name nothing configures: a terminal's
// name is its file's name.
test "the configured terminals are the conf files in the terminals directory" {
    const io = std.testing.io;
    const root = "/tmp/kxdesk-tests-kitty";
    const terminals = root ++ "/quick-access-terminals";

    if (std.Io.Dir.openDirAbsolute(io, root, .{})) |opened| {
        var stale = opened;
        defer stale.close(io);
        stale.deleteTree(io, "quick-access-terminals") catch {};
    } else |_| {}

    try makeTestDir(io, root);
    try makeTestDir(io, terminals);
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "btop.conf", "alpha.conf", "notes.txt" }) |file| {
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ terminals, file });
        var created = try std.Io.Dir.createFileAbsolute(io, path, .{});
        created.close(io);
    }
    // A directory that happens to end in the suffix is not a terminal either.
    try makeTestDir(io, terminals ++ "/nested.conf");

    try std.testing.expectEqual(@as(c_int, 0), setenv("KITTY_CONFIG_DIRECTORY", root, 1));
    defer _ = setenv("KITTY_CONFIG_DIRECTORY", "", 1);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const names = kitty.names(io, arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("alpha", names[0]);
    try std.testing.expectEqualStrings("btop", names[1]);

    try std.testing.expect(kitty.configured(io, "btop"));
    try std.testing.expect(kitty.configured(io, "alpha"));
    try std.testing.expect(!kitty.configured(io, "notes"));
    try std.testing.expect(!kitty.configured(io, "nested"));
    // A name that is not a file's name names no terminal, whether or not
    // something answers to it: it could not be a socket address either.
    try std.testing.expect(!kitty.configured(io, ""));
    try std.testing.expect(!kitty.configured(io, "quick-access-terminals/btop"));
    try std.testing.expect(!kitty.configured(io, "btop\n"));

    // The name a client spells is refused against the same reading of the
    // directory, which is what a typo in a binding is caught by.
    const command = cli.find("term") orelse return error.TestUnexpectedResult;
    try std.testing.expect(try cli.validate(arena.allocator(), io, command, &.{ "toggle", "btop" }) == null);

    const problem = (try cli.validate(arena.allocator(), io, command, &.{ "toggle", "bto" })).?;
    try std.testing.expect(std.mem.indexOf(u8, problem, "configured: alpha, btop") != null);
}

test "a bindings file asks for the grabber only where a .remap is a directive" {
    try std.testing.expect(hotkey.wantsTapHold(".remap a [device builtin] { tap: a, hold: lshift }\n"));
    try std.testing.expect(hotkey.wantsTapHold("  .remap\tj : rcmd\n"));
    try std.testing.expect(hotkey.wantsTapHold("hyper - t : ! term toggle btop\n.remap a : b\n"));
    // What the rest of the file looks like: a comment that mentions one, and a
    // word that merely begins with it.
    try std.testing.expect(!hotkey.wantsTapHold("# .remap a : b\n"));
    try std.testing.expect(!hotkey.wantsTapHold(".remapped a : b\n"));
    try std.testing.expect(!hotkey.wantsTapHold(""));
}

fn grabberFrame(buffer: []u8, body: []const u8) []const u8 {
    std.mem.writeInt(u32, buffer[0..4], @intCast(body.len), .big);
    @memcpy(buffer[4..][0..body.len], body);
    return buffer[0 .. 4 + body.len];
}

test "the grabber's hello reply says what it is and whether it may seize" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [512]u8 = undefined;

    const granted = try grabber.parseReport(arena, grabberFrame(&buffer,
        \\{"type":"ok","grabber_version":"f359304","input_monitoring":"granted"}
    ));
    try std.testing.expectEqualStrings("f359304", granted.version);
    try std.testing.expectEqual(grabber.Report.Access.granted, granted.access);

    // A grabber built before the field existed: it can say what it is and nothing
    // about the grant, and `unknown` is what a caller must treat as "show the
    // panel".
    const older = try grabber.parseReport(arena, grabberFrame(&buffer,
        \\{"type":"ok","grabber_version":"e000001","extra":true}
    ));
    try std.testing.expectEqualStrings("e000001", older.version);
    try std.testing.expectEqual(grabber.Report.Access.unknown, older.access);

    // A word the pinned source grows later must not be mistaken for a grant.
    const future = try grabber.parseReport(arena, grabberFrame(&buffer,
        \\{"type":"ok","input_monitoring":"maybe"}
    ));
    try std.testing.expectEqual(grabber.Report.Access.unknown, future.access);

    try std.testing.expectError(error.GrabberRefused, grabber.parseReport(arena, grabberFrame(&buffer,
        \\{"type":"error","code":"version_mismatch"}
    )));
    try std.testing.expectError(error.MalformedReply, grabber.parseReport(arena, grabberFrame(&buffer,
        \\not json
    )));
    try std.testing.expectError(error.MalformedReply, grabber.parseReport(arena, &[_]u8{ 0, 0, 0 }));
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
