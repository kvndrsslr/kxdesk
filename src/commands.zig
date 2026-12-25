//! kxdesk command descriptions: the local CLI commands that remain after the
//! hotkey engine and window-manager integration were removed.

const std = @import("std");

const Context = @import("context.zig").Context;

/// One command: the name a client spells, what may follow it, and the function
/// that runs it - null for the commands `main.zig` answers itself.
pub const Command = struct {
    name: []const u8,
    summary: []const u8,
    subcommands: []const Sub = &.{},
    args: []const Arg = &.{},
    flags: []const Flag = &.{},
    run: ?*const fn (*Context, []const []const u8) anyerror![]const u8 = null,
};

pub const Sub = struct {
    name: []const u8,
    summary: []const u8,
    default: bool = false,
    args: []const Arg = &.{},
    flags: []const Flag = &.{},
};

pub const Source = enum {
    free,
    fixed,
    commands,
};

pub const Arg = struct {
    name: []const u8,
    summary: []const u8,
    source: Source = .free,
    values: []const []const u8 = &.{},
};

pub const Flag = struct {
    name: []const u8,
    summary: []const u8,
};

pub const all = [_]Command{
    .{
        .name = "state",
        .summary = "read and write the local durable state",
        .subcommands = &.{
            .{
                .name = "get",
                .summary = "print the value stored under a key",
                .args = &.{
                    .{ .name = "<key>", .summary = "the key to read" },
                },
            },
            .{
                .name = "set",
                .summary = "store a value under a key",
                .args = &.{
                    .{ .name = "<key>", .summary = "the key to write" },
                    .{ .name = "[<value>]", .summary = "the value; left out with --null" },
                },
                .flags = &.{
                    .{ .name = "--int", .summary = "store the value as a whole number" },
                    .{ .name = "--real", .summary = "store the value as a decimal number" },
                    .{ .name = "--null", .summary = "store nothing, whatever the key held before" },
                },
            },
            .{
                .name = "unset",
                .summary = "drop a key",
                .args = &.{
                    .{ .name = "<key>", .summary = "the key to drop" },
                },
            },
            .{
                .name = "list",
                .summary = "print the keys, one per line",
                .args = &.{
                    .{ .name = "[<prefix>]", .summary = "only keys starting with this" },
                },
            },
        },
        .run = stateCommand,
    },
    .{
        .name = "shadow",
        .summary = "remove window shadows with a Dock-resident stub (debugging SIP only)",
        .subcommands = &.{
            .{ .name = "install", .summary = "install and start the root shadow helper (root)" },
            .{ .name = "uninstall", .summary = "stop the shadow helper and restore shadows (root)" },
            .{ .name = "status", .summary = "say whether the helper is running and which mode it enforces", .default = true },
            .{ .name = "off", .summary = "remove shadows from standard windows" },
            .{ .name = "on", .summary = "restore normal window shadows" },
        },
    },
    .{
        .name = "server-mode",
        .summary = "serve this machine as a remote coding server",
        .subcommands = &.{
            .{ .name = "enter", .summary = "materialize the keys, start the agent, and rewire ssh and git" },
            .{ .name = "exit", .summary = "put all of that back and wipe the keys" },
            .{ .name = "toggle", .summary = "enter if the mode is off, exit if it is on" },
            .{
                .name = "status",
                .summary = "say whether the mode is on, and what it serves",
                .default = true,
                .flags = &.{
                    .{ .name = "--json", .summary = "print the status as JSON" },
                },
            },
            .{ .name = "refresh", .summary = "exit, then enter: for a key or remote added since" },
            .{ .name = "recover", .summary = "restore and clean up a stale, expired or interrupted session" },
        },
    },
};

pub fn indexIn(registry: []const Command, name: []const u8) ?usize {
    for (registry, 0..) |command, index| {
        if (std.mem.eql(u8, command.name, name)) return index;
    }
    return null;
}

pub fn find(name: []const u8) ?usize {
    return indexIn(&all, name);
}

pub fn stateCommand(context: *Context, args: []const []const u8) ![]const u8 {
    const verb = if (args.len > 0) args[0] else return error.MissingArgument;
    const values = if (args.len > 0) args[1..] else args;
    const store = context.store;

    if (std.mem.eql(u8, verb, "get")) {
        if (values.len == 0) return error.MissingArgument;
        return try store.getTextAlloc(context.io, context.arena, values[0]) orelse error.KeyNotFound;
    }

    if (std.mem.eql(u8, verb, "set")) {
        if (values.len == 0) return error.MissingArgument;
        const key = values[0];

        if (values.len >= 2 and std.mem.eql(u8, values[1], "--null")) {
            try store.setNull(context.io, key);
            return "";
        }
        if (values.len < 2) return error.MissingArgument;
        const raw = values[1];

        var integer = false;
        var real = false;
        for (values[2..]) |flag| {
            if (std.mem.eql(u8, flag, "--int")) {
                integer = true;
            } else if (std.mem.eql(u8, flag, "--real")) {
                real = true;
            } else return error.UnknownArgument;
        }

        if (integer) {
            try store.setInt(context.io, key, std.fmt.parseInt(i64, raw, 10) catch return error.InvalidValue);
        } else if (real) {
            try store.setReal(context.io, key, std.fmt.parseFloat(f64, raw) catch return error.InvalidValue);
        } else {
            try store.setText(context.io, key, raw);
        }
        return "";
    }

    if (std.mem.eql(u8, verb, "unset")) {
        if (values.len == 0) return error.MissingArgument;
        try store.unset(context.io, values[0]);
        return "";
    }

    if (std.mem.eql(u8, verb, "list")) {
        const keys = try store.keys(context.io, context.arena, if (values.len > 0) values[0] else "");
        return std.mem.join(context.arena, "\n", keys) catch return error.OutOfMemory;
    }

    return error.UnknownArgument;
}
