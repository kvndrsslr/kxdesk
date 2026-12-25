//! The context a command runs with, kept apart from the registry so command
//! implementations can name it without importing `commands.zig`.

const std = @import("std");

const state = @import("store.zig");
const omniwm = @import("omniwm.zig");

/// What a command gets to work with.
pub const Context = struct {
    /// Everything the command allocates comes from here, and the task frees the
    /// whole arena when it returns, so nothing has to be handed back.
    arena: std.mem.Allocator,
    io: std.Io,
    omniwm: *omniwm.Client,
    /// Durable state: what the daemon remembers across restarts, and what the
    /// `state` command reads and writes for everything else.
    store: *state.Store,
    /// When this daemon started, for the uptime in `status`.
    started: std.Io.Timestamp,
};
