//! Native OmniWM IPC client: the NUL-terminated JSON protocol spoken over
//! `~/Library/Application Support/com.barut.OmniWM/ipc.sock` (protocol 25).
//!
//! Every query and command is one request line and one response line; the
//! streaming side uses the same line format on a connection that stays open. The
//! client never fails at startup because
//! OmniWM is not running: connection failures are reported per request, so the
//! daemon can start before OmniWM does and pick it up when it appears.

const std = @import("std");

const platform = @import("platform.zig");
const timeouts = @import("timeouts.zig");

/// The protocol version this client speaks; OmniWM rejects mismatched clients.
pub const protocol_version: u32 = 25;

/// Largest response we accept from OmniWM. A workspace-bar snapshot is a few
/// kilobytes; 16 MiB is a guard against a broken peer, not an expected size.
const max_response: usize = 16 * 1024 * 1024;

pub const Error = error{
    OmniwmUnavailable,
    OmniwmRejected,
    OmniwmNoChange,
    OmniwmLayoutMismatch,
    OmniwmUnsupportedLayout,
    OmniwmNoFocusedWindow,
    OmniwmNotFound,
    OmniwmStaleWindowId,
    OmniwmProtocolMismatch,
    OmniwmUnauthorized,
    OmniwmInvalidResponse,
    OmniwmOutputTooLarge,
};

pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
};

pub const WorkspaceRef = struct {
    id: []const u8 = "",
    rawName: []const u8 = "",
    displayName: []const u8 = "",
    number: ?u32 = null,
};

pub const DisplayRef = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    isMain: bool = false,
};

pub const AppRef = struct {
    name: []const u8 = "",
    bundleId: ?[]const u8 = null,
};

pub const Workspace = struct {
    id: ?[]const u8 = null,
    rawName: ?[]const u8 = null,
    displayName: ?[]const u8 = null,
    number: ?u32 = null,
    layout: ?[]const u8 = null,
    display: ?DisplayRef = null,
    isFocused: ?bool = null,
    isVisible: ?bool = null,
    isCurrent: ?bool = null,
    focusedWindowId: ?[]const u8 = null,
};

pub const Window = struct {
    id: ?[]const u8 = null,
    pid: ?i64 = null,
    windowId: ?u32 = null,
    workspace: ?WorkspaceRef = null,
    display: ?DisplayRef = null,
    app: ?AppRef = null,
    title: ?[]const u8 = null,
    frame: ?Rect = null,
    mode: ?[]const u8 = null,
    layoutReason: ?[]const u8 = null,
    manualOverride: ?[]const u8 = null,
    isFocused: ?bool = null,
    isFullscreen: ?bool = null,
    isVisible: ?bool = null,
    isAppHidden: ?bool = null,
    isScratchpad: ?bool = null,
    scratchpadIndex: ?u32 = null,
    hiddenReason: ?[]const u8 = null,
    columnIndex: ?u32 = null,
    focusRank: ?i64 = null,
};

pub const Display = struct {
    id: []const u8 = "",
    name: ?[]const u8 = null,
    uuid: ?[]const u8 = null,
    isMain: ?bool = null,
    isCurrent: ?bool = null,
    frame: ?Rect = null,
    visibleFrame: ?Rect = null,
    hasNotch: ?bool = null,
    menuBarHeight: ?f64 = null,
    activeWorkspace: ?WorkspaceRef = null,
};

pub const BarWindow = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    isFocused: bool = false,
};

pub const BarApp = struct {
    id: []const u8 = "",
    appName: []const u8 = "",
    bundleId: ?[]const u8 = null,
    isFocused: bool = false,
    windowCount: u32 = 0,
    allWindows: []const BarWindow = &.{},
};

pub const BarWorkspace = struct {
    id: []const u8 = "",
    rawName: []const u8 = "",
    displayName: []const u8 = "",
    number: ?u32 = null,
    isFocused: bool = false,
    windows: []const BarApp = &.{},
};

pub const BarMonitor = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    enabled: bool = false,
    isVisible: bool = false,
    workspaces: []const BarWorkspace = &.{},
};

pub const WorkspaceBar = struct {
    interactionMonitorId: ?[]const u8 = null,
    monitors: []const BarMonitor = &.{},
};

pub const FocusedMonitor = struct {
    display: ?DisplayRef = null,
    activeWorkspace: ?WorkspaceRef = null,
};

pub const ActiveWorkspace = struct {
    display: ?DisplayRef = null,
    workspace: ?WorkspaceRef = null,
    focusedApp: ?AppRef = null,
};

const DisplaysPayload = struct { displays: []const Display = &.{} };
const WorkspacesPayload = struct { workspaces: []const Workspace = &.{} };
const WindowsPayload = struct { windows: []const Window = &.{} };
const FocusedWindowPayload = struct { window: ?Window = null };
const Empty = struct {};
const Selectors = struct {};

fn Envelope(comptime T: type) type {
    return struct {
        const Result = struct {
            kind: ?[]const u8 = null,
            payload: ?T = null,
        };

        version: ?u32 = null,
        ok: bool = false,
        status: ?[]const u8 = null,
        code: ?[]const u8 = null,
        message: ?[]const u8 = null,
        result: ?Result = null,
    };
}

fn failure(code: ?[]const u8) Error {
    const text = code orelse return error.OmniwmRejected;
    if (std.mem.eql(u8, text, "no_change")) return error.OmniwmNoChange;
    if (std.mem.eql(u8, text, "layout_mismatch")) return error.OmniwmLayoutMismatch;
    if (std.mem.eql(u8, text, "unsupported_layout")) return error.OmniwmUnsupportedLayout;
    if (std.mem.eql(u8, text, "no_focused_window")) return error.OmniwmNoFocusedWindow;
    if (std.mem.eql(u8, text, "not_found")) return error.OmniwmNotFound;
    if (std.mem.eql(u8, text, "stale_window_id")) return error.OmniwmStaleWindowId;
    if (std.mem.eql(u8, text, "protocol_mismatch")) return error.OmniwmProtocolMismatch;
    if (std.mem.eql(u8, text, "unauthorized")) return error.OmniwmUnauthorized;
    return error.OmniwmRejected;
}

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    socket_path: [:0]u8,
    secret_path: [:0]u8,
    counter: std.atomic.Value(u64) = .init(1),

    pub fn init(gpa: std.mem.Allocator, io: std.Io) !Client {
        var env_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var home_buffer: [std.fs.max_path_bytes]u8 = undefined;

        var socket_text: []const u8 = "";
        if (platform.kx_env("OMNIWM_SOCKET", &env_buffer, env_buffer.len)) {
            socket_text = std.mem.sliceTo(&env_buffer, 0);
        }
        if (socket_text.len == 0) {
            if (!platform.kx_env("HOME", &home_buffer, home_buffer.len)) return error.HomeUnavailable;
            const home = std.mem.sliceTo(&home_buffer, 0);
            socket_text = try std.fmt.bufPrint(
                &env_buffer,
                "{s}/Library/Application Support/com.barut.OmniWM/ipc.sock",
                .{home},
            );
        }

        const socket_path = try gpa.dupeSentinel(u8, socket_text, 0);
        errdefer gpa.free(socket_path);

        var secret_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const secret_text = try std.fmt.bufPrint(&secret_buffer, "{s}.secret", .{socket_text});
        const secret_path = try gpa.dupeSentinel(u8, secret_text, 0);

        return .{
            .gpa = gpa,
            .io = io,
            .socket_path = socket_path,
            .secret_path = secret_path,
        };
    }

    pub fn deinit(self: *Client) void {
        self.gpa.free(self.socket_path);
        self.gpa.free(self.secret_path);
        self.* = undefined;
    }

    fn readToken(self: *Client, scratch: std.mem.Allocator) ![]const u8 {
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            self.secret_path,
            scratch,
            .limited(512),
        ) catch return error.OmniwmUnavailable;
        const token = std.mem.trim(u8, bytes, " \t\r\n");
        if (token.len == 0) return error.OmniwmUnavailable;
        return token;
    }

    fn nextId(self: *Client, buffer: []u8) ![]const u8 {
        const sequence = self.counter.fetchAdd(1, .monotonic);
        return std.fmt.bufPrint(buffer, "kxdesk-{d}-{d}", .{ std.c.getpid(), sequence });
    }

    /// One NDJSON request line, complete with the authorization token.
    fn encodeRequest(
        self: *Client,
        scratch: std.mem.Allocator,
        kind: []const u8,
        payload: anytype,
    ) ![]const u8 {
        const token = try self.readToken(scratch);
        const payload_json = try std.json.Stringify.valueAlloc(
            scratch,
            payload,
            .{ .emit_null_optional_fields = false },
        );

        var id_buffer: [64]u8 = undefined;
        const id = try self.nextId(&id_buffer);

        var line: std.ArrayList(u8) = .empty;
        try line.print(
            scratch,
            "{{\"version\":{d},\"id\":\"{s}\",\"kind\":\"{s}\",\"authorizationToken\":\"{s}\",\"payload\":",
            .{ protocol_version, id, kind, token },
        );
        try line.appendSlice(scratch, payload_json);
        try line.appendSlice(scratch, "}\n");
        return line.items;
    }

    fn exchange(
        self: *Client,
        scratch: std.mem.Allocator,
        kind: []const u8,
        payload: anytype,
        comptime T: type,
    ) !?T {
        const line = try self.encodeRequest(scratch, kind, payload);

        var capacity: usize = 64 * 1024;
        while (true) {
            const out = try scratch.alloc(u8, capacity);
            const received = platform.kx_unix_reply(
                self.socket_path.ptr,
                line.ptr,
                line.len,
                "\n",
                1,
                out.ptr,
                out.len,
                timeouts.omniwm_timeout_ms,
            );
            if (received <= 0) return error.OmniwmUnavailable;
            const total: usize = @intCast(received);
            if (total >= capacity) {
                if (capacity >= max_response) return error.OmniwmOutputTooLarge;
                capacity *= 4;
                continue;
            }

            const parsed = std.json.parseFromSliceLeaky(
                Envelope(T),
                scratch,
                out[0..total],
                .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed },
            ) catch return error.OmniwmInvalidResponse;

            if (parsed.version) |version| {
                if (version != protocol_version) return error.OmniwmProtocolMismatch;
            }
            if (!parsed.ok) return failure(parsed.code);
            if (parsed.result) |result| return result.payload;
            return null;
        }
    }

    pub fn ping(self: *Client, scratch: std.mem.Allocator) !void {
        _ = try self.exchange(scratch, "ping", Empty{}, Empty);
    }

    /// Send a command request; `payload` is the `{name, arguments?}` object.
    pub fn command(self: *Client, scratch: std.mem.Allocator, payload: anytype) !void {
        _ = try self.exchange(scratch, "command", payload, Empty);
    }

    pub fn commandNoArgs(self: *Client, scratch: std.mem.Allocator, name: []const u8) !void {
        return self.command(scratch, .{ .name = name });
    }

    pub fn commandDirection(
        self: *Client,
        scratch: std.mem.Allocator,
        name: []const u8,
        direction: []const u8,
    ) !void {
        return self.command(scratch, .{ .name = name, .arguments = .{ .direction = direction } });
    }

    pub fn commandLayout(
        self: *Client,
        scratch: std.mem.Allocator,
        name: []const u8,
        layout: []const u8,
    ) !void {
        return self.command(scratch, .{ .name = name, .arguments = .{ .layout = layout } });
    }

    pub fn commandWorkspaceNumber(
        self: *Client,
        scratch: std.mem.Allocator,
        name: []const u8,
        number: u32,
    ) !void {
        return self.command(scratch, .{ .name = name, .arguments = .{ .workspaceNumber = number } });
    }

    // Query helpers build the same payload shape exchange encodes, and go through
    // exchange directly so there is one transport path.
    pub fn queryWorkspaceBar(self: *Client, scratch: std.mem.Allocator) !WorkspaceBar {
        return (try self.exchange(scratch, "query", .{
            .name = "workspace-bar",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
        }, WorkspaceBar)) orelse error.OmniwmInvalidResponse;
    }

    pub fn queryDisplays(self: *Client, scratch: std.mem.Allocator) ![]const Display {
        const payload = (try self.exchange(scratch, "query", .{
            .name = "displays",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
        }, DisplaysPayload)) orelse return error.OmniwmInvalidResponse;
        return payload.displays;
    }

    pub fn queryWorkspaces(self: *Client, scratch: std.mem.Allocator) ![]const Workspace {
        const payload = (try self.exchange(scratch, "query", .{
            .name = "workspaces",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
        }, WorkspacesPayload)) orelse return error.OmniwmInvalidResponse;
        return payload.workspaces;
    }

    pub fn queryWindows(self: *Client, scratch: std.mem.Allocator) ![]const Window {
        return self.queryWindowsSorted(scratch, null);
    }

    pub fn queryWindowsSorted(self: *Client, scratch: std.mem.Allocator, sort: ?[]const u8) ![]const Window {
        const payload = (try self.exchange(scratch, "query", .{
            .name = "windows",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
            .sort = sort,
        }, WindowsPayload)) orelse return error.OmniwmInvalidResponse;
        return payload.windows;
    }

    pub fn queryFocusedWindow(self: *Client, scratch: std.mem.Allocator) !?Window {
        const payload = (try self.exchange(scratch, "query", .{
            .name = "focused-window",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
        }, FocusedWindowPayload)) orelse return error.OmniwmInvalidResponse;
        return payload.window;
    }

    pub fn queryFocusedMonitor(self: *Client, scratch: std.mem.Allocator) !FocusedMonitor {
        return (try self.exchange(scratch, "query", .{
            .name = "focused-monitor",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
        }, FocusedMonitor)) orelse error.OmniwmInvalidResponse;
    }

    pub fn queryActiveWorkspace(self: *Client, scratch: std.mem.Allocator) !ActiveWorkspace {
        return (try self.exchange(scratch, "query", .{
            .name = "active-workspace",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
        }, ActiveWorkspace)) orelse error.OmniwmInvalidResponse;
    }

    /// Raw payload JSON for the windows query, for the clipboard copy command.
    pub fn queryWindowsJson(self: *Client, scratch: std.mem.Allocator) ![]const u8 {
        const line = try self.encodeRequest(scratch, "query", .{
            .name = "windows",
            .selectors = Selectors{},
            .fields = &[_][]const u8{},
        });

        var capacity: usize = 64 * 1024;
        while (true) {
            const out = try scratch.alloc(u8, capacity);
            const received = platform.kx_unix_reply(
                self.socket_path.ptr,
                line.ptr,
                line.len,
                "\n",
                1,
                out.ptr,
                out.len,
                timeouts.omniwm_timeout_ms,
            );
            if (received <= 0) return error.OmniwmUnavailable;
            const total: usize = @intCast(received);
            if (total >= capacity) {
                if (capacity >= max_response) return error.OmniwmOutputTooLarge;
                capacity *= 4;
                continue;
            }

            const parsed = std.json.parseFromSliceLeaky(
                std.json.Value,
                scratch,
                out[0..total],
                .{ .allocate = .alloc_if_needed },
            ) catch return error.OmniwmInvalidResponse;
            const root = switch (parsed) {
                .object => |object| object,
                else => return error.OmniwmInvalidResponse,
            };
            if (root.get("ok")) |ok_value| {
                if (ok_value == .bool and !ok_value.bool) {
                    const code = if (root.get("code")) |c| (if (c == .string) c.string else null) else null;
                    return failure(code);
                }
            }
            const result_value = root.get("result") orelse return error.OmniwmInvalidResponse;
            const payload_value = switch (result_value) {
                .object => |object| object.get("payload") orelse return error.OmniwmInvalidResponse,
                else => return error.OmniwmInvalidResponse,
            };
            return std.json.Stringify.valueAlloc(
                scratch,
                payload_value,
                .{ .whitespace = .indent_2 },
            );
        }
    }

    /// One workspace request (`focus-name`, `move-to-monitor`, `rename`).
    pub fn workspaceFocus(self: *Client, scratch: std.mem.Allocator, raw_id: []const u8) !void {
        _ = try self.exchange(scratch, "workspace", .{
            .name = "focus-name",
            .workspaceTarget = .{ .kind = "raw-id", .value = raw_id },
        }, Empty);
    }

    pub fn workspaceMoveToMonitor(
        self: *Client,
        scratch: std.mem.Allocator,
        raw_id: []const u8,
        direction: []const u8,
    ) !void {
        _ = try self.exchange(scratch, "workspace", .{
            .name = "move-to-monitor",
            .workspaceTarget = .{ .kind = "raw-id", .value = raw_id },
            .direction = direction,
            .force = true,
        }, Empty);
    }

    pub fn windowFocus(self: *Client, scratch: std.mem.Allocator, window_id: []const u8) !void {
        _ = try self.exchange(scratch, "window", .{
            .name = "focus",
            .windowId = window_id,
        }, Empty);
    }

    pub fn windowMoveToWorkspace(
        self: *Client,
        scratch: std.mem.Allocator,
        window_id: []const u8,
        raw_id: []const u8,
    ) !void {
        _ = try self.exchange(scratch, "window", .{
            .name = "move-to-workspace",
            .windowId = window_id,
            .workspaceTarget = .{ .kind = "raw-id", .value = raw_id },
        }, Empty);
    }

    pub fn ruleApplyToWindow(self: *Client, scratch: std.mem.Allocator, window_id: []const u8) !void {
        _ = try self.exchange(scratch, "rule", .{
            .name = "apply",
            .arguments = .{ .target = .{ .kind = "window", .windowId = window_id } },
        }, Empty);
    }

    /// Request line for the long-lived event subscription, including its
    /// authorization token. Re-reads the secret so a restarted OmniWM is found.
    pub fn subscribeLine(self: *Client, scratch: std.mem.Allocator) ![]const u8 {
        return self.encodeRequest(scratch, "subscribe", .{
            .channels = &[_][]const u8{
                "workspace-bar",
                "display-changed",
                "layout-changed",
                "windows-changed",
            },
            .allChannels = false,
            .sendInitial = true,
        });
    }
};
