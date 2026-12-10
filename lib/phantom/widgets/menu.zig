const std = @import("std");
const phantom = @import("../../phantom.zig");

/// A focused action menu for use in an overlay. Up and Down wrap through
/// available items, Home and End move to the edges, and typing matches labels.
pub const Menu = struct {
    pub const Item = struct { label: []const u8, enabled: bool = true, id: ?[]const u8 = null };
    pub const Selection = struct { index: ?usize };

    label: []const u8,
    items: []const Item,
    selection: ?Selection = null,
    on_select: *const fn (*anyopaque, usize) void,
    on_dismiss: *const fn (*anyopaque) void,
    ctx: *anyopaque,

    fn itemId(buffer: []u8, index: usize) []const u8 {
        return std.fmt.bufPrint(buffer, State.id_prefix ++ "{d}", .{index}) catch unreachable;
    }

    pub fn widget(self: *const Menu) phantom.Widget {
        return phantom.StatefulWidget(Menu, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        title: phantom.focus.OwnedId = .{},
        entries: []Entry = &.{},
        selection: ?Selection = null,
        on_select: *const fn (*anyopaque, usize) void = undefined,
        on_dismiss: *const fn (*anyopaque) void = undefined,
        ctx: *anyopaque = undefined,
        prefix: [96]u8 = undefined,
        prefix_len: usize = 0,
        last_key: phantom.Scheduler.Nanos = 0,

        const id_prefix = "phantom-menu-item-";
        const Entry = struct {
            label: []const u8,
            id: ?[]const u8,
            enabled: bool,
            menu: *State,
            index: usize,

            fn select(ctx: *anyopaque) void {
                const entry: *Entry = @ptrCast(@alignCast(ctx));
                entry.menu.on_select(entry.menu.ctx, entry.index);
            }
        };

        pub fn initState(s: *State, config: *const Menu) !void {
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const Menu) !void {
            const gpa = s.base.gpa();
            const entries = try gpa.alloc(Entry, config.items.len);
            var initialized: usize = 0;
            errdefer s.freeEntries(entries, initialized);
            for (config.items, entries, 0..) |item, *entry, index| {
                const label = try gpa.dupe(u8, item.label);
                errdefer gpa.free(label);
                entry.* = .{ .label = label, .id = if (item.id) |id| try gpa.dupe(u8, id) else null, .enabled = item.enabled, .menu = s, .index = index };
                initialized += 1;
            }
            try s.title.set(gpa, config.label);
            s.freeEntries(s.entries, s.entries.len);
            s.entries = entries;
            s.selection = config.selection;
            s.on_select = config.on_select;
            s.on_dismiss = config.on_dismiss;
            s.ctx = config.ctx;
        }

        fn freeEntries(s: *State, entries: []Entry, initialized: usize) void {
            for (entries[0..initialized]) |entry| {
                s.base.gpa().free(entry.label);
                if (entry.id) |id| s.base.gpa().free(id);
            }
            s.base.gpa().free(entries);
        }

        pub fn dispose(s: *State) void {
            s.freeEntries(s.entries, s.entries.len);
            s.title.deinit(s.base.gpa());
        }

        fn dismiss(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.on_dismiss(s.ctx);
        }

        fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            const manager = s.base.element.owner.focus orelse return false;
            if (event.mods.ctrl or event.mods.alt or event.mods.super) return false;
            switch (event.keysym) {
                .up => manager.focusPrev(),
                .down => manager.focusNext(),
                .home => manager.focusEdge(false),
                .end => manager.focusEdge(true),
                else => {
                    const text = event.text orelse return false;
                    return s.typeAhead(manager, text);
                },
            }
            s.prefix_len = 0;
            return true;
        }

        fn typeAhead(s: *State, manager: *phantom.FocusManager, text: []const u8) bool {
            if (text.len == 0 or text.len > s.prefix.len or std.ascii.isControl(text[0]) or text[0] == ' ') return false;
            const now = s.base.scheduler().now;
            if (now - s.last_key > std.time.ns_per_s or s.prefix_len + text.len > s.prefix.len) s.prefix_len = 0;
            s.last_key = now;
            const repeated = s.prefix_len == text.len and std.ascii.eqlIgnoreCase(s.prefix[0..s.prefix_len], text);
            if (!repeated) {
                @memcpy(s.prefix[s.prefix_len..][0..text.len], text);
                s.prefix_len += text.len;
            }
            if (s.entries.len == 0) return true;
            var start: usize = 0;
            if (manager.focusedId()) |id| {
                var buffer: [64]u8 = undefined;
                for (s.entries) |entry| {
                    if (!std.mem.eql(u8, id, entry.id orelse Menu.itemId(&buffer, entry.index))) continue;
                    start = if (s.prefix_len == text.len) entry.index + 1 else entry.index;
                    break;
                }
            }
            const prefix = s.prefix[0..s.prefix_len];
            for (0..s.entries.len) |offset| {
                const entry = s.entries[(start + offset) % s.entries.len];
                if (!entry.enabled or entry.label.len < prefix.len or
                    !std.ascii.eqlIgnoreCase(entry.label[0..prefix.len], prefix)) continue;
                var buf: [64]u8 = undefined;
                const id = entry.id orelse Menu.itemId(&buf, entry.index);
                _ = manager.focusById(id);
                return true;
            }
            if (s.prefix_len > text.len) {
                s.prefix_len = 0;
                return s.typeAhead(manager, text);
            }
            return true;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const children = try b.arena.alloc(phantom.Widget, s.entries.len);
            for (s.entries, children) |*entry, *out| {
                const selected = if (s.selection) |selection| selection.index == entry.index else null;
                const label = b.new(phantom.Text{
                    .text = entry.label,
                    .size = theme.typography.label,
                    .wrap = true,
                }).widget();
                out.* = b.new(phantom.Button{
                    .variant = if (selected == true) .tonal else .text,
                    .radius = theme.shape.m,
                    .menu_item = selected == null,
                    .option_selected = selected,
                    .autofocus = selected == true,
                    .enabled = entry.enabled,
                    .id = entry.id orelse try b.arena.print(id_prefix ++ "{d}", .{entry.index}),
                    .on_tap = Entry.select,
                    .ctx = entry,
                    .child = if (selected == true) b.new(phantom.Row(.{ .gap = 8, .children = b.newSlice(phantom.Widget, &.{
                        b.new(phantom.Flexible{ .child = label }).widget(),
                        b.new(phantom.Icon{ .id = .check, .size = 14 }).widget(),
                    }) })).widget() else label,
                }).widget();
            }
            return b.new(phantom.Focus{
                .modal = true,
                .on_key = key,
                .on_escape = dismiss,
                .ctx = s,
                .semantics = .{ .role = if (s.selection != null) .listbox else .menu, .name = s.title.text orelse "" },
                .child = b.new(phantom.Column(.{ .main_size = .min, .cross = .stretch, .gap = 6, .children = children })).widget(),
            }).widget();
        }
    };
};

fn hasRRect(list: phantom.display_list.DisplayList, color: phantom.Color) bool {
    for (list.primitives.items) |p| switch (p) {
        .rrect => |r| if (std.meta.eql(r.color, color)) return true,
        else => {},
    };
    return false;
}

test "Menu paints the selected item in the secondary container and others without a fill" {
    const Noop = struct {
        fn select(_: *anyopaque, _: usize) void {}
        fn dismiss(_: *anyopaque) void {}
    };
    var ctx: u8 = 0;
    const menu = Menu{
        .label = "Choices",
        .items = &.{ .{ .label = "One" }, .{ .label = "Two" } },
        .selection = .{ .index = 1 },
        .on_select = Noop.select,
        .on_dismiss = Noop.dismiss,
        .ctx = &ctx,
    };
    var h = try phantom.testing.mount(std.testing.allocator, menu.widget());
    defer h.deinit();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    try std.testing.expect(hasRRect(h.canvas.list, theme.color(.secondary_container)));
    var clear = theme.color(.on_surface);
    clear.a = 0;
    try std.testing.expect(hasRRect(h.canvas.list, clear));
}

test "a disabled menu item label is faded" {
    const Noop = struct {
        fn select(_: *anyopaque, _: usize) void {}
        fn dismiss(_: *anyopaque) void {}
    };
    var ctx: u8 = 0;
    const menu = Menu{
        .label = "Choices",
        .items = &.{ .{ .label = "Off", .enabled = false }, .{ .label = "On" } },
        .on_select = Noop.select,
        .on_dismiss = Noop.dismiss,
        .ctx = &ctx,
    };
    var h = try phantom.testing.mount(std.testing.allocator, menu.widget());
    defer h.deinit();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var off: ?phantom.Color = null;
    var on: ?phantom.Color = null;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| {
            if (std.mem.eql(u8, t.text, "Off")) off = t.color;
            if (std.mem.eql(u8, t.text, "On")) on = t.color;
        },
        else => {},
    };
    try std.testing.expectEqual(phantom.theme.stateContent(theme.color(.on_surface), .{ .disabled = true }), off.?);
    try std.testing.expectEqual(theme.color(.on_surface), on.?);
}
