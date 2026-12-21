//! Root helper for `kxdesk shadow`: finds the console user's Dock, injects the
//! embedded arm64e stub through Apple's debugserver, and keeps it present across
//! Dock restarts. The native half lives in `src/shadow_helper.c`.

const std = @import("std");

extern "c" fn kx_shadow_helper_main() c_int;

pub fn main() void {
    std.process.exit(@intCast(kx_shadow_helper_main()));
}
