//! The bootstrap name the daemon registers and every client looks up: the CLI's
//! control channel.
//!
//! `KXDESK_BOOTSTRAP` replaces the base (`org.kdressler.kxdesk`), so a checkout
//! daemon and the client that talks to it can run beside the installed service.
//! A daemon started that way is a probe, and `main.zig` leaves the key bindings
//! and the grabber to the installed daemon.

const std = @import("std");

const platform = @import("platform.zig");

/// The base the installed service registers.
pub const default_base = "org.kdressler.kxdesk";

/// Longest base the environment may name. The derived name lives in a buffer
/// shared by every resolve, so a longer one is ignored rather than truncated
/// into a name nothing answers.
const max_base = 200;

var control_buffer: [max_base + 1 + ".control".len]u8 = undefined;

/// The CLI's control name: what a client sends its request to.
pub var control: [:0]const u8 = default_base ++ ".control";

/// Whether the environment named another base. A daemon started with one is a
/// probe and keeps its hands off the installed daemon's bindings and grabber.
pub var overridden = false;

/// Derive the name, from `KXDESK_BOOTSTRAP` when it holds a usable base.
///
/// Called once from `main`, before anything registers or looks a name up, and
/// again by tests: every call recomputes from the environment, so an unset or
/// empty variable is the installed names.
pub fn resolve() void {
    overridden = false;
    control = default_base ++ ".control";

    var raw: [max_base + 1]u8 = undefined;
    if (!platform.kx_env("KXDESK_BOOTSTRAP", &raw, raw.len)) return;
    const base = std.mem.sliceTo(&raw, 0);
    if (base.len == 0 or base.len > max_base) return;

    @memcpy(control_buffer[0..base.len], base);
    @memcpy(control_buffer[base.len..][0..".control".len], ".control");
    control_buffer[base.len + ".control".len] = 0;
    control = control_buffer[0 .. base.len + ".control".len :0];
    overridden = true;
}
