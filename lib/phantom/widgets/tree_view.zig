const std = @import("std");
const phantom = @import("../../phantom.zig");

/// A single-selection tree. Supply items in display order with parents before
/// their children. Expansion and selection are controlled by the caller.
pub const TreeView = struct {
    pub const Item = struct {
        /// Stable and unique within the focus tree.
        id: []const u8,
        label: []const u8,
        parent: ?usize = null,
        /// Null for a leaf, false for a collapsed branch.
        expanded: ?bool = null,
    };

    label: []const u8,
    items: []const Item,
    selected: ?usize = null,
    on_select: *const fn (*anyopaque, usize) void,
    on_expand: *const fn (*anyopaque, usize, bool) void,
    ctx: *anyopaque,

    pub fn widget(self: *const TreeView) phantom.Widget {
        return phantom.StatefulWidget(TreeView, self);
    }

    const Entry = struct { item: Item, level: usize, visible: bool };

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: phantom.focus.OwnedId = .{},
        entries: []Entry = &.{},
        selected: ?usize = null,
        on_select: @FieldType(TreeView, "on_select") = undefined,
        on_expand: @FieldType(TreeView, "on_expand") = undefined,
        ctx: *anyopaque = undefined,

        pub fn initState(s: *State, config: *const TreeView) !void {
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const TreeView) !void {
            const gpa = s.base.gpa();
            const entries = try gpa.alloc(Entry, config.items.len);
            var copied: usize = 0;
            errdefer s.freeEntries(entries, copied);
            for (config.items, entries, 0..) |item, *entry, i| {
                const parent = if (item.parent) |p| blk: {
                    if (p >= i or entries[p].item.expanded == null) return error.InvalidTreeParent;
                    break :blk entries[p];
                } else null;
                const id = try gpa.dupe(u8, item.id);
                errdefer gpa.free(id);
                entry.* = .{
                    .item = item,
                    .level = if (parent) |p| p.level + 1 else 1,
                    .visible = if (parent) |p| p.visible and p.item.expanded == true else true,
                };
                entry.item.id = id;
                entry.item.label = try gpa.dupe(u8, item.label);
                copied += 1;
            }
            try s.label.set(gpa, config.label);
            const owner = s.base.element.owner;
            if (owner.focus) |focus| {
                if (focus.focusedId()) |id| {
                    if (indexOf(s.entries, id)) |old| {
                        var ancestor: ?usize = old;
                        while (ancestor) |i| : (ancestor = s.entries[i].item.parent) {
                            const next = indexOf(entries, s.entries[i].item.id) orelse continue;
                            var visible = next;
                            while (!entries[visible].visible) visible = entries[visible].item.parent.?;
                            // Reconciliation reuses rows by position. Restore the
                            // focused item only if it moves to a different slot
                            // or has to fall back to an ancestor.
                            if (i != old or visible != next or visibleCount(s.entries[0..old]) != visibleCount(entries[0..visible])) {
                                s.requestFocus(entries[visible].item.id);
                            }
                            break;
                        } else if (entries.len != 0) s.requestFocus(entries[0].item.id);
                    }
                }
            }
            s.freeEntries(s.entries, s.entries.len);
            s.entries = entries;
            s.selected = config.selected;
            s.on_select = config.on_select;
            s.on_expand = config.on_expand;
            s.ctx = config.ctx;
            owner.disclosure_revision +%= 1;
        }

        fn visibleCount(entries: []const Entry) usize {
            var count: usize = 0;
            for (entries) |entry| count += @intFromBool(entry.visible);
            return count;
        }

        fn indexOf(entries: []const Entry, id: []const u8) ?usize {
            for (entries, 0..) |entry, i| {
                if (std.mem.eql(u8, entry.item.id, id)) return i;
            }
            return null;
        }

        fn freeEntries(s: *State, entries: []Entry, initialized: usize) void {
            const gpa = s.base.gpa();
            for (entries[0..initialized]) |entry| {
                gpa.free(entry.item.id);
                gpa.free(entry.item.label);
            }
            gpa.free(entries);
        }

        pub fn dispose(s: *State) void {
            s.freeEntries(s.entries, s.entries.len);
            s.label.deinit(s.base.gpa());
        }

        fn requestFocus(s: *State, id: []const u8) void {
            const focus = s.base.element.owner.focus orelse return;
            focus.requestFocusById(s.base.gpa(), id) catch
                s.base.sink().report(.oom, "out of memory restoring tree focus");
        }

        fn focusItem(s: *State, index: usize) void {
            const focus = s.base.element.owner.focus orelse return;
            _ = focus.focusById(s.entries[index].item.id);
        }

        fn entryId(ctx: *anyopaque) ?[]const u8 {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.selected) |i| {
                if (i < s.entries.len and s.entries[i].visible) return s.entries[i].item.id;
            }
            return if (s.entries.len != 0) s.entries[0].item.id else null;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const rows = try b.arena.alloc(phantom.Widget, s.entries.len);
            var len: usize = 0;
            for (s.entries, 0..) |entry, i| {
                if (!entry.visible) continue;
                rows[len] = phantom.StatefulWidget(Row, b.new(Row{ .tree = s, .index = i }));
                len += 1;
            }
            return b.new(phantom.Focus{
                .enabled = len != 0,
                .tab_group = true,
                .tab_entry_id = entryId,
                .ctx = s,
                .semantics = .{ .role = .tree, .name = s.label.text orelse "" },
                .child = b.new(phantom.Column(.{ .cross = .stretch, .main_size = .min, .children = rows[0..len] })).widget(),
            }).widget();
        }
    };

    const Row = struct {
        tree: *TreeView.State,
        index: usize,

        pub const State = struct {
            base: phantom.StateBase = .{},
            row: Row = undefined,

            pub fn initState(s: *@This(), row: *const Row) !void {
                try s.didUpdateWidget(row);
            }

            pub fn didUpdateWidget(s: *@This(), row: *const Row) !void {
                s.row = row.*;
            }

            fn activate(ctx: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                const tree = s.row.tree;
                const index = s.row.index;
                tree.focusItem(index);
                if (tree.entries[index].item.expanded) |expanded| tree.on_expand(tree.ctx, index, !expanded);
                tree.on_select(tree.ctx, index);
            }

            fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                if (event.action == .release or !event.mods.none()) return false;
                const tree = s.row.tree;
                const index = s.row.index;
                const item = tree.entries[index].item;
                switch (event.keysym) {
                    .right => {
                        if (item.expanded) |expanded| {
                            if (!expanded) {
                                tree.on_expand(tree.ctx, index, true);
                            } else {
                                for (tree.entries[index + 1 ..], index + 1..) |entry, i| {
                                    if (entry.item.parent == index) {
                                        tree.focusItem(i);
                                        break;
                                    }
                                }
                            }
                        }
                    },
                    .left => {
                        if (item.expanded == true) {
                            tree.on_expand(tree.ctx, index, false);
                        } else if (item.parent) |i| tree.focusItem(i);
                    },
                    .up, .down, .home, .end => {
                        const backwards = event.keysym == .up or event.keysym == .end;
                        const start = if (event.keysym == .down) index + 1 else 0;
                        const end = if (event.keysym == .up) index else tree.entries.len;
                        for (0..end - start) |offset| {
                            const i = if (backwards) end - 1 - offset else start + offset;
                            if (tree.entries[i].visible) {
                                tree.focusItem(i);
                                break;
                            }
                        }
                    },
                    .enter, @as(phantom.input.Keysym, @fromBackingInt(@intCast(32))) => {
                        if (event.action == .press) tree.on_select(tree.ctx, index);
                    },
                    else => return false,
                }
                return true;
            }

            pub fn build(s: *@This(), b: *phantom.BuildContext) !phantom.Widget {
                const tree = s.row.tree;
                const entry = tree.entries[s.row.index];
                const selected = tree.selected == s.row.index;
                const theme = phantom.Theme.of(b);
                var clear = theme.color(.on_surface);
                clear.a = 0;
                const symbol = if (entry.item.expanded) |expanded| (if (expanded) "▾" else "▸") else "·";
                const indicator = b.new(phantom.SizedBox{
                    .width = 24,
                    .child = b.new(phantom.Center(.{ .child = b.new(phantom.Text{
                        .text = symbol,
                        .color = theme.color(.on_surface_variant),
                    }).widget() })).widget(),
                }).widget();
                const row = b.new(phantom.Row(.{
                    .cross = .center,
                    .children = b.newSlice(phantom.Widget, &.{
                        indicator,
                        b.new(phantom.Expanded(.{ .child = b.new(phantom.ClipRRect{
                            .radius = 0,
                            .child = b.new(phantom.Text{ .text = entry.item.label, .color = if (selected) theme.color(.on_secondary_container) else null }).widget(),
                        }).widget() })).widget(),
                    }),
                })).widget();
                return b.new(phantom.Focus{
                    .id = entry.item.id,
                    .ctx = s,
                    .on_key = key,
                    .outline = .{ .color = theme.color(.focus), .width = theme.controls.focus_width, .radius = 6 },
                    .semantics = .{
                        .role = .tree_item,
                        .name = entry.item.label,
                        .tree_level = entry.level,
                        .expanded = entry.item.expanded,
                        .selected = selected,
                        .activate = activate,
                        .context = s,
                    },
                    .child = b.new(phantom.GestureDetector{
                        .ctx = s,
                        .on_tap = activate,
                        .child = b.new(phantom.SizedBox{
                            .height = 44,
                            .child = b.new(phantom.DecoratedBox{
                                .radius = theme.shape.s,
                                .color = if (selected) theme.color(.secondary_container) else null,
                                .hover_color = phantom.theme.stateFill(if (selected) theme.color(.secondary_container) else clear, theme.color(.on_surface), .{ .hovered = true }),
                                .child = b.new(phantom.Padding{
                                    .insets = .{ .left = 6 + 16 * @as(f32, @floatFromInt(@min(entry.level - 1, 8))), .right = 8 },
                                    .child = row,
                                }).widget(),
                            }).widget(),
                        }).widget(),
                    }).widget(),
                }).widget();
            }
        };
    };
};

test "TreeView hides collapsed descendants and restores focus to their visible ancestor" {
    const Fixture = struct {
        fn select(_: *anyopaque, _: usize) void {}
        fn expand(_: *anyopaque, _: usize, _: bool) void {}
    };
    var items = [_]TreeView.Item{
        .{ .id = "root", .label = "Root", .expanded = true },
        .{ .id = "folder", .label = "Folder", .parent = 0, .expanded = true },
        .{ .id = "file", .label = "File", .parent = 1 },
        .{ .id = "other", .label = "Other" },
    };
    const config: TreeView = .{
        .label = "Files",
        .items = &items,
        .selected = 2,
        .on_select = Fixture.select,
        .on_expand = Fixture.expand,
        .ctx = undefined,
    };
    var h = try phantom.testing.mount(std.testing.allocator, config.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqualStrings("file", h.focus.focusedId().?);

    var b = phantom.BuildContext{ .owner = h.owner, .arena = h.arena.allocator() };
    items[0].expanded = false;
    try config.widget().update(h.root, &b);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("root", h.focus.focusedId().?);
    try std.testing.expect(h.focus.boundsById("file") == null);
    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    try std.testing.expectEqual(.tree, nodes[0].properties.role);
    try std.testing.expectEqual(.tree_item, nodes[1].properties.role);
    try std.testing.expectEqual(@as(?usize, 1), nodes[1].properties.tree_level);
    try std.testing.expectEqual(@as(?bool, false), nodes[1].properties.expanded);
    try h.expectNoFaults();
}

test "the selected tree row is a secondary container without a border" {
    const Fixture = struct {
        fn select(_: *anyopaque, _: usize) void {}
        fn expand(_: *anyopaque, _: usize, _: bool) void {}
    };
    var items = [_]TreeView.Item{
        .{ .id = "root", .label = "Root", .expanded = true },
        .{ .id = "file", .label = "File", .parent = 0 },
    };
    const config: TreeView = .{ .label = "Files", .items = &items, .selected = 1, .on_select = Fixture.select, .on_expand = Fixture.expand, .ctx = undefined };
    var h = try phantom.testing.mount(std.testing.allocator, config.widget());
    defer h.deinit();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var chosen: usize = 0;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .rrect => |r| if (std.meta.eql(r.color, theme.color(.secondary_container))) {
            chosen += 1;
            try std.testing.expectEqual(@as(f32, 0), r.stroke_width);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), chosen);
}
