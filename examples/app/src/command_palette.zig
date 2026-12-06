const std = @import("std");
const phantom = @import("phantom");

pub const Command = struct {
    label: []const u8,
    keywords: []const u8 = "",
    destination: union(enum) {
        route: struct { path: []const u8, focus_id: ?[]const u8 = null },
        toggle_motion,
    },
};

pub const Palette = struct {
    background: *const fn (*phantom.BuildContext) phantom.Widget,
    commands: []const Command,
    toggle_motion: *const fn (*anyopaque) void,
    ctx: *anyopaque,

    pub const State = struct {
        base: phantom.StateBase = .{},
        config: Palette = undefined,
        entries: []Entry = &.{},
        matches: std.ArrayList(usize) = .empty,
        selected: usize = 0,
        open: bool = false,
        router: ?phantom.RouterHandle = null,

        const Entry = struct {
            palette: *State,
            index: usize,

            fn activate(ctx: *anyopaque) void {
                const entry: *Entry = @ptrCast(@alignCast(ctx));
                entry.palette.run(entry.index);
            }
        };

        pub fn initState(s: *State, config: *const Palette) !void {
            try s.matches.ensureTotalCapacity(s.base.gpa(), config.commands.len);
            errdefer s.matches.deinit(s.base.gpa());
            s.entries = try s.base.gpa().alloc(Entry, config.commands.len);
            for (s.entries, 0..) |*entry, index| entry.* = .{ .palette = s, .index = index };
            s.config = config.*;
        }

        pub fn didUpdateWidget(s: *State, config: *const Palette) !void {
            if (s.config.background != config.background) s.open = false;
            s.config = config.*;
        }

        pub fn dispose(s: *State) void {
            s.base.gpa().free(s.entries);
            s.matches.deinit(s.base.gpa());
        }

        fn dismiss(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.open = false;
            phantom.markNeedsBuild(s);
        }

        fn run(s: *State, index: usize) void {
            if (!s.open) return;
            dismiss(s);
            switch (s.config.commands[index].destination) {
                .route => |target| {
                    const router = s.router orelse return;
                    if (!std.mem.eql(u8, router.location(), target.path)) router.push(target.path);
                    if (target.focus_id) |id| {
                        const focus = s.base.element.owner.focus orelse return;
                        focus.requestFocusById(s.base.gpa(), id) catch
                            s.base.sink().report(.oom, "could not focus command destination");
                    }
                },
                .toggle_motion => s.config.toggle_motion(s.config.ctx),
            }
        }

        fn shortcut(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!isShortcut(ev)) return false;
            if (ev.action == .press and !s.open) {
                s.open = true;
                s.filter("");
                phantom.markNeedsBuild(s);
            }
            return true;
        }

        fn filter(s: *State, query: []const u8) void {
            s.matches.clearRetainingCapacity();
            for (s.config.commands, 0..) |command, index| {
                if (matches(command, query)) s.matches.appendAssumeCapacity(index);
            }
            s.selected = 0;
        }

        fn queryChanged(ctx: *anyopaque, query: []const u8) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.filter(query);
            s.revealSelected();
            var buffer: [64]u8 = undefined;
            const message = switch (s.matches.items.len) {
                0 => "No matching commands.",
                1 => "1 matching command.",
                else => std.fmt.bufPrint(&buffer, "{d} matching commands.", .{s.matches.items.len}) catch unreachable,
            };
            s.announce(message);
            phantom.markNeedsBuild(s);
        }

        fn announce(s: *State, message: []const u8) void {
            phantom.semantics.announce(s.base.element.owner, message) catch
                s.base.sink().report(.oom, "could not announce command palette status");
        }

        fn revealSelected(s: *State) void {
            if (s.matches.items.len == 0) return;
            const focus = s.base.element.owner.focus orelse return;
            var buffer: [48]u8 = undefined;
            focus.requestRevealById(s.base.gpa(), resultId(&buffer, s.matches.items[s.selected])) catch
                s.base.sink().report(.oom, "could not reveal command");
        }

        fn searchKey(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (isShortcut(ev)) return true;
            if (ev.action == .release or !ev.mods.none()) return false;
            const count = s.matches.items.len;
            switch (ev.keysym) {
                .up, .down => {
                    if (count == 0) return true;
                    s.selected = if (ev.keysym == .down)
                        (s.selected + 1) % count
                    else
                        (s.selected + count - 1) % count;
                    s.revealSelected();
                    s.announce(s.config.commands[s.matches.items[s.selected]].label);
                    phantom.markNeedsBuild(s);
                },
                .enter => if (ev.action == .press and count != 0) s.run(s.matches.items[s.selected]),
                else => return false,
            }
            return true;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            s.router = if (phantom.Router.of(b)) |router| router.* else null;
            return b.new(phantom.KeyboardListener{
                .on_key = shortcut,
                .ctx = s,
                .child = phantom.Dialog(b, .{
                    .background = s.config.background(b),
                    .panel = if (s.open) try s.panel(b) else null,
                    .title = "Command palette",
                    .on_dismiss = dismiss,
                    .ctx = s,
                }),
            }).widget();
        }

        fn panel(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const text = @import("app.zig").text;
            const rows = try b.arena.alloc(phantom.Widget, s.matches.items.len);
            for (s.matches.items, rows, 0..) |index, *row, position| {
                const highlighted = position == s.selected;
                var buffer: [48]u8 = undefined;
                row.* = b.new(phantom.Button{
                    .id = try b.arena.dupe(u8, resultId(&buffer, index)),
                    .variant = if (highlighted) .primary else .secondary,
                    .padding = .symmetric(12, 9),
                    .on_tap = Entry.activate,
                    .ctx = &s.entries[index],
                    .child = b.new(phantom.Align{
                        .alignment = .center_left,
                        .child = text(b, s.config.commands[index].label, .{
                            .size = theme.typography.label,
                            .color = if (highlighted) theme.color(.on_primary_action) else theme.colors.fg_primary,
                            .wrap = true,
                        }),
                    }).widget(),
                }).widget();
            }
            return b.new(phantom.Padding{
                .insets = .all(12),
                .child = b.new(phantom.SizedBox{
                    .width = 480,
                    .max_height = 440,
                    .child = b.new(phantom.DecoratedBox{
                        .color = theme.color(.surface),
                        .radius = theme.radius,
                        .border_color = theme.color(.border),
                        .border_width = 1,
                        .child = b.new(phantom.Padding{
                            .insets = .all(16),
                            .child = b.new(phantom.Column(.{
                                .cross = .stretch,
                                .main_size = .max,
                                .gap = 10,
                                .children = b.newSlice(phantom.Widget, &.{
                                    text(b, "Command palette", .{ .font = theme.body_bold_font, .size = theme.typography.heading }),
                                    b.new(phantom.TextField{
                                        .id = "command-search",
                                        .label = "Search commands",
                                        .placeholder = "Search pages and settings",
                                        .outlined = true,
                                        .autofocus = true,
                                        .on_change = queryChanged,
                                        .on_key = searchKey,
                                        .ctx = s,
                                    }).widget(),
                                    b.new(phantom.Expanded(.{
                                        .child = if (rows.len == 0) text(b, "No matching commands", .{
                                            .size = theme.typography.label,
                                            .color = theme.colors.fg_muted,
                                        }) else b.new(phantom.ScrollView{
                                            .keyboard_navigation = false,
                                            .child = b.new(phantom.Column(.{
                                                .cross = .stretch,
                                                .main_size = .min,
                                                .gap = 4,
                                                .children = rows,
                                            })).widget(),
                                        }).widget(),
                                    })).widget(),
                                }),
                            })).widget(),
                        }).widget(),
                    }).widget(),
                }).widget(),
            }).widget();
        }
    };
};

fn isShortcut(ev: phantom.input.KeyEvent) bool {
    return ev.keysym == phantom.input.Keysym.fromCodepoint('k') and
        (ev.mods.ctrl or ev.mods.super) and !ev.mods.alt and !ev.mods.shift;
}

fn resultId(buffer: *[48]u8, index: usize) []const u8 {
    return std.fmt.bufPrint(buffer, "command-result-{d}", .{index}) catch unreachable;
}

fn matches(command: Command, query: []const u8) bool {
    var terms = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (terms.next()) |term| {
        if (std.ascii.findIgnoreCase(command.label, term) == null and
            std.ascii.findIgnoreCase(command.keywords, term) == null) return false;
    }
    return true;
}
