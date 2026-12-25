//! Resolving external commands the CLI runs.

const std = @import("std");

const platform = @import("platform.zig");

pub fn path(gpa: std.mem.Allocator, name: [:0]const u8) ![:0]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (!platform.kx_which(name.ptr, &buffer, buffer.len)) return error.NotInstalled;
    return gpa.dupeSentinel(u8, std.mem.sliceTo(&buffer, 0), 0);
}
