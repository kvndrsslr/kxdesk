//! Thin Zig bindings for `src/platform.m`.

pub extern "c" fn kx_uid() u32;
pub extern "c" fn kx_console_uid() u32;
pub extern "c" fn kx_self_path(out: [*]u8, cap: usize) bool;
pub extern "c" fn kx_exec_status(argv: [*]const ?[*:0]const u8) i32;
pub extern "c" fn kx_spawn_detached(argv: [*]const ?[*:0]const u8) i32;
pub extern "c" fn kx_which(name: [*:0]const u8, out: [*]u8, cap: usize) bool;
pub extern "c" fn kx_env(name: [*:0]const u8, out: [*]u8, cap: usize) bool;
pub extern "c" fn kx_socket_message(
    path: [*:0]const u8,
    request: [*]const u8,
    request_size: usize,
    out: [*]u8,
    cap: usize,
) i64;
