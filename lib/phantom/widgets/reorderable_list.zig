const std = @import("std");
const phantom = @import("../../phantom.zig");

/// A vertical list for short, caller-owned sequences. Move the item from
/// `from` to its final index `to` in on_move, then rebuild with the new order.
pub const ReorderableList = struct {
    pub const Item = struct {
        /// A stable, tree-unique focus ID.
        id: []const u8,
        label: []const u8,
    };

    pub const Move = struct { from: usize, to: usize };

    items: []const Item,
    on_move: *const fn (ctx: *anyopaque, move: Move) void,
    ctx: *anyopaque,
    /// Disable if the caller announces the move through a notification.
    announce_moves: bool = true,

    const target_size: f32 = 48;
    const row_height: f32 = target_size + 8;

    pub fn widget(self: *const ReorderableList) phantom.Widget {
        return phantom.StatefulWidget(ReorderableList, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        items: []const Item = &.{},
        on_move: @FieldType(ReorderableList, "on_move") = undefined,
        ctx: *anyopaque = undefined,
        announce_moves: bool = true,
        scale: f32 = 1,
        drag: ?Move = null,

        pub fn initState(s: *State, config: *const ReorderableList) !void {
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const ReorderableList) !void {
            try s.updateItems(config.items);
            s.on_move = config.on_move;
            s.ctx = config.ctx;
            s.announce_moves = config.announce_moves;
        }

        fn updateItems(s: *State, incoming: []const Item) !void {
            if (s.items.len == incoming.len) {
                for (s.items, incoming) |old, new| {
                    if (!std.mem.eql(u8, old.id, new.id) or !std.mem.eql(u8, old.label, new.label)) break;
                } else return;
            }
            const gpa = s.base.gpa();
            const items = try gpa.alloc(Item, incoming.len);
            var copied: usize = 0;
            errdefer s.freeItems(items, copied);
            for (incoming, items) |item, *copy| {
                const id = try gpa.dupe(u8, item.id);
                errdefer gpa.free(id);
                copy.* = .{ .id = id, .label = try gpa.dupe(u8, item.label) };
                copied += 1;
            }
            s.freeItems(s.items, s.items.len);
            s.items = items;
            s.drag = null;
        }

        fn freeItems(s: *State, items: []const Item, initialized: usize) void {
            const gpa = s.base.gpa();
            for (items[0..initialized]) |item| {
                gpa.free(item.id);
                gpa.free(item.label);
            }
            gpa.free(items);
        }

        pub fn dispose(s: *State) void {
            s.freeItems(s.items, s.items.len);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            s.scale = phantom.MediaQuery.of(b).dpr;
            const rows = try b.arena.alloc(phantom.Widget, s.items.len);
            for (rows, 0..) |*row, index| {
                const config = b.new(ItemRow{ .list = s, .index = index });
                row.* = phantom.StatefulWidget(ItemRow, config);
            }
            return b.new(phantom.Column(.{ .cross = .stretch, .main_size = .min, .children = rows })).widget();
        }

        fn commit(s: *State, move: Move) void {
            if (move.from == move.to or move.from >= s.items.len or move.to >= s.items.len) return;
            const item = s.items[move.from];
            const owner = s.base.element.owner;
            if (owner.focus) |focus| focus.requestFocusById(owner.gpa, item.id) catch
                owner.sink.report(.oom, "out of memory restoring reordered item focus");
            if (s.announce_moves) {
                const message = std.fmt.allocPrint(owner.gpa, "{s} moved to position {d} of {d}", .{
                    item.label, move.to + 1, s.items.len,
                }) catch {
                    owner.sink.report(.oom, "out of memory formatting reorder announcement");
                    s.on_move(s.ctx, move);
                    return;
                };
                defer owner.gpa.free(message);
                phantom.semantics.announce(owner, message) catch
                    owner.sink.report(.oom, "out of memory announcing a reordered item");
            }
            s.on_move(s.ctx, move);
        }

        fn target(s: *State, position: phantom.PhysicalOffset) ?usize {
            const render = s.base.element.renderObject() orelse return null;
            const x = position.x - render.origin.x;
            const y = position.y - render.origin.y;
            const height = row_height * s.scale;
            if (!(x >= 0 and x < render.size.width and y >= 0 and y < height * @as(f32, @floatFromInt(s.items.len)))) return null;
            return @min(s.items.len - 1, @as(usize, @intFromFloat(y / height)));
        }
    };

    const ItemRow = struct {
        list: *ReorderableList.State,
        index: usize,

        pub const State = struct {
            base: phantom.StateBase = .{},
            config: ItemRow = undefined,

            pub fn initState(s: *@This(), config: *const ItemRow) !void {
                try s.didUpdateWidget(config);
            }

            pub fn didUpdateWidget(s: *@This(), config: *const ItemRow) !void {
                s.config = config.*;
            }

            fn moveBy(s: *@This(), towards_start: bool) bool {
                const list = s.config.list;
                const from = s.config.index;
                if (towards_start and from == 0 or !towards_start and from + 1 == list.items.len) return false;
                cancel(s);
                list.commit(.{ .from = from, .to = if (towards_start) from - 1 else from + 1 });
                return true;
            }

            fn up(ctx: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                _ = s.moveBy(true);
            }

            fn down(ctx: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                _ = s.moveBy(false);
            }

            fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                if (event.action != .press or !event.mods.none()) return false;
                return switch (event.keysym) {
                    .up => s.moveBy(true),
                    .down => s.moveBy(false),
                    .escape => handled: {
                        if (s.config.list.drag == null) break :handled false;
                        cancel(s);
                        break :handled true;
                    },
                    else => false,
                };
            }

            fn start(ctx: *anyopaque, _: phantom.PointerEvent) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                const list = s.config.list;
                list.drag = .{ .from = s.config.index, .to = s.config.index };
                phantom.markNeedsBuild(list);
            }

            fn hover(ctx: *anyopaque, event: phantom.PointerEvent) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                const list = s.config.list;
                const drag = list.drag orelse return;
                const to = list.target(event.position) orelse drag.from;
                if (to == drag.to) return;
                list.drag = .{ .from = drag.from, .to = to };
                phantom.markNeedsBuild(list);
            }

            fn finish(ctx: *anyopaque, event: phantom.PointerEvent) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                const list = s.config.list;
                const drag = list.drag orelse return;
                cancel(s);
                if (list.target(event.position)) |to| list.commit(.{ .from = drag.from, .to = to });
            }

            fn cancel(ctx: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                const list = s.config.list;
                if (list.drag == null) return;
                list.drag = null;
                phantom.markNeedsBuild(list);
            }

            pub fn build(s: *@This(), b: *phantom.BuildContext) !phantom.Widget {
                const theme = phantom.Theme.of(b);
                const list = s.config.list;
                const index = s.config.index;
                const item = list.items[index];
                const targeted = if (list.drag) |drag| drag.to == index else false;
                const handle = b.new(phantom.Focus{
                    .id = item.id,
                    .ctx = s,
                    .on_key = key,
                    .outline = .{ .color = theme.color(.focus), .width = theme.controls.focus_width, .radius = 6 },
                    .semantics = .{
                        .role = .group,
                        .name = item.label,
                        .description = "Use Up or Down to reorder",
                    },
                    .child = b.new(phantom.SizedBox{
                        .width = target_size,
                        .height = target_size,
                        .child = b.new(phantom.Center(.{
                            .child = b.new(phantom.Text{ .text = "≡", .color = theme.colors.fg_muted }).widget(),
                        })).widget(),
                    }).widget(),
                }).widget();
                const drag_handle = b.new(phantom.Listener{
                    .captures_drag = true,
                    .on_pointer_down = start,
                    .on_pointer_move = hover,
                    .on_pointer_up = finish,
                    .on_pointer_cancel = cancel,
                    .ctx = s,
                    .child = handle,
                }).widget();
                const move_up = try s.moveButton(b, "↑", "Move {s} up", item, index > 0, up);
                const move_down = try s.moveButton(b, "↓", "Move {s} down", item, index + 1 < list.items.len, down);
                const label = b.new(phantom.ClipRRect{
                    .radius = 0,
                    .child = b.new(phantom.Text{ .text = item.label, .wrap = true }).widget(),
                }).widget();
                const row = b.new(phantom.Row(.{
                    .cross = .center,
                    .gap = 4,
                    .children = b.newSlice(phantom.Widget, &.{
                        drag_handle,
                        b.new(phantom.Expanded(.{ .child = label })).widget(),
                        move_up,
                        move_down,
                    }),
                })).widget();
                return b.new(phantom.SizedBox{
                    .height = row_height,
                    .child = b.new(phantom.Padding{
                        .insets = .symmetric(0, 2),
                        .child = b.new(phantom.DecoratedBox{
                            .radius = theme.controls.radius,
                            .color = theme.color(.surface),
                            .border_width = 1,
                            .border_color = if (targeted) theme.color(.focus) else theme.color(.border),
                            .child = b.new(phantom.Padding{ .insets = .symmetric(6, 0), .child = row }).widget(),
                        }).widget(),
                    }).widget(),
                }).widget();
            }

            fn moveButton(s: *@This(), b: *phantom.BuildContext, glyph: []const u8, comptime label: []const u8, item: Item, enabled: bool, callback: *const fn (*anyopaque) void) !phantom.Widget {
                const button = b.new(phantom.Button{
                    .label = try b.arena.print(label, .{item.label}),
                    .variant = .secondary,
                    .enabled = enabled,
                    .padding = .all(0),
                    .ctx = s,
                    .on_tap = callback,
                    .child = b.new(phantom.Center(.{
                        .child = b.new(phantom.Text{ .text = glyph }).widget(),
                    })).widget(),
                }).widget();
                return b.new(phantom.SizedBox{
                    .width = target_size,
                    .height = target_size,
                    .child = button,
                }).widget();
            }
        };
    };
};

test "ReorderableList reports one committed move, restores item focus, and cancels a drag" {
    const Fixture = struct {
        result: ?ReorderableList.Move = null,
        calls: usize = 0,

        fn moved(ctx: *anyopaque, move: ReorderableList.Move) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.result = move;
            f.calls += 1;
        }
    };
    var f: Fixture = .{};
    const a: ReorderableList.Item = .{ .id = "a", .label = "Inbox" };
    const b: ReorderableList.Item = .{ .id = "b", .label = "Later" };
    const c: ReorderableList.Item = .{ .id = "c", .label = "Archive" };
    var list: ReorderableList = .{ .items = &.{ a, b, c }, .ctx = &f, .on_move = Fixture.moved };
    var h = try phantom.testing.mount(std.testing.allocator, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 400, .height = 3 * ReorderableList.row_height };
    h.owner.dispatcher = &h.dispatcher;
    try h.pump();
    try h.collectFocus();
    const first = h.focus.boundsById("a").?;
    const last = h.focus.boundsById("c").?;
    const start: phantom.PhysicalOffset = .{ .x = first.x + first.width / 2, .y = first.y + first.height / 2 };
    const finish: phantom.PhysicalOffset = .{ .x = start.x, .y = last.y + last.height / 2 };

    h.dispatcher.down(h.root, start);
    try h.moveAt(finish);
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    h.dispatcher.cancel();
    h.dispatcher.up(h.root, finish);
    try std.testing.expectEqual(@as(usize, 0), h.owner.announcement.sequence);

    h.dispatcher.down(h.root, start);
    h.dispatcher.up(h.root, .{ .x = -1, .y = finish.y });
    try std.testing.expectEqual(@as(usize, 0), f.calls);
    h.dispatcher.down(h.root, start);
    try h.moveAt(finish);
    h.dispatcher.up(h.root, finish);
    try std.testing.expectEqual(@as(usize, 1), f.calls);
    try std.testing.expectEqual(ReorderableList.Move{ .from = 0, .to = 2 }, f.result.?);
    try std.testing.expectEqualStrings("Inbox moved to position 3 of 3", h.owner.announcement.message);

    var build = phantom.BuildContext{ .owner = h.owner, .arena = h.arena.allocator() };
    list.items = &.{ b, c, a };
    try list.widget().update(h.root, &build);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("a", h.focus.focusedId().?);
    try std.testing.expect(!h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .up }));
    try std.testing.expectEqual(@as(usize, 2), f.calls);
    try std.testing.expectEqual(ReorderableList.Move{ .from = 2, .to = 1 }, f.result.?);
    try std.testing.expectEqual(@as(usize, 2), h.owner.announcement.sequence);
    try h.expectNoFaults();
}
