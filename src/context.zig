//! The context a local command runs with.

const std = @import("std");

const state = @import("store.zig");

pub const Context = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    store: *state.Store,
};
