const std = @import("std");
const phantom = @import("../../phantom.zig");
const text_layout = @import("../text/layout.zig");
const PopupAnchor = @import("popup_anchor.zig").PopupAnchor;

/// Keeps the first action visible and moves trailing actions into a menu as
/// the available width shrinks. Keep action order stable across updates.
pub const AdaptiveToolbar = struct {
    pub const Action = struct { label: []const u8, enabled: bool = true };

    /// A stable, tree-unique namespace for restoring focus if a parent remounts
    /// the toolbar. When omitted, IDs are stable for the mounted lifetime.
    id: ?[]const u8 = null,
    label: []const u8,
    actions: []const Action,
    on_action: *const fn (*anyopaque, usize) void,
    ctx: *anyopaque,

    pub fn widget(self: *const AdaptiveToolbar) phantom.Widget {
        return phantom.StatefulWidget(AdaptiveToolbar, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: phantom.focus.OwnedId = .{},
        entries: []Entry = &.{},
        on_action: @FieldType(AdaptiveToolbar, "on_action") = undefined,
        ctx: *anyopaque = undefined,
        available: f32 = std.math.inf(f32),
        overflow_width: f32 = 0,
        shown: usize = 0,
        open: bool = false,
        anchor: phantom.focus.OwnedId = .{},

        const more = "More actions";
        const gap: f32 = 8;
        const inset: f32 = 12;
        const Entry = struct {
            item: Action,
            id: []const u8,
            toolbar: *State,
            index: usize,
            width: f32 = 0,

            fn invoke(ctx: *anyopaque) void {
                const entry: *Entry = @ptrCast(@alignCast(ctx));
                if (entry.item.enabled) entry.toolbar.on_action(entry.toolbar.ctx, entry.index);
            }
        };

        pub fn initState(s: *State, config: *const AdaptiveToolbar) !void {
            var buffer: [64]u8 = undefined;
            const automatic = try std.fmt.bufPrint(&buffer, "toolbar-{x}-more", .{@intFromPtr(s)});
            try s.anchor.set(s.base.gpa(), config.id orelse automatic);
            errdefer s.anchor.deinit(s.base.gpa());
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const AdaptiveToolbar) !void {
            const gpa = s.base.gpa();
            const entries = try gpa.alloc(Entry, config.actions.len);
            var copied: usize = 0;
            errdefer s.freeEntries(entries, copied);
            for (entries, config.actions, 0..) |*entry, action, i| {
                const action_id = try std.fmt.allocPrint(gpa, "{s}-action-{d}", .{ s.anchorId(), i });
                errdefer gpa.free(action_id);
                entry.* = .{ .item = action, .id = action_id, .toolbar = s, .index = i };
                entry.item.label = try gpa.dupe(u8, action.label);
                copied += 1;
            }
            try s.label.set(gpa, config.label);
            s.freeEntries(s.entries, s.entries.len);
            s.entries = entries;
            s.on_action = config.on_action;
            s.ctx = config.ctx;
        }

        fn freeEntries(s: *State, entries: []Entry, initialized: usize) void {
            for (entries[0..initialized]) |entry| {
                s.base.gpa().free(entry.item.label);
                s.base.gpa().free(entry.id);
            }
            s.base.gpa().free(entries);
        }

        pub fn dispose(s: *State) void {
            s.freeEntries(s.entries, s.entries.len);
            s.label.deinit(s.base.gpa());
            s.anchor.deinit(s.base.gpa());
        }

        fn anchorId(s: *State) []const u8 {
            return s.anchor.text.?;
        }

        fn visibleCount(s: *State, available: f32) usize {
            if (s.entries.len <= 1) return s.entries.len;
            var all: f32 = gap * @as(f32, @floatFromInt(s.entries.len - 1));
            for (s.entries) |entry| all += entry.width;
            if (all <= available) return s.entries.len;
            var used = s.entries[0].width + gap + s.overflow_width;
            for (s.entries[1..], 1..) |entry, index| {
                used += gap + entry.width;
                if (used > available) return index;
            }
            return s.entries.len - 1;
        }

        fn resized(ctx: *anyopaque, width: f32) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.available = width;
            if (s.visibleCount(width) != s.shown) phantom.markNeedsBuild(s);
        }

        fn request(s: *State, id: []const u8) void {
            const focus = s.base.element.owner.focus orelse return;
            focus.requestFocusById(s.base.gpa(), id) catch
                s.base.sink().report(.oom, "out of memory restoring toolbar focus");
        }

        fn reflow(s: *State, count: usize) void {
            const previous = s.shown;
            if (count == previous) {
                if (count == s.entries.len) s.open = false;
                return;
            }
            s.shown = count;
            const owner = s.base.element.owner;
            const focus = owner.focus orelse {
                if (count == s.entries.len) s.open = false;
                return;
            };
            const focused = focus.focusedId() orelse "";
            if (count == s.entries.len) s.open = false;
            for (s.entries) |entry| {
                if (!entry.item.enabled or !std.mem.eql(u8, focused, entry.id)) continue;
                const was_inline = entry.index < previous;
                const now_inline = entry.index < count;
                if (was_inline != now_inline) {
                    s.open = !now_inline;
                    s.request(entry.id);
                } else if (!now_inline and s.open) {
                    s.request(entry.id);
                }
                return;
            }
            if (count != 0 and count == s.entries.len and std.mem.eql(u8, focused, s.anchorId())) {
                for (0..count) |i| {
                    const index = (i + @min(previous, count - 1)) % count;
                    if (!s.entries[index].item.enabled) continue;
                    s.request(s.entries[index].id);
                    break;
                }
            }
        }

        fn show(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.open or s.shown == s.entries.len) return;
            if (s.base.element.owner.focus) |focus| _ = focus.focusById(s.anchorId());
            s.open = true;
            phantom.markNeedsBuild(s);
        }

        fn onKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            if (event.keysym != .down or event.action != .press or !event.mods.none()) return false;
            show(ctx);
            return true;
        }

        fn dismiss(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.open) return;
            s.open = false;
            s.request(s.anchorId());
            phantom.markNeedsBuild(s);
        }

        fn invokeOverflow(ctx: *anyopaque, index: usize) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.open or index >= s.entries.len - s.shown) return;
            const entry = &s.entries[s.shown + index];
            dismiss(ctx);
            Entry.invoke(entry);
        }

        fn measure(b: *phantom.BuildContext, label: []const u8, theme: *const phantom.ThemeData) !f32 {
            var paragraph = try text_layout.layoutParagraph(b.arena, theme.body_font, label, theme.typography.label, b.owner.text_metrics, 0);
            defer paragraph.deinit(b.arena);
            return @ceil(paragraph.width) + 2 * inset;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            for (s.entries) |*entry| entry.width = try measure(b, entry.item.label, theme);
            s.overflow_width = try measure(b, more, theme);
            s.reflow(s.visibleCount(s.available));
            const overflow = s.shown < s.entries.len;
            const buttons = try b.arena.alloc(phantom.Widget, s.shown + @intFromBool(overflow));
            for (s.entries[0..s.shown], buttons[0..s.shown]) |*entry, *button| {
                button.* = b.new(phantom.Button{
                    .id = entry.id,
                    .variant = if (entry.index == 0) .primary else .secondary,
                    .padding = .symmetric(inset, 9),
                    .enabled = entry.item.enabled,
                    .on_tap = Entry.invoke,
                    .ctx = entry,
                    .child = b.new(phantom.Text{ .text = entry.item.label, .size = theme.typography.label, .wrap = true }).widget(),
                }).widget();
            }
            if (overflow) {
                buttons[s.shown] = b.new(phantom.Button{
                    .id = s.anchorId(),
                    .variant = .secondary,
                    .padding = .symmetric(inset, 9),
                    .menu_expanded = s.open,
                    .on_tap = show,
                    .on_key = onKey,
                    .ctx = s,
                    .child = b.new(phantom.Text{ .text = more, .size = theme.typography.label, .wrap = true }).widget(),
                }).widget();
            }
            const trigger = b.new(phantom.Focus{
                .enabled = false,
                .semantics = .{ .role = .group, .name = s.label.text orelse "" },
                .child = b.new(phantom.Wrap(.{ .gap = gap, .run_gap = gap, .cross = .center, .children = buttons })).widget(),
            }).widget();
            const panel = if (s.open and overflow) blk: {
                const items = try b.arena.alloc(phantom.Menu.Item, s.entries.len - s.shown);
                for (items, s.entries[s.shown..]) |*item, entry| {
                    item.* = .{ .label = entry.item.label, .enabled = entry.item.enabled, .id = entry.id };
                }
                break :blk b.new(phantom.SizedBox{
                    .width = @max(230, s.overflow_width),
                    .child = b.new(phantom.DecoratedBox{
                        .color = theme.color(.surface),
                        .border_color = theme.color(.border),
                        .border_width = 1,
                        .radius = theme.controls.radius,
                        .child = b.new(phantom.Padding{
                            .insets = .all(10),
                            .child = b.new(phantom.ScrollView{
                                .keyboard_navigation = false,
                                .shrink_wrap = true,
                                .child = b.new(phantom.Menu{
                                    .label = more,
                                    .items = items,
                                    .on_dismiss = dismiss,
                                    .on_select = invokeOverflow,
                                    .ctx = s,
                                }).widget(),
                            }).widget(),
                        }).widget(),
                    }).widget(),
                }).widget();
            } else null;
            return b.new(PopupAnchor{
                .trigger = trigger,
                .panel = panel,
                .anchor_id = s.anchorId(),
                .dismiss = dismiss,
                .on_width = resized,
                .ctx = s,
            }).widget();
        }
    };
};

test "AdaptiveToolbar moves the focused action between the toolbar and its overflow" {
    const Fixture = struct {
        fn invoke(_: *anyopaque, _: usize) void {}
    };
    const toolbar: AdaptiveToolbar = .{
        .label = "File actions",
        .actions = &.{
            .{ .label = "Expand all" },
            .{ .label = "Collapse all" },
            .{ .label = "Select README and reveal it in the project tree" },
        },
        .on_action = Fixture.invoke,
        .ctx = undefined,
    };
    var h = try phantom.testing.mount(std.testing.allocator, toolbar.widget());
    defer h.deinit();
    const s = try h.stateOf(phantom.testing.find.byType(AdaptiveToolbar), AdaptiveToolbar.State);
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById(s.entries[2].id));
    h.viewport.width = 240;
    try h.pump();
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(usize, 1), s.shown);
    try std.testing.expect(s.open);
    try std.testing.expectEqualStrings(s.entries[2].id, h.focus.focusedId().?);
    h.viewport.width = s.entries[0].width + s.entries[1].width + s.overflow_width + AdaptiveToolbar.State.gap * 2 + 1;
    try h.pump();
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(usize, 2), s.shown);
    try std.testing.expect(s.open);
    try std.testing.expectEqualStrings(s.entries[2].id, h.focus.focusedId().?);

    h.viewport.width = 800;
    try h.pump();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(!s.open);
    try std.testing.expectEqualStrings(s.entries[2].id, h.focus.focusedId().?);
    try h.expectNoFaults();
}
