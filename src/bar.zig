//! The bar's configuration: what every item is, how it looks and which events
//! reach the daemon, declared through `config` and compiled to one `--set` each.
//!
//! Everything lands in one batch; items the daemon feeds declare `mach_helper`,
//! and the space, front-app and separator items are driven from the helper's own
//! batches. `config.declare` clears `script` and `click_script` on every item.

const std = @import("std");

const sb = @import("sb.zig");
const config = @import("config.zig");
const style = @import("style.zig");
const items_audio = @import("items_audio.zig");
const items_hex = @import("items_hex.zig");
const items_tern = @import("items_tern.zig");
const items_system = @import("items_system.zig");
const items_usage = @import("items_usage.zig");
const pomodoro = @import("pomodoro.zig");
const server_mode = @import("server_mode.zig");
const state = @import("store.zig");
const theme = @import("theme.zig");

/// Items an earlier configuration declared and this one does not; SketchyBar
/// keeps items across reloads, so retiring one means removing it here.
const retired_items = [_][]const u8{
    "/spotify\\..*/",
    "/^spotify$/",
    "/^flow$/",
    "/^fan_alias$/",
    // OpenRouter's popup, which an earlier version built and had nothing to put in it.
    "/^openrouter\\.day$/",
    "/^openrouter\\.week$/",
    // Anchored, so `battery.ring` - the item that took its place - is not matched.
    "/^battery$/",
    // An item's type is fixed at creation and `--add` refuses a name it knows, so a
    // ring means removing the plain item and creating it again, in the same batch.
    "/^opencode-go$/",
    // Aliases to other applications' status items drew nothing on the two macOS versions before this one either.
    "/^network_alias$/",
    // The Herdr mark, whose place the Tern mark took.
    "/^herdr$/",
};

/// Spaces 1..16 exist as items; yabai decides which ones are real.
pub const max_spaces = 16;
/// Displays 1..4 get a `front_app` / `yabai_status` pair.
pub const max_displays = 4;

/// The two item positions that face each other across the notch, spelled as
/// SketchyBar's layout switches on them (`bar.c` reads `position[0]`):
/// `q` is center-left, whose items are laid out right-to-left from the notch's
/// left edge, and `e` is center-right, laid out left-to-right from its right
/// edge. On a display without a notch the two sections meet at the middle of the
/// bar. The pomodoro's countdown takes the left one and the audio spectrum the
/// right, so the pair brackets the notch — see `pomodoroItem` and `spectrumItem`.
const notch_left = "q";
const notch_right = "e";

pub const Config = struct {
    /// Bootstrap name this daemon is registered under - the value SketchyBar
    /// needs in an item's `mach_helper` property to route events here.
    helper: []const u8,
    /// The daemon's store, for the one decision in it that changes what the bar
    /// holds: whether this machine may serve at all. No store leaves the item on
    /// the bar, which is what every machine but a compliance one wants.
    store: ?*state.Store = null,
};

/// Emit the complete configuration.
pub fn apply(c: *sb.Client, io: std.Io, config_input: Config) !void {
    for (retired_items) |pattern| try config.remove(c, pattern);

    try bar(c);
    try spaces(c);
    try frontAppItems(c, config_input);
    try rightItems(c, io, config_input);
    try c.arg("--update");
    try c.commit();
}

fn bar(c: *sb.Client) !void {
    @setEvalBranchQuota(1_000_000);
    try c.arg("--bar");
    const bar_cfg = config.node(.{
        .height = theme.bar_height,
        .color = config.color(theme.bar_color),
        .shadow = false,
        .position = "top",
        .sticky = true,
        .topmost = false,
        .padding_right = 8,
        .padding_left = 2,
        .corner_radius = 0,
        .y_offset = 0,
        .margin = 0,
        .blur_radius = 20,
        .notch_width = 225,
    });
    try bar_cfg.queue(c);

    // Defaults are copied into items when they are created, so they must precede every `--add`.
    try c.arg("--default");
    const defaults = config.node(.{
        .updates = "when_shown",
        .icon = .{
            .font = style.mono(.Bold, 14),
            .color = config.color(theme.icon_color),
            .padding_left = theme.padding,
            .padding_right = theme.padding,
        },
        .label = .{
            .font = style.mono(.SemiBold, 13),
            .color = config.color(theme.label_color),
            .padding_left = theme.padding,
            .padding_right = theme.padding,
        },
        .background = .{
            .padding_right = theme.padding,
            .padding_left = theme.padding,
            .height = theme.bar_height,
            .corner_radius = 9,
        },
        .popup = .{ .background = .{
            .border_width = 0,
            .corner_radius = 0,
            .border_color = config.color(theme.black),
            .color = config.color(theme.black),
            .shadow = .{ .drawing = false },
        } },
    });
    try defaults.queue(c);
}

fn spaces(c: *sb.Client) !void {
    @setEvalBranchQuota(1_000_000);
    inline for (1..max_spaces + 1) |index| {
        try config.declare(c, .{
            .kind = .space,
            .name = std.fmt.comptimePrint("space.{d}", .{index}),
            .position = "left",
            // `icon.value` is the space number: `value` collapses to its parent's
            // key, so `icon` is set to the number *and* carries font and colours.
            .props = config.node(.{
                .associated_space = index,
                .padding_left = style.item_padding,
                .padding_right = style.item_padding,
                .icon = .{
                    .value = index,
                    .padding_left = 10,
                    .padding_right = 10,
                    .color = config.color(theme.white),
                    .highlight_color = config.color(theme.green),
                    .font = style.mono(.ExtraBold, 13),
                },
                .label = .{
                    .font = style.app(14),
                    .y_offset = -1,
                    .color = config.color(theme.white),
                    .highlight_color = config.color(theme.background_1),
                    .width = "dynamic",
                    .padding_right = 6,
                    .padding_left = 6,
                    .background = .{
                        .height = style.space_chip_height,
                        .drawing = true,
                        .color = config.color(theme.background_2),
                        .corner_radius = 0,
                    },
                    .drawing = false,
                },
                .background = .{
                    .color = config.color(theme.black),
                    .drawing = false,
                    .corner_radius = 0,
                },
            }),
            .events = &.{.@"mouse.clicked"},
        }, "");
    }

    try config.declare(c, .{
        .name = "separator",
        .position = "left",
        .props = config.node(.{
            .drawing = true,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .icon = .{
                .value = theme.glyph.separator,
                .font = style.mono(.Regular, 11),
                .color = config.color(theme.separator_icon),
            },
            .label = .{ .drawing = false },
        }),
    }, "");
}

fn frontAppItems(c: *sb.Client, config_input: Config) !void {
    @setEvalBranchQuota(1_000_000);
    // One hidden driver item, for the one event the daemon has no other way to
    // hear: the windows' own events reach it from its native observers, but that the
    // display arrangement moved is the bar's to report - it is what drops the
    // updater's cached display map, and the batch below rebuilds the rest.
    try config.declare(c, .{
        .name = "system.yabai",
        .position = "left",
        .props = config.node(.{
            .drawing = false,
            .updates = true,
            .associated_display = 1,
        }),
        .helper = true,
        .events = &.{.display_change},
    }, config_input.helper);

    inline for (1..max_displays + 1) |display| {
        try config.declare(c, .{
            .name = std.fmt.comptimePrint("yabai_status.{d}", .{display}),
            .position = "left",
            .props = config.node(.{
                .drawing = true,
                .padding_left = style.item_padding,
                .padding_right = style.item_padding,
                .icon = .{
                    .value = theme.glyph.yabai_grid,
                    .width = 24,
                    .font = style.mono(.Bold, 14),
                    .color = config.color(theme.orange),
                },
                .label = .{
                    .drawing = false,
                    .font = style.mono(.Regular, 12),
                },
                .updates = false,
                .associated_display = display,
            }),
        }, config_input.helper);

        try config.declare(c, .{
            .name = std.fmt.comptimePrint("front_app.{d}", .{display}),
            .position = "left",
            .props = config.node(.{
                .drawing = true,
                .padding_left = style.item_padding,
                .padding_right = style.item_padding,
                .icon = .{
                    .color = config.color(theme.white),
                    .font = style.mono(.ExtraBold, 12),
                },
                .label = .{
                    .color = config.color(theme.grey),
                    .font = style.mono(.Italic, 12),
                },
                .associated_display = display,
            }),
        }, config_input.helper);
    }
}

/// Declare one pair of the graph items `style.Graph` describes. `load` is the
/// pair the load is read in: its click shows or hides the terminal that reads the
/// same numbers, and it is the pair that carries the helper, so the click reaches
/// the daemon rather than the bar.
fn graphPair(
    c: *sb.Client,
    helper: []const u8,
    comptime pair: [2]style.Graph,
    comptime load: bool,
) !void {
    @setEvalBranchQuota(1_000_000);
    inline for (pair, 0..) |series, index| {
        const icon_slot = comptime style.graphSlot(series, true, series.top);
        const label_slot = comptime style.graphSlot(series, false, series.top);
        // The room the item takes on the bar, as against the window `--add`'s
        // width argument gives its graph. The first of a pair takes no room, so
        // the second begins at the same x and the two windows coincide; the
        // second sizes itself to what it draws, which is where the graph is
        // read. It is a property of the item's own `--set` because a bare
        // `key=value` appended after `declare` is read as one more *event* by
        // the `--subscribe` that ends it - which cost this pair its alignment
        // when the pair grew a click.
        const room: []const u8 = if (index == 0) "0" else "dynamic";
        try config.declare(c, .{
            .kind = .graph,
            .name = series.name,
            .width = style.graph_width,
            .helper = load,
            .events = if (load) &.{.@"mouse.clicked"} else &.{},
            .props = config.node(.{
                .width = room,
                .padding_left = style.item_padding,
                .padding_right = style.item_padding,
                .drawing = true,
                .associated_display = 1,
                .icon = icon_slot,
                .label = label_slot,
                .background = .{
                    .drawing = true,
                    .color = style.graph_fill,
                    .height = style.graph_height,
                },
                .graph = .{
                    .color = config.color(series.color),
                    .fill_color = style.graph_fill,
                    .line_width = style.graph_line_width,
                },
            }),
        }, helper);
    }
}

/// Whether this bar carries the server-mode item. A machine whose store says it
/// must not serve gets none: the mode is off wholesale, and an item whose click
/// could only be refused is worse than no item at all.
fn serving(io: std.Io, config_input: Config) bool {
    const store = config_input.store orelse return true;
    return !server_mode.disabled(io, store);
}

fn rightItems(c: *sb.Client, io: std.Io, config_input: Config) !void {
    const server_item = serving(io, config_input);

    try batteryRing(c, config_input);
    try calendarItem(c, config_input);
    // Nothing to declare where the store forbids the mode, and an item an earlier
    // configuration left on the bar comes off here.
    if (server_item) try serverItem(c, io, config_input) else try config.remove(c, server_mode.bar_item_pattern);

    // The ring belongs against the calendar: an item created again lands at the end of the list.
    try config.move(c, items_system.ring_item, "calendar");

    // The two graph pairs, the load pair first, since it is the nearer the clock.
    // The load pair is the one whose click shows the terminal btop reads in.
    try graphPair(c, config_input.helper, .{
        .{ .name = items_system.cpu_item, .color = theme.graph_cpu, .readout = true, .top = true, .air = false, .chars = style.load_readout_chars },
        .{ .name = items_system.gpu_item, .color = theme.graph_gpu, .readout = true, .air = false, .chars = style.load_readout_chars },
    }, true);
    try graphPair(c, config_input.helper, .{
        .{ .name = items_system.net_down_item, .color = theme.graph_net_down, .readout = true },
        .{ .name = items_system.net_up_item, .color = theme.graph_net_up, .readout = true, .top = true },
    }, false);

    // Declared with the graphs, since it is one, but placed at the notch rather
    // than in this row: its own position and no move is what puts it there.
    try spectrumItem(c, config_input);
    try linkItem(c);

    // The link and the four graphs are moved into place between the date and the
    // Homebrew status, each against the item to its right: an item keeps the place
    // it was given when it was created.
    try config.move(c, items_system.link_item, "brew");
    try config.move(c, items_system.net_up_item, items_system.link_item);
    try config.move(c, items_system.net_down_item, items_system.net_up_item);
    try config.move(c, items_system.gpu_item, items_system.net_down_item);
    try config.move(c, items_system.cpu_item, items_system.gpu_item);
    // Server mode sits against the date, on the far side of the graphs; moved after them.
    if (server_item) try config.move(c, server_mode.bar_item, items_system.cpu_item);

    try brewItem(c, config_input);
    try githubBell(c, config_input);
    try githubTemplate(c, config_input);
    try ternItem(c, config_input);
    try hexItem(c, io, config_input);
    try neuralwattItem(c, config_input);
    try openrouterItem(c, config_input);
    try opencodeItem(c, config_input);
    try ompPassItem(c, config_input);
    try usageRows(c);
    try pomodoroItem(c, config_input);
    // The tern mark goes beside the plan item, on its left: the bar lays the
    // right side out from its own end, so an item is placed against the one it
    // belongs beside rather than at a position of its own.
    try config.moveAfter(c, items_tern.item, items_usage.opencode_item);
    // The Hex mark goes beside the Tern mark, on its left: two application marks
    // in the same corner of the bar rather than one at either end.
    try config.moveAfter(c, items_hex.item, items_tern.item);
    // The omp pass ring goes beside the Go ring, on its right: the two
    // subscriptions show the same kind of reading side by side.
    try config.move(c, items_usage.omp_pass_item, items_usage.opencode_item);
}

/// The battery as one ring: the charge is its value, the level glyph its marker,
/// and the charge's own band the colour the ring and its glyph wear, which the
/// daemon republishes.
fn batteryRing(c: *sb.Client, config_input: Config) !void {
    // Green until the daemon publishes the charge's own band.
    const baseline = config.color(theme.green);
    try config.declare(c, .{
        .kind = .ring,
        .name = items_system.ring_item,
        .width = style.ring_diameter,
        .props = config.node(.{
            .drawing = true,
            // A ring is round, so the clock's own padding is gap enough on the ring's left.
            .padding_left = 0,
            .padding_right = style.item_padding,
            .ring = .{
                .color = baseline,
                .track_color = style.ring_track,
                // The diameter is given to `--add` and set here as well: that
                // argument only lands when the item is created.
                .width = style.ring_diameter,
                .line_width = style.ring_line_width,
                .marker = .{
                    .position = "center",
                    .font = style.mono(.Bold, 12),
                    .color = baseline,
                    .x_offset = style.battery_marker_nudge,
                },
            },
            // A battery that is not changing sends nothing, so the level is re-read on the item's own clock.
            .update_freq = 120,
        }),
        .helper = true,
        .events = &.{ .battery, .system_woke, .power_source_change },
    }, config_input.helper);
}

fn calendarItem(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = "calendar",
        .props = config.node(.{
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .icon = .{
                .value = "cal",
                .font = style.mono(.ExtraBold, 11),
                .padding_right = 8,
                .color = config.color(theme.calendar_icon),
                .y_offset = -2,
                .padding_left = 0,
                .drawing = true,
            },
            .label = .{
                .width = 40,
                .@"align" = "right",
            },
            .update_freq = 5,
        }),
        .helper = true,
        .events = &.{.@"mouse.clicked"},
    }, config_input.helper);
}

/// The server-mode indicator, carrying the one `click_script` on the bar: `op` is
/// refused to a child of the bar, so the click hands the work to a launchd job.
fn serverItem(c: *sb.Client, io: std.Io, config_input: Config) !void {
    var click_buffer: [4 * std.fs.max_path_bytes]u8 = undefined;
    try config.declare(c, .{
        .name = server_mode.bar_item,
        .props = config.node(.{
            .drawing = true,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .associated_display = 1,
            // The client that changes the mode sets the icon; only a reload has to be told.
            .updates = false,
            .icon = .{
                .value = theme.glyph.server,
                .drawing = true,
                .color = config.color(style.dim),
            },
            .label = .{ .value = null, .drawing = false },
            // Cleared by name, not a script clear: an item carrying a helper would
            // have its clicks sent to the daemon, which cannot run the mode.
            .mach_helper = null,
        }),
        .click_script = try server_mode.clickScript(io, &click_buffer),
    }, config_input.helper);
}

/// The audio spectrum: the machine's own output audio, drawn with one column per
/// band rather than as a series over time.
///
/// It is the one graph the daemon fills at its own cadence - twenty frames a
/// second, because the bars have to move with the music - and it carries nothing
/// to click, so it takes no events. It draws in the section right of the notch,
/// facing the pomodoro's countdown across it; see `notch_right`. See
/// `items_audio.zig` for the frames themselves.
///
/// Its colours are the two the daemon fades: a machine that has been quiet for
/// a second is drawn with both at zero opacity, so the item's room on the bar is
/// empty rather than holding a flat line and an empty wash.
fn spectrumItem(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .kind = .graph,
        // The graph's width is the number of values a frame pushes; the item
        // states both from the one constant so they cannot drift apart.
        .name = items_audio.item,
        .position = notch_right,
        .width = items_audio.values,
        .props = config.node(.{
            // Stated as a property as well as to `--add`: an item that already
            // exists is not added again, so a position an earlier configuration
            // gave it is only ever corrected by a `--set`.
            .position = notch_right,
            .drawing = true,
            .associated_display = 1,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            // The graph is the whole item: no icon, no label, and no room kept
            // for either - an item outlives the configuration that set it, so an
            // earlier one's slot is cleared by name rather than left alone.
            .icon = .{ .value = null, .drawing = false, .padding_left = 0, .padding_right = 0 },
            .label = .{ .value = null, .drawing = false, .padding_left = 0, .padding_right = 0 },
            // As on the pairs: a height for the window the graph draws into, and
            // no colour of its own.
            .background = .{
                .drawing = true,
                .color = style.graph_fill,
                .height = style.graph_height,
            },
            .graph = .{
                .color = config.color(theme.graph_spectrum),
                .fill_color = config.color(theme.graph_spectrum_fill),
                .line_width = style.graph_line_width,
            },
        }),
    }, config_input.helper);
}

/// The link icon: the one thing about the network a flat graph line cannot say.
fn linkItem(c: *sb.Client) !void {
    try config.declare(c, .{
        .name = items_system.link_item,
        .props = config.node(.{
            .drawing = true,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .associated_display = 1,
            .icon = .{
                .value = null,
                .font = style.mono(.Bold, 14),
                .drawing = true,
            },
            .label = .{ .value = null, .drawing = false },
        }),
    }, "");
}

/// Homebrew's outdated count and the click that upgrades: `brew outdated` and
/// `brew upgrade` are both far too slow for the event path, so the daemon runs
/// the count off it and starts the upgrade in a terminal; see `items_brew.zig`.
///
/// The count is asked for on the item's own hour, and by `kxdesk brew refresh`
/// when a shell has just upgraded: no `brew_update` event is declared for it, so
/// nothing has to be routed through the bar to have it re-read.
fn brewItem(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = "brew",
        .props = config.node(.{
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .icon = .{
                .value = theme.glyph.brew,
                // The count is a badge so that two digits cannot widen the item;
                // `badge.*` is a property of the local SketchyBar fork - an
                // upstream bar draws no badge.
                .badge = style.BadgeChip{ .value = "?" },
            },
            .label = .{ .value = null, .drawing = false },
            .update_freq = 3600,
            .associated_display = 1,
            .drawing = true,
        }),
        .helper = true,
        .events = &.{.@"mouse.clicked"},
    }, config_input.helper);
}

/// GitHub's notification count, on the same chip as the brew count.
fn githubBell(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = "github.bell",
        .props = config.node(.{
            .drawing = true,
            .update_freq = 180,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            // The label is emptied and switched off because an item outlives the
            // configuration that set it; the count itself is the badge.
            .icon = .{
                .value = theme.glyph.github,
                .font = style.mono(.Bold, 15),
                .color = config.color(theme.blue),
                .badge = style.BadgeChip{ .value = theme.glyph.loading },
            },
            .label = .{ .value = null, .drawing = false },
            .popup = .{ .@"align" = "right" },
            // Dynamic rather than a fixed width, which would swallow the padding and overlap the balance beside it.
            .width = "dynamic",
            .associated_display = 1,
        }),
        .helper = true,
        .events = &.{ .@"mouse.entered", .@"mouse.exited", .@"mouse.exited.global", .@"mouse.clicked" },
    }, config_input.helper);
}

fn githubTemplate(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = "github.template",
        .position = "popup.github.bell",
        .props = config.node(.{
            .drawing = false,
            .background = style.popup_row,
            .icon = .{
                .background = .{
                    .height = 2,
                    .y_offset = -12,
                },
            },
            .updates = true,
        }),
        // A row is built by `--clone` and clicked long after the refresh that built
        // it, so the routing is stated here *and* per row.
        .helper = true,
        .events = &.{.@"mouse.clicked"},
    }, config_input.helper);
}

/// The tern item: a purple mark with a count above it for the entries in Tern's
/// needs-attention inbox, and one below for the panes that are working - readings
/// of the same kind the graphs draw, without a chip of their own. The daemon
/// fills both in off the item's own clock; see `items_tern.zig`.
fn ternItem(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = items_tern.item,
        .props = config.node(.{
            .drawing = true,
            .associated_display = 1,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .width = "dynamic",
            // The mark. Its width is stated rather than measured: the label slot,
            // which carries the lower count, begins at the mark's right edge, and
            // that count's own offset is measured from there.
            .icon = .{
                .value = ":tern:",
                .font = style.app(style.tern_mark_size),
                .width = style.tern_mark_size,
                .padding_left = 0,
                .padding_right = 0,
                // Dim until a daemon answers, which is also the state before the
                // first refresh has run.
                .color = config.color(style.dim),
                .badge = style.tern_counts.attention,
            },
            // Nothing of its own to draw: the slot is there for the lower
            // count's box, and its `padding_right` is the room both counts take.
            .label = .{
                .value = null,
                .drawing = true,
                .padding_left = 0,
                .padding_right = style.tern_count_room,
                .badge = style.tern_counts.working,
            },
            // Nothing but Tern knows that an agent finished, so the count is
            // polled - off this item's own clock, which stops while the bar is
            // not drawing it.
            .update_freq = 2,
        }),
        .helper = true,
    }, config_input.helper);
}

/// The Hex item: the app font's `:hex:` mark and the language of the model Hex
/// has selected. The language arrives from Hex's settings watcher, with the item's
/// own clock as fallback; see `items_hex.zig`.
fn hexItem(c: *sb.Client, io: std.Io, config_input: Config) !void {
    // A machine without Hex gets no item, and so no clock and no watcher. Removing
    // here is what makes an uninstall, or a settings file that was never created,
    // take an item an earlier configuration declared off the bar.
    if (!items_hex.available(io)) return config.remove(c, "/^hex$/");

    try config.declare(c, .{
        .name = items_hex.item,
        .props = config.node(.{
            .drawing = true,
            .associated_display = 1,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .width = "dynamic",
            .icon = .{
                .value = ":hex:",
                .font = style.app(style.hex_mark_size),
                // The font's glyph cell is wider than the mark's ink and is fixed
                // for every icon; the label begins at this width, as the Tern
                // mark's does.
                .width = style.hex_mark_size,
                .padding_left = 0,
                .padding_right = 0,
                // Dim until Hex answers, which is also the state before the first
                // refresh has run.
                .color = config.color(style.dim),
            },
            // The label is the selected language, written by the refresh. The slot
            // is empty until the first answer.
            .label = .{
                .value = null,
                .drawing = true,
                .padding_left = 2,
                .padding_right = 0,
            },
            // The clock is the fallback: Hex's settings watcher already posts the
            // event a model or language switch causes, so this only reconciles a
            // missed watcher or a Hex that quit.
            .update_freq = 5,
        }),
        .helper = true,
    }, config_input.helper);
}

fn neuralwattItem(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = items_usage.neuralwatt_item,
        .props = config.node(.{
            // Drawn by the refresh, and only if a token for it is in the store.
            .drawing = false,
            .associated_display = 1,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            // `dynamic` is the default, but a property an earlier configuration set stays set.
            .width = "dynamic",
            // Smaller than its neighbour on purpose: at 16 points `:neuralwatt:` inks
            // a 16x16 square where `:openrouter:` inks 16x13.7.
            .icon = .{
                .value = ":neuralwatt:",
                .font = style.app(14),
                .padding_right = 2,
                // Dim until the first answer arrives; a reading that stopped refreshing is dimmed rather than left bright.
                .color = config.color(style.dim),
            },
            .label = .{ .value = "?" },
        }),
        .helper = true,
        .events = &.{ .@"mouse.entered", .@"mouse.exited", .@"mouse.exited.global", .@"mouse.clicked" },
    }, config_input.helper);
}

/// What is left on OpenRouter; a click opens its usage page, and there is no popup to fill.
fn openrouterItem(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = items_usage.openrouter_item,
        .props = config.node(.{
            .drawing = false,
            .associated_display = 1,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .width = "dynamic",
            .icon = .{
                .value = ":openrouter:",
                .font = style.app(16),
                .padding_right = 2,
                .color = config.color(style.dim),
            },
            .label = .{ .value = "?" },
        }),
        .helper = true,
        .events = &.{.@"mouse.clicked"},
    }, config_input.helper);
}

/// How much of the OpenCode Go plan is spent; its number is a share of a limit.
fn opencodeItem(c: *sb.Client, config_input: Config) !void {
    // The daemon colours this item's mark on the ring's marker, not on an icon,
    // which only works while the item is a ring.
    comptime std.debug.assert(items_usage.providerFor(items_usage.opencode_item).?.ringed);

    try config.declare(c, .{
        .kind = .ring,
        .name = items_usage.opencode_item,
        .width = style.ring_diameter,
        .props = config.node(.{
            .drawing = false,
            .associated_display = 1,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .width = "dynamic",
            // The mark is the ring's own marker, because an item draws its icon
            // *before* its ring; the empty assignment clears an earlier icon.
            .icon = .{ .value = "", .padding_left = 0, .padding_right = 0 },
            .ring = .{
                // Only the start: the colour and the share are the daemon's, from the month's usage.
                .color = config.color(theme.green),
                .track_color = style.ring_track,
                .width = style.ring_diameter,
                .line_width = style.ring_line_width,
                .marker = .{
                    // The app font spells this one `:opencode_go:` and has no
                    // hyphenated form; the item's own name keeps the hyphen.
                    .value = ":opencode_go:",
                    .position = "center",
                    // Twelve points in a twenty-point ring: the app font's glyphs
                    // ink a full square, and a wider one would run into the stroke.
                    .font = style.app(12),
                    // The ink box and the font's ascent and descent leave the ring's
                    // own centring 3.5 points left of centre and 2 above it, whole
                    // points being what the fork takes; measured against the font.
                    .x_offset = 3,
                    .y_offset = 0,
                },
            },
            .label = .{ .value = "?", .padding_left = 2 },
        }),
        .helper = true,
        .events = &.{ .@"mouse.entered", .@"mouse.exited", .@"mouse.exited.global", .@"mouse.clicked" },
    }, config_input.helper);
}

/// How much of the omp pass subscription is spent; its number is the tighter
/// of the two windows Stencil Cloud reports.
fn ompPassItem(c: *sb.Client, config_input: Config) !void {
    // The daemon colours this item's mark on the ring's marker, not on an icon,
    // which only works while the item is a ring.
    comptime std.debug.assert(items_usage.providerFor(items_usage.omp_pass_item).?.ringed);

    try config.declare(c, .{
        .kind = .ring,
        .name = items_usage.omp_pass_item,
        .width = style.ring_diameter,
        .props = config.node(.{
            .drawing = false,
            .associated_display = 1,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .width = "dynamic",
            // The mark is the ring's own marker, because an item draws its icon
            // *before* its ring; the empty assignment clears an earlier icon.
            .icon = .{ .value = "", .padding_left = 0, .padding_right = 0 },
            .ring = .{
                // Only the start: the colour and the share are the daemon's, from the week's usage.
                .color = config.color(theme.green),
                .track_color = style.ring_track,
                .width = style.ring_diameter,
                .line_width = style.ring_line_width,
                .marker = .{
                    // Stencil's pen-through-layers mark, from stencil.so; the app
                    // font spells the ligature after the brand.
                    .value = ":stencil:",
                    .position = "center",
                    // Twelve points tall in a twenty-point ring: the mark's own
                    // narrower box leaves air on every side of its ink.
                    .font = style.app(12),
                    // The ink is centred in the font's em like the Go mark's, so
                    // the ring's own centring leaves it the same nudge.
                    .x_offset = 3,
                    .y_offset = 0,
                },
            },
            .label = .{ .value = "?", .padding_left = 2 },
        }),
        .helper = true,
        .events = &.{ .@"mouse.entered", .@"mouse.exited", .@"mouse.exited.global", .@"mouse.clicked" },
    }, config_input.helper);
}

/// One popup row per window per provider, from the table the refresh fills.
fn usageRows(c: *sb.Client) !void {
    @setEvalBranchQuota(1_000_000);
    inline for (items_usage.providers) |provider| {
        inline for (provider.rows) |row| {
            var name_buffer: [48]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "{s}.{s}", .{ provider.item, row.suffix });

            var position_buffer: [48]u8 = undefined;
            const position = try std.fmt.bufPrint(&position_buffer, "popup.{s}", .{provider.item});

            try config.declare(c, .{
                .name = name,
                .position = position,
                .props = config.node(.{
                    .drawing = true,
                    .background = style.popup_row,
                    .label = .{
                        .value = row.label ++ " -",
                        .padding_left = 7,
                        .padding_right = 7,
                        .color = config.color(provider.color),
                    },
                }),
            }, "");
        }
    }
}

/// The pomodoro timer: the daemon pushes its countdown when the second changes.
fn pomodoroItem(c: *sb.Client, config_input: Config) !void {
    try config.declare(c, .{
        .name = pomodoro.item,
        .position = notch_left,
        .props = config.node(.{
            // Stated as a property as well as to `--add`: an item that already
            // exists is not added again, so a position an earlier configuration
            // gave it is only ever corrected by a `--set`.
            .position = notch_left,
            .padding_left = style.item_padding,
            .padding_right = style.item_padding,
            .associated_display = 1,
            // The widths are stated for the same reason, with the one spelling
            // that means content-sized: `dynamic`. A width set once outlives the
            // configuration that set it, and SketchyBar reads a value it does not
            // know - `auto` - as a constant width of 0, which collapses the item
            // and every text on it.
            .width = "dynamic",
            .icon = .{
                .value = ":clock:",
                .width = "dynamic",
                .font = style.app(16),
                .padding_right = 2,
                .color = config.color(style.dim),
                .drawing = true,
            },
            // A 52-point slot, so the countdown's digits do not move the item. The
            // daemon hides the label while it has nothing to show, which is what
            // drops the slot: a drawn empty label still costs its padding.
            .label = .{
                .value = null,
                .drawing = false,
                .width = 52,
                .@"align" = "left",
                .color = config.color(style.dim),
            },
        }),
        .helper = true,
        .events = &.{.@"mouse.clicked"},
    }, config_input.helper);
}
