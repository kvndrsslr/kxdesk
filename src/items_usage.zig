//! Provider usage: what is left on NeuralWatt and on OpenRouter, and how much of
//! the OpenCode Go and omp pass subscriptions is spent.
//!
//! One background task runs `omp usage --json` on the brew item's slow cadence:
//! omp queries its own accounts, and its extensions supply NeuralWatt's rolling
//! windows and OpenRouter's balance.
//!
//! A provider omp reports no usage for is not drawn: the bar shows each balance,
//! each subscription's tightest window, and OpenRouter's balance alone.

const std = @import("std");

const exec = @import("exec.zig");
const log = @import("log.zig");
const Props = @import("props.zig").Props;
const sb = @import("sb.zig");
const style = @import("style.zig");
const theme = @import("theme.zig");

/// The items this refresh owns; `dispatch.zig` routes their events by these
/// names.
pub const neuralwatt_item = "neuralwatt";
pub const openrouter_item = "openrouter";
pub const opencode_item = "opencode-go";
pub const omp_pass_item = "omp-pass";

/// Where a click goes: each provider's own usage page.
pub const neuralwatt_url = "https://portal.neuralwatt.com/dashboard/usage";
pub const openrouter_url = "https://openrouter.ai/activity";
/// The console rather than the plan's own page: the console is where the three
/// windows are drawn, and the plan page is only what they are bought against.
pub const opencode_url = "https://opencode.ai/auth";
/// Stencil Cloud's console is where the omp pass windows and their resets are
/// drawn.
pub const omp_pass_url = "https://cloud.stencil.so/";

/// How often the providers are refreshed. What is left only changes when you
/// spend, and each cycle runs one `omp usage --json`.
pub const cadence_seconds: i64 = 300;

/// The shortest gap between two refreshes, so that the receive loop asking
/// twice while the first is still starting does not fetch everything twice.
const floor_seconds: i64 = 60;

/// When the last refresh ran, and so when the next is due. Zero until the first
/// one, which is what makes a daemon that has just started fetch immediately.
var last_refresh: i64 = 0;

/// Whether the schedule says a refresh is due.
pub fn due(io: std.Io) bool {
    return last_refresh == 0 or now(io) - last_refresh >= cadence_seconds;
}

/// Ask for a refresh now, whoever is asking. The `apply` that a bar runs on
/// startup uses this, so a restarted bar does not wait five minutes for numbers
/// whose labels it has just blanked.
pub fn invalidate() void {
    last_refresh = 0;
}

/// How long the receive loop may wait before this needs attention, in
/// milliseconds, following its convention that 0 means "nothing scheduled".
pub fn waitMs(io: std.Io) u32 {
    if (last_refresh == 0) return 1;
    const remaining = cadence_seconds - (now(io) - last_refresh);
    if (remaining <= 0) return 1;
    // Capped at a minute, so a machine that slept through the moment still
    // notices within a minute of waking rather than trusting arithmetic.
    return @intCast(@min(remaining * 1000, 60_000));
}

/// A window a popup reports: the suffix its item name carries, the label it is
/// drawn under, and the omp report limit that feeds it.
pub const Row = struct {
    suffix: []const u8,
    label: []const u8,
    /// The `limit.id` in the provider's `omp usage --json` report.
    limit_id: []const u8,
};

/// NeuralWatt's rolling spend windows, shortest first. The bar declares one item
/// per row from this list and the refresh fills each one, so the items that exist
/// and the readings that feed them cannot drift apart.
pub const neuralwatt_rows = [_]Row{
    .{ .suffix = "day", .label = "24h", .limit_id = "spend-24h" },
    .{ .suffix = "week", .label = "7d", .limit_id = "spend-7d" },
    .{ .suffix = "month", .label = "30d", .limit_id = "spend-30d" },
};

/// OpenCode Go's windows, in the order omp reports them: five rolling hours, the
/// week and the billing month, each a share of that window's own limit. The
/// suffix is the field's name in the response and the label is the console's word
/// for it, so a row and the number it shows are one word apart.
pub const opencode_rows = [_]Row{
    .{ .suffix = "rolling", .label = "5h", .limit_id = "rolling-5h" },
    .{ .suffix = "weekly", .label = "week", .limit_id = "weekly" },
    .{ .suffix = "monthly", .label = "month", .limit_id = "monthly" },
};

/// omp pass's two windows, in the order Stencil Cloud reports them: five rolling
/// hours and the week, each a share of its own limit. The suffix is the field's
/// name in the response and the label is the compact word the popup prints.
pub const omp_pass_rows = [_]Row{
    .{ .suffix = "rolling5h", .label = "5h", .limit_id = "stencil:5h" },
    .{ .suffix = "weekly7d", .label = "week", .limit_id = "stencil:7d" },
};

const Kind = enum { neuralwatt, openrouter, opencode, omp_pass };

/// One provider's bar item: its name, the omp provider whose report feeds it,
/// where a click goes, the colour its icon and popup rows carry, and the windows
/// its popup shows.
pub const Provider = struct {
    item: []const u8,
    /// The `provider` field of its report in `omp usage --json`.
    omp_id: []const u8,
    url: []const u8,
    color: theme.Color,
    /// Empty for a provider with no windows to report - which is also the item a
    /// hover has nothing to show for.
    rows: []const Row,
    /// Whether the item carries a ring. Its mark is then ringed - the glyph the
    /// ring draws inside it rather than the item's own icon - so the mark's colour
    /// belongs to the ring's marker, and there is an icon to keep clear.
    ringed: bool = false,
    kind: Kind,
};

/// Every provider item, in the order the bar draws them and the refresh fills
/// them. One entry per item, so a click, a hover and the rows under it are all
/// read off this table rather than matched by name in three files.
pub const providers = [_]Provider{
    .{
        .item = neuralwatt_item,
        .omp_id = "neuralwatt",
        .url = neuralwatt_url,
        .color = neuralwatt_color,
        .rows = &neuralwatt_rows,
        .kind = .neuralwatt,
    },
    .{
        .item = openrouter_item,
        .omp_id = "openrouter",
        .url = openrouter_url,
        .color = openrouter_color,
        .rows = &.{},
        .kind = .openrouter,
    },
    .{
        .item = opencode_item,
        .omp_id = "opencode-go",
        .url = opencode_url,
        .color = opencode_color,
        .rows = &opencode_rows,
        .ringed = true,
        .kind = .opencode,
    },
    .{
        .item = omp_pass_item,
        .omp_id = "stencil",
        .url = omp_pass_url,
        .color = omp_pass_color,
        .rows = &omp_pass_rows,
        .ringed = true,
        .kind = .omp_pass,
    },
};

/// The provider a bar item stands for, or null for any other item: what a click
/// opens, and whether a hover has a popup to show.
pub fn providerFor(item: []const u8) ?*const Provider {
    for (&providers) |*provider| {
        if (std.mem.eql(u8, provider.item, item)) return provider;
    }
    return null;
}

/// The colours the four items carry, so they are told apart at a glance.
const neuralwatt_color = theme.green;
const openrouter_color = theme.aqua;
const opencode_color = theme.orange;
const omp_pass_color = theme.blue;

/// One `omp usage --json` run, parsed only for the fields the bar reads.
const OmpUsage = struct {
    reports: []const Report = &.{},
    accountsWithoutUsage: []const Account = &.{},
};

const Report = struct {
    provider: []const u8 = "",
    limits: []const Limit = &.{},
};

const Limit = struct {
    id: []const u8 = "",
    window: ?LimitWindow = null,
    amount: Amount = .{},
};

const LimitWindow = struct {
    resetsAt: ?i64 = null,
};

const Amount = struct {
    used: ?f64 = null,
    limit: ?f64 = null,
    remaining: ?f64 = null,
    usedFraction: ?f64 = null,
};

const Account = struct {
    provider: []const u8 = "",
    usageAuthRejected: ?u16 = null,
};

/// Whether omp knows a credential for a provider without reporting usage for it:
/// no entry at all, a transient miss, or one omp rejected as unauthorized.
const AccountState = enum { none, transient, rejected };

fn accountState(usage: OmpUsage, omp_id: []const u8) AccountState {
    var seen = false;
    for (usage.accountsWithoutUsage) |account| {
        if (!std.mem.eql(u8, account.provider, omp_id)) continue;
        if (account.usageAuthRejected == null) return .transient;
        seen = true;
    }
    return if (seen) .rejected else .none;
}

fn findReport(usage: OmpUsage, omp_id: []const u8) ?Report {
    for (usage.reports) |report| {
        if (std.mem.eql(u8, report.provider, omp_id)) return report;
    }
    return null;
}

fn findLimit(report: Report, id: []const u8) ?Limit {
    for (report.limits) |limit| {
        if (std.mem.eql(u8, limit.id, id)) return limit;
    }
    return null;
}

/// The providers the last successful `omp usage --json` run reported, one bit
/// per entry in `providers`; what `configured` answers from.
var reported_mask = std.atomic.Value(u32).init(0);

fn bitAt(index: usize) u32 {
    return @as(u32, 1) << @intCast(index);
}

fn fetchOmpUsage(io: std.Io, arena: std.mem.Allocator) !OmpUsage {
    const omp = try exec.path(arena, "omp");
    const result = std.process.run(arena, io, .{
        .argv = &.{ omp, "usage", "--json" },
    }) catch return error.RequestFailed;

    const succeeded = switch (result.term) {
        .exited => |status| status == 0,
        else => false,
    };
    if (!succeeded) return error.OmpFailed;

    return std.json.parseFromSliceLeaky(OmpUsage, arena, result.stdout, .{
        .ignore_unknown_fields = true,
    }) catch return error.UnreadableResponse;
}

/// Refresh every provider from a single `omp usage --json` run.
pub fn refresh(io: std.Io, gpa: std.mem.Allocator) anyerror!void {
    const started_at = now(io);
    if (last_refresh != 0 and started_at - last_refresh < floor_seconds) return;
    last_refresh = started_at;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var client = sb.Client.init(gpa, sb.sketchybar_service);
    defer client.deinit();
    try client.connect();

    const previous_mask = reported_mask.load(.monotonic);
    const usage = fetchOmpUsage(io, arena) catch |err| {
        log.warn("usage: omp usage: {s}", .{@errorName(err)});
        // An account that was on the bar stays, dimmed: only the refresh failed.
        for (&providers, 0..) |*provider, index| {
            if (previous_mask & bitAt(index) != 0) stale(&client, provider.item) catch {};
        }
        return;
    };

    const when = now(io);
    var mask: u32 = 0;
    for (&providers, 0..) |*provider, index| {
        const bit = bitAt(index);
        const report = findReport(usage, provider.omp_id);
        const state = accountState(usage, provider.omp_id);
        if (report != null) {
            mask |= bit;
        } else if (state == .transient) {
            // A credential omp knows but could not fetch for yet: keep the item
            // where it was instead of taking it off the bar for one bad cycle.
            mask |= previous_mask & bit;
        }

        const outcome: anyerror!void = if (report) |found|
            updateProvider(&client, provider, found, when)
        else switch (state) {
            // A rejected credential and no credential at all have nothing to
            // meter: the item comes off the bar rather than sitting there dim.
            .rejected, .none => hide(&client, provider.item),
            .transient => if (previous_mask & bit != 0) stale(&client, provider.item) else hide(&client, provider.item),
        };
        outcome catch |err| {
            log.warn("{s} usage: {s}", .{ provider.item, @errorName(err) });
            stale(&client, provider.item) catch {};
        };
    }
    reported_mask.store(mask, .release);
}

fn updateProvider(client: *sb.Client, provider: *const Provider, report: Report, when: i64) !void {
    switch (provider.kind) {
        .neuralwatt => try updateNeuralwatt(client, report),
        .openrouter => try updateOpenrouter(client, report),
        .opencode => try updateOpencode(client, report, when),
        .omp_pass => try updateOmpPass(client, report, when),
    }
}

/// The Unix second a report window resets at, from the epoch milliseconds omp
/// carries. A missing, zero or negative instant gives no countdown.
fn resetSeconds(window: ?LimitWindow) ?i64 {
    const stamp = (window orelse return null).resetsAt orelse return null;
    if (stamp <= 0) return null;
    return @divFloor(stamp, 1000);
}

/// NeuralWatt's rolling windows use the percent `used` field; fall back to the
/// fraction when only that is present.
fn percentOf(limit: Limit) ?f64 {
    if (limit.amount.used) |used| {
        if (std.math.isFinite(used)) return used;
        return null;
    }
    const fraction = limit.amount.usedFraction orelse return null;
    if (!std.math.isFinite(fraction)) return null;
    return @max(0, fraction) * full_percent;
}

/// A limit's share used as a fraction of one, preferring the report's own
/// fraction and deriving it from used and limit when only those are present.
fn fractionOf(limit: Limit) ?f64 {
    if (limit.amount.usedFraction) |fraction| {
        if (std.math.isFinite(fraction)) return fraction;
    }
    const used = limit.amount.used orelse return null;
    const total = limit.amount.limit orelse return null;
    if (!(total > 0)) return null;
    const fraction = used / total;
    return if (std.math.isFinite(fraction)) fraction else null;
}

/// NeuralWatt: the credit balance and the three rolling spend windows from its
/// own summary.
fn updateNeuralwatt(client: *sb.Client, report: Report) !void {
    const credits = findLimit(report, "credits") orelse return error.UnreadableResponse;
    const remaining = credits.amount.remaining orelse return error.UnreadableResponse;
    if (!std.math.isFinite(remaining)) return error.UnreadableResponse;

    var text_buffers: [neuralwatt_rows.len][48]u8 = undefined;
    var texts: [neuralwatt_rows.len][]const u8 = undefined;
    for (neuralwatt_rows, &text_buffers, &texts) |row, *buffer, *text| {
        const limit = findLimit(report, row.limit_id) orelse return error.UnreadableResponse;
        const spent = limit.amount.used orelse return error.UnreadableResponse;
        if (!std.math.isFinite(spent)) return error.UnreadableResponse;
        text.* = try windowLabel(buffer, row, spent);
    }

    var money_buffer: [32]u8 = undefined;
    try publish(client, neuralwatt_item, .{
        .label = try money(&money_buffer, remaining),
        .mark_color = neuralwatt_color,
    }, &neuralwatt_rows, &texts);
}

/// OpenRouter: the credit balance, and nothing to hover: it has no window
/// endpoint to offer a normal key.
fn updateOpenrouter(client: *sb.Client, report: Report) !void {
    const credits = findLimit(report, "credits") orelse return error.UnreadableResponse;
    const remaining = credits.amount.remaining orelse return error.UnreadableResponse;
    if (!std.math.isFinite(remaining)) return error.UnreadableResponse;

    var money_buffer: [32]u8 = undefined;
    try publish(client, openrouter_item, .{
        .label = try money(&money_buffer, remaining),
        .mark_color = openrouter_color,
    }, &.{}, null);
}

/// OpenCode Go: the share of its tightest window under the mark, the month's own
/// share on the ring, and the three windows on hover.
///
/// A plan with no window left drops the label - there is no number left to give -
/// and reddens the ring and the mark.
fn updateOpencode(client: *sb.Client, report: Report, when: i64) !void {
    var windows: [opencode_rows.len]Window = undefined;
    for (opencode_rows, &windows) |row, *window| {
        const limit = findLimit(report, row.limit_id) orelse return error.UnreadableResponse;
        const percent = percentOf(limit) orelse return error.UnreadableResponse;
        window.* = .{
            .percent = percent,
            .resetsAt = resetSeconds(limit.window),
        };
    }
    const reading = face(windows) orelse return error.UnreadableResponse;

    var text_buffers: [opencode_rows.len][64]u8 = undefined;
    var texts: [opencode_rows.len][]const u8 = undefined;
    for (windows, opencode_rows, &text_buffers, &texts) |window, row, *buffer, *text| {
        text.* = try opencodeRow(buffer, row, window.percent.?, window.resetsAt, when);
    }

    var percent_buffer: [32]u8 = undefined;
    try publish(client, opencode_item, .{
        .label = try shareText(&percent_buffer, reading.label),
        // A window at its limit is what the mark and its ring say, since it is the
        // state the next request runs into; the identity colour is for a plan with
        // room.
        .mark_color = if (reading.spent) theme.red else opencode_color,
        .label_drawn = !reading.spent,
        .ring = .{
            .share = reading.ring / 100,
            .color = ringColor(reading.spent, reading.ring),
        },
    }, &opencode_rows, &texts);
}

/// omp pass: the share of its tightest window under the Stencil mark, the week's
/// own share on the ring, and both windows on hover.
fn updateOmpPass(client: *sb.Client, report: Report, when: i64) !void {
    var gauges: [omp_pass_rows.len]Gauge = undefined;
    for (omp_pass_rows, &gauges) |row, *gauge| {
        const limit = findLimit(report, row.limit_id) orelse return error.UnreadableResponse;
        const fraction = fractionOf(limit) orelse return error.UnreadableResponse;
        gauge.* = .{
            .usedFraction = fraction,
            .resetsAt = resetSeconds(limit.window),
        };
    }
    const reading = ompPassFace(gauges) orelse return error.UnreadableResponse;

    var text_buffers: [omp_pass_rows.len][64]u8 = undefined;
    var texts: [omp_pass_rows.len][]const u8 = undefined;
    for (gauges, omp_pass_rows, &text_buffers, &texts) |gauge, row, *buffer, *text| {
        text.* = try ompPassRow(buffer, row, gauge.usedFraction.?, gauge.resetsAt, when);
    }

    var percent_buffer: [32]u8 = undefined;
    try publish(client, omp_pass_item, .{
        .label = try percentText(&percent_buffer, reading.label),
        .mark_color = if (reading.spent) theme.red else omp_pass_color,
        .label_drawn = !reading.spent,
        .ring = .{
            .share = @min(@max(reading.ring, 0), full_percent) / full_percent,
            .color = ringColor(reading.spent, reading.ring),
        },
    }, &omp_pass_rows, &texts);
}

/// What a ringed subscription item says on its own line, read off its windows.
pub const Face = struct {
    /// The tightest window's share, which is the number under the icon.
    label: f64,
    /// The longest window's share, which is what the ring is filled to.
    ring: f64,
    /// Whether any window is at its limit. That drops the label - the ring is
    /// still worth reading, and the number would only repeat it - and reddens the
    /// icon, since what has run out is what stops the next request.
    spent: bool,
};

/// Read the three windows - in `opencode_rows` order - into the item's own line.
///
/// Null for a window the endpoint reported without a number: that is a response
/// that cannot be shown, because zero spent and nothing said are not the same
/// answer.
pub fn face(windows: [opencode_rows.len]Window) ?Face {
    var tightest: f64 = 0;
    var monthly: f64 = 0;
    var spent = false;

    for (windows, 0..) |window, index| {
        const share = window.percent orelse return null;
        tightest = @max(tightest, share);
        spent = spent or share >= full_percent;
        // The month is the last of the three, and the window the ring carries.
        if (index == windows.len - 1) monthly = share;
    }

    return .{ .label = tightest, .ring = monthly, .spent = spent };
}

/// The ring's colour: the red of a plan that is spent, and otherwise the longer
/// window's own bracket - green while half of it is left, yellow to four fifths,
/// orange past that. The longer window at its limit is spent too, so the top
/// bracket is the eighty-to-ninety-nine range the red does not cover.
pub fn ringColor(spent: bool, longer: f64) theme.Color {
    if (spent) return theme.red;
    if (longer < 50) return theme.green;
    if (longer < 80) return theme.yellow;
    return theme.orange;
}

/// A share at its limit: the point a window is spent, and the point the month is
/// at the top of the ring's brackets.
const full_percent: f64 = 100;

/// One window of the Go plan's usage: the share of it that is spent, and the
/// Unix second it resets. `percent` is null rather than zero when the report
/// names a window without a number: a window it says nothing about is not an
/// unspent one.
pub const Window = struct {
    percent: ?f64 = null,
    resetsAt: ?i64 = null,
};

/// One omp pass window as the omp report carries it: the share of its own limit
/// that is spent (`usedFraction`, from zero to one) and the Unix second it
/// resets. Null rather than zero for a window the report leaves out: a window it
/// says nothing about is not an unspent one.
pub const Gauge = struct {
    usedFraction: ?f64 = null,
    resetsAt: ?i64 = null,
};

/// Read omp pass's two gauges - in `omp_pass_rows` order - into the ringed
/// item's own line. `Face.label` is the tightest window's share in percent and
/// `Face.ring` is the longer, weekly window's share, which the ring carries.
pub fn ompPassFace(windows: [omp_pass_rows.len]Gauge) ?Face {
    var tightest: f64 = 0;
    var weekly: f64 = 0;
    var spent = false;

    for (windows, 0..) |window, index| {
        const fraction = window.usedFraction orelse return null;
        if (!std.math.isFinite(fraction)) return null;
        const percent = @max(0, fraction) * full_percent;
        tightest = @max(tightest, percent);
        spent = spent or percent >= full_percent;
        // The week is the last of the two, and the window the ring carries.
        if (index == windows.len - 1) weekly = percent;
    }

    return .{ .label = tightest, .ring = weekly, .spent = spent };
}

/// What one Go popup row says: the window, the share of it that is spent, and -
/// when the report carries one - how long is left of it.
pub fn opencodeRow(
    buffer: []u8,
    row: Row,
    percent: f64,
    resets_at: ?i64,
    when: i64,
) ![]const u8 {
    var percent_buffer: [32]u8 = undefined;
    const spent = try percentText(&percent_buffer, percent);
    const reset = if (resets_at) |stamp| (if (stamp > 0) stamp else null) else null;
    return windowRow(buffer, row, spent, reset, when);
}

/// What one omp pass popup row says: the window, the share of it that is spent,
/// and - when the report carries one - how long is left of it.
pub fn ompPassRow(
    buffer: []u8,
    row: Row,
    fraction: f64,
    resets_at: ?i64,
    when: i64,
) ![]const u8 {
    var percent_buffer: [32]u8 = undefined;
    const spent = try fractionText(&percent_buffer, fraction);
    const reset = if (resets_at) |stamp| (if (stamp > 0) stamp else null) else null;
    return windowRow(buffer, row, spent, reset, when);
}

/// One row's label and share, followed by the countdown when the reset instant
/// can be read.
fn windowRow(
    buffer: []u8,
    row: Row,
    share: []const u8,
    instant: ?i64,
    when: i64,
) ![]const u8 {
    const reset = instant orelse return std.fmt.bufPrint(buffer, "{s} {s}", .{ row.label, share });

    var countdown_buffer: [24]u8 = undefined;
    const left = try countdown(&countdown_buffer, reset - when);
    return std.fmt.bufPrint(buffer, "{s} {s} · resets in {s}", .{ row.label, share, left });
}

/// A share of a limit, as the endpoint reports it: whole percents, with a decimal
/// only if it ever sends one.
fn shareText(buffer: []u8, percent: f64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{d}%", .{percent});
}

/// A share of a limit as a percent, from the fraction Stencil Cloud reports:
/// floored to a tenth so a window that has not reached its limit never reads as
/// if it had, and trimmed to whole percents when the tenth is zero.
fn fractionText(buffer: []u8, fraction: f64) ![]const u8 {
    return percentText(buffer, @max(0, fraction) * full_percent);
}

/// A percent as the omp pass items print it: tenths floored, whole percents
/// trimmed of their `.0`.
fn percentText(buffer: []u8, percent: f64) ![]const u8 {
    const tenths: i64 = @intFromFloat(@floor(@max(0, percent) * 10 + 1e-9));
    if (@rem(tenths, 10) == 0) return std.fmt.bufPrint(buffer, "{d}%", .{@divTrunc(tenths, 10)});
    return std.fmt.bufPrint(buffer, "{d}.{d}%", .{ @divTrunc(tenths, 10), @rem(tenths, 10) });
}

/// How long is left of a window, in the two coarsest units that describe it: days
/// and hours, hours and minutes, or minutes alone. Rounded up, so a window that
/// closes in seconds reads as a minute rather than as nothing, and never
/// negative, since an instant in the past is a window that has already reset.
fn countdown(buffer: []u8, seconds: i64) ![]const u8 {
    const minutes = @divTrunc(@max(0, seconds) + 59, 60);
    if (minutes < 60) return std.fmt.bufPrint(buffer, "{d}m", .{minutes});

    const hours = @divTrunc(minutes, 60);
    if (hours < 24) return std.fmt.bufPrint(buffer, "{d}h {d}m", .{ hours, minutes % 60 });

    return std.fmt.bufPrint(buffer, "{d}d {d}h", .{ @divTrunc(hours, 24), hours % 24 });
}

/// What one provider's item says on its own line: the label under its mark, the
/// colour of that mark, and - for the one provider whose item carries one - the
/// ring around it.
const Reading = struct {
    label: []const u8,
    /// The colour of the provider's mark: its icon glyph, or the glyph inside a
    /// ringed mark's ring. Red once nothing is left, dimmed by a failed refresh.
    mark_color: theme.Color,
    /// Whether the label is drawn at all. Only a ringed item ever hides it, so
    /// only that one states it: the other two have nothing else to say what is
    /// left.
    label_drawn: bool = true,
    /// Absent for a provider with no ring.
    ring: ?Ring = null,
};

/// The ring around a mark: the share of it that is filled, and its colour.
const Ring = struct {
    share: f64,
    color: theme.Color,
};

/// Colour a provider item's mark, which is where its state is read: the glyph the
/// ring draws inside a ringed item, or the item's own icon.
fn writeMark(props: *Props, item: []const u8, color: theme.Color) !void {
    const ringed = if (providerFor(item)) |provider| provider.ringed else false;
    if (ringed) {
        try props.write(.{ .ring = .{ .marker = .{ .color = try props.argb(color) } } });
    } else {
        try props.write(.{ .icon = .{ .color = try props.argb(color) } });
    }
}

/// Fill in what one provider's item says on its own line: the label under its
/// mark, the colour of that mark, and - for a mark that is ringed - the ring's
/// share, its colour, and whether the label is drawn at all.
pub fn lineProps(props: *Props, item: []const u8, reading: Reading) !void {
    // A reading puts the item back: a provider omp stopped reporting was taken off
    // the bar, and one it reports again belongs on it.
    try props.write(.{ .drawing = true, .label = reading.label });
    // Order matters on the wire, and a node runs to its own end: the mark's colour
    // is its own run, between the label's keys and the ring's.
    try writeMark(props, item, reading.mark_color);
    if (reading.ring) |ring| {
        try props.write(.{ .label = .{ .drawing = reading.label_drawn } });
        // Four decimals: a share the report sends with a decimal is worth a tenth
        // of a percent on the ring. `ring.value` is a dotted leaf, since a field
        // named `value` collapses to the ring's own key.
        try props.write(.{
            .@"ring.value" = ring.share,
            .ring = .{ .color = try props.argb(ring.color) },
        });
    }
}

/// Show one provider's reading on the bar, and its windows in the popup.
///
/// `texts` is one text per entry in `rows_list` - what that row says once the
/// item's placeholder is replaced - or null for a provider that has no windows to
/// report and so no rows to write.
fn publish(
    client: *sb.Client,
    item: []const u8,
    reading: Reading,
    rows_list: []const Row,
    texts: ?[]const []const u8,
) !void {
    var props: Props = .{};
    try lineProps(&props, item, reading);
    try client.set(item, props.slice());

    // A provider without windows has no rows to write: OpenRouter's popup is
    // empty by nature, so it has none.
    const readings = texts orelse {
        try client.commit();
        return;
    };
    std.debug.assert(readings.len == rows_list.len);

    for (readings, rows_list) |text, row| {
        var name_buffer: [48]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "{s}.{s}", .{ item, row.suffix });

        var row_props: Props = .{};
        try row_props.write(.{ .label = text });
        try client.set(name, row_props.slice());
    }

    try client.commit();
}

/// Take a provider's item off the bar: omp reports no usage for it, so there is
/// no reading to show. Nothing else is touched - the label keeps whatever it had,
/// so an account added later shows a number the moment the refresh answers.
fn hide(client: *sb.Client, item: []const u8) !void {
    var props: Props = .{};
    try props.write(.{ .drawing = false });
    try client.set(item, props.slice());
    try client.commit();
}

/// A refresh that failed leaves the last number where it was - it is still the
/// last thing omp said - and dims the mark, so a reading that has stopped being
/// refreshed cannot pass for a fresh one.
fn stale(client: *sb.Client, item: []const u8) !void {
    var props: Props = .{};
    try props.write(.{ .drawing = true });
    try writeMark(&props, item, style.dim);
    try client.set(item, props.slice());
    try client.commit();
}

/// What a popup row says: the window it covers, and what was spent across it.
fn windowLabel(buffer: []u8, row: Row, spent_usd: f64) ![]const u8 {
    var money_buffer: [32]u8 = undefined;
    return std.fmt.bufPrint(buffer, "{s} {s}", .{ row.label, try money(&money_buffer, spent_usd) });
}

/// Cents for a balance, and a third decimal for the sums a single day of
/// requests adds up to.
fn money(buffer: []u8, amount: f64) ![]const u8 {
    if (amount < 1) return std.fmt.bufPrint(buffer, "${d:.3}", .{amount});
    return std.fmt.bufPrint(buffer, "${d:.2}", .{amount});
}

/// Whether omp's last usage run reported this provider, which is what says
/// whether its item belongs on the bar at all. Every other item answers true:
/// this is only about the providers.
pub fn configured(item: []const u8) bool {
    for (&providers, 0..) |*provider, index| {
        if (std.mem.eql(u8, provider.item, item)) {
            return reported_mask.load(.monotonic) & bitAt(index) != 0;
        }
    }
    return true;
}

/// Seconds since the epoch.
fn now(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
}
