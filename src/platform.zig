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
pub extern "c" fn kx_lstat(path: [*:0]const u8, mode: *u32, uid: *u32, gid: *u32) i32;
pub extern "c" fn kx_chmod_nofollow(path: [*:0]const u8, mode: u32) bool;
pub extern "c" fn kx_fsync_dir(path: [*:0]const u8) bool;
pub extern "c" fn kx_boot_id(out: [*]u8, cap: usize) bool;
pub extern "c" fn kx_real_path(path: [*:0]const u8, out: [*]u8, cap: usize) bool;
pub extern "c" fn kx_process_info(
    pid: i32,
    start_usec: *i64,
    uid: *u32,
    path: [*]u8,
    cap: usize,
) bool;
pub extern "c" fn kx_process_matches(pid: i32, start_usec: i64, expected_path: [*:0]const u8) bool;
pub extern "c" fn kx_socket_is_live(path: [*:0]const u8) bool;
