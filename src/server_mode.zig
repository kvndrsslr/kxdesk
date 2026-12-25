//! "Remote coding server" mode: materialize the personal 1Password account's
//! tagged SSH keys, serve them from one fresh agent on a socket of its own, and
//! wire ssh and git signing to it - plus an AC-only keep-awake agent and a
//! cleanup agent - until `exit` puts the snapshot back. Only the personal
//! account is read; the business one is off-limits.
//!
//! Client-run, not daemon-run: `op`'s unlock is the desktop app's to grant in the
//! session that asked.
//!
//! A machine that must not have the mode at all - a compliance one - says so once
//! in the store (`disabled_key`), or with a root-owned kill switch file: every
//! verb then refuses. A store that exists but cannot be read is treated as
//! disabled too; only an absent store means "not configured".

const std = @import("std");

const exec = @import("exec.zig");
const log = @import("log.zig");
const platform = @import("platform.zig");
const state = @import("store.zig");

/// The 1Password account whose keys are served, and the only one this touches.
const account = "my.1password.com";

/// The tag a key has to carry before it may be materialized or served.
const key_tag = "server-mode";

/// The keep-awake and cleanup services, owned by server mode: installed on
/// `enter`, removed on `exit` and by `recover`.
const caffeinate_label = "local.kxdesk.server-mode.caffeinate";
const cleanup_label = "local.kxdesk.server-mode.cleanup";

/// The store key that takes the mode off this machine wholesale, for a machine
/// that must not serve at all: with it set, every verb refuses. See `disabled`.
pub const disabled_key = "server-mode.disabled";

/// Optional lifetime in seconds; when positive, keys are added with `ssh-add -t`
/// and the cleanup agent expires the session.
pub const ttl_key = "server-mode.ttl-seconds";

/// Root-owned kill switch for a managed machine.
pub const kill_switch_path = "/Library/Application Support/kxdesk/server-mode.disabled";

/// Names another state directory. A probe uses it to run against a throwaway
/// one; nothing else should.
const state_override: [:0]const u8 = "KXDESK_SERVER_MODE_STATE";

/// The state directory is the owner's alone - it holds private keys in the clear
/// - and so is everything written into it.
const directory_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o700));
const file_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o600));
const executable_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o700));
const plist_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o644));
const launch_agents_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(0o755));

/// POSIX file-type bits (masked out of `lstat`'s mode).
const s_ifmt: u32 = 0o170000;
const s_ifreg: u32 = 0o100000;
const s_ifdir: u32 = 0o040000;
const s_iflnk: u32 = 0o120000;
const s_ifsock: u32 = 0o140000;

/// How long to wait for the agent to answer / stop.
const socket_timeout_ms: u32 = 5_000;
const socket_poll_ms: u32 = 100;
const stop_timeout_ms: u32 = 3_000;

/// Largest text this reads into an arena: the ssh config, the state file, the
/// git snapshot. None of them is anywhere near it.
const max_text = 1024 * 1024;

/// The git settings server mode changes, and therefore the ones `enter`
/// snapshots.
const git_settings = [_][]const u8{ "user.signingkey", "gpg.ssh.program", "gpg.format" };

const caffeinate_plist =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>Label</key>
    \\  <string>local.kxdesk.server-mode.caffeinate</string>
    \\  <key>ProgramArguments</key>
    \\  <array>
    \\    <string>/usr/bin/caffeinate</string>
    \\    <string>-s</string>
    \\  </array>
    \\  <key>ProcessType</key>
    \\  <string>Background</string>
    \\  <key>RunAtLoad</key>
    \\  <true/>
    \\  <key>KeepAlive</key>
    \\  <true/>
    \\</dict>
    \\</plist>
    \\
;

/// `kxdesk server-mode [enter|exit|toggle|status|refresh|recover]`, `status` by
/// default; `status --json` prints the machine-readable form.
pub fn serverMode(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) anyerror![]const u8 {
    const verb = if (args.len > 0) args[0] else "status";

    var want_json = false;
    if (args.len > 1) {
        if (std.mem.eql(u8, verb, "status") and args.len == 2 and std.mem.eql(u8, args[1], "--json")) {
            want_json = true;
        } else return error.UnknownArgument;
    }

    // Root is the wrong session for every verb: `op` refuses a config directory
    // owned by another user (`~/.config/op` is the caller's), and the app
    // integration answers the logged-in user, not a root process.
    if (std.c.geteuid() == 0) return error.ServerModeNeedsUser;

    // HOME is required; falling back to /tmp would put state and wiring in a
    // world-writable place.
    const home_dir = try home(arena);

    // Before anything else, and for every verb including `status`: a machine the
    // store or root kill switch has switched off has no mode to enter, leave or
    // ask about.
    var store_path: [std.fs.max_path_bytes]u8 = undefined;
    var store = state.Store.openForReading(state.Store.defaultPath(&store_path));
    defer store.close();
    if (disabled(io, &store)) return error.ServerModeDisabled;

    const paths = try Paths.derive(arena, home_dir);

    if (std.mem.eql(u8, verb, "enter")) return transition(arena, io, paths, .enter);
    if (std.mem.eql(u8, verb, "exit")) return transition(arena, io, paths, .leave);
    if (std.mem.eql(u8, verb, "refresh")) return transition(arena, io, paths, .refresh);
    if (std.mem.eql(u8, verb, "toggle")) return transition(arena, io, paths, .toggle);
    if (std.mem.eql(u8, verb, "recover")) return transition(arena, io, paths, .recover);
    if (std.mem.eql(u8, verb, "status")) return report(arena, io, paths, want_json);
    return error.UnknownArgument;
}

/// Whether the mode is forbidden on this machine.
///
/// * A present store that cannot be opened or read is treated as disabled: fail
///   closed rather than assuming a missed switch is off. An absent store is the
///   ordinary "never configured" state.
/// * The root-owned kill switch disables when it exists, is owned by uid 0, is a
///   regular file, and is not group/world writable.
/// * The stored key keeps explicit-false semantics: `0`, `false`, `no`, `off`,
///   or whitespace alone leave the mode available; everything else disables.
pub fn disabled(io: std.Io, store: *state.Store) bool {
    if (killSwitchDisablesFile(io)) return true;

    if (!store.enabled()) {
        // Fail closed if the database file exists but could not be opened.
        if (store.path_len > 0) {
            const path = store.path[0..store.path_len];
            const info = lstatPath(path) catch return true;
            if (info != null) return true;
        }
        return false;
    }

    var buffer: [64]u8 = undefined;
    const text = store.getText(io, disabled_key, &buffer) catch return true;
    const value = text orelse return false;
    return readsDisabled(value);
}

/// Pure reading of the stored switch, from the text alone.
fn readsDisabled(text: []const u8) bool {
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (value.len == 0) return false;
    for ([_][]const u8{ "0", "false", "no", "off" }) |word| {
        if (std.ascii.eqlIgnoreCase(value, word)) return false;
    }
    return true;
}

/// Pure decision for a root kill switch entry: root-owned regular file that is
/// not group- or world-writable.
pub fn killSwitchDisables(mode: u32, uid: u32) bool {
    if (uid != 0) return false;
    if ((mode & s_ifmt) != s_ifreg) return false;
    return (mode & 0o022) == 0;
}

fn killSwitchDisablesFile(io: std.Io) bool {
    _ = io;
    const info = (lstatPath(kill_switch_path) catch return true) orelse return false;
    return killSwitchDisables(info.mode, info.uid);
}

/// The kind of change a `server-mode` verb asks for.
const Transition = enum { enter, leave, refresh, toggle, recover };

/// Run one of them, serialized on the mode's lock.
fn transition(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    change: Transition,
) anyerror![]const u8 {
    try ensurePrivateDir(io, paths.dir);
    const home_dir = try home(arena);
    const held = try lock(io, paths);
    defer held.close(io);

    // The store may be opened just for the TTL; disabled() already checked it.
    var store_path: [std.fs.max_path_bytes]u8 = undefined;
    var store = state.Store.openForReading(state.Store.defaultPath(&store_path));
    defer store.close();
    const ttl_seconds = readTtl(io, &store);

    return switch (change) {
        .enter => blk: {
            if (try activeCurrent(arena, io, paths)) return error.ServerModeActive;
            try recoverBeforeMutation(arena, io, paths);
            break :blk enter(arena, io, paths, home_dir, ttl_seconds);
        },
        .leave => leave(arena, io, paths, home_dir),
        .refresh => blk: {
            try recoverBeforeMutation(arena, io, paths);
            if (try activeCurrent(arena, io, paths)) {
                _ = try leave(arena, io, paths, home_dir);
            }
            break :blk enter(arena, io, paths, home_dir, ttl_seconds);
        },
        .toggle => blk: {
            if (try activeCurrent(arena, io, paths)) {
                break :blk leave(arena, io, paths, home_dir);
            }
            try recoverBeforeMutation(arena, io, paths);
            break :blk enter(arena, io, paths, home_dir, ttl_seconds);
        },
        .recover => recoverCommand(arena, io, paths, home_dir),
    };
}

/// Read `server-mode.ttl-seconds`, accepting an integer or numeric text.
fn readTtl(io: std.Io, store: *state.Store) i64 {
    if (store.getInt(io, ttl_key) catch null) |value| return if (value > 0) value else 0;
    var buffer: [32]u8 = undefined;
    const text = (store.getText(io, ttl_key, &buffer) catch return 0) orelse return 0;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const value = std.fmt.parseInt(i64, trimmed, 10) catch return 0;
    return if (value > 0) value else 0;
}

/// The state directory, in the caller's storage, for callers without an arena.
fn stateDirectory(storage: []u8, home_dir: []const u8) ![]const u8 {
    var environment: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.kx_env(state_override, &environment, environment.len)) {
        return std.fmt.bufPrint(storage, "{s}", .{std.mem.sliceTo(&environment, 0)});
    }
    return std.fmt.bufPrint(storage, "{s}/Library/Application Support/kxdesk/server-mode", .{home_dir});
}

/// Take the lock the mode's changes serialize on. It is released when the
/// process ends however it ends, so a change killed halfway does not leave the
/// mode uncallable. A non-regular lock path is refused rather than followed.
fn lock(io: std.Io, paths: Paths) !std.Io.File {
    if (try lstatPath(paths.lock)) |info| {
        if ((info.mode & s_ifmt) != s_ifreg) return error.ServerModeUnsafePath;
        var file = try std.Io.Dir.openFileAbsolute(io, paths.lock, .{
            .mode = .read_write,
            .follow_symlinks = false,
        });
        errdefer file.close(io);
        try chmodNoFollow(io, paths.lock, 0o600);
        if (!try file.tryLock(io, .exclusive)) return error.ServerModeBusy;
        return file;
    }

    var file = std.Io.Dir.createFileAbsolute(io, paths.lock, .{
        .truncate = false,
        .exclusive = true,
        .permissions = file_mode,
    }) catch |err| return err;
    errdefer file.close(io);
    _ = chmodNoFollow(io, paths.lock, 0o600) catch {};
    if (!try file.tryLock(io, .exclusive)) return error.ServerModeBusy;
    return file;
}

/// Everything server mode keeps, under one directory.
const Paths = struct {
    dir: []const u8,
    sock: []const u8,
    state: []const u8,
    /// The pre-hardening empty marker, still understood by recovery/status.
    legacy_cookie: []const u8,
    /// The pre-hardening pid file; removed by recovery but never trusted to kill.
    legacy_pidfile: []const u8,
    keys: []const u8,
    backup: []const u8,
    ssh_backup: []const u8,
    git_backup: []const u8,
    ssh_fragment: []const u8,
    wrapper: []const u8,
    /// The file the mode's changes serialize on, one at a time; see `lock`.
    lock: []const u8,

    fn derive(arena: std.mem.Allocator, home_dir: []const u8) !Paths {
        var directory_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try arena.dupe(u8, try stateDirectory(&directory_buffer, home_dir));
        const backup = try under(arena, dir, "backup");
        return .{
            .dir = dir,
            .sock = try under(arena, dir, "agent.sock"),
            .state = try under(arena, dir, "state.json"),
            .legacy_cookie = try under(arena, dir, "active"),
            .legacy_pidfile = try under(arena, dir, "agent.pid"),
            .keys = try under(arena, dir, "keys"),
            .backup = backup,
            .ssh_backup = try under(arena, backup, "ssh_config"),
            .git_backup = try under(arena, backup, "git_state"),
            .ssh_fragment = try under(arena, dir, "ssh_config.fragment"),
            .wrapper = try under(arena, dir, "git-sign-wrapper"),
            .lock = try under(arena, dir, "lock"),
        };
    }

    fn under(arena: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
        return arena.print("{s}/{s}", .{ dir, name });
    }
};

/// Session state, written atomically as JSON.
pub const SessionState = struct {
    phase: Phase = .preparing,
    boot_id: []const u8 = "",
    started_at: i64 = 0,
    updated_at: i64 = 0,
    expires_at: ?i64 = null,
    agent_pid: ?i32 = null,
    agent_start_usec: ?i64 = null,
    agent_path: ?[]const u8 = null,
    selected_key_ids: []const []const u8 = &.{},
    selected_key_titles: []const []const u8 = &.{},
    warnings: []const []const u8 = &.{},
    last_error: ?[]const u8 = null,
    ssh_config_present: bool = false,
    ssh_snapshot: bool = false,
    git_snapshot: bool = false,
    ttl_seconds: i64 = 0,
};

pub const Phase = enum { preparing, active, leaving, @"error" };

pub fn parseSessionState(arena: std.mem.Allocator, bytes: []const u8) !SessionState {
    return std.json.parseFromSliceLeaky(SessionState, arena, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch return error.InvalidSessionState;
}

pub fn formatSessionState(arena: std.mem.Allocator, session: SessionState) ![]u8 {
    const text = try std.json.Stringify.valueAlloc(arena, session, .{ .whitespace = .indent_2 });
    return std.mem.concat(arena, u8, &.{ text, "\n" });
}

/// Write the session file atomically at mode 0600.
fn writeState(arena: std.mem.Allocator, io: std.Io, paths: Paths, session: SessionState) !void {
    const bytes = try formatSessionState(arena, session);
    try writeAtomic(io, paths.state, bytes, .{ .mode = file_mode });
}

fn persist(arena: std.mem.Allocator, io: std.Io, paths: Paths, session: *SessionState) !void {
    session.updated_at = nowSeconds(io);
    try writeState(arena, io, paths, session.*);
}

const LoadedState = union(enum) {
    missing,
    ok: SessionState,
    corrupt: []const u8,
};

fn loadState(arena: std.mem.Allocator, io: std.Io, paths: Paths) !LoadedState {
    const text = (try readManagedText(arena, io, paths.state)) orelse return .missing;
    const parsed = parseSessionState(arena, text) catch |err| {
        return .{ .corrupt = @errorName(err) };
    };
    return .{ .ok = parsed };
}

fn stateSnapshotExists(io: std.Io, paths: Paths) bool {
    if (exists(io, paths.ssh_backup)) return true;
    if (exists(io, paths.git_backup)) return true;
    return false;
}

fn sessionArtifactsExist(io: std.Io, paths: Paths) bool {
    if (exists(io, paths.legacy_cookie)) return true;
    if (exists(io, paths.legacy_pidfile)) return true;
    if (stateSnapshotExists(io, paths)) return true;
    if (exists(io, paths.sock)) return true;
    if (exists(io, paths.ssh_fragment)) return true;
    if (exists(io, paths.wrapper)) return true;
    if (exists(io, paths.keys)) return true;
    return false;
}

fn stateNeedsRecovery(arena: std.mem.Allocator, io: std.Io, state_value: SessionState, boot: []const u8) !bool {
    _ = arena;
    switch (state_value.phase) {
        .active => {
            if (!std.mem.eql(u8, state_value.boot_id, boot)) return true;
            if (state_value.expires_at) |expires| {
                if (nowSeconds(io) >= expires) return true;
            }
            return false;
        },
        .preparing, .leaving, .@"error" => return true,
    }
}

fn activeCurrent(arena: std.mem.Allocator, io: std.Io, paths: Paths) !bool {
    const loaded = loadState(arena, io, paths) catch return false;
    switch (loaded) {
        .ok => |session| {
            if (session.phase != .active) return false;
            const boot = currentBootId(arena) catch return false;
            return !(try stateNeedsRecovery(arena, io, session, boot));
        },
        else => return false,
    }
}

/// Recover before a mutating verb proceeds, if a stale, incomplete or legacy
/// session is present. An active session for this boot is left alone.
fn recoverBeforeMutation(arena: std.mem.Allocator, io: std.Io, paths: Paths) !void {
    const loaded = try loadState(arena, io, paths);
    switch (loaded) {
        .ok => |session_value| {
            var session = session_value;
            const boot = currentBootId(arena) catch return error.BootIdUnavailable;
            if (!(try stateNeedsRecovery(arena, io, session, boot))) return;
            _ = try teardown(arena, io, paths, &session, "recovery before mutation");
        },
        .corrupt => {
            _ = try teardown(arena, io, paths, null, "corrupt session state");
        },
        .missing => {
            if (sessionArtifactsExist(io, paths)) {
                _ = try teardown(arena, io, paths, null, "incomplete legacy session");
            }
        },
    }
}

/// One SSH key materialized from 1Password.
pub const Key = struct {
    id: []const u8,
    title: []const u8,
    private: []const u8,
    public_path: []const u8,
    public: []const u8,
};

/// An item as `op item list` describes it.
pub const Item = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    category: []const u8 = "",
    tags: []const []const u8 = &.{},
    vault: Vault = .{},

    pub const Vault = struct { id: []const u8 = "" };
};

/// Parse and filter an `op item list` response: SSH_KEY items carrying the
/// `server-mode` tag only. Exported for tests.
pub fn selectKeyItems(arena: std.mem.Allocator, listing: []const u8) ![]const Item {
    const items = std.json.parseFromSliceLeaky([]const Item, arena, listing, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch return error.InvalidOnePasswordResponse;

    var selected = std.ArrayList(Item).empty;
    for (items) |item| {
        if (!std.mem.eql(u8, item.category, "SSH_KEY")) continue;
        var tagged = false;
        for (item.tags) |tag| {
            if (std.mem.eql(u8, tag, key_tag)) {
                tagged = true;
                break;
            }
        }
        if (!tagged) continue;
        try selected.append(arena, item);
    }
    return selected.items;
}

/// Start serving. Must be called with the lock held and after recovery.
fn enter(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    home_dir: []const u8,
    ttl_seconds: i64,
) anyerror![]const u8 {
    try ensurePrivateDir(io, paths.dir);

    const op = try exec.path(arena, "op");
    const ssh_agent = try exec.path(arena, "ssh-agent");
    const ssh_add = try exec.path(arena, "ssh-add");

    try ensurePrivateDir(io, paths.keys);
    try ensurePrivateDir(io, paths.backup);

    var warnings = std.ArrayList([]const u8).empty;

    var session = SessionState{
        .phase = .preparing,
        .boot_id = try currentBootId(arena),
        .started_at = nowSeconds(io),
        .updated_at = nowSeconds(io),
        .ttl_seconds = ttl_seconds,
        .expires_at = if (ttl_seconds > 0) nowSeconds(io) + ttl_seconds else null,
    };
    try persist(arena, io, paths, &session);

    enterSession(arena, io, paths, home_dir, &session, &warnings, op, ssh_agent, ssh_add) catch |err| {
        session.warnings = warnings.items;
        log.warn("server mode enter failed ({s}); rolling back", .{@errorName(err)});
        teardown(arena, io, paths, &session, "enter failed") catch |rollback_err| {
            log.warn("rollback after enter failure also failed: {s}", .{@errorName(rollback_err)});
            return rollback_err;
        };
        return err;
    };

    session.warnings = warnings.items;
    session.phase = .active;
    session.last_error = null;
    try persist(arena, io, paths, &session);

    return arena.print(
        "server mode active\n  socket  {s}\n  keys    {d} of {d} loaded\n  signing {s}",
        .{
            paths.sock,
            session.selected_key_ids.len,
            session.selected_key_ids.len,
            sessionSigning(arena, io, paths) orelse "(unset)",
        },
    );
}

fn enterSession(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    home_dir: []const u8,
    session: *SessionState,
    warnings: *std.ArrayList([]const u8),
    op: []const u8,
    ssh_agent: []const u8,
    ssh_add: []const u8,
) !void {
    const items = try sshKeyItems(arena, io, op);
    if (items.len == 0) return error.NoSshKeys;

    var ids = std.ArrayList([]const u8).empty;
    var titles = std.ArrayList([]const u8).empty;
    for (items) |item| {
        try ids.append(arena, item.id);
        try titles.append(arena, item.title);
    }
    session.selected_key_ids = ids.items;
    session.selected_key_titles = titles.items;
    try persist(arena, io, paths, session);

    const keys = try materialize(arena, io, paths, op, items);
    if (keys.len == 0) return error.NoSshKeys;
    if (keys.len != items.len) return error.KeyMaterializationFailed;

    try ensureAgent(arena, io, paths, session, ssh_agent, ssh_add);

    const loaded = try loadKeys(arena, io, ssh_add, paths.sock, keys, session.ttl_seconds);
    if (loaded == 0) return error.NoSshKeys;

    // Private material is gone as soon as the agent holds it.
    try deletePrivateKeys(io, keys);

    // Snapshot ssh before touching it; the backup/absence record plus the
    // fragment are in place so a crash from here on can be restored.
    try snapshotSsh(arena, io, paths, session);

    // Wire ssh through the managed fragment and verify the effective config.
    try wireSsh(arena, io, paths);

    try snapshotGit(arena, io, paths, session);
    const signing = try wireSigning(arena, io, paths, home_dir, keys);
    if (signing == null) {
        // No key could be chosen: keep the mode active but say so.
        try addWarning(arena, warnings, "no materialized key could be chosen for git signing");
    }

    try setLaunchAgents(arena, io, paths, home_dir, true, session.ttl_seconds, warnings);

    // Verify once more that ssh actually sees our socket while everything else
    // is in place; never report active unwired.
    try verifySshWiring(arena, io, paths);
}

/// Stop serving: put back everything `enter` changed, then take down what it
/// started. Incomplete cleanup keeps backups and error state for retry.
fn leave(arena: std.mem.Allocator, io: std.Io, paths: Paths, home_dir: []const u8) ![]const u8 {
    _ = home_dir;
    const loaded = loadState(arena, io, paths) catch |err| {
        if (err == error.ServerModeUnsafePath) return err;
        return err;
    };

    switch (loaded) {
        .ok => |session_value| {
            var session = session_value;
            const boot = try currentBootId(arena);
            const needs = try stateNeedsRecovery(arena, io, session, boot);
            if (needs) {
                _ = try teardown(arena, io, paths, &session, "leaving stale session");
                return "server mode ended: ssh and git restored, keys wiped";
            }
            _ = try teardown(arena, io, paths, &session, "leave");
            return "server mode ended: ssh and git restored, keys wiped";
        },
        .corrupt => {
            _ = try teardown(arena, io, paths, null, "leaving corrupt session");
            return "server mode ended: ssh and git restored, keys wiped";
        },
        .missing => {
            if (sessionArtifactsExist(io, paths)) {
                _ = try teardown(arena, io, paths, null, "leaving legacy session");
                return "server mode ended: ssh and git restored, keys wiped";
            }
            return error.ServerModeInactive;
        },
    }
}

fn recoverCommand(arena: std.mem.Allocator, io: std.Io, paths: Paths, home_dir: []const u8) ![]const u8 {
    const loaded = loadState(arena, io, paths) catch |err| {
        if (err == error.ServerModeUnsafePath) return err;
        return err;
    };

    switch (loaded) {
        .ok => |session_value| {
            var session = session_value;
            const boot = try currentBootId(arena);
            if (!(try stateNeedsRecovery(arena, io, session, boot))) {
                return arena.print("server mode: {s}; nothing to recover", .{@tagName(session.phase)});
            }
            const expired = if (session.expires_at) |e| nowSeconds(io) >= e else false;
            _ = try teardown(arena, io, paths, &session, if (expired) "expired session" else "stale session");
            return if (expired)
                "server mode: expired session ended: ssh and git restored, keys wiped"
            else
                "server mode: recovered: ssh and git restored, keys wiped";
        },
        .corrupt => {
            _ = try teardown(arena, io, paths, null, "corrupt session");
            return "server mode: recovered corrupt session state; ssh and git restored, keys wiped";
        },
        .missing => {
            if (sessionArtifactsExist(io, paths)) {
                _ = try teardown(arena, io, paths, null, "legacy session");
                return "server mode: recovered incomplete session; ssh and git restored, keys wiped";
            }
            try removeOwnLaunchAgents(arena, io, paths, home_dir);
            return "server mode: nothing to recover";
        },
    }
}

const AgentRecord = struct {
    pid: i32,
    start_usec: i64,
    path: []const u8,
};

fn agentRecordOf(session: *const SessionState) ?AgentRecord {
    const pid = session.agent_pid orelse return null;
    const start = session.agent_start_usec orelse return null;
    const path = session.agent_path orelse return null;
    if (pid <= 0 or start == 0 or path.len == 0) return null;
    return .{ .pid = pid, .start_usec = start, .path = path };
}

/// Put everything back, wipe materialized material, and delete the session
/// marker last. On any failure, leave backups and an error session behind and
/// report `ServerModeRecoveryIncomplete`.
fn teardown(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    session_opt: ?*SessionState,
    reason: []const u8,
) !void {
    var errors = std.ArrayList([]const u8).empty;

    if (session_opt) |session| {
        session.phase = .leaving;
        persist(arena, io, paths, session) catch |err| {
            log.warn("cannot record leaving phase: {s}", .{@errorName(err)});
        };
    }

    restoreSshConfig(arena, io, paths, session_opt) catch |err| {
        try appendError(arena, &errors, "ssh restore", err);
    };
    restoreGit(arena, io, paths, session_opt) catch |err| {
        try appendError(arena, &errors, "git restore", err);
    };

    // Managed helper files go regardless; restore never needs them.
    deleteRegularMaybe(io, paths.ssh_fragment) catch |err| {
        try appendError(arena, &errors, "fragment removal", err);
    };
    deleteRegularMaybe(io, paths.wrapper) catch |err| {
        try appendError(arena, &errors, "wrapper removal", err);
    };
    deleteRegularMaybe(io, paths.legacy_pidfile) catch |err| {
        try appendError(arena, &errors, "legacy pid removal", err);
    };

    // Keys - private material in particular - go regardless.
    deleteKeysDir(io, paths) catch |err| {
        try appendError(arena, &errors, "key wipe", err);
    };

    stopAgent(arena, io, paths, session_opt) catch |err| {
        try appendError(arena, &errors, "agent stop", err);
    };

    setLaunchAgents(arena, io, paths, try home(arena), false, 0, null) catch |err| {
        try appendError(arena, &errors, "launch agent removal", err);
    };

    if (errors.items.len > 0) {
        var joined = std.ArrayList(u8).empty;
        try joined.appendSlice(arena, reason);
        for (errors.items) |entry| {
            try joined.appendSlice(arena, "; ");
            try joined.appendSlice(arena, entry);
        }
        const message = joined.items;
        log.warn("server mode cleanup incomplete: {s}", .{message});
        var session_error = if (session_opt) |session| session.* else SessionState{
            .phase = .@"error",
            .boot_id = currentBootId(arena) catch "",
            .started_at = nowSeconds(io),
            .updated_at = nowSeconds(io),
        };
        session_error.phase = .@"error";
        session_error.updated_at = nowSeconds(io);
        session_error.last_error = message;
        if (session_opt != null) {
            session_opt.?.phase = .@"error";
            session_opt.?.updated_at = session_error.updated_at;
            session_opt.?.last_error = message;
        }
        // If the marker was corrupt or absent, persist the error state so a
        // retry knows what is still outstanding.
        writeState(arena, io, paths, session_error) catch |err| {
            log.warn("cannot write error session state: {s}", .{@errorName(err)});
        };
        return error.ServerModeRecoveryIncomplete;
    }

    // Delete the session marker LAST, after everything else has succeeded.
    try deleteRegularMaybe(io, paths.legacy_cookie);
    try deleteRegularMaybe(io, paths.state);
    if (std.fs.path.dirname(paths.dir)) |parent| {
        _ = fsyncDir(parent);
    }
}

fn appendError(arena: std.mem.Allocator, errors: *std.ArrayList([]const u8), label: []const u8, err: anyerror) !void {
    log.warn("{s} failed during cleanup: {s}", .{ label, @errorName(err) });
    try errors.append(arena, try arena.print("{s}: {s}", .{ label, @errorName(err) }));
}

fn addWarning(arena: std.mem.Allocator, warnings: *std.ArrayList([]const u8), text: []const u8) !void {
    log.warn("{s}", .{text});
    try warnings.append(arena, try arena.dupe(u8, text));
}

/// What the mode is doing, for a prompt, a probe or `--json`.
fn report(arena: std.mem.Allocator, io: std.Io, paths: Paths, want_json: bool) anyerror![]const u8 {
    if (try lstatPath(paths.dir)) |info| {
        if ((info.mode & s_ifmt) != s_ifdir or info.uid != platform.kx_uid()) {
            return statusError(arena, io, paths, want_json, "error", "state directory is unsafe (symlink, wrong owner or not a directory)", &.{}, "ServerModeUnsafePath");
        }
    }
    const loaded = loadState(arena, io, paths) catch |err| {
        if (err == error.ServerModeUnsafePath) {
            return statusError(arena, io, paths, want_json, "error", "unsafe session state path", &.{}, @errorName(err));
        }
        return err;
    };

    switch (loaded) {
        .corrupt => |detail| {
            const message = try arena.print("session state is unreadable ({s}); run `kxdesk server-mode recover`", .{detail});
            return statusError(arena, io, paths, want_json, "error", message, &.{}, message);
        },
        .ok => |session| {
            const boot = try currentBootId(arena);
            const boot_matches = std.mem.eql(u8, session.boot_id, boot);
            const expired = if (session.expires_at) |e| nowSeconds(io) >= e else false;

            if (session.phase == .@"error") {
                const msg = session.last_error orelse "cleanup incomplete; run `kxdesk server-mode recover`";
                return statusError(arena, io, paths, want_json, "error", msg, session.warnings, msg);
            }
            if (session.phase == .preparing or session.phase == .leaving or !boot_matches) {
                const phase_name = if (!boot_matches) "stale" else @tagName(session.phase);
                const msg = if (!boot_matches)
                    "session is from another boot; run `kxdesk server-mode recover`"
                else
                    "session was interrupted; run `kxdesk server-mode recover`";
                return statusIncomplete(arena, io, paths, want_json, phase_name, msg, session);
            }
            if (expired) {
                return statusExpired(arena, io, paths, want_json, session);
            }

            const identities: ?usize = blk: {
                const ssh_add = exec.path(arena, "ssh-add") catch break :blk null;
                if (!agentAnswers(arena, io, ssh_add, paths.sock)) break :blk null;
                break :blk identityCount(arena, io, ssh_add, paths.sock);
            };
            const signing = gitGet(arena, io, "user.signingkey") catch null;
            const warnings = session.warnings;

            if (want_json) {
                const StatusJson = struct {
                    active: bool,
                    phase: []const u8,
                    expires_at: ?i64,
                    expires: ?i64,
                    warnings: []const []const u8,
                    @"error": ?[]const u8,
                    identities: ?usize,
                    signing: ?[]const u8,
                };
                const bytes = try std.json.Stringify.valueAlloc(arena, StatusJson{
                    .active = true,
                    .phase = "active",
                    .expires_at = session.expires_at,
                    .expires = session.expires_at,
                    .warnings = warnings,
                    .@"error" = null,
                    .identities = identities,
                    .signing = signing,
                }, .{ .whitespace = .indent_2 });
                return bytes;
            }

            var out = std.ArrayList(u8).empty;
            const ident_text = if (identities) |count| try arena.print("{d}", .{count}) else "no agent is answering";
            try out.appendSlice(arena, try arena.print(
                "server mode: active\n  socket     {s}\n  identities {s}\n  signing    {s}",
                .{ paths.sock, ident_text, signing orelse "(unset)" },
            ));
            if (session.expires_at) |expires| {
                try out.appendSlice(arena, try arena.print("\n  expires    {d}", .{expires}));
            }
            for (warnings) |warning| {
                try out.appendSlice(arena, try arena.print("\n  warning    {s}", .{warning}));
            }
            return out.items;
        },
        .missing => {
            if (sessionArtifactsExist(io, paths)) {
                const msg = "legacy or incomplete session files present; run `kxdesk server-mode recover`";
                if (want_json) {
                    return statusJson(
                        arena,
                        false,
                        "stale",
                        null,
                        &.{},
                        msg,
                        null,
                        null,
                    );
                }
                return arena.print("server mode: stale\n  incomplete {s}", .{msg});
            }
            if (want_json) {
                return statusJson(arena, false, "inactive", null, &.{}, null, null, null);
            }
            return "server mode: inactive";
        },
    }
}

fn statusJson(
    arena: std.mem.Allocator,
    active: bool,
    phase: []const u8,
    expires_at: ?i64,
    warnings: []const []const u8,
    err_text: ?[]const u8,
    identities: ?usize,
    signing: ?[]const u8,
) ![]const u8 {
    const StatusJson = struct {
        active: bool,
        phase: []const u8,
        expires_at: ?i64,
        expires: ?i64,
        warnings: []const []const u8,
        @"error": ?[]const u8,
        identities: ?usize,
        signing: ?[]const u8,
    };
    return std.json.Stringify.valueAlloc(arena, StatusJson{
        .active = active,
        .phase = phase,
        .expires_at = expires_at,
        .expires = expires_at,
        .warnings = warnings,
        .@"error" = err_text,
        .identities = identities,
        .signing = signing,
    }, .{ .whitespace = .indent_2 });
}

fn statusError(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    want_json: bool,
    phase: []const u8,
    message: []const u8,
    warnings: []const []const u8,
    err_text: []const u8,
) ![]const u8 {
    _ = io;
    _ = paths;
    if (want_json) {
        return statusJson(arena, false, phase, null, warnings, err_text, null, null);
    }
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(arena, try arena.print("server mode: {s}\n  error      {s}", .{ phase, message }));
    for (warnings) |warning| {
        try out.appendSlice(arena, try arena.print("\n  warning    {s}", .{warning}));
    }
    return out.items;
}

fn statusIncomplete(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    want_json: bool,
    phase: []const u8,
    message: []const u8,
    session: SessionState,
) ![]const u8 {
    _ = io;
    _ = paths;
    if (want_json) {
        return statusJson(arena, false, phase, session.expires_at, session.warnings, null, null, null);
    }
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(arena, "server mode: stale");
    if (!std.mem.eql(u8, phase, "stale")) {
        try out.appendSlice(arena, try arena.print("\n  phase      {s}", .{phase}));
    }
    try out.appendSlice(arena, try arena.print("\n  state      {s}", .{message}));
    for (session.warnings) |warning| {
        try out.appendSlice(arena, try arena.print("\n  warning    {s}", .{warning}));
    }
    return out.items;
}

fn statusExpired(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    want_json: bool,
    session: SessionState,
) ![]const u8 {
    _ = io;
    _ = paths;
    if (want_json) {
        return statusJson(arena, false, "expired", session.expires_at, session.warnings, null, null, null);
    }
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(arena, try arena.print(
        "server mode: expired\n  expires    {d}\n  state      run `kxdesk server-mode recover`",
        .{session.expires_at orelse 0},
    ));
    for (session.warnings) |warning| {
        try out.appendSlice(arena, try arena.print("\n  warning    {s}", .{warning}));
    }
    return out.items;
}

/// Tagged SSH key items of the personal account.
fn sshKeyItems(arena: std.mem.Allocator, io: std.Io, op: []const u8) ![]const Item {
    if (try output(arena, io, &.{ op, "signin", "--account", account }, null) == null) {
        log.warn("1Password sign-in did not finish; using the session op already has", .{});
    }

    const listing = try output(arena, io, &.{ op, "item", "list", "--account", account, "--format=json" }, null) orelse {
        // Said rather than returned silently: its cause is not the mode's but
        // the process's - a child of the daemon is refused 1Password's app
        // however well the CLI is set up, while a shell is answered.
        log.warn(
            "`op item list` answered nothing: either the CLI is not signed in, or this process is not one 1Password answers - a shell is, the daemon is not",
            .{},
        );
        return error.OnePasswordUnavailable;
    };

    return selectKeyItems(arena, listing);
}

/// Materialize every selected key. All must succeed: a partial set is worse than
/// none. Private halves are later deleted once the agent has loaded them.
fn materialize(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    op: []const u8,
    items: []const Item,
) ![]const Key {
    var keys = std.ArrayList(Key).empty;

    for (items) |item| {
        if (item.id.len == 0 or item.vault.id.len == 0) return error.InvalidOnePasswordResponse;
        const base = try arena.print("{s}/{s}_{s}", .{
            paths.keys,
            try slug(arena, item.title),
            item.id,
        });
        const public_path = try arena.print("{s}.pub", .{base});

        const reference = try arena.print("op://{s}/{s}/private key?ssh-format=openssh", .{
            item.vault.id,
            item.id,
        });
        const private_key = try output(arena, io, &.{ op, "read", "--account", account, reference }, null) orelse {
            log.warn("1Password would not hand over the private key for '{s}'", .{item.title});
            return error.OnePasswordUnavailable;
        };
        if (private_key.len == 0) return error.KeyMaterializationFailed;
        try writeAtomic(io, base, private_key, .{ .mode = file_mode });

        const public_reference = try arena.print("op://{s}/{s}/public key", .{
            item.vault.id,
            item.id,
        });
        const public_key = try output(arena, io, &.{ op, "read", "--account", account, public_reference }, null) orelse {
            log.warn("1Password would not hand over the public key for '{s}'", .{item.title});
            return error.OnePasswordUnavailable;
        };
        const trimmed_public = std.mem.trim(u8, public_key, " \t\r\n");
        if (trimmed_public.len == 0) return error.KeyMaterializationFailed;
        try writeAtomic(io, public_path, trimmed_public, .{ .mode = file_mode });

        try keys.append(arena, .{
            .id = item.id,
            .title = item.title,
            .private = base,
            .public_path = public_path,
            .public = trimmed_public,
        });
    }

    return keys.items;
}

fn deletePrivateKeys(io: std.Io, keys: []const Key) !void {
    for (keys) |key| {
        if (try lstatPath(key.private)) |info| {
            if ((info.mode & s_ifmt) != s_ifreg) return error.ServerModeUnsafePath;
            try std.Io.Dir.deleteFileAbsolute(io, key.private);
        }
    }
    if (keys.len > 0) {
        if (std.fs.path.dirname(keys[0].private)) |dir| _ = fsyncDir(dir);
    }
}

fn slug(arena: std.mem.Allocator, title: []const u8) ![]const u8 {
    const kept = try arena.alloc(u8, title.len);
    var length: usize = 0;
    for (title) |character| {
        const mapped: u8 = switch (character) {
            'A'...'Z' => character + ('a' - 'A'),
            '/', ' ' => '_',
            else => character,
        };
        switch (mapped) {
            'a'...'z', '0'...'9', '_', '-' => {
                kept[length] = mapped;
                length += 1;
            },
            else => {},
        }
    }
    if (length == 0) return "key";
    return kept[0..length];
}

/// Spawn a fresh agent on our socket. An existing live socket is never reused
/// or killed; a stale socket file owned by us is removed first.
fn ensureAgent(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    session: *SessionState,
    ssh_agent: []const u8,
    ssh_add: []const u8,
) !void {
    switch (try inspectSocket(paths.sock)) {
        .absent => {},
        .stale => try removeSocketFile(io, paths.sock),
        .live => return error.AgentSocketOccupied,
    }

    const vector = try terminated(arena, &.{ ssh_agent, "-D", "-a", paths.sock });
    const pid = platform.kx_spawn_detached(vector.items.ptr);
    if (pid <= 0) return error.AgentNotStarted;

    var start_usec: i64 = 0;
    var uid: u32 = 0;
    var process_path: [std.fs.max_path_bytes]u8 = undefined;
    if (!platform.kx_process_info(pid, &start_usec, &uid, &process_path, process_path.len)) {
        std.posix.kill(pid, .TERM) catch {};
        return error.AgentNotStarted;
    }
    if (uid != platform.kx_uid()) {
        std.posix.kill(pid, .TERM) catch {};
        return error.AgentNotStarted;
    }

    const expected = try resolveRealPath(arena, ssh_agent);
    session.agent_pid = pid;
    session.agent_start_usec = start_usec;
    session.agent_path = expected;
    try persist(arena, io, paths, session);

    var waited: u32 = 0;
    while (waited < socket_timeout_ms) : (waited += socket_poll_ms) {
        if ((try lstatPath(paths.sock)) != null) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(socket_poll_ms), .awake) catch {};
    }

    const info = (try lstatPath(paths.sock)) orelse return error.AgentNotStarted;
    if ((info.mode & s_ifmt) != s_ifsock) return error.ServerModeUnsafePath;
    if (info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
    try chmodNoFollow(io, paths.sock, 0o600);

    if (!agentAnswers(arena, io, ssh_add, paths.sock)) return error.AgentNotStarted;
}

/// Load every key; any refusal fails the run so a partial set is never served.
fn loadKeys(
    arena: std.mem.Allocator,
    io: std.Io,
    ssh_add: []const u8,
    socket: []const u8,
    keys: []const Key,
    ttl_seconds: i64,
) !usize {
    const environment = try minimalEnvironment(arena, socket);
    const ttl_text = try arena.print("{d}", .{ttl_seconds});
    var loaded: usize = 0;

    for (keys) |key| {
        const argv: []const []const u8 = if (ttl_seconds > 0)
            &.{ ssh_add, "-t", ttl_text, key.private }
        else
            &.{ ssh_add, key.private };
        const result = std.process.run(arena, io, .{
            .argv = argv,
            .environ_map = &environment,
        }) catch |err| {
            log.warn("cannot run ssh-add for '{s}': {s}", .{ key.title, @errorName(err) });
            return error.SshAddFailed;
        };
        switch (result.term) {
            .exited => |code| if (code != 0) {
                log.warn("ssh-add refused '{s}' (exit {d})", .{ key.title, code });
                return error.SshAddFailed;
            },
            else => return error.SshAddFailed,
        }
        loaded += 1;
    }
    return loaded;
}

const SocketState = enum { absent, stale, live };

/// Validate a socket path: it must be a real socket owned by us, never a
/// symlink or another file type.
fn inspectSocket(socket: []const u8) !SocketState {
    const info = (try lstatPath(socket)) orelse return .absent;
    if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
    if ((info.mode & s_ifmt) != s_ifsock) return error.ServerModeUnsafePath;
    if (info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;

    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const c = try cPath(&buf, socket);
    if (platform.kx_socket_is_live(c)) return .live;
    return .stale;
}

fn removeSocketFile(io: std.Io, socket: []const u8) !void {
    const info = (try lstatPath(socket)) orelse return;
    if ((info.mode & s_ifmt) != s_ifsock or info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
    try std.Io.Dir.deleteFileAbsolute(io, socket);
    if (std.fs.path.dirname(socket)) |dir| _ = fsyncDir(dir);
}

/// Stop our recorded agent only when its pid, start time and executable path
/// still match. An unknown live socket is refused, never killed.
fn stopAgent(arena: std.mem.Allocator, io: std.Io, paths: Paths, session_opt: ?*SessionState) !void {
    _ = arena;
    var stopped_ours = false;
    if (session_opt) |session| {
        if (agentRecordOf(session)) |record| {
            var buf: [std.fs.max_path_bytes:0]u8 = undefined;
            const expected = try cPath(&buf, record.path);
            if (platform.kx_process_matches(record.pid, record.start_usec, expected)) {
                std.posix.kill(record.pid, .TERM) catch |err| switch (err) {
                    error.ProcessNotFound => {},
                    else => return err,
                };
                if (!waitGone(io, record.pid, record.start_usec, expected, stop_timeout_ms)) {
                    if (platform.kx_process_matches(record.pid, record.start_usec, expected)) {
                        std.posix.kill(record.pid, .KILL) catch {};
                    }
                    if (!waitGone(io, record.pid, record.start_usec, expected, stop_timeout_ms)) return error.AgentNotStopped;
                }
                stopped_ours = true;
            }
        }
    }

    switch (try inspectSocket(paths.sock)) {
        .absent => {},
        .stale => try removeSocketFile(io, paths.sock),
        .live => {
            // Either our agent did not die or something unknown occupies the
            // socket; never kill an unknown process.
            if (!stopped_ours) {
                log.warn("a live process unknown to server mode occupies {s}; refusing to kill it", .{paths.sock});
            }
            return error.AgentSocketOccupied;
        },
    }
}

fn waitGone(io: std.Io, pid: i32, start_usec: i64, expected: [*:0]const u8, timeout_ms: u32) bool {
    var waited: u32 = 0;
    while (waited <= timeout_ms) : (waited += socket_poll_ms) {
        if (!platform.kx_process_matches(pid, start_usec, expected)) return true;
        if (waited >= timeout_ms) break;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(socket_poll_ms), .awake) catch {};
    }
    return false;
}

/// Delete the whole `keys` directory, refusing to traverse a symlinked one.
fn deleteKeysDir(io: std.Io, paths: Paths) !void {
    const info = (try lstatPath(paths.keys)) orelse return;
    if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
    if ((info.mode & s_ifmt) != s_ifdir) return error.ServerModeUnsafePath;
    if (info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;

    var parent = try std.Io.Dir.openDirAbsolute(io, paths.dir, .{ .iterate = true });
    defer parent.close(io);
    try parent.deleteTree(io, "keys");
    _ = fsyncDir(paths.dir);
}

fn agentAnswers(arena: std.mem.Allocator, io: std.Io, ssh_add: []const u8, socket: []const u8) bool {
    const environment = minimalEnvironment(arena, socket) catch return false;
    const result = std.process.run(arena, io, .{
        .argv = &.{ ssh_add, "-l" },
        .environ_map = &environment,
    }) catch return false;
    return switch (result.term) {
        .exited => |code| code == 0 or code == 1,
        else => false,
    };
}

fn identityCount(arena: std.mem.Allocator, io: std.Io, ssh_add: []const u8, socket: []const u8) usize {
    const environment = minimalEnvironment(arena, socket) catch return 0;
    const result = std.process.run(arena, io, .{
        .argv = &.{ ssh_add, "-l" },
        .environ_map = &environment,
    }) catch return 0;

    switch (result.term) {
        .exited => |code| if (code > 1) return 0,
        else => return 0,
    }

    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, result.stdout, " \t\r\n"), '\n');
    while (lines.next()) |line| {
        if (line.len > 0) count += 1;
    }
    return count;
}

/// A small environment for ssh/git/ssh-add helpers: HOME, PATH, user identity,
/// TMPDIR, plus SSH_AUTH_SOCK when given. `op` keeps the inherited environment
/// because the desktop app integration needs it.
fn minimalEnvironment(arena: std.mem.Allocator, socket: ?[]const u8) !std.process.Environ.Map {
    var environment = std.process.Environ.Map.init(arena);
    var raw: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.kx_env("HOME", &raw, raw.len)) {
        try environment.put("HOME", try arena.dupe(u8, std.mem.sliceTo(&raw, 0)));
    }
    if (platform.kx_env("PATH", &raw, raw.len)) {
        try environment.put("PATH", try arena.dupe(u8, std.mem.sliceTo(&raw, 0)));
    } else {
        try environment.put("PATH", "/usr/bin:/bin:/usr/sbin:/sbin");
    }
    for ([_][]const u8{ "USER", "LOGNAME", "TMPDIR", "LANG" }) |name| {
        var name_buf: [16:0]u8 = undefined;
        const cname = try cPathFixed(&name_buf, name);
        if (platform.kx_env(cname, &raw, raw.len)) {
            try environment.put(name, try arena.dupe(u8, std.mem.sliceTo(&raw, 0)));
        }
    }
    if (socket) |sock| try environment.put("SSH_AUTH_SOCK", sock);
    return environment;
}

/// The fragment ssh includes: a catch-all host with our agent.
fn sshFragmentText(arena: std.mem.Allocator, socket: []const u8) ![]const u8 {
    return arena.print("Host *\n  IdentityAgent \"{s}\"\n", .{socket});
}

/// The ssh config with our Include at the top, idempotently. Exported for tests.
pub fn withSshInclude(arena: std.mem.Allocator, original: []const u8, fragment: []const u8) ![]u8 {
    const line = try arena.print("Include \"{s}\"\n", .{fragment});
    if (std.mem.startsWith(u8, original, line)) return arena.dupe(u8, original);
    return std.mem.concat(arena, u8, &.{ line, original });
}

/// Snapshot the original ssh config byte-for-byte (or record its absence) and
/// write the managed fragment. Persists before the config is touched.
fn snapshotSsh(arena: std.mem.Allocator, io: std.Io, paths: Paths, session: *SessionState) !void {
    const config_path = try sshConfigPath(arena);
    const info = try lstatPath(config_path);
    if (info) |existing| {
        if ((existing.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
        if ((existing.mode & s_ifmt) != s_ifreg) return error.ServerModeUnsafePath;
        const original = (try readManagedText(arena, io, config_path)) orelse return error.ServerModeUnsafePath;
        if ((try lstatPath(paths.ssh_backup)) == null) {
            try writeAtomic(io, paths.ssh_backup, original, .{ .mode = file_mode });
        }
        session.ssh_config_present = true;
    } else {
        session.ssh_config_present = false;
    }
    session.ssh_snapshot = true;
    try persist(arena, io, paths, session);

    const fragment = try sshFragmentText(arena, paths.sock);
    try writeAtomic(io, paths.ssh_fragment, fragment, .{ .mode = file_mode });
}

/// Point ~/.ssh/config at the fragment and verify the effective config.
fn wireSsh(arena: std.mem.Allocator, io: std.Io, paths: Paths) !void {
    const config_path = try sshConfigPath(arena);
    const ssh_dir = std.fs.path.dirname(config_path) orelse return error.InvalidPath;
    try ensureSshDirectory(io, ssh_dir);

    const original = (try readManagedText(arena, io, config_path)) orelse "";
    const rewritten = try withSshInclude(arena, original, paths.ssh_fragment);
    try writeAtomic(io, config_path, rewritten, .{ .mode = file_mode, .preserve = true });
    try verifySshWiring(arena, io, paths);
}

fn verifySshWiring(arena: std.mem.Allocator, io: std.Io, paths: Paths) !void {
    const ssh = exec.path(arena, "ssh") catch return error.SshWiringUnverified;
    const environment = try minimalEnvironment(arena, null);
    const result = std.process.run(arena, io, .{
        .argv = &.{ ssh, "-G", "kxdesk.invalid" },
        .environ_map = &environment,
    }) catch return error.SshWiringUnverified;
    switch (result.term) {
        .exited => |code| if (code != 0) return error.SshWiringUnverified,
        else => return error.SshWiringUnverified,
    }

    var found = false;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        const space = std.mem.indexOfAny(u8, line, " \t") orelse continue;
        const key = line[0..space];
        if (!std.ascii.eqlIgnoreCase(key, "identityagent")) continue;
        var value = std.mem.trim(u8, line[space..], " \t");
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
            value = value[1 .. value.len - 1];
        }
        found = std.mem.eql(u8, value, paths.sock);
    }
    if (!found) return error.SshWiringUnverified;
}

/// Put the original ssh config back, removing it when it was absent originally.
fn restoreSshConfig(arena: std.mem.Allocator, io: std.Io, paths: Paths, session_opt: ?*SessionState) !void {
    const backup_exists = (try lstatPath(paths.ssh_backup)) != null;
    if (backup_exists) {
        const recorded = (try readManagedText(arena, io, paths.ssh_backup)) orelse return error.MissingSshBackup;
        const config_path = try sshConfigPath(arena);
        const ssh_dir = std.fs.path.dirname(config_path) orelse return error.InvalidPath;
        try ensureSshDirectory(io, ssh_dir);
        try writeAtomic(io, config_path, recorded, .{ .mode = file_mode, .preserve = true });
        try deleteRegularMaybe(io, paths.ssh_backup);
        if (session_opt) |session| {
            session.ssh_snapshot = false;
            session.ssh_config_present = false;
        }
        return;
    }

    if (session_opt) |session| {
        if (!session.ssh_snapshot) return;
        if (session.ssh_config_present) return error.MissingSshBackup;
        const config_path = try sshConfigPath(arena);
        if (try lstatPath(config_path)) |info| {
            if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
            if ((info.mode & s_ifmt) != s_ifreg) return error.ServerModeUnsafePath;
            try std.Io.Dir.deleteFileAbsolute(io, config_path);
            if (std.fs.path.dirname(config_path)) |dir| _ = fsyncDir(dir);
        }
        session.ssh_snapshot = false;
    }
}

/// A git setting and its snapshot value (null means unset).
pub const GitSetting = struct {
    key: []const u8,
    value: ?[]const u8,
};

pub fn parseGitSnapshot(arena: std.mem.Allocator, text: []const u8) ![]const GitSetting {
    return std.json.parseFromSliceLeaky([]const GitSetting, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch return error.InvalidGitSnapshot;
}

fn snapshotGit(arena: std.mem.Allocator, io: std.Io, paths: Paths, session: *SessionState) !void {
    var settings = std.ArrayList(GitSetting).empty;
    for (git_settings) |key| {
        try settings.append(arena, .{
            .key = key,
            .value = try gitGet(arena, io, key),
        });
    }
    const text = try std.json.Stringify.valueAlloc(arena, settings.items, .{ .whitespace = .indent_2 });
    try writeAtomic(io, paths.git_backup, try arena.print("{s}\n", .{text}), .{ .mode = file_mode });
    session.git_snapshot = true;
    try persist(arena, io, paths, session);
}

fn restoreGit(arena: std.mem.Allocator, io: std.Io, paths: Paths, session_opt: ?*SessionState) !void {
    const backup_exists = (try lstatPath(paths.git_backup)) != null;
    if (!backup_exists) {
        if (session_opt) |session| {
            if (session.git_snapshot) return error.MissingGitBackup;
        }
        return;
    }

    const recorded = (try readManagedText(arena, io, paths.git_backup)) orelse return error.MissingGitBackup;
    const settings = try parseGitSnapshot(arena, recorded);
    for (settings) |setting| {
        if (setting.value) |value| {
            try gitSet(arena, io, setting.key, value);
        } else {
            try gitUnset(arena, io, setting.key);
        }
    }
    try deleteRegularMaybe(io, paths.git_backup);
    if (session_opt) |session| session.git_snapshot = false;
}

/// Write the signing wrapper and point git at the chosen public key.
fn wireSigning(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    home_dir: []const u8,
    keys: []const Key,
) !?[]const u8 {
    if (keys.len == 0) return null;

    const current = try gitGet(arena, io, "user.signingkey");

    var chosen: ?Key = null;
    if (current) |identity| {
        for (keys) |key| {
            if (try identityMatches(arena, io, home_dir, identity, key)) {
                chosen = key;
                break;
            }
        }
    }
    if (chosen == null) {
        for (keys) |key| {
            if (isEd25519(key.public)) {
                chosen = key;
                break;
            }
        }
    }
    if (chosen == null) {
        // No ed25519 matched: still serve the first key rather than leave git
        // signing unwired, but prefer ed25519 when it exists.
        for (keys) |key| {
            chosen = key;
            break;
        }
    }
    const key = chosen orelse return null;

    const ssh_keygen = try resolveRealPath(arena, try exec.path(arena, "ssh-keygen"));
    const wrapper = try arena.print(
        "#!/bin/sh\nexport SSH_AUTH_SOCK={s}\nexec {s} \"$@\"\n",
        .{ try shellQuote(arena, paths.sock), try shellQuote(arena, ssh_keygen) },
    );
    try writeAtomic(io, paths.wrapper, wrapper, .{ .mode = executable_mode });

    try gitSet(arena, io, "gpg.format", "ssh");
    try gitSet(arena, io, "gpg.ssh.program", paths.wrapper);
    try gitSet(arena, io, "user.signingkey", key.public_path);
    return key.public_path;
}

fn isEd25519(public_text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, public_text, " \t\r\n");
    return std.mem.startsWith(u8, trimmed, "ssh-ed25519 ");
}

const KeyTokens = struct { kind: []const u8, blob: []const u8 };

fn keyTokens(text: []const u8) ?KeyTokens {
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const kind = tokens.next() orelse return null;
    const blob = tokens.next() orelse return null;
    if (!(std.mem.startsWith(u8, kind, "ssh-") or
        std.mem.startsWith(u8, kind, "ecdsa-") or
        std.mem.startsWith(u8, kind, "sk-"))) return null;
    return .{ .kind = kind, .blob = blob };
}

fn keyMaterialMatches(current: []const u8, public_text: []const u8) bool {
    const target = keyTokens(public_text) orelse return false;
    const trimmed = std.mem.trim(u8, current, " \t\r\n");
    if (keyTokens(trimmed)) |tokens| {
        return std.mem.eql(u8, tokens.kind, target.kind) and std.mem.eql(u8, tokens.blob, target.blob);
    }
    // A bare base64 blob is also accepted.
    if (std.mem.indexOfScalar(u8, trimmed, ' ') == null and std.mem.indexOfScalar(u8, trimmed, '\t') == null) {
        if (std.mem.eql(u8, trimmed, target.blob)) return true;
    }
    return false;
}

fn identityMatches(
    arena: std.mem.Allocator,
    io: std.Io,
    home_dir: []const u8,
    raw_current: []const u8,
    key: Key,
) !bool {
    var current = std.mem.trim(u8, raw_current, " \t\r\n");
    if (std.mem.startsWith(u8, current, "key::")) current = current["key::".len..];
    if (current.len == 0) return false;

    if (keyMaterialMatches(current, key.public)) return true;
    if (std.mem.eql(u8, current, key.public_path)) return true;

    // Path form: ~/..., absolute, or relative to the home directory.
    var path = current;
    if (std.mem.startsWith(u8, path, "~/")) {
        path = try arena.print("{s}/{s}", .{ home_dir, path[2..] });
    }
    const contents = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_text)) catch return false;
    return keyMaterialMatches(contents, key.public);
}

fn gitGet(arena: std.mem.Allocator, io: std.Io, key: []const u8) !?[]const u8 {
    const git = try exec.path(arena, "git");
    const environment = try minimalEnvironment(arena, null);
    const result = std.process.run(arena, io, .{
        .argv = &.{ git, "config", "--global", "--get", key },
        .environ_map = &environment,
    }) catch |err| return err;
    switch (result.term) {
        .exited => |code| {
            if (code == 0) return std.mem.trimEnd(u8, result.stdout, "\r\n");
            if (code == 1) return null;
            log.warn("git config --get {s} exited {d}", .{ key, code });
            return error.GitConfigFailed;
        },
        else => return error.GitConfigFailed,
    }
}

fn gitSet(arena: std.mem.Allocator, io: std.Io, key: []const u8, value: []const u8) !void {
    const git = try exec.path(arena, "git");
    const environment = try minimalEnvironment(arena, null);
    const result = std.process.run(arena, io, .{
        .argv = &.{ git, "config", "--global", key, value },
        .environ_map = &environment,
    }) catch return error.GitConfigFailed;
    switch (result.term) {
        .exited => |code| if (code != 0) {
            log.warn("git config {s} exited {d}", .{ key, code });
            return error.GitConfigFailed;
        },
        else => return error.GitConfigFailed,
    }
}

fn gitUnset(arena: std.mem.Allocator, io: std.Io, key: []const u8) !void {
    const git = try exec.path(arena, "git");
    const environment = try minimalEnvironment(arena, null);
    const result = std.process.run(arena, io, .{
        .argv = &.{ git, "config", "--global", "--unset-all", key },
        .environ_map = &environment,
    }) catch return error.GitConfigFailed;
    switch (result.term) {
        .exited => |code| {
            // 5 means the key was already unset, which is the state being restored.
            if (code != 0 and code != 5) {
                log.warn("git config --unset-all {s} exited {d}", .{ key, code });
                return error.GitConfigFailed;
            }
        },
        else => return error.GitConfigFailed,
    }
}

fn sessionSigning(arena: std.mem.Allocator, io: std.Io, paths: Paths) ?[]const u8 {
    _ = paths;
    return gitGet(arena, io, "user.signingkey") catch null;
}

fn setLaunchAgents(
    arena: std.mem.Allocator,
    io: std.Io,
    paths: Paths,
    home_dir: []const u8,
    on: bool,
    ttl_seconds: i64,
    warnings: ?*std.ArrayList([]const u8),
) !void {
    if (!on) {
        try removeOwnLaunchAgents(arena, io, paths, home_dir);
        return;
    }

    const launch_agents = try arena.print("{s}/Library/LaunchAgents", .{home_dir});
    const caffeinate_plist_path = try arena.print("{s}/{s}.plist", .{ launch_agents, caffeinate_label });
    const cleanup_plist_path = try arena.print("{s}/{s}.plist", .{ launch_agents, cleanup_label });
    const domain = try arena.print("gui/{d}", .{platform.kx_uid()});
    const launchctl = exec.path(arena, "launchctl") catch null;

    try ensureLaunchAgentsDir(io, launch_agents);

    // Caffeinate: AC keep-awake.
    try writeAtomic(io, caffeinate_plist_path, caffeinate_plist, .{ .mode = plist_mode });
    // Cleanup: run after reboot/login and, when a TTL is set, every minute.
    const self_path = selfPath(arena, io) catch null;
    if (self_path) |self| {
        const cleanup_plist = try cleanupPlistText(arena, self, ttl_seconds);
        try writeAtomic(io, cleanup_plist_path, cleanup_plist, .{ .mode = plist_mode });
    } else {
        const text = "cannot resolve this executable path; cleanup agent not installed";
        if (warnings) |list| try addWarning(arena, list, text) else log.warn("{s}", .{text});
    }

    if (launchctl) |lc| {
        for ([_][]const u8{ caffeinate_label, cleanup_label }) |label| {
            const service = try arena.print("{s}/{s}", .{ domain, label });
            const plist_path = if (std.mem.eql(u8, label, caffeinate_label)) caffeinate_plist_path else cleanup_plist_path;
            if (std.mem.eql(u8, label, cleanup_label) and self_path == null) continue;
            if (!launchdKnows(arena, lc, service)) {
                if (!succeeded(arena, &.{ lc, "bootstrap", domain, plist_path })) {
                    const text = try arena.print("launchd would not load {s}", .{plist_path});
                    if (warnings) |list| try addWarning(arena, list, text) else log.warn("{s}", .{text});
                }
            }
        }
    }
}

fn removeOwnLaunchAgents(arena: std.mem.Allocator, io: std.Io, paths: Paths, home_dir: []const u8) !void {
    _ = paths;
    const launch_agents = try arena.print("{s}/Library/LaunchAgents", .{home_dir});
    const domain = try arena.print("gui/{d}", .{platform.kx_uid()});
    const launchctl = exec.path(arena, "launchctl") catch null;

    // A cleanup job removing itself must not be terminated by its own bootout
    // before the rest of recovery finishes; its plist is still deleted.
    var self_is_cleanup = false;
    var service_name: [128]u8 = undefined;
    if (platform.kx_env("XPC_SERVICE_NAME", &service_name, service_name.len)) {
        self_is_cleanup = std.mem.eql(u8, std.mem.sliceTo(&service_name, 0), cleanup_label);
    }

    for ([_][]const u8{ caffeinate_label, cleanup_label }) |label| {
        const plist = try arena.print("{s}/{s}.plist", .{ launch_agents, label });
        try deleteRegularMaybe(io, plist);
        if (launchctl) |lc| {
            if (self_is_cleanup and std.mem.eql(u8, label, cleanup_label)) continue;
            const service = try arena.print("{s}/{s}", .{ domain, label });
            if (launchdKnows(arena, lc, service)) {
                _ = succeeded(arena, &.{ lc, "bootout", service });
            }
        }
    }
}

fn cleanupPlistText(arena: std.mem.Allocator, self: []const u8, ttl_seconds: i64) ![]const u8 {
    const escaped = try xmlEscape(arena, self);
    if (ttl_seconds > 0) {
        return arena.print(
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \\<plist version="1.0">
            \\<dict>
            \\  <key>Label</key>
            \\  <string>{s}</string>
            \\  <key>ProgramArguments</key>
            \\  <array>
            \\    <string>{s}</string>
            \\    <string>server-mode</string>
            \\    <string>recover</string>
            \\  </array>
            \\  <key>ProcessType</key>
            \\  <string>Background</string>
            \\  <key>RunAtLoad</key>
            \\  <true/>
            \\  <key>StartInterval</key>
            \\  <integer>60</integer>
            \\</dict>
            \\</plist>
            \\
        , .{ cleanup_label, escaped });
    }
    return arena.print(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>Label</key>
        \\  <string>{s}</string>
        \\  <key>ProgramArguments</key>
        \\  <array>
        \\    <string>{s}</string>
        \\    <string>server-mode</string>
        \\    <string>recover</string>
        \\  </array>
        \\  <key>ProcessType</key>
        \\  <string>Background</string>
        \\  <key>RunAtLoad</key>
        \\  <true/>
        \\</dict>
        \\</plist>
        \\
    , .{ cleanup_label, escaped });
}

fn xmlEscape(arena: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    for (input) |char| {
        switch (char) {
            '&' => try out.appendSlice(arena, "&amp;"),
            '<' => try out.appendSlice(arena, "&lt;"),
            '>' => try out.appendSlice(arena, "&gt;"),
            '"' => try out.appendSlice(arena, "&quot;"),
            '\'' => try out.appendSlice(arena, "&apos;"),
            else => try out.append(arena, char),
        }
    }
    return out.items;
}

fn selfPath(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try std.process.executablePath(io, &buffer);
    return arena.dupe(u8, buffer[0..length]);
}

fn launchdKnows(arena: std.mem.Allocator, launchctl: []const u8, service: []const u8) bool {
    return succeeded(arena, &.{ launchctl, "print", service });
}

fn shellQuote(arena: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.append(arena, '\'');
    for (input) |char| {
        if (char == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else {
            try out.append(arena, char);
        }
    }
    try out.append(arena, '\'');
    return out.items;
}

fn resolveRealPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var raw: [std.fs.max_path_bytes:0]u8 = undefined;
    const c = try cPath(&raw, path);
    var out: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.kx_real_path(c, &out, out.len)) {
        return arena.dupe(u8, std.mem.sliceTo(&out, 0));
    }
    return arena.dupe(u8, path);
}

/// Write `bytes` atomically: temp file in the same directory, fsync, rename,
/// parent fsync. Refuses symlinks and non-regular destinations. Existing mode is
/// preserved when requested, otherwise forced to `mode`.
const WriteOptions = struct {
    mode: std.Io.File.Permissions,
    preserve: bool = false,
};

fn writeAtomic(io: std.Io, path: []const u8, bytes: []const u8, options: WriteOptions) !void {
    const directory = std.fs.path.dirname(path) orelse return error.InvalidPath;
    const basename = std.fs.path.basename(path);

    var mode = options.mode;
    if (try lstatPath(path)) |info| {
        if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
        if ((info.mode & s_ifmt) != s_ifreg) return error.ServerModeUnsafePath;
        if (options.preserve) mode = permissionsFromMode(info.mode & 0o7777);
    }

    var attempt: u32 = 0;
    var temp_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var temp_path: []const u8 = "";
    var file: std.Io.File = undefined;
    while (true) : (attempt += 1) {
        if (attempt > 100) return error.TempFileUnavailable;
        const stamp = std.Io.Timestamp.now(io, .real).nanoseconds;
        temp_path = std.fmt.bufPrint(&temp_buffer, "{s}/.{s}.tmp.{d}.{d}", .{
            directory,
            basename,
            stamp,
            attempt,
        }) catch return error.NameTooLong;
        file = std.Io.Dir.createFileAbsolute(io, temp_path, .{
            .truncate = true,
            .exclusive = true,
            .permissions = mode,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        break;
    }

    var closed = false;
    defer if (!closed) file.close(io);
    errdefer std.Io.Dir.deleteFileAbsolute(io, temp_path) catch {};

    try file.writeStreamingAll(io, bytes);
    try file.setPermissions(io, mode);
    try file.sync(io);
    file.close(io);
    closed = true;

    std.Io.Dir.renameAbsolute(temp_path, path, io) catch |err| {
        std.Io.Dir.deleteFileAbsolute(io, temp_path) catch {};
        return err;
    };
    _ = fsyncDir(directory);
}

fn readManagedText(arena: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    if (try lstatPath(path)) |info| {
        if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
        if ((info.mode & s_ifmt) != s_ifreg) return error.ServerModeUnsafePath;
    } else return null;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_text));
    return bytes;
}

fn deleteRegularMaybe(io: std.Io, path: []const u8) !void {
    if (try lstatPath(path)) |info| {
        if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
        if ((info.mode & s_ifmt) != s_ifreg) return error.ServerModeUnsafePath;
        try std.Io.Dir.deleteFileAbsolute(io, path);
        if (std.fs.path.dirname(path)) |dir| _ = fsyncDir(dir);
    }
}

fn ensureSshDirectory(io: std.Io, ssh_dir: []const u8) !void {
    if (try lstatPath(ssh_dir)) |info| {
        if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
        if ((info.mode & s_ifmt) != s_ifdir) return error.ServerModeUnsafePath;
        if (info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
        try chmodNoFollow(io, ssh_dir, 0o700);
        return;
    }
    try ensureParents(io, ssh_dir);
    std.Io.Dir.createDirAbsolute(io, ssh_dir, directory_mode) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const info = (try lstatPath(ssh_dir)) orelse return error.ServerModeUnsafePath;
    if ((info.mode & s_ifmt) != s_ifdir or info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
    try chmodNoFollow(io, ssh_dir, 0o700);
}

fn ensureLaunchAgentsDir(io: std.Io, dir: []const u8) !void {
    if (try lstatPath(dir)) |info| {
        if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
        if ((info.mode & s_ifmt) != s_ifdir) return error.ServerModeUnsafePath;
        if (info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
        return;
    }
    try ensureParents(io, dir);
    std.Io.Dir.createDirAbsolute(io, dir, launch_agents_mode) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const info = (try lstatPath(dir)) orelse return error.ServerModeUnsafePath;
    if ((info.mode & s_ifmt) != s_ifdir or info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
}

/// State/keys/backup directories: created 0700 when absent, owned by us, never a
/// symlink, and forced back to 0700 every time.
fn ensurePrivateDir(io: std.Io, path: []const u8) !void {
    if (try lstatPath(path)) |info| {
        if ((info.mode & s_ifmt) == s_iflnk) return error.ServerModeUnsafePath;
        if ((info.mode & s_ifmt) != s_ifdir) return error.ServerModeUnsafePath;
        if (info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
    } else {
        try ensureParents(io, path);
        std.Io.Dir.createDirAbsolute(io, path, directory_mode) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const info = (try lstatPath(path)) orelse return error.ServerModeUnsafePath;
        if ((info.mode & s_ifmt) != s_ifdir or info.uid != platform.kx_uid()) return error.ServerModeUnsafePath;
    }
    try chmodNoFollow(io, path, 0o700);
}

fn ensureParents(io: std.Io, path: []const u8) !void {
    var index: usize = 1;
    while (index < path.len) : (index += 1) {
        if (path[index] != '/') continue;
        if (index == 0) continue;
        std.Io.Dir.createDirAbsolute(io, path[0..index], directory_mode) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

fn chmodNoFollow(io: std.Io, path: []const u8, mode: u32) !void {
    _ = io;
    var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
    const c = try cPath(&buffer, path);
    if (!platform.kx_chmod_nofollow(c, mode)) return error.PermissionDenied;
}

fn fsyncDir(path: []const u8) bool {
    var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
    const c = cPath(&buffer, path) catch return false;
    return platform.kx_fsync_dir(c);
}

const PathInfo = struct { mode: u32, uid: u32, gid: u32 };

fn lstatPath(path: []const u8) !?PathInfo {
    var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
    const c = try cPath(&buffer, path);
    var mode: u32 = 0;
    var uid: u32 = 0;
    var gid: u32 = 0;
    const answer = platform.kx_lstat(c, &mode, &uid, &gid);
    if (answer == 0) return null;
    if (answer < 0) return error.PathLookupFailed;
    return .{ .mode = mode, .uid = uid, .gid = gid };
}

fn cPath(buffer: *[std.fs.max_path_bytes:0]u8, path: []const u8) ![*:0]const u8 {
    if (path.len >= std.fs.max_path_bytes) return error.NameTooLong;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    return @ptrCast(buffer);
}

fn cPathFixed(buffer: *[16:0]u8, path: []const u8) ![*:0]const u8 {
    if (path.len >= 16) return error.NameTooLong;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    return @ptrCast(buffer);
}

fn permissionsFromMode(mode: u32) std.Io.File.Permissions {
    return @fromBackingInt(@intCast(mode));
}

fn nowSeconds(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
}

fn currentBootId(arena: std.mem.Allocator) ![]const u8 {
    var buffer: [128]u8 = undefined;
    if (!platform.kx_boot_id(&buffer, buffer.len)) return error.BootIdUnavailable;
    return arena.dupe(u8, std.mem.sliceTo(&buffer, 0));
}

fn readText(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_text));
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = io;
    const info = lstatPath(path) catch return false;
    return info != null;
}

/// Run `argv` and report whether it exited zero.
fn succeeded(scratch: std.mem.Allocator, argv: []const []const u8) bool {
    const vector = terminated(scratch, argv) catch return false;
    return platform.kx_exec_status(vector.items.ptr) == 0;
}

/// Run `argv` to completion and return its standard output, or null when it did
/// not exit zero - and when it could not be started at all.
fn output(
    scratch: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    environment: ?*const std.process.Environ.Map,
) !?[]u8 {
    const result = std.process.run(scratch, io, .{ .argv = argv, .environ_map = environment }) catch |err| {
        log.warn("cannot run {s}: {s}", .{ argv[0], @errorName(err) });
        return null;
    };
    switch (result.term) {
        .exited => |code| if (code != 0) {
            const said = std.mem.trim(u8, result.stderr, " \t\r\n");
            if (said.len == 0) {
                log.warn("{s} exited {d}", .{ argv[0], code });
            } else {
                log.warn("{s} exited {d}: {s}", .{ argv[0], code, said });
            }
            return null;
        },
        else => return null,
    }
    return result.stdout;
}

fn terminated(scratch: std.mem.Allocator, argv: []const []const u8) !std.ArrayList(?[*:0]const u8) {
    var vector = std.ArrayList(?[*:0]const u8).empty;
    for (argv) |argument| try vector.append(scratch, try scratch.dupeSentinel(u8, argument, 0));
    try vector.append(scratch, null);
    return vector;
}

/// The user's home directory, from the environment this client inherited.
fn home(arena: std.mem.Allocator) ![]const u8 {
    var environment: [std.fs.max_path_bytes]u8 = undefined;
    if (platform.kx_env("HOME", &environment, environment.len)) {
        return try arena.dupe(u8, std.mem.sliceTo(&environment, 0));
    }
    return error.HomeUnset;
}

fn sshConfigPath(arena: std.mem.Allocator) ![]const u8 {
    return arena.print("{s}/.ssh/config", .{try home(arena)});
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

const SavedEnv = struct {
    name: [:0]const u8,
    buffer: [std.fs.max_path_bytes:0]u8 = undefined,
    present: bool = false,

    fn save(name: [:0]const u8) SavedEnv {
        var saved = SavedEnv{ .name = name };
        if (getenv(name.ptr)) |value| {
            const text = std.mem.sliceTo(value, 0);
            if (text.len < saved.buffer.len) {
                @memcpy(saved.buffer[0..text.len], text);
                saved.buffer[text.len] = 0;
                saved.present = true;
            }
        }
        return saved;
    }

    fn restore(self: *const SavedEnv) void {
        if (self.present) {
            _ = setenv(self.name.ptr, @ptrCast(&self.buffer), 1);
        } else {
            _ = unsetenv(self.name.ptr);
        }
    }
};

fn removeTestTree(io: std.Io, path: []const u8) void {
    const parent = std.fs.path.dirname(path) orelse return;
    const base = std.fs.path.basename(path);
    var dir = std.Io.Dir.openDirAbsolute(io, parent, .{ .iterate = true }) catch return;
    defer dir.close(io);
    dir.deleteTree(io, base) catch {};
}

fn setEnvTest(name: [:0]const u8, value: []const u8) void {
    var buffer: [std.fs.max_path_bytes:0]u8 = undefined;
    const length = @min(value.len, buffer.len - 1);
    @memcpy(buffer[0..length], value[0..length]);
    buffer[length] = 0;
    _ = setenv(name.ptr, @ptrCast(&buffer), 1);
}

fn fakeOpDir(io: std.Io) ![]const u8 {
    const dir = "/tmp/kxdesk-tests-fake-bin";
    removeTestTree(io, dir);
    try ensureParents(io, dir);
    std.Io.Dir.createDirAbsolute(io, dir, directory_mode) catch {};
    const op = try std.mem.concat(std.heap.page_allocator, u8, &.{ dir, "/op" });
    defer std.heap.page_allocator.free(op);
    try writeAtomic(io, op, "#!/bin/sh\ncase \"$1\" in\n  signin) exit 0 ;;\n  item) printf '[]\\n'; exit 0 ;;\n  *) exit 1 ;;\nesac\n", .{ .mode = executable_mode });
    return dir;
}

test "session state JSON roundtrip and validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const original = SessionState{
        .phase = .@"error",
        .boot_id = "boot-uuid",
        .started_at = 10,
        .updated_at = 20,
        .expires_at = 30,
        .agent_pid = 1234,
        .agent_start_usec = 999_000,
        .agent_path = "/usr/bin/ssh-agent",
        .selected_key_ids = &.{ "id-1", "id-2" },
        .selected_key_titles = &.{ "Key One", "Key Two" },
        .warnings = &.{"a warning"},
        .last_error = "cleanup failed",
        .ssh_config_present = true,
        .ssh_snapshot = true,
        .git_snapshot = true,
        .ttl_seconds = 60,
    };
    const text = try formatSessionState(a, original);
    const parsed = try parseSessionState(a, text);
    try std.testing.expectEqual(original.phase, parsed.phase);
    try std.testing.expectEqualStrings(original.boot_id, parsed.boot_id);
    try std.testing.expectEqual(original.expires_at.?, parsed.expires_at.?);
    try std.testing.expectEqual(original.agent_pid.?, parsed.agent_pid.?);
    try std.testing.expectEqual(original.agent_start_usec.?, parsed.agent_start_usec.?);
    try std.testing.expectEqualStrings(original.agent_path.?, parsed.agent_path.?);
    try std.testing.expectEqual(@as(usize, 2), parsed.selected_key_ids.len);
    try std.testing.expectEqualStrings("id-2", parsed.selected_key_ids[1]);
    try std.testing.expectEqualStrings("Key Two", parsed.selected_key_titles[1]);
    try std.testing.expectEqualStrings("a warning", parsed.warnings[0]);
    try std.testing.expectEqualStrings("cleanup failed", parsed.last_error.?);
    try std.testing.expect(parsed.ssh_config_present);
    try std.testing.expect(parsed.ssh_snapshot);
    try std.testing.expect(parsed.git_snapshot);
    try std.testing.expectEqual(@as(i64, 60), parsed.ttl_seconds);

    // A minimal active session parses with the defaults.
    const active = try parseSessionState(a, "{\"phase\":\"active\",\"boot_id\":\"b\"}");
    try std.testing.expectEqual(Phase.active, active.phase);
    try std.testing.expect(active.expires_at == null);
    try std.testing.expect(active.selected_key_ids.len == 0);

    try std.testing.expectError(error.InvalidSessionState, parseSessionState(a, "not json"));
    try std.testing.expectError(error.InvalidSessionState, parseSessionState(a, "{\"phase\":\"bogus\"}"));
}

test "key selection requires SSH_KEY category and the server-mode tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const listing =
        \\[
        \\ {"id":"one","title":"Tagged","category":"SSH_KEY","tags":["server-mode"],"vault":{"id":"v"}},
        \\ {"id":"two","title":"Untagged","category":"SSH_KEY","tags":[],"vault":{"id":"v"}},
        \\ {"id":"three","title":"Other","category":"SSH_KEY","tags":["other"],"vault":{"id":"v"}},
        \\ {"id":"four","title":"Login","category":"LOGIN","tags":["server-mode"],"vault":{"id":"v"}},
        \\ {"id":"five","title":"No tags field","category":"SSH_KEY","vault":{"id":"v"}},
        \\ {"id":"six","title":"Mixed","category":"SSH_KEY","tags":["other","server-mode"],"vault":{"id":"v"}}
        \\]
    ;
    const selected = try selectKeyItems(a, listing);
    try std.testing.expectEqual(@as(usize, 2), selected.len);
    try std.testing.expectEqualStrings("one", selected[0].id);
    try std.testing.expectEqualStrings("six", selected[1].id);

    const none = try selectKeyItems(a, "[]");
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expectError(error.InvalidOnePasswordResponse, selectKeyItems(a, "{}"));
}

test "managed ssh include is inserted at the top and is idempotent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const original = "Host example\n  HostName example.com\n";
    const rewritten = try withSshInclude(a, original, "/state/ssh_config.fragment");
    try std.testing.expectEqualStrings(
        "Include \"/state/ssh_config.fragment\"\nHost example\n  HostName example.com\n",
        rewritten,
    );
    const again = try withSshInclude(a, rewritten, "/state/ssh_config.fragment");
    try std.testing.expectEqualStrings(rewritten, again);
}

test "atomic writes force or preserve mode and refuse symlinks" {
    const io = std.testing.io;
    const dir = "/tmp/kxdesk-tests-atomic";
    removeTestTree(io, dir);
    defer removeTestTree(io, dir);
    try ensureParents(io, dir);
    std.Io.Dir.createDirAbsolute(io, dir, directory_mode) catch {};

    const path = dir ++ "/file";
    try writeAtomic(io, path, "one", .{ .mode = file_mode });
    const info = (try lstatPath(path)).?;
    try std.testing.expectEqual(@as(u32, 0o600), info.mode & 0o777);
    const first = (try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(64)));
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings("one", first);

    // Preserve an existing non-private mode.
    try std.Io.Dir.cwd().setFilePermissions(io, path, permissionsFromMode(0o644), .{});
    try writeAtomic(io, path, "two", .{ .mode = file_mode, .preserve = true });
    const preserved = (try lstatPath(path)).?;
    try std.testing.expectEqual(@as(u32, 0o644), preserved.mode & 0o777);
    const second = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings("two", second);

    // Forcing private mode overrides a looser existing mode.
    try writeAtomic(io, path, "three", .{ .mode = file_mode });
    const forced = (try lstatPath(path)).?;
    try std.testing.expectEqual(@as(u32, 0o600), forced.mode & 0o777);

    // A symlinked destination is refused and left alone.
    const target = dir ++ "/target";
    const link = dir ++ "/link";
    try writeAtomic(io, target, "target", .{ .mode = file_mode });
    try std.Io.Dir.symLinkAbsolute(io, target, link, .{});
    try std.testing.expectError(
        error.ServerModeUnsafePath,
        writeAtomic(io, link, "overwritten", .{ .mode = file_mode }),
    );
    const untouched = try std.Io.Dir.cwd().readFileAlloc(io, target, std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(untouched);
    try std.testing.expectEqualStrings("target", untouched);
}

test "ssh config restore writes original bytes and removes backup" {
    const io = std.testing.io;
    const root = "/tmp/kxdesk-tests-restore-ok";
    removeTestTree(io, root);
    defer removeTestTree(io, root);

    var saved_home = SavedEnv.save("HOME");
    defer saved_home.restore();
    var saved_state = SavedEnv.save("KXDESK_SERVER_MODE_STATE");
    defer saved_state.restore();

    const home_dir = root ++ "/home";
    const state_dir = root ++ "/state";
    try ensureParents(io, home_dir ++ "/.ssh");
    std.Io.Dir.createDirAbsolute(io, home_dir ++ "/.ssh", directory_mode) catch {};
    setEnvTest("HOME", home_dir);
    setEnvTest("KXDESK_SERVER_MODE_STATE", state_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = try Paths.derive(a, home_dir);
    try ensurePrivateDir(io, paths.dir);
    try ensurePrivateDir(io, paths.backup);

    const config_path = home_dir ++ "/.ssh/config";
    try writeAtomic(io, config_path, "modified\n", .{ .mode = file_mode });
    try writeAtomic(io, paths.ssh_backup, "original bytes\n", .{ .mode = file_mode });

    try restoreSshConfig(a, io, paths, null);
    const restored = try std.Io.Dir.cwd().readFileAlloc(io, config_path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("original bytes\n", restored);
    try std.testing.expect((try lstatPath(paths.ssh_backup)) == null);
}

test "restore failure keeps backups and error state for retry" {
    const io = std.testing.io;
    const root = "/tmp/kxdesk-tests-restore-fail";
    removeTestTree(io, root);
    defer removeTestTree(io, root);

    var saved_home = SavedEnv.save("HOME");
    defer saved_home.restore();
    var saved_state = SavedEnv.save("KXDESK_SERVER_MODE_STATE");
    defer saved_state.restore();

    const home_dir = root ++ "/home";
    const state_dir = root ++ "/state";
    try ensureParents(io, home_dir ++ "/.ssh");
    std.Io.Dir.createDirAbsolute(io, home_dir ++ "/.ssh", directory_mode) catch {};
    setEnvTest("HOME", home_dir);
    setEnvTest("KXDESK_SERVER_MODE_STATE", state_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = try Paths.derive(a, home_dir);
    try ensurePrivateDir(io, paths.dir);
    try ensurePrivateDir(io, paths.keys);
    try writeAtomic(io, try a.print("{s}/key", .{paths.keys}), "private", .{ .mode = file_mode });
    try ensurePrivateDir(io, paths.backup);
    try writeAtomic(io, paths.ssh_backup, "original bytes\n", .{ .mode = file_mode });

    // A directory where the config file should be makes the restore fail.
    try std.Io.Dir.createDirAbsolute(io, home_dir ++ "/.ssh/config", directory_mode);

    var session = SessionState{
        .phase = .active,
        .boot_id = try currentBootId(a),
        .started_at = nowSeconds(io),
        .updated_at = nowSeconds(io),
        .ssh_config_present = true,
        .ssh_snapshot = true,
    };
    try writeState(a, io, paths, session);

    try std.testing.expectError(
        error.ServerModeRecoveryIncomplete,
        teardown(a, io, paths, &session, "test"),
    );

    // Backup and error state survive; private keys were still wiped.
    try std.testing.expect((try lstatPath(paths.ssh_backup)) != null);
    const backup = try std.Io.Dir.cwd().readFileAlloc(io, paths.ssh_backup, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(backup);
    try std.testing.expectEqualStrings("original bytes\n", backup);
    try std.testing.expect((try lstatPath(paths.keys)) == null);

    const loaded = try loadState(a, io, paths);
    switch (loaded) {
        .ok => |stored| {
            try std.testing.expectEqual(Phase.@"error", stored.phase);
            try std.testing.expect(stored.last_error != null);
            try std.testing.expect(std.mem.indexOf(u8, stored.last_error.?, "ssh restore") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "enter with no tagged keys fails and rolls back" {
    const io = std.testing.io;
    const root = "/tmp/kxdesk-tests-no-keys";
    removeTestTree(io, root);
    defer removeTestTree(io, root);

    var saved_home = SavedEnv.save("HOME");
    defer saved_home.restore();
    var saved_path = SavedEnv.save("PATH");
    defer saved_path.restore();
    var saved_state_db = SavedEnv.save("KXDESK_STATE");
    defer saved_state_db.restore();
    var saved_state_dir = SavedEnv.save("KXDESK_SERVER_MODE_STATE");
    defer saved_state_dir.restore();

    const home_dir = root ++ "/home";
    try ensureParents(io, home_dir);
    std.Io.Dir.createDirAbsolute(io, home_dir, directory_mode) catch {};
    const bin_dir = try fakeOpDir(io);
    defer removeTestTree(io, bin_dir);
    const path_value = try std.fmt.allocPrint(std.heap.page_allocator, "{s}:/usr/bin:/bin", .{bin_dir});
    defer std.heap.page_allocator.free(path_value);
    setEnvTest("PATH", path_value);
    setEnvTest("HOME", home_dir);
    const state_dir = root ++ "/state";
    setEnvTest("KXDESK_SERVER_MODE_STATE", state_dir);
    const db_path = root ++ "/state.db";
    setEnvTest("KXDESK_STATE", db_path);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.NoSshKeys, serverMode(a, io, &.{"enter"}));

    const paths = try Paths.derive(a, home_dir);
    try std.testing.expect((try lstatPath(paths.state)) == null);
    try std.testing.expect((try lstatPath(paths.keys)) == null);
}
