//! Unit tests for the platform-free logic: the store and the `KXDESK_STATE`
//! seam, cli validation, the `config`/`props`/`style` assembly layer, the
//! usage/system formatting, and the quick access terminals' names and socket
//! answers. A dedicated root rather than `main.zig`, which pulls in
//! `build_options` and the daemon; the platform seam is linked in, and the
//! tests stay off it apart from `store`'s file I/O.

const std = @import("std");

const bootstrap = @import("bootstrap.zig");
const cli = @import("cli.zig");
const hotkey = @import("hotkey.zig");
const config = @import("config.zig");
const grabber = @import("grabber.zig");
const items_audio = @import("items_audio.zig");
const items_hex = @import("items_hex.zig");
const items_tern = @import("items_tern.zig");
const items_system = @import("items_system.zig");
const items_usage = @import("items_usage.zig");
const kitty = @import("kitty.zig");
const log = @import("log.zig");
const platform = @import("platform.zig");
const pomodoro = @import("pomodoro.zig");
const skhd = @import("skhd");
const Props = @import("props.zig").Props;
const sb = @import("sb.zig");
const server_mode = @import("server_mode.zig");
const spectrum = @import("spectrum.zig");
const store = @import("store.zig");
const style = @import("style.zig");
const theme = @import("theme.zig");
const yabai = @import("yabai.zig");
const yabai_ops = @import("yabai_ops.zig");
const zen = @import("zen.zig");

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

test "config: nested node flattens to flat key=value args" {
    const cfg = config.node(.{
        .drawing = true,
        .icon = .{
            .font = "JetBrainsMono Nerd Font:Bold:7.0",
            .badge = .{
                .anchor = config.Anchors.bottom_right,
                .x_offset = 2,
                .y_offset = -1,
                .background = .{
                    .drawing = true,
                    .color = config.color(theme.badge_background),
                    .corner_radius = 6,
                    .padding_left = 1,
                    .padding_right = 1,
                },
            },
        },
        .label = .{ .drawing = false, .value = null },
    });

    const expected = [_][]const u8{
        "drawing=on",
        "icon.font=JetBrainsMono Nerd Font:Bold:7.0",
        "icon.badge.anchor=bottom_right",
        "icon.badge.x_offset=2",
        "icon.badge.y_offset=-1",
        "icon.badge.background.drawing=on",
        "icon.badge.background.color=0xff3c3836",
        "icon.badge.background.corner_radius=6",
        "icon.badge.background.padding_left=1",
        "icon.badge.background.padding_right=1",
        "label.drawing=off",
        "label=",
    };

    try expectArgs(cfg.args, &expected);
}

test "config: colour hex and integer leaves" {
    const cfg = config.node(.{
        .x_offset = 2,
        .icon = .{ .color = config.color(theme.green) },
    });

    const expected = [_][]const u8{
        "x_offset=2",
        "icon.color=0xffb8bb27",
    };
    try expectArgs(cfg.args, &expected);
}

test "config: single flag becomes one NUL-terminated arg" {
    const cfg = config.node(.{ .drawing = true });
    try expectArgs(cfg.args, &.{"drawing=on"});
    try std.testing.expectEqual(@as(usize, 11), cfg.args.len);
}

test "the spectrum's bands are one geometric series over the audible range" {
    // The bands are the display's whole frequency axis: each one starts where the
    // last ended, so no frequency falls between two of them and the axis is
    // monotone - which is what makes a tone's band a reading of its pitch.
    const rates = [_]f64{ 48_000, 44_100 };
    for (rates) |rate| {
        var start = spectrum.bandRangeHz(rate, 0)[0];
        try std.testing.expectApproxEqAbs(@as(f64, 40), start, 1e-9);
        for (0..spectrum.bands) |band| {
            const range = spectrum.bandRangeHz(rate, band);
            try std.testing.expectEqual(start, range[0]);
            try std.testing.expect(range[1] > range[0]);
            // Each band is wider than the last, by the same factor.
            start = range[1];
        }
        try std.testing.expectApproxEqAbs(@as(f64, 16_000), start, 1e-6);
    }
}

test "the spectrum puts a tone in the band its frequency names" {
    const rate = 48_000.0;
    // Tones at a bin's own frequency - 1024-point bins are 46.875 Hz wide at
    // 48 kHz, so 3000 and 9000 Hz are exactly bins 64 and 192 - where the window
    // leaves the whole tone in one bin, and so in one band.
    const tones = [_]f64{ 3_000, 9_000 };

    // Silence is a flat line, and not a floor of noise.
    var span: spectrum.Span = .{};
    const silence: [spectrum.window_size]f32 = @splat(0);
    for (span.analyse(&silence, rate)) |level| {
        try std.testing.expectEqual(@as(f64, 0), level);
    }

    var previous: ?usize = null;
    for (tones) |tone| {
        // A span of its own per tone: the bands of one tone fall for a frame or
        // two, which is the decay test's business rather than this one's.
        var fresh: spectrum.Span = .{};
        const levels = fresh.analyse(&tone_window(tone, 0.5, rate), rate);
        const peak = std.mem.indexOfMax(f64, levels);
        const range = spectrum.bandRangeHz(rate, peak);
        try std.testing.expect(range[0] <= tone and tone < range[1]);

        // Half scale is a loud tone, and the graph is scaled so that it fills its
        // band: the bands above it are near the bottom, and a higher tone lands in
        // a higher band.
        try std.testing.expect(levels[peak] > 0.95);
        for (levels, 0..) |level, band| {
            if (band != peak) try std.testing.expect(level < 0.5);
        }
        if (previous) |earlier| try std.testing.expect(peak > earlier);
        previous = peak;
    }
}

test "the spectrum's lowest bands read their own frequency, not one bin's" {
    // The bottom of the display is finer than the transform: twenty of the
    // lowest bands are narrower than the 47 Hz a 1024-point bin covers at
    // 48 kHz, so a band that narrow is read at its own centre, and the bands
    // that share one bin do not all read alike.
    const rate = 48_000.0;
    var span: spectrum.Span = .{};
    const levels = span.analyse(&tone_window(100, 0.5, rate), rate);

    const low = levels[0 .. spectrum.bands / 3];
    var distinct: usize = 1;
    for (low[1..], low[0 .. low.len - 1]) |level, previous| {
        if (level != previous) distinct += 1;
    }
    try std.testing.expect(distinct > low.len / 3);
}

test "the spectrum's bands fall when the sound stops, rather than blink" {
    const rate = 48_000.0;
    var span: spectrum.Span = .{};
    const silence: [spectrum.window_size]f32 = @splat(0);

    const loud = span.analyse(&tone_window(3_000, 0.5, rate), rate);
    const band = std.mem.indexOfMax(f64, loud);
    const peak = loud[band];
    try std.testing.expect(peak > 0.95);

    // One silent frame after a loud one leaves the band below where it was and
    // above nothing, and the frames after it walk it down to nothing - which is
    // what keeps a bar from vanishing between two frames of a note.
    const after_one = span.analyse(&silence, rate)[band];
    try std.testing.expect(after_one < peak);
    try std.testing.expect(after_one > 0);

    var frames: usize = 1;
    while (span.analyse(&silence, rate)[band] > 0) : (frames += 1) {
        try std.testing.expect(frames < 100);
    }
    try std.testing.expect(frames > 1);
}

test "the spectrum is faded out a second after it goes flat, and back at once" {
    // The item's block is drawn at the opacity this hands back: one while there
    // is sound, one for the second a flat spectrum is still shown, then a fade to
    // nothing over the half second after that.
    const flat: [spectrum.bands]f64 = @splat(0);
    const loud: [spectrum.bands]f64 = @splat(0.5);

    var silence: spectrum.Silence = .{};
    var now: i64 = 1_000_000;
    try std.testing.expectEqual(@as(f64, 1), silence.opacity(&loud, now));

    // The quiet stretch is counted from the frame the levels went flat, not from
    // the last frame with sound in it: the bars decay for a few frames first.
    now += 50;
    try std.testing.expectEqual(@as(f64, 1), silence.opacity(&flat, now));
    const flat_at = now;

    now = flat_at + spectrum.quiet_ms - 1;
    try std.testing.expectEqual(@as(f64, 1), silence.opacity(&flat, now));
    now = flat_at + spectrum.quiet_ms;
    try std.testing.expectEqual(@as(f64, 1), silence.opacity(&flat, now));

    now = flat_at + spectrum.quiet_ms + spectrum.fade_ms / 2;
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), silence.opacity(&flat, now), 1e-9);

    // The fade lands on nothing and stays there: a frame the loop was late for
    // does not leave the block faintly drawn.
    now = flat_at + spectrum.quiet_ms + spectrum.fade_ms;
    try std.testing.expectEqual(@as(f64, 0), silence.opacity(&flat, now));
    now += 60_000;
    try std.testing.expectEqual(@as(f64, 0), silence.opacity(&flat, now));

    // Sound is drawn whole again at once - a fade back in would dim the first
    // note - and the quiet stretch starts over from that frame.
    now += 50;
    try std.testing.expectEqual(@as(f64, 1), silence.opacity(&loud, now));
    now += 50;
    try std.testing.expectEqual(@as(f64, 1), silence.opacity(&flat, now));
    now += spectrum.quiet_ms - 1;
    try std.testing.expectEqual(@as(f64, 1), silence.opacity(&flat, now));
}

test "the spectrum weights a band by what the ear hears, not by the energy in it" {
    const rate = 48_000.0;
    // One tone at a time, the same amplitude: the window carries the same energy
    // at 100 Hz and at 3 kHz, and what separates the two readings is the
    // weighting alone - 100 Hz is weighted around 20 dB below 3 kHz, which on a
    // graph 64 dB tall is a third of its height.
    var low: spectrum.Span = .{};
    var mid: spectrum.Span = .{};
    const at_100 = low.analyse(&tone_window(100, 0.5, rate), rate);
    const at_3000 = mid.analyse(&tone_window(3_000, 0.5, rate), rate);

    const low_band = std.mem.indexOfMax(f64, at_100);
    const mid_band = std.mem.indexOfMax(f64, at_3000);
    try std.testing.expect(at_100[low_band] > 0.5);
    try std.testing.expect(at_3000[mid_band] > at_100[low_band] + 0.2);

    // And a band nothing is playing in is still drawn empty: the weighting moves
    // where the floor sits for a band, it does not lift the band above it.
    const silent: [spectrum.window_size]f32 = @splat(0);
    var quiet: spectrum.Span = .{};
    for (quiet.analyse(&silent, rate)) |level| try std.testing.expectEqual(@as(f64, 0), level);
}

test "a frame carries the bands in the order the graph draws them" {
    // `graph.c` starts a left-to-right graph at the left edge with `y[0]` and then
    // paints `y[width - 1]` first, walking right: the value at the path's start is
    // drawn on the column under the frame's last value, and the graph's own last
    // column is never painted. So the frame is the lowest band at both ends, and
    // the bands in between run highest first - which is what puts low frequencies
    // on the left of the item and the highest band one column in from its right.
    var levels: [spectrum.bands]f64 = undefined;
    for (&levels, 0..) |*level, band| level.* = @as(f64, @floatFromInt(band)) / 100.0;

    const frame = items_audio.frameOrder(&levels);
    try std.testing.expectEqual(@as(usize, spectrum.bands + 1), frame.len);
    try std.testing.expectEqual(levels[0], frame[0]);
    try std.testing.expectEqual(levels[0], frame[items_audio.values - 1]);
    try std.testing.expectEqual(levels[spectrum.bands - 1], frame[1]);
    for (frame[1..], 0..) |value, position| {
        try std.testing.expectEqual(levels[spectrum.bands - 1 - position], value);
    }
}

test "a faded colour keeps its hue and moves only its alpha" {
    // The alpha is the byte the bar reads as opacity, so a full opacity is the
    // colour the configuration declared, byte for byte - the frame's own colours
    // have to be the bar's when there is nothing to fade.
    try std.testing.expectEqual(theme.graph_spectrum, style.faded(theme.graph_spectrum, 1));
    try std.testing.expectEqual(@as(theme.Color, 0xff8ec07c), style.faded(theme.graph_spectrum, 1));

    // Nothing at all is nothing drawn, whatever the colour's own alpha was.
    try std.testing.expectEqual(@as(theme.Color, 0x008ec07c), style.faded(theme.graph_spectrum, 0));
    try std.testing.expectEqual(@as(theme.Color, 0x008ec07c), style.faded(theme.graph_spectrum_fill, 0));

    // Half way through the fade is half the colour's own alpha, not half of a
    // full one: the wash is translucent as it is declared.
    try std.testing.expectEqual(@as(theme.Color, 0x808ec07c), style.faded(theme.graph_spectrum, 0.5));
    try std.testing.expectEqual(@as(theme.Color, 0x288ec07c), style.faded(theme.graph_spectrum_fill, 0.5));

    // An opacity off the scale is where it ends, never over it: a fade that
    // overshot by a frame would brighten the colour it is fading.
    try std.testing.expectEqual(theme.graph_spectrum, style.faded(theme.graph_spectrum, 1.2));
    try std.testing.expectEqual(@as(theme.Color, 0x008ec07c), style.faded(theme.graph_spectrum, -0.2));
}

test "a frame sets the spectrum's colours at its own opacity" {
    // The two colours the block is drawn with are set by name on every frame, so
    // a name the item does not answer to is a fade that never happens: the item
    // declaration (`bar.spectrumItem`) and these keys are one spelling apart.
    const cases = [_]struct { opacity: f64, expected: [2][]const u8 }{
        .{ .opacity = 1, .expected = .{ "graph.color=0xff8ec07c", "graph.fill_color=0x508ec07c" } },
        .{ .opacity = 0.5, .expected = .{ "graph.color=0x808ec07c", "graph.fill_color=0x288ec07c" } },
        .{ .opacity = 0, .expected = .{ "graph.color=0x008ec07c", "graph.fill_color=0x008ec07c" } },
    };

    for (cases) |case| {
        var props: Props = .{};
        try items_audio.frameProps(&props, case.opacity);
        try std.testing.expectEqual(case.expected.len, props.slice().len);
        for (case.expected, props.slice()) |want, got| {
            try std.testing.expectEqualStrings(want, got);
        }
    }
}

/// One window of a `tone` at `amplitude`, at `rate` Hz.
fn tone_window(tone: f64, amplitude: f64, rate: f64) [spectrum.window_size]f32 {
    var samples: [spectrum.window_size]f32 = undefined;
    for (&samples, 0..) |*sample, index| {
        const seconds = @as(f64, @floatFromInt(index)) / rate;
        sample.* = @floatCast(amplitude * std.math.sin(2.0 * std.math.pi * tone * seconds));
    }
    return samples;
}

test "netLevel maps a rate onto the graph logarithmically" {
    // A rate at the graph's floor is a line on the bottom, and the graph is six
    // decades tall, so a decade is a sixth of its height.
    try std.testing.expectEqual(@as(f64, 0), items_system.netLevel(0));
    try std.testing.expectEqual(@as(f64, 0), items_system.netLevel(1_000));
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 / 6.0), items_system.netLevel(10_000), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), items_system.netLevel(1_000_000), 1e-9);
    // A rate at the ceiling fills the graph, and one past it stays in it.
    try std.testing.expectApproxEqAbs(@as(f64, 1), items_system.netLevel(1_000_000_000), 1e-9);
    try std.testing.expectEqual(@as(f64, 1), items_system.netLevel(10_000_000_000));
}

test "formatRate keeps a reading inside three digits and a unit" {
    const cases = [_]struct { rate: f64, text: []const u8 }{
        .{ .rate = 0, .text = "0B" },
        .{ .rate = 512, .text = "512B" },
        .{ .rate = 999.9, .text = "999B" },
        .{ .rate = 1_000, .text = "1.00K" },
        .{ .rate = 9_999, .text = "9.99K" },
        .{ .rate = 10_000, .text = "10.0K" },
        .{ .rate = 99_999, .text = "99.9K" },
        .{ .rate = 100_000, .text = "100K" },
        .{ .rate = 999_999, .text = "999K" },
        .{ .rate = 1_000_000, .text = "1.00M" },
        .{ .rate = 9_999_999, .text = "9.99M" },
        .{ .rate = 10_000_000, .text = "10.0M" },
        .{ .rate = 29_700_000, .text = "29.7M" },
        .{ .rate = 999_999_999, .text = "999M" },
        .{ .rate = 1_000_000_000, .text = "1.00G" },
        .{ .rate = 42_000_000_000, .text = "42.0G" },
    };

    for (cases) |case| {
        var buffer: [8]u8 = undefined;
        const text = try items_system.formatRate(case.rate, &buffer);
        try std.testing.expectEqualStrings(case.text, text);
        // Three digits, one separator and the unit is what the graph's right
        // padding is sized for - see `readout_chars` in `style.zig` - so the width
        // is a contract and not a coincidence of these cases.
        try std.testing.expect(text.len <= 5);
    }
}

test "loadText keeps a temperature beside the load's own percentage" {
    var buffer: [12]u8 = undefined;

    // One slash, and no room wasted around it: the pair's box is sized from the
    // widest reading, not from this one.
    try std.testing.expectEqualStrings("12%/45°", try items_system.loadText(0.12, 45.4, &buffer));

    // A machine that answers no temperature keeps the reading the bar had before.
    try std.testing.expectEqualStrings("100%", try items_system.loadText(1, null, &buffer));

    // Both numbers at their widest still fit the box `style.load_readout_chars`
    // reserves, which is that box's contract. It counts glyphs, and `°` is two
    // bytes of UTF-8.
    const widest = try items_system.loadText(1, 105, &buffer);
    try std.testing.expect(try std.unicode.utf8CountCodepoints(widest) <= style.load_readout_chars);
}

test "the battery ring's colour steps with the level glyph's bands" {
    // The thresholds are the glyph switch's own, so a charge the ring calls
    // yellow is one the marker draws with a level to match.
    const cases = [_]struct { percent: i32, color: theme.Color }{
        .{ .percent = 100, .color = theme.green },
        .{ .percent = 60, .color = theme.green },
        .{ .percent = 59, .color = theme.yellow },
        .{ .percent = 30, .color = theme.yellow },
        .{ .percent = 29, .color = theme.orange },
        .{ .percent = 10, .color = theme.orange },
        .{ .percent = 9, .color = theme.red },
        .{ .percent = 0, .color = theme.red },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.color, items_system.batteryColor(case.percent));
    }
}

test "the battery ring and its glyph publish one colour, and the bolt wears green" {
    var props: Props = .{};
    try items_system.batteryProps(&props, 20, false);
    const level = [_][]const u8{
        "drawing=on",
        "ring.value=0.2000",
        // The band the charge falls in dresses the ring and the glyph inside it.
        "ring.color=0xfffe8019",
        "ring.marker=\u{f243}",
        "ring.marker.color=0xfffe8019",
        "ring.marker.x_offset=-2",
    };
    try std.testing.expectEqual(level.len, props.slice().len);
    for (level, props.slice()) |want, got| try std.testing.expectEqualStrings(want, got);

    // Charging swaps in the bolt and drops the ring's nudge, and the ring keeps
    // the charge's band: it is the bolt that says what is happening, and green is
    // what says it.
    var charging: Props = .{};
    try items_system.batteryProps(&charging, 8, true);
    const bolt = [_][]const u8{
        "drawing=on",
        "ring.value=0.0800",
        "ring.color=0xfffa4934",
        "ring.marker=\u{f0e7}",
        "ring.marker.color=0xffb8bb27",
        "ring.marker.x_offset=0",
    };
    try std.testing.expectEqual(bolt.len, charging.slice().len);
    for (bolt, charging.slice()) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "an unreadable reset instant costs a Go row its countdown, not its number" {
    var buffer: [64]u8 = undefined;
    const rolling = items_usage.opencode_rows[0];

    // The endpoint's own shape: UTC, and the countdown is what is left between the
    // row's instant and now. `20716` is 2026-09-20, checked against the epoch.
    const noon = 20716 * std.time.s_per_day + 12 * std.time.s_per_hour;
    try std.testing.expectEqualStrings(
        "5h 14% · resets in 2h 30m",
        try items_usage.opencodeRow(&buffer, rolling, 14, "2026-09-20T12:00:00Z", noon - 2 * std.time.s_per_hour - 30 * std.time.s_per_min),
    );

    // Fractional seconds are dropped rather than refused, and an offset is
    // subtracted, so `+02:00` means an instant two hours earlier than the clock
    // says - the one mistake a countdown must not make. Half an hour before it is
    // half an hour left; read as UTC it would have been two and a half.
    try std.testing.expectEqualStrings(
        "5h 14% · resets in 30m",
        try items_usage.opencodeRow(&buffer, rolling, 14, "2026-09-20T14:00:00.500+02:00", noon - 30 * std.time.s_per_min),
    );

    // Longer than a day reads in days and hours, and a window whose instant has
    // already passed reads as none left rather than as one in the past.
    try std.testing.expectEqualStrings(
        "month 3% · resets in 1d 1h",
        try items_usage.opencodeRow(&buffer, items_usage.opencode_rows[2], 3, "2026-09-21T13:00:00Z", noon),
    );
    try std.testing.expectEqualStrings(
        "5h 0% · resets in 0m",
        try items_usage.opencodeRow(&buffer, rolling, 0, "2026-09-20T11:00:00Z", noon),
    );

    // A stamp this cannot read is not counted from: an instant without a zone, a
    // month that does not exist, and a word that is not a stamp at all all cost
    // the row its countdown and leave the share alone.
    for ([_][]const u8{
        "2026-09-20T12:00:00",
        "2026-13-20T12:00:00Z",
        "2026-09-20 12:00:00Z",
        "2026-09-20T12:00:00+0200",
        "soon",
        "",
    }) |stamp| {
        try std.testing.expectEqualStrings(
            "5h 14%",
            try items_usage.opencodeRow(&buffer, rolling, 14, stamp, noon),
        );
    }
}

test "the Go item's face is the tightest window, the month's ring, and spent" {
    // The three windows in `opencode_rows` order: rolling, weekly, monthly.
    const reading = items_usage.face(.{
        .{ .percent = 12 },
        .{ .percent = 64 },
        .{ .percent = 30 },
    }) orelse return error.TestUnexpectedResult;

    // The label carries what would stop the next request, the ring the month.
    try std.testing.expectEqual(@as(f64, 64), reading.label);
    try std.testing.expectEqual(@as(f64, 30), reading.ring);
    try std.testing.expect(!reading.spent);

    // Any window at its limit is spent, not the month alone: the rolling window is
    // the one that cuts the next request off, and the label goes with it.
    const spent = items_usage.face(.{
        .{ .percent = 100 },
        .{ .percent = 5 },
        .{ .percent = 9 },
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(spent.spent);
    try std.testing.expectEqual(@as(f64, 9), spent.ring);

    // The month at its limit is spent too, and it is that flag - not the ring's own
    // bracket, which stops at ninety-nine - that reddens the ring.
    const monthly_spent = items_usage.face(.{
        .{ .percent = 0 },
        .{ .percent = 0 },
        .{ .percent = 100 },
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expect(monthly_spent.spent);
    try std.testing.expectEqual(theme.red, items_usage.ringColor(monthly_spent.spent, monthly_spent.ring));

    // A window the endpoint reports without a number is not an unspent one: there
    // is nothing to draw, so nothing is drawn.
    try std.testing.expect(items_usage.face(.{
        .{ .percent = 1 },
        .{},
        .{ .percent = 2 },
    }) == null);
}

test "the omp pass face reads its two windows like the Go ring" {
    const room = items_usage.ompPassFace(.{
        .{ .usedFraction = 0.14 },
        .{ .usedFraction = 0.64 },
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 64), room.label);
    try std.testing.expectEqual(@as(f64, 64), room.ring);
    try std.testing.expect(!room.spent);

    // The tighter window is the number under the mark even when it is not the
    // week the ring carries, and either window at its limit is spent.
    const tight = items_usage.ompPassFace(.{
        .{ .usedFraction = 1 },
        .{ .usedFraction = 0.2 },
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 100), tight.label);
    try std.testing.expectEqual(@as(f64, 20), tight.ring);
    try std.testing.expect(tight.spent);

    // A gauge without its fraction is not an unspent one.
    try std.testing.expect(items_usage.ompPassFace(.{ .{}, .{ .usedFraction = 0.2 } }) == null);
}

test "an omp pass row floors its fraction to a tenth and counts down from Unix seconds" {
    var buffer: [64]u8 = undefined;
    const rolling = items_usage.omp_pass_rows[0];
    const noon = 20716 * std.time.s_per_day + 12 * std.time.s_per_hour;

    try std.testing.expectEqualStrings(
        "5h 14% · resets in 2h 30m",
        try items_usage.ompPassRow(&buffer, rolling, 0.14, noon + 2 * std.time.s_per_hour + 30 * std.time.s_per_min, noon),
    );

    // Stencil Cloud sends a fraction: a tenth shows when it is not whole, and a
    // window that has not reached its limit never floors up to one hundred.
    try std.testing.expectEqualStrings(
        "5h 0.8%",
        try items_usage.ompPassRow(&buffer, rolling, 0.0083, null, noon),
    );
    try std.testing.expectEqualStrings(
        "5h 99.9%",
        try items_usage.ompPassRow(&buffer, rolling, 0.9999, 0, noon),
    );
    try std.testing.expectEqualStrings(
        "5h 100%",
        try items_usage.ompPassRow(&buffer, rolling, 1, null, noon),
    );
}

test "only a Go subscription refusal takes its item off the bar" {
    try std.testing.expect(items_usage.noSubscription(401));
    try std.testing.expect(items_usage.noSubscription(403));
    for ([_]u16{ 200, 204, 400, 429, 500, 503 }) |status| {
        try std.testing.expect(!items_usage.noSubscription(status));
    }
}

test "the Go ring's colour: the month's brackets, and red once anything is spent" {
    const cases = [_]struct { monthly: f64, color: theme.Color }{
        .{ .monthly = 0, .color = theme.green },
        .{ .monthly = 49, .color = theme.green },
        .{ .monthly = 50, .color = theme.yellow },
        .{ .monthly = 79, .color = theme.yellow },
        .{ .monthly = 80, .color = theme.orange },
        .{ .monthly = 99, .color = theme.orange },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.color, items_usage.ringColor(false, case.monthly));
    }

    // Red is the spent state rather than a bracket, and it is spent that says so -
    // any window at its limit, whatever the month reads, since the window that is
    // spent is the one the next request is up against.
    try std.testing.expectEqual(theme.red, items_usage.ringColor(true, 0));
    try std.testing.expectEqual(theme.red, items_usage.ringColor(true, 30));
    try std.testing.expectEqual(theme.red, items_usage.ringColor(true, 99));
}

test "a spent Go reading drops the label and reddens the ringed mark" {
    var props: Props = .{};
    try items_usage.lineProps(&props, "opencode-go", .{
        .label = "100%",
        .mark_color = theme.red,
        .label_drawn = false,
        .ring = .{ .share = 1, .color = theme.red },
    });

    const expected = [_][]const u8{
        "drawing=on",
        "label=100%",
        // The mark is the glyph the ring draws, so its colour is the marker's and
        // not the item's own icon - which is why an icon on this item is cleared.
        "ring.marker.color=0xfffa4934",
        "label.drawing=off",
        "ring.value=1.0000",
        "ring.color=0xfffa4934",
    };
    try std.testing.expectEqual(expected.len, props.slice().len);
    for (expected, props.slice()) |want, got| try std.testing.expectEqualStrings(want, got);

    // A provider with room keeps its label, and a provider with no ring never
    // touches either property: its mark is its icon.
    var plain: Props = .{};
    try items_usage.lineProps(&plain, "neuralwatt", .{ .label = "$12.00", .mark_color = theme.green });
    const plain_expected = [_][]const u8{ "drawing=on", "label=$12.00", "icon.color=0xffb8bb27" };
    try std.testing.expectEqual(plain_expected.len, plain.slice().len);
    for (plain_expected, plain.slice()) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a pomodoro reading draws its label only while the timer has one" {
    // The running phase's own colour, which label and icon share.
    var running: Props = .{};
    const work = try running.argb(theme.magenta);
    try pomodoro.readingProps(&running, "07:23", work);
    const running_expected = [_][]const u8{
        "label=07:23",
        "label.drawing=on",
        "label.color=0xffd3869b",
        "icon.color=0xffd3869b",
    };
    try std.testing.expectEqual(running_expected.len, running.slice().len);
    for (running_expected, running.slice()) |want, got| try std.testing.expectEqualStrings(want, got);

    // An idle timer shows nothing, and nothing drawn is what drops the label's
    // 52-point slot: an empty label that is still drawn costs its padding, so the
    // item would keep the width of a countdown that is not running.
    var idle: Props = .{};
    const dim = try idle.argb(style.dim);
    try pomodoro.readingProps(&idle, "", dim);
    const idle_expected = [_][]const u8{
        "label=",
        "label.drawing=off",
        "label.color=0xff7c6f64",
        "icon.color=0xff7c6f64",
    };
    try std.testing.expectEqual(idle_expected.len, idle.slice().len);
    for (idle_expected, idle.slice()) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "a provider item is drawn only while its token is in the store" {
    const io = std.testing.io;
    const path = "/tmp/kxdesk-tests-usage.db";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        std.Io.Dir.deleteFileAbsolute(io, path ++ "-wal") catch {};
        std.Io.Dir.deleteFileAbsolute(io, path ++ "-shm") catch {};
    }

    var db = store.Store.open(io, path);
    defer db.close();

    // No token: every provider is off the bar, and every other item - which this
    // is not about - is not.
    try std.testing.expect(!items_usage.configured(io, &db, "neuralwatt"));
    try std.testing.expect(!items_usage.configured(io, &db, "openrouter"));
    try std.testing.expect(!items_usage.configured(io, &db, "opencode-go"));
    try std.testing.expect(!items_usage.configured(io, &db, "omp-pass"));
    try std.testing.expect(items_usage.configured(io, &db, "brew"));
    try std.testing.expect(items_usage.configured(io, &db, "opencode-go.rolling"));

    // A token, and only that provider's item is drawn. Whitespace is not a token:
    // an empty `state set` is a key that was cleared, not one that was given.
    try db.setText(io, "opencode-go.token", "sk-test");
    try std.testing.expect(items_usage.configured(io, &db, "opencode-go"));
    try std.testing.expect(!items_usage.configured(io, &db, "neuralwatt"));

    try db.setText(io, "neuralwatt.token", "  \t ");
    try std.testing.expect(!items_usage.configured(io, &db, "neuralwatt"));

    try db.setText(io, "omp-pass.token", "sk-omp-test");
    try std.testing.expect(items_usage.configured(io, &db, "omp-pass"));
    try std.testing.expect(items_usage.configured(io, &db, "omp-pass.weekly7d"));
    try std.testing.expect(!items_usage.configured(io, &db, "openrouter"));
}

test "zen keeps the collapsed bar's furniture and hides the rest" {
    // Spaces keep whole, the clock keeps, and everything the bar carries news in
    // is hidden - which is what makes zen opt-out: an item is hidden unless it is
    // named, and these are the only names.
    try std.testing.expect(zen.isKept("space.7"));
    try std.testing.expect(zen.isKept("calendar"));
    try std.testing.expect(zen.isKept("battery.ring"));
    try std.testing.expect(zen.isKept("pomodoro"));

    try std.testing.expect(!zen.isKept("cpu"));
    try std.testing.expect(!zen.isKept("net.down"));
    try std.testing.expect(!zen.isKept("net.up"));
    try std.testing.expect(!zen.isKept("net.link"));
    try std.testing.expect(!zen.isKept("brew"));
    try std.testing.expect(!zen.isKept("front_app.2"));

    // A provider's popup rows stay, its item does not: the rows are drawn inside
    // the popup and only while it is open, while the item is content zen hides.
    try std.testing.expect(zen.isKept("opencode-go.monthly"));
    try std.testing.expect(!zen.isKept("opencode-go"));
    try std.testing.expect(zen.isKept("omp-pass.weekly7d"));
    try std.testing.expect(!zen.isKept("omp-pass"));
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
// run beside the installed service: one base, both names derived from it. Empty
// or past what the buffers hold, the installed names stay - a truncated name is
// one nothing answers.
test "an environment base renames both bootstrap services" {
    defer {
        _ = unsetenv("KXDESK_BOOTSTRAP");
        bootstrap.resolve();
    }

    bootstrap.resolve();
    try std.testing.expectEqualStrings("org.kdressler.kxdesk", bootstrap.event);
    try std.testing.expectEqualStrings("org.kdressler.kxdesk.control", bootstrap.control);
    try std.testing.expect(!bootstrap.overridden);

    _ = setenv("KXDESK_BOOTSTRAP", "org.kdressler.kxdesk.probe", 1);
    bootstrap.resolve();
    try std.testing.expectEqualStrings("org.kdressler.kxdesk.probe", bootstrap.event);
    try std.testing.expectEqualStrings("org.kdressler.kxdesk.probe.control", bootstrap.control);
    try std.testing.expect(bootstrap.overridden);

    // 201 bytes, one past the longest base both names share a buffer with.
    var long: [201:0]u8 = @splat('x');
    _ = setenv("KXDESK_BOOTSTRAP", &long, 1);
    bootstrap.resolve();
    try std.testing.expectEqualStrings("org.kdressler.kxdesk", bootstrap.event);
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
        yabai_ops.WindowToggle.float_sticky_topmost,
        yabai_ops.wordToEnum(yabai_ops.WindowToggle, "float-sticky-topmost").?,
    );
    try std.testing.expectEqual(
        yabai_ops.WindowToggle.expose,
        yabai_ops.wordToEnum(yabai_ops.WindowToggle, "expose").?,
    );
    try std.testing.expectEqual(
        yabai_ops.FocusTarget.same_app,
        yabai_ops.wordToEnum(yabai_ops.FocusTarget, "same-app").?,
    );
    try std.testing.expectEqual(
        yabai_ops.Direction.west,
        yabai_ops.wordToEnum(yabai_ops.Direction, "west").?,
    );

    // A word that names no tag is nobody's tag, however close it looks.
    try std.testing.expect(yabai_ops.wordToEnum(yabai_ops.WindowToggle, "sideways") == null);
    try std.testing.expect(yabai_ops.wordToEnum(yabai_ops.Direction, "south-west") == null);
    try std.testing.expect(yabai_ops.wordToEnum(yabai_ops.WindowToggle, "exposed") == null);
}

// A window switch walks yabai's window list, and an application's auxiliary
// windows are in it: a help tag in flight, a sheet, an invisible
// `AXSystemDialog` panel, and the roleless entry yabai keeps while a window is
// replaced - the one it refuses to focus. Only the three subroles yabai's own
// `window_is_real` accepts, under the `AXWindow` role, are windows to land on.
test "only a standard, floating or dialog AXWindow is a real window" {
    const real = [_][]const u8{ "AXStandardWindow", "AXFloatingWindow", "AXDialog" };
    for (real) |subrole| {
        try std.testing.expect(yabai.isRealWindow(.{ .role = "AXWindow", .subrole = subrole }));
    }

    const auxiliary = [_]struct { role: []const u8, subrole: []const u8 }{
        .{ .role = "AXWindow", .subrole = "AXSystemDialog" },
        .{ .role = "AXWindow", .subrole = "AXUnknown" },
        .{ .role = "AXHelpTag", .subrole = "" },
        .{ .role = "AXSheet", .subrole = "AXStandardWindow" },
        .{ .role = "", .subrole = "" },
    };
    for (auxiliary) |window| {
        try std.testing.expect(!yabai.isRealWindow(.{ .role = window.role, .subrole = window.subrole }));
    }
}

test "the wm verb table and the registry's subcommands are the same list" {
    // The names exist twice - `Sub` carries no run function - so this is what
    // fails if either list gains, loses or renames an entry.
    const wm = cli.find("wm") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(yabai_ops.wm_verbs.len, wm.subcommands.len);

    for (wm.subcommands) |sub| {
        var found = false;
        for (yabai_ops.wm_verbs) |verb| {
            if (std.mem.eql(u8, verb.name, sub.name)) found = true;
        }
        try std.testing.expect(found);
    }
    for (yabai_ops.wm_verbs) |verb| {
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

test "the Mission Control fallback spells a bare ctrl+arrow, not ctrl+fn+arrow" {
    // `wm cycle-display-spaces` synthesizes ctrl+left/right when yabai will not
    // focus the neighbouring space, and which chord that is depends on the
    // engine's key table: `left` and `right` are in the literal group that
    // carries the implicit fn modifier, so `ctrl - left` would post ctrl+fn+left
    // - home, not Mission Control. The hex form has no implicit modifier, which
    // is why the call site spells the keycode.
    var parser = try skhd.Parser.init(std.testing.allocator, std.testing.io);
    defer parser.deinit();

    const hex = try parser.parseKeySpec("ctrl - 0x7B");
    try std.testing.expect(hex.flags.control);
    try std.testing.expect(!hex.flags.@"fn");
    try std.testing.expect(hex.key == 0x7B);

    const literal = try parser.parseKeySpec("ctrl - left");
    try std.testing.expect(literal.flags.@"fn");
}

test "the mode indicator follows the mode the engine reports" {
    // The indices are the ones the mode indicator takes; the names are the ones
    // `skhdrc` declares, and `default` is also what a reload's reset reports.
    try std.testing.expectEqualStrings("1", hotkey.indicatorFor("op").?);
    try std.testing.expectEqualStrings("2", hotkey.indicatorFor("wmode").?);
    try std.testing.expectEqualStrings("3", hotkey.indicatorFor("smode").?);
    try std.testing.expectEqualStrings("-", hotkey.indicatorFor("default").?);

    // A mode nobody colours is not an error: the config may declare modes of its
    // own, and the highlight simply stays as it was.
    try std.testing.expect(hotkey.indicatorFor("nav") == null);
    try std.testing.expect(hotkey.indicatorFor("bypass") == null);
}

// Pinned spellings of every leaf kind `props.write` flattens, in field order.
test "props.write spells every leaf kind the way the bar reads it" {
    var props: Props = .{};
    const green = try props.argb(theme.green);
    const cleared: ?[]const u8 = null;
    const width: ?u32 = 30;
    const anchor: config.Anchors = .bottom_center;
    const share: f64 = 0.85;
    try props.write(.{
        .text = "hello",
        .drawing = true,
        .count = 42,
        .share = share,
        .anchor = anchor,
        .bare = null,
        .cleared = cleared,
        .width = width,
        .nested = .{ .inner = "x" },
        .label = .{ .value = "hey" },
        .color = green,
    });

    const expected = [_][]const u8{
        "text=hello",
        "drawing=on",
        "count=42",
        "share=0.8500",
        "anchor=bottom_center",
        "bare=",
        "cleared=",
        "width=30",
        "nested.inner=x",
        "label=hey",
        "color=0xffb8bb27",
    };
    try std.testing.expectEqual(expected.len, props.slice().len);
    for (expected, props.slice()) |want, got| try std.testing.expectEqualStrings(want, got);
}

// The runtime and the comptime flatteners produce the same args for one node.
test "props.write and config.node flatten one node to the same args" {
    const runtime_node = .{
        .drawing = true,
        .count = 7,
        .text = "hi",
        .anchor = config.Anchors.center,
        .clear = null,
        .icon = .{ .value = "v", .badge = .{ .x_offset = 1, .y_offset = -1 } },
    };
    const compiled_node = .{
        .drawing = true,
        .count = 7,
        .text = "hi",
        .anchor = config.Anchors.center,
        .clear = null,
        .icon = .{ .value = "v", .badge = .{ .x_offset = 1, .y_offset = -1 } },
    };

    var runtime: Props = .{};
    try runtime.write(runtime_node);
    const compiled = config.node(compiled_node);

    const expected = [_][]const u8{
        "drawing=on",
        "count=7",
        "text=hi",
        "anchor=center",
        "clear=",
        "icon=v",
        "icon.badge.x_offset=1",
        "icon.badge.y_offset=-1",
    };
    try std.testing.expectEqual(expected.len, runtime.slice().len);
    for (expected, runtime.slice()) |want, got| try std.testing.expectEqualStrings(want, got);
    try expectArgs(compiled.args, &expected);
}

// `config.add` spells `--add <kind> <name> <position> [<width>]`, and an event
// takes neither position nor width.
test "config.add spells --add per kind" {
    var client = sb.Client.init(std.testing.allocator, sb.sketchybar_service);
    defer client.deinit();

    try config.add(&client, .item, "brew", "right", null);
    try config.add(&client, .graph, "net.down", "left", 60);
    try config.add(&client, .ring, "battery.ring", "right", 20);
    // Position and width are spelled anyway, but an event carries neither.
    try config.add(&client, .event, "system_woke", "right", 99);

    const expected = [_][]const u8{
        "--add",       "item",  "brew",     "right",
        "--add",       "graph", "net.down", "left",
        "60",          "--add", "ring",     "battery.ring",
        "right",       "20",    "--add",    "event",
        "system_woke",
    };
    try expectArgs(client.args.items, &expected);
}

// `config.subscribe` queues one `--subscribe <name> <events...>`, and an empty
// list queues nothing at all.
test "config.subscribe queues one --subscribe, or nothing when no events" {
    var client = sb.Client.init(std.testing.allocator, sb.sketchybar_service);
    defer client.deinit();

    try config.subscribe(&client, "brew", &.{});
    try std.testing.expectEqual(@as(usize, 0), client.args.items.len);

    try config.subscribe(&client, "brew", &.{ .@"mouse.clicked", .system_woke });
    const expected = [_][]const u8{ "--subscribe", "brew", "mouse.clicked", "system_woke" };
    try expectArgs(client.args.items, &expected);
}

// `config.move` spells `--move <item> before <anchor>` and `config.moveAfter`
// the same with `after`; `config.remove` spells `--remove <pattern>`.
test "config.move and config.remove spell their commands" {
    var client = sb.Client.init(std.testing.allocator, sb.sketchybar_service);
    defer client.deinit();

    try config.move(&client, "space.7", "space.3");
    try config.moveAfter(&client, "tern", "opencode-go");
    try config.remove(&client, "space.*");

    const expected = [_][]const u8{
        "--move",   "space.7", "before", "space.3",
        "--move",   "tern",    "after",  "opencode-go",
        "--remove", "space.*",
    };
    try expectArgs(client.args.items, &expected);
}

// A full `config.declare` item: the `script=`/`click_script=` clears coming
// before the node's own args is the reload-leak invariant, pinned.
test "config.declare queues add, set with the clears, helper, click script, subscribe" {
    var client = sb.Client.init(std.testing.allocator, sb.sketchybar_service);
    defer client.deinit();

    try config.declare(&client, .{
        .kind = .item,
        .name = "brew",
        .position = "right",
        .props = config.node(.{ .drawing = true, .icon = .{ .value = "B" } }),
        .helper = true,
        .click_script = "echo clicked",
        .events = &.{ .@"mouse.clicked", .system_woke },
    }, "org.kdressler.kxdesk.item.brew");

    const expected = [_][]const u8{
        "--add",       "item",   "brew",                                       "right",
        "--set",       "brew",   "script=",                                    "click_script=",
        "drawing=on",  "icon=B", "mach_helper=org.kdressler.kxdesk.item.brew", "click_script=echo clicked",
        "--subscribe", "brew",   "mouse.clicked",                              "system_woke",
    };
    try expectArgs(client.args.items, &expected);
}

// A `.event` declaration is exactly the bare `--add event <name>`.
test "config.declare for an event kind is only the --add" {
    var client = sb.Client.init(std.testing.allocator, sb.sketchybar_service);
    defer client.deinit();

    try config.declare(&client, .{ .kind = .event, .name = "system_woke" }, "org.kdressler.kxdesk");

    const expected = [_][]const u8{ "--add", "event", "system_woke" };
    try expectArgs(client.args.items, &expected);
}

// `style.badge` flattens to the one badge chip, and the font helpers spell
// SketchyBar's font specs.
test "style.badge flattens to the pinned badge chip args" {
    const cfg = config.node(.{ .icon = .{ .badge = style.badge } });
    const expected = [_][]const u8{
        "icon.badge.font=JetBrainsMono Nerd Font:Bold:9.0",
        "icon.badge.anchor=bottom_right",
        "icon.badge.x_offset=2",
        "icon.badge.y_offset=-1",
        "icon.badge.background.drawing=on",
        "icon.badge.background.color=0xff3c3836",
        "icon.badge.background.width=dynamic",
        "icon.badge.background.height=0",
        "icon.badge.background.corner_radius=6",
        "icon.badge.background.padding_left=1",
        "icon.badge.background.padding_right=1",
    };
    try expectArgs(cfg.args, &expected);

    try std.testing.expectEqualStrings("JetBrainsMono Nerd Font:Bold:9.0", style.mono(.Bold, 9));
    try std.testing.expectEqualStrings("sketchybar-app-font:Regular:14.0", style.app(14));
    try std.testing.expectEqual(@as(u32, 25), style.space_chip_height);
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
test "graphSlot sizes the room from the widest reading of the pair" {
    const load = style.Graph{
        .name = "cpu",
        .color = theme.green,
        .readout = true,
        .top = true,
        .air = false,
        .chars = style.load_readout_chars,
    };
    const top = style.graphSlot(load, false, true);

    try std.testing.expect(top.drawing);
    try std.testing.expectEqual(@as(u32, 51), top.padding_right);
    try std.testing.expectEqual(@as(u32, 49), top.badge.width);
    try std.testing.expectEqual(@as(i32, 0), top.badge.y_offset);
    try std.testing.expectEqual(@as(i32, 1), top.badge.x_offset);
    try std.testing.expectEqual(config.Anchors.bottom_left, top.badge.anchor);
    try std.testing.expectEqualStrings("right", top.badge.@"align");
    try std.testing.expect(!top.badge.background.drawing);

    // A reading in the bottom half is moved a reading's height down from the
    // middle, which is the only thing telling the two apart.
    try std.testing.expectEqual(@as(i32, -8), style.graphSlot(load, false, false).badge.y_offset);

    // The icon slot is declared, not left out, and switched off: it is what keeps
    // the bar's default icon padding off the item's left end.
    const icon = style.graphSlot(load, true, true);
    try std.testing.expect(!icon.drawing);
    try std.testing.expectEqual(@as(u32, 0), icon.padding_right);

    // A pair whose readings run longer keeps a character of air, and the room
    // grows with it.
    const rate = style.Graph{ .name = "net.down", .color = theme.blue, .readout = true };
    const air = style.graphSlot(rate, false, true);
    try std.testing.expectEqual(@as(u32, 35), air.padding_right);
    try std.testing.expectEqual(@as(u32, 33), air.badge.width);
    try std.testing.expectEqualStrings(style.mono(.Bold, 9), air.badge.font);
    try std.testing.expectEqualStrings(config.color(theme.blue), air.badge.color);
}

// `tern inspect --json` counts a pane as working when its program reports work,
// and a body from a Tern with no daemon - not a listing at all - counts nothing
// rather than zeroes. The inbox count comes from the window's own state, which a
// daemon alone cannot report.
test "the tern counts take working panes and the attention inbox" {
    const listing =
        \\{"sessions":[],"detached":[],"panes":[{"working":true},{"working":false},{"working":true}],"clients":[]}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const counts = items_tern.countListing(arena, listing) orelse return error.AnswerNotRead;
    try std.testing.expect(counts.answered);
    try std.testing.expectEqual(@as(u32, 2), counts.working);
    try std.testing.expectEqual(@as(u32, 0), counts.attention);

    try std.testing.expectEqual(
        @as(?items_tern.Counts, null),
        items_tern.countListing(arena, "tern inspect: no Tern is running (no session daemon on /tmp/tern.sock)"),
    );

    const state =
        \\{"ok":true,"tabs":[],"inbox":{"open":false,"count":3,"selected":null,"entries":[],"banners":[]}}
    ;
    try std.testing.expectEqual(@as(?u32, 3), items_tern.countInbox(arena, state));
    const not_state =
        \\{"ok":false,"error":"no window"}
    ;
    try std.testing.expectEqual(@as(?u32, null), items_tern.countInbox(arena, not_state));
}

// `hex status --json` names the selected model's language. An answer with no
// model, no language or no body at all shows nothing rather than a guess.
test "the Hex label is the language of the selected model" {
    const status =
        \\{"version":4,"status":"status","app_version":"3.5.0","model":{"id":"parakeet_v3","name":"Parakeet v3","language":"de"}}
    ;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try std.testing.allocator.dupe(u8, status);
    defer std.testing.allocator.free(body);

    // The body is freed as soon as the CLI's output is read, so the label must
    // not point into it; clobbering it is what an unowned string would show.
    const language = items_hex.languageOf(arena, body) orelse return error.LanguageNotRead;
    @memset(body, 'x');
    try std.testing.expectEqualStrings("de", language);
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        items_hex.languageOf(arena, "{\"version\":4,\"status\":\"status\",\"model\":null}"),
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        items_hex.languageOf(arena, "{\"model\":{\"id\":\"parakeet_v3\"}}"),
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        items_hex.languageOf(arena, "{\"error\":\"Hex isn't running\"}"),
    );
}

// A machine without Hex must not declare the item or start looking for it. The
// settings file is the signal: no file under HOME means no item.
test "the Hex item is unavailable without its settings file" {
    const io = std.testing.io;

    // The suite's other tests read the real HOME; put it back afterwards.
    var home_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const had_home = platform.kx_env("HOME", &home_buffer, home_buffer.len);
    var restore_buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
    const restore = if (had_home)
        std.mem.printSentinel(&restore_buffer, "{s}", .{std.mem.sliceTo(&home_buffer, 0)}, 0) catch null
    else
        null;
    defer if (restore) |path| {
        _ = setenv("HOME", path.ptr, 1);
    } else {
        _ = unsetenv("HOME");
    };

    var empty_buffer: [64]u8 = undefined;
    const empty_home = std.mem.printSentinel(
        &empty_buffer,
        "/tmp/kxdesk-tests-no-hex-{d}",
        .{std.c.getpid()},
        0,
    ) catch unreachable;
    _ = setenv("HOME", empty_home.ptr, 1);

    try std.testing.expect(!items_hex.available(io));
}

// An empty message is nothing to report, and it does not disturb what the guard
// remembers.
test "log.Once never reports an empty message" {
    var once = log.Once{};

    try std.testing.expect(!once.changed(""));
    try std.testing.expect(once.changed("kanata refused the message"));
    try std.testing.expect(!once.changed(""));
    try std.testing.expect(!once.changed("kanata refused the message"));
}

// A field named `value` collapses to its parent's key, so a two-level key whose
// last segment is `value` - the ring's share - is written as the field named for
// the whole key.
test "props.write spells a two-level key whose last segment is value" {
    var props: Props = .{};
    try props.write(.{
        .drawing = true,
        .@"ring.value" = @as(f64, 0.85),
        .ring = .{ .color = try props.argb(theme.red) },
    });

    const expected = [_][]const u8{ "drawing=on", "ring.value=0.8500", "ring.color=0xfffa4934" };
    try std.testing.expectEqual(expected.len, props.slice().len);
    for (expected, props.slice()) |want, got| try std.testing.expectEqualStrings(want, got);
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

    const granted = try grabber.parseReport(arena, grabberFrame(
        &buffer,
        \\{"type":"ok","grabber_version":"f359304","input_monitoring":"granted"}
    ));
    try std.testing.expectEqualStrings("f359304", granted.version);
    try std.testing.expectEqual(grabber.Report.Access.granted, granted.access);

    // A grabber built before the field existed: it can say what it is and nothing
    // about the grant, and `unknown` is what a caller must treat as "show the
    // panel".
    const older = try grabber.parseReport(arena, grabberFrame(
        &buffer,
        \\{"type":"ok","grabber_version":"e000001","extra":true}
    ));
    try std.testing.expectEqualStrings("e000001", older.version);
    try std.testing.expectEqual(grabber.Report.Access.unknown, older.access);

    // A word the pinned source grows later must not be mistaken for a grant.
    const future = try grabber.parseReport(arena, grabberFrame(
        &buffer,
        \\{"type":"ok","input_monitoring":"maybe"}
    ));
    try std.testing.expectEqual(grabber.Report.Access.unknown, future.access);

    try std.testing.expectError(error.GrabberRefused, grabber.parseReport(arena, grabberFrame(
        &buffer,
        \\{"type":"error","code":"version_mismatch"}
    )));
    try std.testing.expectError(error.MalformedReply, grabber.parseReport(arena, grabberFrame(
        &buffer,
        \\not json
    )));
    try std.testing.expectError(error.MalformedReply, grabber.parseReport(arena, &[_]u8{ 0, 0, 0 }));
}
