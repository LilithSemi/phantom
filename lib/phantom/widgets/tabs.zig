const std = @import("std");
const phantom = @import("../../phantom.zig");

pub const Tabs = struct {
    pub const Item = struct {
        label: []const u8,
        enabled: bool = true,
        /// Builders are called for the active panel. Switching away unmounts it.
        panel: phantom.NavigationScaffold.Builder,
        /// Use false when Tab should go straight to a control inside the panel.
        panel_tab_stop: bool = true,
    };

    label: []const u8,
    items: []const Item,
    initial_index: usize = 0,

    pub fn widget(self: *const Tabs) phantom.Widget {
        return phantom.StatefulWidget(Tabs, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: phantom.focus.OwnedId = .{},
        items: []Item = &.{},
        selected: ?usize = null,
        group: phantom.semantics.Id = 0,
        entry_id: [64]u8 = undefined,

        pub fn initState(s: *State, config: *const Tabs) !void {
            const owner = s.base.element.owner;
            owner.next_semantics_id += 1;
            s.group = owner.next_semantics_id;
            s.selected = config.initial_index;
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const Tabs) !void {
            const gpa = s.base.gpa();
            const items = try gpa.alloc(Item, config.items.len);
            errdefer gpa.free(items);
            var copied: usize = 0;
            errdefer for (items[0..copied]) |item| gpa.free(item.label);
            for (config.items, items) |source, *item| {
                item.* = source;
                item.label = try gpa.dupe(u8, source.label);
                copied += 1;
            }
            try s.label.set(gpa, config.label);
            s.freeItems();
            s.items = items;
            if (!s.enabled(s.selected)) s.selected = s.edge(false);
        }

        pub fn dispose(s: *State) void {
            s.freeItems();
            s.label.deinit(s.base.gpa());
        }

        fn freeItems(s: *State) void {
            const gpa = s.base.gpa();
            for (s.items) |item| gpa.free(item.label);
            gpa.free(s.items);
        }

        fn enabled(s: *const State, index: ?usize) bool {
            const i = index orelse return false;
            return i < s.items.len and s.items[i].enabled;
        }

        fn edge(s: *const State, last: bool) ?usize {
            for (0..s.items.len) |offset| {
                const index = if (last) s.items.len - 1 - offset else offset;
                if (s.enabled(index)) return index;
            }
            return null;
        }

        fn adjacent(s: *const State, current: usize, previous: bool) ?usize {
            var index = current;
            for (0..s.items.len) |_| {
                index = if (previous)
                    (if (index == 0) s.items.len - 1 else index - 1)
                else
                    (index + 1) % s.items.len;
                if (s.enabled(index)) return index;
            }
            return null;
        }

        fn id(s: *const State, buffer: []u8, index: usize) []const u8 {
            return std.fmt.bufPrint(buffer, "tabs-{d}-{d}", .{ s.group, index }) catch unreachable;
        }

        fn entry(ctx: *anyopaque) ?[]const u8 {
            const s: *State = @ptrCast(@alignCast(ctx));
            return s.id(&s.entry_id, s.selected orelse return null);
        }

        fn select(s: *State, index: usize) void {
            if (s.selected == index or !s.enabled(index)) return;
            s.selected = index;
            phantom.markNeedsBuild(s);
        }

        fn focusTab(s: *State, index: usize) void {
            const manager = s.base.element.owner.focus orelse return;
            var buffer: [64]u8 = undefined;
            _ = manager.focusById(s.id(&buffer, index));
        }

        fn onKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!event.mods.none()) return false;
            const current = s.selected orelse return false;
            const next = switch (event.keysym) {
                .left => s.adjacent(current, true),
                .right => s.adjacent(current, false),
                .home => s.edge(false),
                .end => s.edge(true),
                else => return false,
            };
            if (next) |index| s.focusTab(index);
            return true;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const buttons = try b.arena.alloc(phantom.Widget, s.items.len);
            const panels = try b.arena.alloc(phantom.Widget, s.items.len);
            for (s.items, buttons, panels, 0..) |item, *button, *panel, index| {
                button.* = b.new(Tab{ .tabs = s, .index = index }).widget();
                // Each slot owns its panel independently, even when two panel
                // builders return the same widget type.
                panel.* = if (s.selected == index) b.new(phantom.Focus{
                    .programmatic_only = !item.panel_tab_stop,
                    .outline = .{ .color = theme.color(.focus), .width = theme.controls.focus_width, .radius = theme.controls.radius },
                    .semantics = .{
                        .role = .tab_panel,
                        .tab = .{ .group = s.group, .index = index },
                    },
                    .child = item.panel.build(item.panel.ctx, b),
                }).widget() else b.new(phantom.Column(.{ .children = &.{} })).widget();
            }

            const strip = b.new(phantom.Focus{
                .enabled = s.selected != null,
                .tab_group = true,
                .tab_entry_id = entry,
                .on_key = onKey,
                .ctx = s,
                .semantics = .{ .role = .tab_list, .name = s.label.text orelse "" },
                .child = b.new(phantom.Wrap(.{ .gap = 6, .run_gap = 6, .children = buttons })).widget(),
            }).widget();
            return b.new(phantom.Column(.{ .cross = .stretch, .gap = 10, .children = b.newSlice(phantom.Widget, &.{
                strip,
                b.new(phantom.Column(.{ .cross = .stretch, .children = panels })).widget(),
            }) })).widget();
        }
    };
};

const Tab = struct {
    tabs: *Tabs.State,
    index: usize,

    fn widget(self: *const Tab) phantom.Widget {
        return phantom.StatefulWidget(Tab, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        config: Tab = undefined,

        pub fn initState(s: *State, config: *const Tab) !void {
            s.config = config.*;
        }

        pub fn didUpdateWidget(s: *State, config: *const Tab) !void {
            s.config = config.*;
        }

        fn activate(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.config.tabs.select(s.config.index);
            s.config.tabs.focusTab(s.config.index);
        }

        fn focused(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.config.tabs.select(s.config.index);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const tabs = s.config.tabs;
            const index = s.config.index;
            const item = tabs.items[index];
            const selected = tabs.selected == index;
            const theme = phantom.Theme.of(b);
            var buffer: [64]u8 = undefined;
            return b.new(phantom.Button{
                .id = try b.arena.dupe(u8, tabs.id(&buffer, index)),
                .variant = if (selected) .tonal else .text,
                .radius = theme.shape.full,
                .padding = .symmetric(14, 10),
                .enabled = item.enabled,
                .tab = .{ .group = tabs.group, .index = index, .selected = selected },
                .on_tap = activate,
                .on_focus = focused,
                .ctx = s,
                .child = b.new(phantom.Text{
                    .text = item.label,
                    .font = theme.body_bold_font,
                    .size = theme.typography.label,
                }).widget(),
            }).widget();
        }
    };
};

test "Tabs skip disabled entries and keep separate panel mounts" {
    const Fixture = struct {
        fn panel(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            return b.new(phantom.Text{ .text = "Panel content" }).widget();
        }

        fn frame(h: *phantom.testing.Harness) !void {
            try h.pump();
            try h.collectFocus();
        }

        fn panelNode(h: *phantom.testing.Harness) !phantom.semantics.Node {
            const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
            defer h.gpa.free(nodes);
            var found: ?phantom.semantics.Node = null;
            for (nodes) |node| {
                if (node.properties.role != .tab_panel) continue;
                try std.testing.expect(found == null);
                found = node;
            }
            return found orelse error.PanelMissing;
        }
    };

    const tabs: Tabs = .{
        .label = "Views",
        .initial_index = 1,
        .items = &.{
            .{ .label = "First", .panel = .{ .build = Fixture.panel } },
            .{ .label = "Disabled", .enabled = false, .panel = .{ .build = Fixture.panel } },
            .{ .label = "Last", .panel = .{ .build = Fixture.panel } },
        },
    };
    var h = try phantom.testing.mount(std.testing.allocator, tabs.widget());
    defer h.deinit();
    try Fixture.frame(&h);
    const first = try Fixture.panelNode(&h);
    try std.testing.expectEqual(@as(usize, 0), first.properties.tab.?.index);

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .right }));
    try Fixture.frame(&h);
    const last = try Fixture.panelNode(&h);
    try std.testing.expectEqual(@as(usize, 2), last.properties.tab.?.index);
    try std.testing.expect(first.id != last.id);

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect((try Fixture.panelNode(&h)).focused);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab, .mods = .{ .shift = true } }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .right }));
    try Fixture.frame(&h);
    const wrapped = try Fixture.panelNode(&h);
    try std.testing.expectEqual(@as(usize, 0), wrapped.properties.tab.?.index);
    try std.testing.expect(first.id != wrapped.id);
    try h.expectNoFaults();
}

test "the selected tab is a tonal pill and the others have no fill" {
    const Fixture = struct {
        fn panel(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            return b.new(phantom.Text{ .text = "Panel" }).widget();
        }
    };
    const tabs: Tabs = .{
        .label = "Views",
        .initial_index = 0,
        .items = &.{
            .{ .label = "First", .panel = .{ .build = Fixture.panel } },
            .{ .label = "Second", .panel = .{ .build = Fixture.panel } },
        },
    };
    var h = try phantom.testing.mount(std.testing.allocator, tabs.widget());
    defer h.deinit();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var tonal: usize = 0;
    var clear: usize = 0;
    var label_colors: [2]?phantom.Color = .{ null, null };
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .rrect => |r| {
            if (std.meta.eql(r.color, theme.color(.secondary_container))) tonal += 1;
            if (r.color.a == 0 and r.stroke_width == 0 and r.hover_color != null) clear += 1;
        },
        .text => |t| {
            if (std.mem.eql(u8, t.text, "First")) label_colors[0] = t.color;
            if (std.mem.eql(u8, t.text, "Second")) label_colors[1] = t.color;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), tonal);
    try std.testing.expectEqual(@as(usize, 1), clear);
    try std.testing.expectEqual(theme.color(.on_secondary_container), label_colors[0].?);
    try std.testing.expectEqual(theme.color(.on_surface), label_colors[1].?);
}
