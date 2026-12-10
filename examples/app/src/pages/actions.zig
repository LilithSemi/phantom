const std = @import("std");
const phantom = @import("phantom");
const gallery = @import("../app.zig");

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const link = b.new(phantom.Link{
        .url = "https://ziglang.org",
        .child = gallery.text(b, "Open ziglang.org in a new tab", .{ .color = theme.accent }),
    });
    return gallery.page(b, "Actions", &.{
        gallery.section(b, "Buttons in the primary and secondary variants", b.new(Counter{}).widget()),
        gallery.section(b, "A Link opens a url through the platform", link.widget()),
        gallery.section(b, "Tabs", tabs(b)),
        gallery.section(b, "A GestureDetector makes any widget tappable", b.new(TapBox{}).widget()),
        gallery.section(b, "Undo a removal", phantom.StatefulWidget(RemovalDemo, b.new(RemovalDemo{}))),
        gallery.section(b, "Reorder records", phantom.StatefulWidget(ReorderDemo, b.new(ReorderDemo{}))),
    });
}

fn tabs(b: *phantom.BuildContext) phantom.Widget {
    const items = &[_]phantom.Tabs.Item{
        .{ .label = "Overview", .panel = .{ .build = overviewPanel } },
        .{ .label = "Options", .panel = .{ .build = optionsPanel } },
        .{ .label = "Activity", .panel = .{ .build = activityPanel } },
    };
    return b.new(phantom.Tabs{ .label = "Action views", .items = items }).widget();
}

fn overviewPanel(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
    return gallery.text(b, "Use Left and Right to switch tabs.", .{ .wrap = true });
}

fn optionsPanel(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
    return phantom.StatefulWidget(Options, b.new(Options{}));
}

const Options = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        show_tip: bool = false,

        fn change(ctx: *anyopaque, value: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.show_tip = value;
            phantom.markNeedsBuild(s);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const toggle = gallery.wrappedRow(b, 8, .center, &.{
                b.new(phantom.Switch{ .label = "Show keyboard tip", .value = s.show_tip, .on_changed = change, .ctx = s }).widget(),
                gallery.text(b, "Show keyboard tip", .{}),
            });
            const children = if (s.show_tip)
                b.newSlice(phantom.Widget, &.{ toggle, gallery.text(b, "Home and End jump to the first and last tab.", .{ .wrap = true }) })
            else
                b.newSlice(phantom.Widget, &.{toggle});
            return b.new(phantom.Column(.{ .gap = 8, .children = children })).widget();
        }
    };
};

fn activityPanel(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
    return gallery.text(b, "No recent activity.", .{ .wrap = true });
}

const Counter = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        count: i32 = 0,

        fn add(s: *State) void {
            s.count += 1;
        }

        fn subtract(s: *State) void {
            s.count -= 1;
        }

        fn onAdd(ctx: *anyopaque) void {
            phantom.setState(@as(*State, @ptrCast(@alignCast(ctx))), add);
        }

        fn onSubtract(ctx: *anyopaque) void {
            phantom.setState(@as(*State, @ptrCast(@alignCast(ctx))), subtract);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) anyerror!phantom.Widget {
            const minus = b.new(phantom.Button{
                .variant = .secondary,
                .on_tap = onSubtract,
                .ctx = s,
                .child = buttonLabel(b, "Subtract"),
            });
            const plus = b.new(phantom.Button{
                .on_tap = onAdd,
                .ctx = s,
                .child = buttonLabel(b, "Add"),
            });
            const disabled = b.new(phantom.Button{
                .enabled = false,
                .child = buttonLabel(b, "Disabled"),
            });
            return gallery.wrappedRow(b, 16, .center, &.{
                minus.widget(),
                gallery.text(b, gallery.format(b, "{d}", .{s.count}), .{ .size = 32 }),
                plus.widget(),
                disabled.widget(),
            });
        }
    };

    pub fn widget(self: *const Counter) phantom.Widget {
        return phantom.StatefulWidget(Counter, self);
    }
};

fn buttonLabel(b: *phantom.BuildContext, label: []const u8) phantom.Widget {
    return b.new(phantom.Padding{
        .insets = .symmetric(16, 8),
        .child = gallery.text(b, label, .{ .size = 18 }),
    }).widget();
}

const TapBox = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        taps: u32 = 0,

        fn tap(s: *State) void {
            s.taps += 1;
        }

        fn onTap(ctx: *anyopaque) void {
            phantom.setState(@as(*State, @ptrCast(@alignCast(ctx))), tap);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) anyerror!phantom.Widget {
            const theme = phantom.Theme.of(b);
            const label = if (s.taps == 0) "Tap this box" else gallery.format(b, "Tapped {d} times", .{s.taps});
            const box = b.new(phantom.SizedBox{
                .width = 240,
                .height = 96,
                .child = b.new(phantom.DecoratedBox{
                    .color = theme.colors.purple_dark,
                    .radius = 12,
                    .child = b.new(phantom.Center(.{
                        .child = gallery.text(b, label, .{ .color = theme.colors.bg_dark }),
                    })).widget(),
                }).widget(),
            });
            return b.new(phantom.GestureDetector{ .on_tap = onTap, .ctx = s, .child = box.widget() }).widget();
        }
    };

    pub fn widget(self: *const TapBox) phantom.Widget {
        return phantom.StatefulWidget(TapBox, self);
    }
};

const RemovalDemo = struct {
    const records = [_]struct { name: []const u8, remove: []const u8, removed: []const u8, restored: []const u8 }{
        .{ .name = "Draft", .remove = "Remove Draft", .removed = "Draft removed", .restored = "Draft restored" },
        .{ .name = "Notes", .remove = "Remove Notes", .removed = "Notes removed", .restored = "Notes restored" },
        .{ .name = "Outline", .remove = "Remove Outline", .removed = "Outline removed", .restored = "Outline restored" },
    };
    const empty_id = "removal-demo-empty";
    const ButtonContext = struct { state: *State, index: usize };

    pub const State = struct {
        base: phantom.StateBase = .{},
        visible: [records.len]bool = @splat(true),
        pending: ?usize = null,
        buttons: [records.len]ButtonContext = undefined,

        fn focus(s: *State, id: []const u8) void {
            const manager = s.base.element.owner.focus orelse return;
            manager.requestFocusById(s.base.gpa(), id) catch
                s.base.sink().report(.oom, "out of memory restoring record focus");
        }

        fn remove(ctx: *anyopaque) void {
            const button: *ButtonContext = @ptrCast(@alignCast(ctx));
            const s = button.state;
            if (!s.visible[button.index]) return;
            s.visible[button.index] = false;
            s.pending = button.index;
            const manager = s.base.element.owner.focus;
            const focused = if (manager) |m| m.focusedId() orelse "" else "";
            if (std.mem.eql(u8, focused, records[button.index].remove)) {
                for (1..records.len) |distance| {
                    const index = (button.index + distance) % records.len;
                    if (!s.visible[index]) continue;
                    s.focus(records[index].remove);
                    break;
                } else s.focus(empty_id);
            }
            phantom.markNeedsBuild(s);
        }

        fn undo(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const index = s.pending orelse return;
            s.visible[index] = true;
            s.focus(records[index].remove);
            phantom.semantics.announce(s.base.element.owner, records[index].restored) catch
                s.base.sink().report(.oom, "out of memory announcing record restoration");
        }

        fn close(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.pending = null;
            phantom.markNeedsBuild(s);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            var rows: [records.len]phantom.Widget = undefined;
            var count: usize = 0;
            for (records, s.visible, 0..) |record, visible, i| {
                if (!visible) continue;
                s.buttons[i] = .{ .state = s, .index = i };
                rows[count] = gallery.wrappedRow(b, 8, .center, &.{
                    gallery.text(b, record.name, .{}),
                    b.new(phantom.Button{
                        .id = record.remove,
                        .variant = .secondary,
                        .padding = .symmetric(12, 8),
                        .on_tap = remove,
                        .ctx = &s.buttons[i],
                        .child = gallery.text(b, record.remove, .{}),
                    }).widget(),
                });
                count += 1;
            }
            if (count == 0) {
                rows[0] = b.new(phantom.Focus{
                    .id = empty_id,
                    .programmatic_only = true,
                    .semantics = .{ .role = .group, .name = "No records" },
                    .child = gallery.text(b, "No records", .{}),
                }).widget();
                count = 1;
            }
            const list = b.new(phantom.Column(.{ .gap = 8, .children = b.newSlice(phantom.Widget, rows[0..count]) })).widget();
            var items = [_]phantom.Widget{ list, undefined };
            if (s.pending) |index| {
                items[1] = b.new(phantom.Toast{
                    .message = records[index].removed,
                    .action = .{ .label = "Undo", .on_tap = undo },
                    .on_dismiss = close,
                    .ctx = s,
                }).widget();
            }
            return b.new(phantom.Column(.{
                .gap = 10,
                .children = b.newSlice(phantom.Widget, items[0..if (s.pending != null) 2 else 1]),
            })).widget();
        }
    };
};

const ReorderDemo = struct {
    const Item = phantom.ReorderableList.Item;
    const Move = phantom.ReorderableList.Move;
    const initial = [_]Item{
        .{ .id = "reorder-inbox", .label = "Inbox" },
        .{ .id = "reorder-today", .label = "Today" },
        .{ .id = "reorder-later", .label = "Later" },
        .{ .id = "reorder-archive", .label = "Archive" },
    };

    pub const State = struct {
        base: phantom.StateBase = .{},
        items: [initial.len]Item = initial,
        pending: ?Move = null,

        fn apply(s: *State, move: Move) void {
            const item = s.items[move.from];
            if (move.from < move.to) {
                std.mem.copyForwards(Item, s.items[move.from..move.to], s.items[move.from + 1 .. move.to + 1]);
            } else {
                std.mem.copyBackwards(Item, s.items[move.to + 1 .. move.from + 1], s.items[move.to..move.from]);
            }
            s.items[move.to] = item;
        }

        fn moved(ctx: *anyopaque, move: Move) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.apply(move);
            s.pending = move;
            phantom.markNeedsBuild(s);
        }

        fn undo(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const move = s.pending orelse return;
            s.apply(.{ .from = move.to, .to = move.from });
            const owner = s.base.element.owner;
            if (owner.focus) |focus| focus.requestFocusById(owner.gpa, s.items[move.from].id) catch
                owner.sink.report(.oom, "out of memory restoring reordered item focus");
            phantom.semantics.announce(owner, "Previous order restored") catch
                owner.sink.report(.oom, "out of memory announcing restored order");
        }

        fn close(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.pending = null;
            phantom.markNeedsBuild(s);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const list = b.new(phantom.ReorderableList{
                .items = &s.items,
                .on_move = moved,
                .ctx = s,
                .announce_moves = false,
            }).widget();
            var children = [_]phantom.Widget{ list, undefined };
            if (s.pending) |move| {
                children[1] = b.new(phantom.Toast{
                    .message = try b.arena.print("{s} moved to position {d} of {d}", .{
                        s.items[move.to].label, move.to + 1, s.items.len,
                    }),
                    .action = .{ .label = "Undo", .on_tap = undo },
                    .on_dismiss = close,
                    .ctx = s,
                }).widget();
            }
            return b.new(phantom.Column(.{
                .gap = 10,
                .cross = .stretch,
                .children = b.newSlice(phantom.Widget, children[0..if (s.pending != null) 2 else 1]),
            })).widget();
        }
    };
};
