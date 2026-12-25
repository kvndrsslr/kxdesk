//! Window, workspace and display verbs over OmniWM's native IPC surface.
//!
//! Each verb keeps the name the key bindings and the help already use; where
//! OmniWM has no exact counterpart the nearest action is chosen:
//!
//!   * `bsp` and `dwindle` select OmniWM's dwindle layout, `stack` and `niri`
//!     its niri columns, and `float` toggles the focused window's floating state;
//!   * `window-swap` and `window-warp` both move the focused window in the
//!     layout's own direction;
//!   * `space-rotate` toggles the Dwindle split orientation;
//!   * `window-fill-display` expands the Niri container to full primary span or
//!     toggles managed fullscreen in Dwindle.

const std = @import("std");

const Context = @import("context.zig").Context;
const exec = @import("exec.zig");
const log = @import("log.zig");
const omniwm = @import("omniwm.zig");
const platform = @import("platform.zig");

/// The four directions the verbs take, in the yabai vocabulary the bindings use.
pub const Direction = enum {
    west,
    south,
    north,
    east,

    pub fn name(self: Direction) []const u8 {
        return @tagName(self);
    }

    pub fn omni(self: Direction) []const u8 {
        return switch (self) {
            .west => "left",
            .east => "right",
            .north => "up",
            .south => "down",
        };
    }
};

/// The layout words the bindings pass. `bsp`/`dwindle` select OmniWM's dwindle
/// layout, `stack`/`niri` select its niri layout, and `float` toggles the
/// focused window's floating state.
pub const Layout = enum { bsp, stack, float, niri, dwindle };

/// What `window-focus` focuses: the previous window, or the next window of the
/// focused window's application.
pub const FocusTarget = enum { recent, same_app };

/// One of the window states `window-toggle` toggles.
pub const WindowToggle = enum {
    zoom_fullscreen,
    native_fullscreen,
    expose,
    float_sticky_topmost,
};

fn ignoreNoChange(result: anyerror!void) !void {
    result catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
}

/// A CLI word as the enum tag it names, `-` and `_` spelling the same word.
pub fn wordToEnum(comptime T: type, word: []const u8) ?T {
    const info = @typeInfo(T).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (eqlLoose(name, word)) return @fromBackingInt(value);
    }
    return null;
}

/// A tag name with `_` spelled as the CLI's `-`, at compile time.
pub fn hyphenTags(comptime T: type) [@typeInfo(T).@"enum".field_names.len][]const u8 {
    const tags = comptime blk: {
        const names_info = @typeInfo(T).@"enum".field_names;
        var names: [names_info.len][]const u8 = undefined;
        for (names_info, 0..) |name, position| {
            names[position] = hyphenated(name);
        }
        break :blk names;
    };
    return tags;
}

fn hyphenated(comptime name: []const u8) []const u8 {
    const frozen = comptime blk: {
        var out: [name.len]u8 = undefined;
        for (name, 0..) |character, position| {
            out[position] = if (character == '_') '-' else character;
        }
        break :blk out;
    };
    return &frozen;
}

fn eqlLoose(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (spelled(left) != spelled(right)) return false;
    }
    return true;
}

fn spelled(character: u8) u8 {
    return if (character == '-') '_' else character;
}

fn wordArg(comptime T: type, args: []const []const u8, arg_index: usize) !T {
    if (arg_index >= args.len) return error.MissingArgument;
    return wordToEnum(T, args[arg_index]) orelse error.InvalidValue;
}

fn numberArg(comptime T: type, args: []const []const u8, arg_index: usize) !T {
    if (arg_index >= args.len) return error.MissingArgument;
    return std.fmt.parseInt(T, args[arg_index], 10) catch error.InvalidValue;
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |argument| {
        if (std.mem.eql(u8, argument, flag)) return true;
    }
    return false;
}

/// The focused workspace's layout, from the workspaces snapshot.
fn activeLayout(arena: std.mem.Allocator, client: *omniwm.Client) []const u8 {
    const workspaces = client.queryWorkspaces(arena) catch return "niri";
    for (workspaces) |workspace| {
        if (workspace.isCurrent orelse false) return workspace.layout orelse "niri";
    }
    for (workspaces) |workspace| {
        if (workspace.isFocused orelse false) return workspace.layout orelse "niri";
    }
    return "niri";
}

/// Displays in OmniWM's monitor-cycle order: left to right, then top to bottom.
fn sortedDisplays(arena: std.mem.Allocator, client: *omniwm.Client) ![]omniwm.Display {
    const displays = try client.queryDisplays(arena);
    const copy = try arena.dupe(omniwm.Display, displays);
    std.mem.sort(omniwm.Display, copy, {}, lessDisplay);
    return copy;
}

fn lessDisplay(_: void, a: omniwm.Display, b: omniwm.Display) bool {
    const ax = if (a.frame) |frame| frame.x else 0;
    const bx = if (b.frame) |frame| frame.x else 0;
    if (ax != bx) return ax < bx;
    const am = if (a.frame) |frame| frame.y + frame.height else 0;
    const bm = if (b.frame) |frame| frame.y + frame.height else 0;
    return am > bm;
}

/// Cycle focus through the active workspace's windows. Niri has a linear
/// workspace traversal; Dwindle steps through the focused group's windows.
pub fn cycleSpaceWindows(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const reverse = hasFlag(args, "--reverse");
    const layout = activeLayout(context.arena, context.omniwm);

    if (std.mem.eql(u8, layout, "dwindle")) {
        ignoreNoChange(context.omniwm.commandNoArgs(
            context.arena,
            if (reverse) "focus-window-up-or-bottom" else "focus-window-down-or-top",
        )) catch |err| switch (err) {
            error.OmniwmNoChange => {},
            else => return err,
        };
        return "";
    }

    ignoreNoChange(context.omniwm.commandNoArgs(
        context.arena,
        if (reverse) "focus-down-or-left" else "focus-up-or-right",
    )) catch |err| switch (err) {
        error.OmniwmNoChange => return "",
        error.OmniwmLayoutMismatch => {
            ignoreNoChange(context.omniwm.commandNoArgs(
                context.arena,
                if (reverse) "focus-window-up-or-bottom" else "focus-window-down-or-top",
            )) catch |fallback_err| switch (fallback_err) {
                error.OmniwmNoChange => {},
                else => return fallback_err,
            };
            return "";
        },
        else => return err,
    };
    return "";
}

/// Move focus to the neighbouring workspace on the current monitor.
pub fn cycleDisplaySpaces(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const reverse = hasFlag(args, "--reverse");
    ignoreNoChange(context.omniwm.commandNoArgs(
        context.arena,
        if (reverse) "switch-workspace-previous" else "switch-workspace-next",
    )) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Move focus to the neighbouring display in OmniWM's cycle order.
pub fn cycleDisplays(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const reverse = hasFlag(args, "--reverse");
    ignoreNoChange(context.omniwm.commandNoArgs(
        context.arena,
        if (reverse) "focus-monitor-previous" else "focus-monitor-next",
    )) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Focus a workspace named by one of the comma-separated labels. A match on the
/// currently focused monitor wins; otherwise the last matching workspace by
/// number, mirroring yabai's old selection rule.
pub fn switchWorkspace(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const arena = context.arena;
    if (args.len < 2) return error.MissingArgument;

    const wanted = try parseLabels(args[1], arena);
    if (wanted.len == 0) return "";

    const workspaces = try context.omniwm.queryWorkspaces(arena);
    const active = context.omniwm.queryActiveWorkspace(arena) catch omniwm.ActiveWorkspace{};
    const active_display_id = if (active.display) |display| display.id else "";

    var on_active_display: ?omniwm.Workspace = null;
    var last_match: ?omniwm.Workspace = null;

    for (workspaces) |workspace| {
        const raw = workspace.rawName orelse continue;
        const display_name = workspace.displayName orelse raw;
        if (!isSelected(wanted, raw) and !isSelected(wanted, display_name)) continue;

        const workspace_display_id = if (workspace.display) |display| display.id else "";
        if (active_display_id.len > 0 and std.mem.eql(u8, workspace_display_id, active_display_id)) {
            on_active_display = workspace;
        }
        if (last_match == null or (workspace.number orelse 0) >= (last_match.?.number orelse 0)) {
            last_match = workspace;
        }
    }

    const chosen = on_active_display orelse last_match orelse return "";
    const raw_name = chosen.rawName orelse return error.InvalidValue;
    if (std.fmt.parseInt(u32, raw_name, 10)) |number| {
        ignoreNoChange(context.omniwm.commandWorkspaceNumber(arena, "switch-workspace-anywhere", number)) catch |err| switch (err) {
            error.OmniwmNoChange => {},
            else => return err,
        };
    } else |_| {
        ignoreNoChange(context.omniwm.workspaceFocus(arena, raw_name)) catch |err| switch (err) {
            error.OmniwmNoChange => {},
            else => return err,
        };
    }
    return "";
}

/// Every workspace's display name, one per line, in workspace-number order.
pub fn spaceLabels(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    const arena = context.arena;

    const workspaces = try context.omniwm.queryWorkspaces(arena);
    const copy = try arena.dupe(omniwm.Workspace, workspaces);
    std.mem.sort(omniwm.Workspace, copy, {}, lessWorkspaceNumber);

    var labels: std.ArrayList([]const u8) = .empty;
    for (copy) |workspace| {
        const label = workspace.displayName orelse workspace.rawName orelse continue;
        if (label.len == 0) continue;
        if (isSelected(labels.items, label)) continue;
        try labels.append(arena, label);
    }
    return std.mem.join(arena, "\n", labels.items) catch return error.OutOfMemory;
}

fn lessWorkspaceNumber(_: void, a: omniwm.Workspace, b: omniwm.Workspace) bool {
    const an = a.number orelse std.math.maxInt(u32);
    const bn = b.number orelse std.math.maxInt(u32);
    if (an != bn) return an < bn;
    return std.mem.lessThan(u8, a.rawName orelse "", b.rawName orelse "");
}

/// Verify OmniWM IPC is reachable; OmniWM owns its own rule definitions in
/// settings.luau, so there is no kxdesk-managed settings table left to assert.
pub fn applySettings(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    try context.omniwm.ping(context.arena);
    return "";
}

/// Re-apply OmniWM's persisted rules to every managed window, the nearest
/// replacement for re-provisioning yabai's managed rules.
pub fn refreshRules(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    const arena = context.arena;
    const windows = try context.omniwm.queryWindows(arena);
    for (windows) |window| {
        const id = window.id orelse continue;
        context.omniwm.ruleApplyToWindow(arena, id) catch |err| switch (err) {
            error.OmniwmNoChange => {},
            else => log.warn("rule apply failed for {s}: {s}", .{ id, @errorName(err) }),
        };
    }
    return "";
}

/// Show or hide OmniWM's own workspace bar on the interaction monitor. The bar
/// stays configured and running; this is OmniWM's runtime visibility toggle, so
/// flipping it again restores the bar without touching settings.luau.
pub fn omniwmBarToggle(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    ignoreNoChange(context.omniwm.commandNoArgs(context.arena, "toggle-workspace-bar")) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Black out every display but the focused window's.
pub fn blackout(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    const arena = context.arena;

    var socket_buffer: [128]u8 = undefined;
    const socket = try std.fmt.bufPrintSentinel(
        &socket_buffer,
        "/tmp/kxdesk-blackout-{d}.sock",
        .{platform.kx_uid()},
        0,
    );
    if (platform.kx_blackout_stop(socket.ptr)) return "";

    var display_id: u32 = 0;
    if (context.omniwm.queryFocusedWindow(arena) catch null) |window| {
        if (window.display) |display| {
            var name_buffer: [256]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&name_buffer, "{s}", .{display.name}, 0)) |name| {
                _ = platform.kx_display_id_by_name(name.ptr, &display_id);
            } else |_| {}
        }
    }
    if (display_id == 0) {
        const displays = context.omniwm.queryDisplays(arena) catch return error.OmniwmUnavailable;
        for (displays) |display| {
            if (!(display.isMain orelse false)) continue;
            const name = display.name orelse continue;
            var name_buffer: [256]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&name_buffer, "{s}", .{name}, 0)) |terminated| {
                _ = platform.kx_display_id_by_name(terminated.ptr, &display_id);
            } else |_| {}
            break;
        }
    }
    if (display_id == 0) return error.OmniwmNotFound;

    var executable_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (!platform.kx_self_path(&executable_buffer, executable_buffer.len)) return error.LaunchFailed;
    const executable = std.mem.sliceTo(&executable_buffer, 0);

    var id_buffer: [16]u8 = undefined;
    const id_argument = try std.fmt.bufPrint(&id_buffer, "{d}", .{display_id});
    try exec.spawn(context.io, arena, &.{
        executable,
        "__blackout",
        id_argument,
        socket,
    });
    return "";
}

/// Move the focused window in the named direction, with OmniWM's layout-aware
/// moving semantics.
pub fn windowSwap(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const direction = try wordArg(Direction, args, 1);
    ignoreNoChange(context.omniwm.commandDirection(context.arena, "move", direction.omni())) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Nearest mapping for yabai's warp: OmniWM's directional move.
pub fn windowWarp(context: *Context, args: []const []const u8) anyerror![]const u8 {
    return windowSwap(context, args);
}

/// Move the focused window to the active workspace of the numbered display.
pub fn windowToDisplay(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const arena = context.arena;
    const number = try numberArg(u8, args, 1);
    if (number == 0) return error.InvalidValue;

    const displays = try sortedDisplays(arena, context.omniwm);
    if (number > displays.len) return error.InvalidValue;
    const target = displays[number - 1];

    const target_raw: []const u8 = if (target.activeWorkspace) |workspace|
        workspace.rawName
    else blk: {
        const workspaces = try context.omniwm.queryWorkspaces(arena);
        for (workspaces) |workspace| {
            if (workspace.display) |display| {
                if (std.mem.eql(u8, display.id, target.id)) {
                    if (workspace.isVisible orelse false) break :blk workspace.rawName orelse continue;
                }
            }
        }
        return error.OmniwmNotFound;
    };

    const focused = (try context.omniwm.queryFocusedWindow(arena)) orelse return error.OmniwmNoFocusedWindow;
    const window_id = focused.id orelse return error.OmniwmNoFocusedWindow;
    try context.omniwm.windowMoveToWorkspace(arena, window_id, target_raw);
    return "";
}

/// Focus the numbered display in OmniWM's monitor-cycle order.
pub fn displayFocus(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const arena = context.arena;
    const number = try numberArg(u8, args, 1);
    if (number == 0) return error.InvalidValue;

    const displays = try sortedDisplays(arena, context.omniwm);
    if (number > displays.len) return error.InvalidValue;

    const focused = context.omniwm.queryFocusedMonitor(arena) catch omniwm.FocusedMonitor{};
    const active = context.omniwm.queryActiveWorkspace(arena) catch omniwm.ActiveWorkspace{};
    const current_id = if (focused.display) |display|
        display.id
    else if (active.display) |display|
        display.id
    else
        return "";

    var current_index: usize = 0;
    for (displays, 0..) |display, index| {
        if (std.mem.eql(u8, display.id, current_id)) {
            current_index = index;
            break;
        }
    }
    const target_index: usize = number - 1;
    if (target_index == current_index) return "";

    const count = displays.len;
    const forward = (target_index + count - current_index) % count;
    const backward = count - forward;

    if (forward <= backward) {
        var step: usize = 0;
        while (step < forward) : (step += 1) {
            ignoreNoChange(context.omniwm.commandNoArgs(arena, "focus-monitor-next")) catch |err| switch (err) {
                error.OmniwmNoChange => break,
                else => return err,
            };
        }
    } else {
        var step: usize = 0;
        while (step < backward) : (step += 1) {
            ignoreNoChange(context.omniwm.commandNoArgs(arena, "focus-monitor-previous")) catch |err| switch (err) {
                error.OmniwmNoChange => break,
                else => return err,
            };
        }
    }
    return "";
}

/// Move the focused workspace to the display in the named direction.
pub fn spaceToDisplay(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const arena = context.arena;
    const direction = try wordArg(Direction, args, 1);

    const active = try context.omniwm.queryActiveWorkspace(arena);
    const workspace = active.workspace orelse return error.OmniwmNotFound;
    const raw = if (workspace.rawName.len > 0) workspace.rawName else workspace.id;
    context.omniwm.workspaceMoveToMonitor(arena, raw, direction.omni()) catch |err| switch (err) {
        error.OmniwmNoChange => return "",
        else => return err,
    };
    return "";
}

/// Set the active workspace's OmniWM layout, with the yabai spellings mapped to
/// the nearest OmniWM layout and `float` toggling the focused window's float.
pub fn spaceLayout(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const layout = try wordArg(Layout, args, 1);
    switch (layout) {
        .bsp, .dwindle => try context.omniwm.commandLayout(context.arena, "set-workspace-layout", "dwindle"),
        .stack, .niri => try context.omniwm.commandLayout(context.arena, "set-workspace-layout", "niri"),
        .float => ignoreNoChange(context.omniwm.commandNoArgs(context.arena, "toggle-focused-window-floating")) catch |err| switch (err) {
            error.OmniwmNoChange => {},
            else => return err,
        },
    }
    return "";
}

/// Rotate the focused space's tree: nearest is Dwindle's split-orientation toggle.
pub fn spaceRotate(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = try numberArg(u16, args, 1);
    ignoreNoChange(context.omniwm.commandNoArgs(context.arena, "toggle-split")) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Even out the active workspace's sizes.
pub fn spaceBalance(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    ignoreNoChange(context.omniwm.commandNoArgs(context.arena, "balance-sizes")) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Focus the previously focused window, or the next window of the same app.
pub fn windowFocus(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const target = try wordArg(FocusTarget, args, 1);
    switch (target) {
        .recent => {
            ignoreNoChange(context.omniwm.commandNoArgs(context.arena, "focus-previous")) catch |err| switch (err) {
                error.OmniwmNoChange => {},
                else => return err,
            };
        },
        .same_app => try windowFocusSameApp(context),
    }
    return "";
}

fn windowFocusSameApp(context: *Context) !void {
    const arena = context.arena;
    const windows = try context.omniwm.queryWindowsSorted(arena, "mru");

    var current: ?omniwm.Window = null;
    for (windows) |window| {
        if (window.isFocused orelse false) {
            current = window;
            break;
        }
    }
    const focused = current orelse return error.OmniwmNoFocusedWindow;
    const focused_id = focused.id orelse return error.OmniwmNoFocusedWindow;
    const app_name = if (focused.app) |app| app.name else "";
    const bundle_id = if (focused.app) |app| app.bundleId else null;

    for (windows) |window| {
        const id = window.id orelse continue;
        if (std.mem.eql(u8, id, focused_id)) continue;
        const app = window.app orelse continue;
        const same = if (bundle_id != null and app.bundleId != null)
            std.mem.eql(u8, bundle_id.?, app.bundleId.?)
        else
            std.mem.eql(u8, app_name, app.name);
        if (!same) continue;
        try context.omniwm.windowFocus(arena, id);
        return;
    }
    return error.OmniwmNoFocusedWindow;
}

/// Toggle a window state with the nearest OmniWM command.
pub fn windowToggle(context: *Context, args: []const []const u8) anyerror![]const u8 {
    const toggle = try wordArg(WindowToggle, args, 1);
    const command_name: []const u8 = switch (toggle) {
        .zoom_fullscreen => "toggle-fullscreen",
        .native_fullscreen => "toggle-native-fullscreen",
        .expose => "toggle-overview",
        .float_sticky_topmost => "toggle-focused-window-floating",
    };
    ignoreNoChange(context.omniwm.commandNoArgs(context.arena, command_name)) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Fill the focused window's display: expand the Niri container to full primary
/// span and reset the window's secondary span; in Dwindle toggle managed
/// fullscreen, which gives the focused window the whole workspace.
pub fn windowFillDisplay(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    const arena = context.arena;
    const layout = activeLayout(arena, context.omniwm);

    if (std.mem.eql(u8, layout, "dwindle")) {
        ignoreNoChange(context.omniwm.commandNoArgs(arena, "toggle-fullscreen")) catch |err| switch (err) {
            error.OmniwmNoChange => {},
            else => return err,
        };
        return "";
    }

    context.omniwm.command(arena, .{
        .name = "set-container-primary-span",
        .arguments = .{ .change = .{ .kind = "set-proportion", .value = 1.0 } },
    }) catch |err| switch (err) {
        error.OmniwmLayoutMismatch => {
            ignoreNoChange(context.omniwm.commandNoArgs(arena, "toggle-fullscreen")) catch |fallback_err| switch (fallback_err) {
                error.OmniwmNoChange => {},
                else => return fallback_err,
            };
            return "";
        },
        error.OmniwmNoChange => return "",
        else => return err,
    };
    ignoreNoChange(context.omniwm.commandNoArgs(arena, "reset-window-secondary-span")) catch |err| switch (err) {
        error.OmniwmNoChange => {},
        else => return err,
    };
    return "";
}

/// Put OmniWM's window list JSON on the clipboard.
pub fn copyWindows(context: *Context, args: []const []const u8) anyerror![]const u8 {
    _ = args;
    const arena = context.arena;
    const json = try context.omniwm.queryWindowsJson(arena);
    const text = try arena.dupeSentinel(u8, json, 0);
    if (!platform.kx_clipboard_set(text.ptr)) return error.ClipboardUnavailable;
    return "";
}

/// One `wm` verb: the word a client types after `wm`, and the run over its argv.
pub const WmVerb = struct {
    name: []const u8,
    run: *const fn (*Context, []const []const u8) anyerror![]const u8,
};

/// Every verb of `kxdesk wm`, in the order the help lists them.
pub const wm_verbs = [_]WmVerb{
    .{ .name = "cycle-space-windows", .run = cycleSpaceWindows },
    .{ .name = "cycle-display-spaces", .run = cycleDisplaySpaces },
    .{ .name = "cycle-displays", .run = cycleDisplays },
    .{ .name = "switch-workspace", .run = switchWorkspace },
    .{ .name = "space-labels", .run = spaceLabels },
    .{ .name = "apply-settings", .run = applySettings },
    .{ .name = "refresh-rules", .run = refreshRules },
    .{ .name = "omniwm-bar-toggle", .run = omniwmBarToggle },
    .{ .name = "blackout", .run = blackout },
    .{ .name = "window-swap", .run = windowSwap },
    .{ .name = "window-warp", .run = windowWarp },
    .{ .name = "window-to-display", .run = windowToDisplay },
    .{ .name = "display-focus", .run = displayFocus },
    .{ .name = "space-to-display", .run = spaceToDisplay },
    .{ .name = "space-layout", .run = spaceLayout },
    .{ .name = "space-rotate", .run = spaceRotate },
    .{ .name = "space-balance", .run = spaceBalance },
    .{ .name = "window-focus", .run = windowFocus },
    .{ .name = "window-toggle", .run = windowToggle },
    .{ .name = "window-fill-display", .run = windowFillDisplay },
    .{ .name = "copy-windows", .run = copyWindows },
};

/// `kxdesk wm <verb> …`: run the verb the first word names.
pub fn wmRun(context: *Context, args: []const []const u8) anyerror![]const u8 {
    if (args.len == 0) return error.MissingArgument;
    for (wm_verbs) |verb| {
        if (std.mem.eql(u8, verb.name, args[0])) return verb.run(context, args);
    }
    return error.UnknownArgument;
}

fn parseLabels(input: []const u8, arena: std.mem.Allocator) ![]const []const u8 {
    var labels: std.ArrayList([]const u8) = .empty;
    var iterator = std.mem.splitScalar(u8, input, ',');
    while (iterator.next()) |raw| {
        const stripped = std.mem.trim(u8, raw, "\"");
        if (stripped.len > 0) try labels.append(arena, stripped);
    }
    return labels.items;
}

fn isSelected(wanted: []const []const u8, label: []const u8) bool {
    for (wanted) |candidate| {
        if (std.mem.eql(u8, candidate, label)) return true;
    }
    return false;
}
