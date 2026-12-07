const std = @import("std");
const phantom = @import("../../phantom.zig");

pub const RadioGroup = struct {
    pub const Item = struct {
        label: []const u8,
        enabled: bool = true,
    };

    label: []const u8,
    items: []const Item,
    /// The checked option, by position. Null allows an initially unchecked group.
    selected: ?usize = null,
    /// Store the index and rebuild the group with the new selection.
    on_changed: *const fn (*anyopaque, usize) void,
    ctx: *anyopaque = undefined,

    pub fn widget(self: *const RadioGroup) phantom.Widget {
        return phantom.StatefulWidget(RadioGroup, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: phantom.focus.OwnedId = .{},
        items: []Item = &.{},
        selected: ?usize = null,
        on_changed: @FieldType(RadioGroup, "on_changed") = undefined,
        ctx: *anyopaque = undefined,
        entry_buffer: [64]u8 = undefined,

        pub fn initState(s: *State, config: *const RadioGroup) !void {
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const RadioGroup) !void {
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
            s.selected = if (config.selected) |index| (if (index < items.len) index else null) else null;
            s.on_changed = config.on_changed;
            s.ctx = config.ctx;
            s.base.element.owner.radio_revision +%= 1;
        }

        pub fn dispose(s: *State) void {
            s.freeItems();
            s.label.deinit(s.base.gpa());
            s.base.element.owner.radio_revision +%= 1;
        }

        fn freeItems(s: *State) void {
            const gpa = s.base.gpa();
            for (s.items) |item| gpa.free(item.label);
            gpa.free(s.items);
        }

        fn id(s: *const State, buffer: []u8, index: usize) []const u8 {
            return std.fmt.bufPrint(buffer, "radio-{x}-{d}", .{ @intFromPtr(s), index }) catch unreachable;
        }

        fn firstEnabled(s: *const State) ?usize {
            for (s.items, 0..) |item, index| if (item.enabled) return index;
            return null;
        }

        fn entry(ctx: *anyopaque) ?[]const u8 {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.selected) |index| {
                if (s.items[index].enabled) return s.id(&s.entry_buffer, index);
            }
            return s.id(&s.entry_buffer, s.firstEnabled() orelse return null);
        }

        fn activate(s: *State, index: usize) void {
            if (!s.items[index].enabled) return;
            if (s.base.element.owner.focus) |manager| {
                var buffer: [64]u8 = undefined;
                _ = manager.focusById(s.id(&buffer, index));
            }
            if (s.selected == index) return;
            // Several key events can arrive before the parent has rebuilt.
            s.selected = index;
            s.on_changed(s.ctx, index);
        }

        fn onKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!event.mods.none()) return false;
            const previous = switch (event.keysym) {
                .up, .left => true,
                .down, .right => false,
                else => return false,
            };
            const manager = s.base.element.owner.focus orelse return false;
            const current = manager.currentNode() orelse return false;
            const info = current.semantics orelse return false;
            if (info.role != .radio_button) return false;
            var index = info.radio_index orelse return false;
            for (0..s.items.len) |_| {
                index = if (previous)
                    (if (index == 0) s.items.len - 1 else index - 1)
                else
                    (index + 1) % s.items.len;
                if (s.items[index].enabled) {
                    s.activate(index);
                    break;
                }
            }
            return true;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const choices = try b.arena.alloc(phantom.Widget, s.items.len);
            for (choices, 0..) |*child, index| {
                child.* = b.new(Option{ .group = s, .index = index }).widget();
            }
            return b.new(phantom.Focus{
                .enabled = s.firstEnabled() != null,
                .tab_group = true,
                .tab_entry_id = entry,
                .on_key = onKey,
                .ctx = s,
                .semantics = .{ .role = .radio_group, .name = s.label.text orelse "" },
                .child = b.new(phantom.Wrap(.{ .gap = 8, .run_gap = 8, .children = choices })).widget(),
            }).widget();
        }
    };
};

const Option = struct {
    group: *RadioGroup.State,
    index: usize,

    fn widget(self: *const Option) phantom.Widget {
        return phantom.StatefulWidget(Option, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        config: Option = undefined,

        pub fn initState(s: *State, config: *const Option) !void {
            s.config = config.*;
        }

        pub fn didUpdateWidget(s: *State, config: *const Option) !void {
            s.config = config.*;
        }

        fn activate(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.config.group.activate(s.config.index);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const group = s.config.group;
            const index = s.config.index;
            const item = group.items[index];
            const checked = group.selected == index;
            const theme = phantom.Theme.of(b);
            const on_surface = theme.color(.on_surface);
            const color = if (!item.enabled)
                theme.roles.disabled orelse phantom.theme.stateContent(on_surface, .{ .disabled = true })
            else if (checked)
                theme.roles.primary_action orelse theme.color(.primary)
            else
                theme.color(.outline);
            const label_color = if (item.enabled) on_surface else color;
            const dot = b.new(phantom.SizedBox{
                .width = 8,
                .height = 8,
                .child = b.new(phantom.ColoredBox{ .color = if (checked) color else .{ .r = 0, .g = 0, .b = 0, .a = 0 }, .radius = 4 }).widget(),
            }).widget();
            const indicator = b.new(phantom.SizedBox{
                .width = 18,
                .height = 18,
                .child = b.new(phantom.DecoratedBox{
                    .radius = 9,
                    .border_color = color,
                    .border_width = 1.5,
                    .child = b.new(phantom.Center(.{ .child = dot })).widget(),
                }).widget(),
            }).widget();
            var buffer: [64]u8 = undefined;
            return b.new(phantom.Button{
                .id = try b.arena.dupe(u8, group.id(&buffer, index)),
                .variant = .text,
                .padding = .symmetric(14, 10),
                .enabled = item.enabled,
                .radio = .{ .index = index, .checked = checked },
                .on_tap = activate,
                .ctx = s,
                .child = b.new(phantom.Row(.{ .cross = .center, .gap = 8, .children = b.newSlice(phantom.Widget, &.{
                    indicator,
                    b.new(phantom.Text{
                        .text = item.label,
                        .font = theme.body_bold_font,
                        .size = theme.typography.label,
                        .color = label_color,
                        .wrap = true,
                    }).widget(),
                }) })).widget(),
            }).widget();
        }
    };
};

test "RadioGroup checks enabled options and returns to the checked choice" {
    const Fixture = struct {
        pub const State = struct {
            base: phantom.StateBase = .{},
            selected: ?usize = null,
            changes: usize = 0,

            fn changed(ctx: *anyopaque, index: usize) void {
                const s: *State = @ptrCast(@alignCast(ctx));
                s.selected = index;
                s.changes += 1;
                phantom.markNeedsBuild(s);
            }

            pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
                return b.new(phantom.Column(.{ .children = b.newSlice(phantom.Widget, &.{
                    b.new(RadioGroup{
                        .label = "Choices",
                        .items = &.{ .{ .label = "First" }, .{ .label = "Disabled", .enabled = false }, .{ .label = "Last" } },
                        .selected = s.selected,
                        .on_changed = changed,
                        .ctx = s,
                    }).widget(),
                    b.new(phantom.Button{ .id = "after", .child = b.new(phantom.Text{ .text = "After" }).widget() }).widget(),
                }) })).widget();
            }
        };
    };

    var h = try phantom.testing.mount(std.testing.allocator, phantom.StatefulWidget(Fixture, &Fixture{}));
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    const state: *Fixture.State = @ptrCast(@alignCast(h.root.state.?));

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqual(@as(?usize, null), state.selected);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = phantom.input.Keysym.fromCodepoint(' ') }));
    try std.testing.expectEqual(@as(?usize, 0), state.selected);
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expectEqual(@as(?usize, 2), state.selected);
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqualStrings("after", h.focus.focusedId().?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab, .mods = .{ .shift = true } }));
    try std.testing.expectEqual(@as(?usize, 2), h.focus.currentNode().?.semantics.?.radio_index);
    try std.testing.expect(h.focus.currentNode().?.semantics.?.checked);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .right }));
    try std.testing.expectEqual(@as(?usize, 0), state.selected);
    try std.testing.expectEqual(@as(usize, 3), state.changes);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .left }));
    try std.testing.expectEqual(@as(?usize, 2), state.selected);
    try std.testing.expectEqual(@as(usize, 4), state.changes);
    try h.expectNoFaults();
}
