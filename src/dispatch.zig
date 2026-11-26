//! Event routing: every event SketchyBar addresses to the item that declared
//! `mach_helper`, routed on `NAME` (`SENDER` says what happened). The names here
//! mirror the items in `bar.zig` that declare the helper.
//!
//! The events a client posts (`EVT`-tagged blocks, see `control.postEvent`)
//! arrive on the same loop and are routed by `handleClientEvent`: the work the
//! bar's own triggers used to relay, with no item in the way.
//!
//! Nothing on this path forks a process, and every event is handled inline except
//! the ones whose work is slow: a refresh that reaches the network, the brew icon's
//! click, which starts the upgrade in a terminal, and the load graphs' click, which
//! starts one of their own. Those run as `std.Io.async` tasks so the receive loop
//! keeps running while they work - see `background.zig`.

const std = @import("std");

const background = @import("background.zig");
const items_audio = @import("items_audio.zig");
const items_brew = @import("items_brew.zig");
const items_github = @import("items_github.zig");
const items_hex = @import("items_hex.zig");
const items_tern = @import("items_tern.zig");
const items_system = @import("items_system.zig");
const items_usage = @import("items_usage.zig");
const items_yabai = @import("items_yabai.zig");
const kitty = @import("kitty.zig");
const log = @import("log.zig");
const platform = @import("platform.zig");
const Props = @import("props.zig").Props;
const pomodoro = @import("pomodoro.zig");
const state = @import("store.zig");
const sb = @import("sb.zig");
const yabai = @import("yabai.zig");
const zen = @import("zen.zig");

/// The quick access terminals a click brings up, named as the files in the kitty
/// configuration directory's `quick-access-terminals` are: the load graphs show
/// what btop shows in full, and the GitHub bell what ghr shows in full.
const load_terminal = "btop";
const github_terminal = "ghr";

/// Show or hide one of them. It runs as a background task because a toggle talks
/// to a socket and, when the terminal is not running, starts a whole kitty
/// process - and the receive loop has to keep running while that happens. A
/// failure is a line in the log, like every other background task's.
///
/// The terminal is brought to the display the focused window is on: a click does
/// not move the focus, so that is the display whose bar was clicked.
fn toggleTerminal(
    io: std.Io,
    gpa: std.mem.Allocator,
    yabai_client: *yabai.Client,
    name: []const u8,
) background.Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buffer: [kitty.max_display_name]u8 = undefined;
    const display = kitty.focusedDisplay(yabai_client, arena, &buffer);
    return kitty.toggleNamed(io, arena, name, display);
}

/// Where a Telegram window goes: the main display, focused, which is the rule the
/// retired yabai signal ran (`window_created app=Telegram`). The wait is the
/// signal's own 1.5 s, long enough for the window to have finished appearing.
///
/// A task because it sleeps and then forks yabai, and the receive loop has to keep
/// serving the bar while it does.
fn telegramToDisplay(
    io: std.Io,
    gpa: std.mem.Allocator,
    yabai_client: *yabai.Client,
    window_id: u32,
) background.Result {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1500), .awake) catch {};
    var id_buf: [10]u8 = undefined;
    const id = try std.fmt.bufPrint(&id_buf, "{d}", .{window_id});
    return yabai_client.command(arena, &.{ "-m", "window", id, "--display", "1", "--focus" });
}

/// The popup rows under an item are shown and hidden, never toggled: what a
/// hover means is unambiguous.
const Popup = enum { show, hide };

/// Open a URL with the user's default handler - what a click on a provider item
/// asks for. A free function because it needs nothing of the dispatcher.
fn openPage(url: []const u8) !void {
    var target: [std.fs.max_path_bytes]u8 = undefined;
    const terminated = try std.mem.printSentinel(&target, "{s}", .{url}, 0);
    if (!platform.kx_open_url(terminated.ptr)) return error.CouldNotOpenUrl;
}

/// Space items are named `space.<index>`, and the index is the space's `SID`.
const space_prefix = "space.";

pub const Dispatcher = struct {
    /// The event loop's own command channel to SketchyBar. Handlers here run
    /// one at a time, so sharing it is safe; background tasks build their own.
    bar: *sb.Client,
    io: std.Io,
    gpa: std.mem.Allocator,
    /// Bootstrap name items carry as `mach_helper`; a refresh that builds new
    /// items has to name it again.
    helper: []const u8,

    yabai_items: items_yabai.Updater,
    system_items: items_system.Updater,
    /// The spectrum, whose frames come from the machine's own output audio; the
    /// only item the loop wakes for at its own cadence rather than a second's.
    audio_items: items_audio.Updater,
    pomodoro: *pomodoro.Timer,
    store: *state.Store,

    /// At most one of each refresh in flight.
    brew: background.Slot = .{},
    github: background.Slot = .{},
    usage: background.Slot = .{},
    /// The tern item's counts, which the item's own clock asks for; the read
    /// shells out to `tern`, so it runs off the event path like the others.
    tern: background.Slot = .{},
    /// The Hex item's language, which its own clock asks for; the read shells out
    /// to Hex's CLI, so it runs off the event path too.
    hex: background.Slot = .{},
    /// The load graphs' terminal toggle, at most one in flight: a click that
    /// arrives while one runs waits for it rather than racing it.
    terminal: background.Slot = .{},
    /// The Telegram placement rule: a window that appeared is moved to the main
    /// display a moment later, which is a yabai round trip off the event path.
    telegram: background.Slot = .{},
    /// The desk's spaces as the last look found them, and how much of
    /// `space_signature` is theirs: a space created, destroyed or focused is
    /// compared for rather than listened to - see `pollSpaces`.
    space_signature: [space_signature_bytes]u8 = @splat(0),
    space_signature_len: usize = 0,
    /// A refresh asked for while one ran too recently to repeat. The receive
    /// loop's timer drains it through `pollYabai` once the interval closes.
    yabai_pending: bool = false,
    /// Awake-clock instant the last full refresh started; `.zero` for none yet.
    yabai_refreshed: std.Io.Timestamp = .zero,

    /// A full refresh forks yabai twice and rebuilds every strip, and a drag or a
    /// space flood turns into a stream of `window_moved` events; the loop runs one
    /// update at a time, so holding refreshes this far apart collapses the stream
    /// into one while a lone event still refreshes at once.
    const yabai_refresh_interval_ms: i64 = 120;

    /// How often the desk's spaces are compared. A space create or destroy is rare
    /// and there is nothing to be late for: the strips are rebuilt a couple of
    /// seconds later at worst, and each look is one window server call.
    const space_poll_ms: u32 = 2000;

    /// Room for the signature: the focused space, and four numbers per space.
    const space_signature_bytes = 192;

    /// Milliseconds since the last full refresh; effectively infinite before the
    /// first one, so that an event with nothing in flight refreshes immediately.
    fn refreshAgeMs(self: *const Dispatcher) i64 {
        if (self.yabai_refreshed.nanoseconds == 0) return std.math.maxInt(i64);
        const age = self.yabai_refreshed.durationTo(std.Io.Timestamp.now(self.io, .awake));
        return @intCast(@divTrunc(age.nanoseconds, std.time.ns_per_ms));
    }

    /// Refresh the strips now, or hold the refresh for the timer when one ran
    /// inside `yabai_refresh_interval_ms`.
    fn requestYabai(self: *Dispatcher) !void {
        if (self.refreshAgeMs() < yabai_refresh_interval_ms) {
            self.yabai_pending = true;
            return;
        }
        return self.refreshYabai();
    }

    fn refreshYabai(self: *Dispatcher) !void {
        self.yabai_refreshed = std.Io.Timestamp.now(self.io, .awake);
        return self.yabai_items.update();
    }

    pub fn handle(self: *Dispatcher, block: [*:0]const u8) !void {
        const env = sb.Env{ .block = block };
        const name = env.getOrEmpty("NAME");

        if (std.mem.eql(u8, env.getOrEmpty("SENDER"), "mouse.clicked")) {
            return self.click(name, env);
        }
        if (std.mem.eql(u8, name, items_yabai.item)) {
            // The display map is cached, so a display change has to drop it; the
            // full update below then rebuilds it.
            if (std.mem.eql(u8, env.getOrEmpty("SENDER"), "display_change")) {
                self.yabai_items.invalidateDisplays();
            }
            return self.requestYabai();
        }
        if (std.mem.eql(u8, name, items_system.ring_item)) return self.system_items.battery();
        if (std.mem.eql(u8, name, "calendar")) return self.system_items.calendar();

        // The tern mark's own clock, and the only thing that asks for its
        // counts: `tern` is what knows an agent finished, and it answers from a
        // socket rather than a sample, so every event it sends refreshes.
        if (std.mem.eql(u8, name, items_tern.item)) {
            self.tern.request(self.io, items_tern.refresh, .{ self.io, self.gpa });
            return;
        }

        // The Hex mark's own clock: the language is Hex's to know, and it answers
        // from its local API rather than from a sample.
        if (std.mem.eql(u8, name, items_hex.item)) {
            self.hex.request(self.io, items_hex.refresh, .{ self.io, self.gpa });
            return;
        }

        // `brew outdated` and `gh api` take a second or more, so they run as
        // background tasks rather than on this loop.
        if (std.mem.eql(u8, name, items_brew.item)) {
            self.brew.request(self.io, items_brew.refresh, .{ self.io, self.gpa, self.store });
            return;
        }
        // Provider items are refreshed by the receive loop's clock, not by their
        // own events - a refresh pushes labels back to the items, and an item
        // subscribed to updates turns that push into another event - so only the
        // mouse matters here, and only a provider with windows has a popup.
        if (items_usage.providerFor(name)) |provider| {
            if (provider.rows.len == 0) return;

            const sender = env.getOrEmpty("SENDER");
            if (std.mem.eql(u8, sender, "mouse.entered")) {
                return self.setUsagePopup(name, .show);
            }
            if (std.mem.eql(u8, sender, "mouse.exited") or
                std.mem.eql(u8, sender, "mouse.exited.global"))
            {
                return self.setUsagePopup(name, .hide);
            }
            return;
        }
        if (std.mem.eql(u8, name, items_github.bell)) {
            // Only a scheduled refresh reaches the network; the mouse events
            // just move the popup, so a hover must not start a `gh` call.
            const sender = env.getOrEmpty("SENDER");
            if (std.mem.eql(u8, sender, "routine") or std.mem.eql(u8, sender, "forced")) {
                self.github.request(
                    self.io,
                    items_github.refresh,
                    .{ self.io, self.gpa, self.helper },
                );
                return;
            }
            if (std.mem.eql(u8, sender, "mouse.entered")) {
                return items_github.setPopup(self.bar, .show);
            }
            if (std.mem.eql(u8, sender, "mouse.exited") or
                std.mem.eql(u8, sender, "mouse.exited.global"))
            {
                return items_github.setPopup(self.bar, .hide);
            }
            return;
        }

        // Unknown senders are ignored; `space_change` reaches the space items
        // only because they were created with that subscription.
    }

    /// An event a client posted for the daemon: the native observers' reports - a
    /// window's title moved, a window appeared, anything else changed - and
    /// `kxdesk brew refresh`, which is what a shell runs after upgrading Homebrew.
    /// Both name the item they are about: unlike a bar event, neither carries an
    /// item's own environment.
    ///
    /// A title event names its window, and only that window's label moves; a created
    /// event also names the application, which is what the Telegram rule is asked
    /// about. Anything else rebuilds every strip.
    pub fn handleClientEvent(self: *Dispatcher, block: [*:0]const u8) !void {
        const env = sb.Env{ .block = block };
        const item = env.getOrEmpty("item");

        if (std.mem.eql(u8, item, items_brew.item)) {
            self.brew.request(self.io, items_brew.refresh, .{ self.io, self.gpa, self.store });
            return;
        }
        // Hex's settings watcher: a model or language switch rewrote the file, so
        // the label is re-read now rather than at the next tick.
        if (std.mem.eql(u8, item, items_hex.item)) {
            self.hex.request(self.io, items_hex.refresh, .{ self.io, self.gpa });
            return;
        }
        // An item this build knows nothing about is a client from another
        // version; like an unknown sender, it is ignored.
        if (!std.mem.eql(u8, item, items_yabai.item)) return;

        if (std.mem.eql(u8, env.getOrEmpty("event"), "created")) {
            if (std.mem.eql(u8, env.getOrEmpty("app"), "Telegram")) {
                if (std.fmt.parseInt(u32, env.getOrEmpty("window"), 10)) |id| {
                    if (id != 0) self.telegram.request(
                        self.io,
                        telegramToDisplay,
                        .{ self.io, self.gpa, self.yabai_items.yabai_client, id },
                    );
                } else |_| {}
            }
            return self.requestYabai();
        }

        const window = env.getOrEmpty("window");
        if (window.len > 0) return self.yabai_items.updateTitle(window);
        return self.requestYabai();
    }

    /// What a click asks for.
    fn click(self: *Dispatcher, name: []const u8, env: sb.Env) !void {
        if (std.mem.eql(u8, name, "calendar")) return self.toggleZen();
        if (std.mem.eql(u8, name, pomodoro.item)) return self.clickPomodoro(env);
        // The brew icon: a failure waiting to be read is what the click shows a
        // terminal for, and the upgrade starts one when there is none. Both are
        // `brew`, which takes seconds to minutes, so they run as background tasks.
        if (std.mem.eql(u8, name, items_brew.item)) {
            self.brew.request(
                self.io,
                items_brew.clicked,
                .{ self.io, self.gpa, self.yabai_items.yabai_client, self.store },
            );
            return;
        }
        // The load graphs draw what the terminal shows in full, so a click on
        // either of them brings it up - and the next click puts it away again.
        if (std.mem.eql(u8, name, items_system.cpu_item) or
            std.mem.eql(u8, name, items_system.gpu_item))
        {
            self.terminal.request(
                self.io,
                toggleTerminal,
                .{ self.io, self.gpa, self.yabai_items.yabai_client, load_terminal },
            );
            return;
        }
        // A provider's number opens that provider's usage page.
        if (items_usage.providerFor(name)) |provider| return openPage(provider.url);
        if (std.mem.eql(u8, name, items_github.bell)) {
            // The popup is the hover's business, in `handle`; the click is the
            // dashboard, which is where the notifications are worked through.
            // The count follows the click rather than its own three-minute
            // schedule: what the dashboard reads is what the item renders, and
            // waiting that out would leave the badge showing notifications that
            // were just worked through.
            self.terminal.request(
                self.io,
                toggleTerminal,
                .{ self.io, self.gpa, self.yabai_items.yabai_client, github_terminal },
            );
            self.github.request(
                self.io,
                items_github.refresh,
                .{ self.io, self.gpa, self.helper },
            );
            return;
        }

        if (std.mem.startsWith(u8, name, items_github.notification_row)) {
            return self.openNotification(name[items_github.notification_row.len..]);
        }

        if (std.mem.startsWith(u8, name, space_prefix)) {
            // The click block carries the space the item stands for, so the
            // focus needs no lookup; the item's own name is the fallback.
            const sid = if (env.getOrEmpty("SID").len > 0)
                env.getOrEmpty("SID")
            else
                name[space_prefix.len..];
            return self.yabai(&.{ "-m", "space", "--focus", sid });
        }
    }

    /// Start a usage refresh if the clock says one is due, and report how long
    /// the receive loop may wait next. Called from that loop's timer.
    pub fn pollUsage(self: *Dispatcher) u32 {
        if (items_usage.due(self.io)) {
            self.usage.request(self.io, items_usage.refresh, .{ self.io, self.gpa, self.store });
            return 1000;
        }
        return items_usage.waitMs(self.io);
    }

    /// Drain a refresh that was held back because one had just run, and report how
    /// long the receive loop may wait next; 0 means "nothing scheduled", so a
    /// refresh still inside the interval reports the wait left instead of sleeping
    /// through it.
    pub fn pollYabai(self: *Dispatcher) u32 {
        if (!self.yabai_pending) return 0;

        const age = self.refreshAgeMs();
        if (age < yabai_refresh_interval_ms) {
            return @intCast(yabai_refresh_interval_ms - age);
        }

        self.yabai_pending = false;
        self.refreshYabai() catch |err| {
            log.warn("yabai refresh failed: {s}", .{@errorName(err)});
        };
        return 0;
    }

    /// Compare the desk's spaces with the last look's, refresh when they differ, and
    /// report how long the receive loop may wait next. Space create, destroy and
    /// switch are the one class no notification reaches this process with on this
    /// macOS; see `platform.kx_space_signature`.
    pub fn pollSpaces(self: *Dispatcher) u32 {
        var buffer: [space_signature_bytes]u8 = undefined;
        if (!platform.kx_space_signature(&buffer, buffer.len)) return space_poll_ms;

        const signature = std.mem.sliceTo(&buffer, 0);
        const unchanged = self.space_signature_len == signature.len and
            std.mem.eql(u8, self.space_signature[0..self.space_signature_len], signature);
        if (unchanged) return space_poll_ms;

        @memcpy(self.space_signature[0..signature.len], signature);
        self.space_signature_len = signature.len;
        self.requestYabai() catch |err| {
            log.warn("yabai refresh failed: {s}", .{@errorName(err)});
        };
        return space_poll_ms;
    }

    /// Show or hide the rows under one of the provider items.
    fn setUsagePopup(self: *Dispatcher, name: []const u8, wanted: Popup) !void {
        var props: Props = .{};
        try props.write(.{ .popup = .{ .drawing = wanted == .show } });
        try self.bar.set(name, props.slice());
        try self.bar.commit();
    }

    /// The pomodoro item: a left click starts or stops the timer, a right click
    /// puts it back to a fresh work interval.
    fn clickPomodoro(self: *Dispatcher, env: sb.Env) !void {
        if (std.mem.eql(u8, env.getOrEmpty("BUTTON"), "right")) {
            self.pomodoro.reset(self.io);
        } else {
            self.pomodoro.toggle(self.io);
        }
        self.pomodoro.render(self.io, self.bar);
    }

    /// Open the notification a popup row stands for, and dismiss the popup.
    fn openNotification(self: *Dispatcher, digits: []const u8) !void {
        const index = std.fmt.parseInt(usize, digits, 10) catch return;

        // The row's URL is only known to the refresh that built it. No URL means
        // the row was rebuilt away between the click and this handler, or the
        // bell has an empty inbox; either way there is nothing to open.
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const url = items_github.rowUrl(self.io, index, &buffer) orelse return;

        // Dismissed first, so the popup is gone before the browser appears.
        try items_github.setPopup(self.bar, .hide);

        var target: [std.fs.max_path_bytes]u8 = undefined;
        const terminated = try std.mem.printSentinel(&target, "{s}", .{url}, 0);
        if (!platform.kx_open_url(terminated.ptr)) return error.CouldNotOpenUrl;
    }

    /// The calendar's click: collapse the bar down to the essentials and back.
    fn toggleZen(self: *Dispatcher) !void {
        var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch_state.deinit();

        return zen.set(self.bar, scratch_state.allocator(), .toggle, self.store, self.io);
    }

    /// Run a yabai command from the event loop, on a scratch arena of its own so
    /// that nothing it allocates is left behind for the next item update.
    fn yabai(self: *Dispatcher, args: []const []const u8) !void {
        var scratch_state = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch_state.deinit();

        return self.yabai_items.yabai_client.command(scratch_state.allocator(), args);
    }
};
