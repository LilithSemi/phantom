const std = @import("std");
const phantom = @import("phantom");
const gallery = @import("../app.zig");

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    return gallery.page(b, "Scrolling", &.{
        gallery.section(b, "A vertical ScrollView of 100 rows", verticalList(b)),
        gallery.section(b, "A ListView of 10,000 rows that builds only what shows", lazyList(b)),
        gallery.section(b, "A horizontal ScrollView", horizontalStrip(b)),
        gallery.section(b, "A GridView of coloured tiles that scrolls on its own", grid(b)),
        gallery.section(b, "Tab and arrow keys bring focused controls into view", focusTargets(b)),
    });
}

fn focusTargets(b: *phantom.BuildContext) phantom.Widget {
    var targets: [12]phantom.Widget = undefined;
    for (&targets, 1..) |*target, index| {
        target.* = b.new(phantom.Button{
            .variant = .secondary,
            .child = gallery.text(b, gallery.format(b, "Focus target {d}", .{index}), .{ .size = 17 }),
        }).widget();
    }
    const column = b.new(phantom.Column(.{ .cross = .stretch, .gap = 8, .children = b.newSlice(phantom.Widget, &targets) }));
    return bounded(b, 320, 240, b.new(phantom.ScrollView{ .arrow_focus = true, .child = column.widget() }).widget());
}

/// A scroll view fills the box it gets, so one inside a page needs a box of
/// fixed size or it would take the whole page.
fn bounded(b: *phantom.BuildContext, width: f32, height: f32, child: phantom.Widget) phantom.Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.SizedBox{
        .width = width,
        .height = height,
        .child = b.new(phantom.DecoratedBox{
            .color = theme.colors.bg_dark,
            .radius = 8,
            .border_color = theme.colors.fg_dim,
            .border_width = 1,
            .child = b.new(phantom.ClipRRect{ .radius = 8, .child = child }).widget(),
        }).widget(),
    }).widget();
}

fn verticalList(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    var rows: [100]phantom.Widget = undefined;
    for (&rows, 1..) |*row, i| {
        const color = if (i % 2 == 0) theme.colors.fg_primary else theme.colors.fg_muted;
        row.* = b.new(phantom.Padding{
            .insets = .symmetric(12, 4),
            .child = gallery.text(b, gallery.format(b, "Row {d}", .{i}), .{ .size = 18, .color = color }),
        }).widget();
    }
    const column = b.new(phantom.Column(.{ .children = b.newSlice(phantom.Widget, &rows) }));
    return bounded(b, 320, 240, b.new(phantom.ScrollView{ .child = column.widget() }).widget());
}

fn lazyList(b: *phantom.BuildContext) phantom.Widget {
    return phantom.StatefulWidget(LazyList, b.new(LazyList{}));
}

const LazyList = struct {
    const row_count = 10_000;
    const batch_size = 10;
    const stride = batch_size + 1;
    const header_indices = blk: {
        var indices: [row_count / batch_size]usize = undefined;
        for (&indices, 0..) |*index, batch| index.* = batch * stride;
        break :blk indices;
    };

    pub const State = struct {
        base: phantom.StateBase = .{},
        controller: phantom.ScrollController = .{},
        expanded: bool = false,

        fn jumpToEnd(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const end = s.controller.maxOffset() orelse return;
            _ = s.controller.jumpTo(end);
        }

        fn expandFirstRow(ctx: *anyopaque, expanded: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.expanded = expanded;
            phantom.markNeedsBuild(s);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const jump = b.new(phantom.Button{
                .variant = .secondary,
                .on_tap = jumpToEnd,
                .ctx = s,
                .child = b.new(phantom.Padding{
                    .insets = .symmetric(16, 8),
                    .child = gallery.text(b, "Jump to end", .{ .size = 18 }),
                }).widget(),
            });
            const expand = gallery.wrappedRow(b, 8, .center, &.{
                b.new(phantom.Switch{
                    .label = "Expand row 1",
                    .value = s.expanded,
                    .on_changed = expandFirstRow,
                    .ctx = s,
                }).widget(),
                gallery.text(b, "Expand row 1", .{ .size = 16 }),
            });
            const list = b.new(phantom.ListView{
                .count = row_count + header_indices.len,
                .sticky_headers = .{ .indices = &header_indices, .extent = 32 },
                .builder = lazyRow,
                .ctx = s,
                .controller = &s.controller,
                .arrow_focus = true,
            });
            return gallery.spacedColumn(b, 12, &.{
                gallery.wrappedRow(b, 12, .center, &.{ jump.widget(), expand }),
                bounded(b, 320, 240, list.widget()),
            });
        }

        fn lazyRow(ctx: *anyopaque, b: *phantom.BuildContext, slot: usize) phantom.Widget {
            const s: *State = @ptrCast(@alignCast(ctx));
            const theme = phantom.Theme.of(b);
            const batch = slot / stride;
            if (slot % stride == 0) {
                return b.new(phantom.DecoratedBox{
                    .color = theme.colors.bg_medium,
                    .child = b.new(phantom.Padding{
                        .insets = .symmetric(12, 0),
                        .child = b.new(phantom.Align{
                            .alignment = .center_left,
                            .child = gallery.text(b, gallery.format(b, "Batch {d}", .{batch + 1}), .{
                                .font = theme.body_bold_font,
                                .size = theme.typography.label,
                                .heading_level = .h3,
                            }),
                        }).widget(),
                    }).widget(),
                }).widget();
            }
            const index = slot - batch - 1;
            const step: f32 = @floatFromInt(index % 3);
            const color = if (index % 2 == 0) theme.colors.fg_primary else theme.colors.fg_muted;
            const label = gallery.format(b, "Row {d}", .{index + 1});
            const title = gallery.text(b, label, .{ .size = 18, .color = color });
            const content = if (index == 0 and s.expanded) gallery.spacedColumn(b, 6, &.{
                title,
                gallery.text(b, "This row grows with its text. Scroll it just out of view, then toggle it to see the visible rows stay in place.", .{
                    .size = 16,
                    .wrap = true,
                    .color = theme.colors.fg_muted,
                }),
            }) else title;
            return b.new(phantom.Focus{
                .id = gallery.format(b, "lazy-row-{d}", .{index + 1}),
                .outline = .{ .color = theme.colors.cyan, .width = 2, .radius = 4 },
                .semantics = .{ .role = .group, .name = label },
                .child = b.new(phantom.Padding{
                    .insets = .symmetric(12, 4 + step * 10),
                    .child = content,
                }).widget(),
            }).widget();
        }
    };
};

fn horizontalStrip(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const palette = [_]phantom.Color{ c.blue, c.cyan, c.teal, c.green, c.yellow, c.orange, c.red, c.purple };
    var cards: [24]phantom.Widget = undefined;
    for (&cards, 0..) |*card, i| {
        const box = b.new(phantom.DecoratedBox{
            .color = palette[i % palette.len],
            .radius = 10,
            .child = b.new(phantom.SizedBox{
                .width = 96,
                .height = 72,
                .child = b.new(phantom.Center(.{
                    .child = gallery.text(b, gallery.format(b, "{d}", .{i + 1}), .{ .size = 22, .color = c.bg_dark }),
                })).widget(),
            }).widget(),
        });
        card.* = b.new(phantom.Padding{ .insets = .all(8), .child = box.widget() }).widget();
    }
    const row = b.new(phantom.Row(.{ .children = b.newSlice(phantom.Widget, &cards) }));
    return bounded(b, 480, 88, b.new(phantom.ScrollView{ .axis = .horizontal, .child = row.widget() }).widget());
}

fn grid(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const c = theme.colors;
    const palette = [_]phantom.Color{ c.blue, c.cyan, c.teal, c.green, c.yellow, c.orange, c.red, c.purple };
    const tile_names = comptime names: {
        var labels: [48][]const u8 = undefined;
        for (&labels, 1..) |*label, number| label.* = std.fmt.comptimePrint("Tile {d}", .{number});
        break :names labels;
    };
    var tiles: [tile_names.len]phantom.Widget = undefined;
    for (&tiles, 0..) |*tile, i| {
        const box = b.new(phantom.DecoratedBox{
            .color = palette[i % palette.len],
            .radius = 8,
            .child = b.new(phantom.Center(.{
                .child = gallery.text(b, gallery.format(b, "{d}", .{i + 1}), .{ .size = 18, .color = c.bg_dark }),
            })).widget(),
        });
        tile.* = b.new(phantom.Focus{
            .outline = .{ .color = c.bg_dark, .radius = 8, .width = theme.controls.focus_width },
            .semantics = .{ .role = .group, .name = tile_names[i] },
            .child = box.widget(),
        }).widget();
    }
    const view = b.new(phantom.GridView{
        .columns = 6,
        .spacing = 8,
        .cell_navigation = true,
        .children = b.newSlice(phantom.Widget, &tiles),
    });
    return bounded(b, 480, 260, b.new(phantom.Padding{ .insets = .all(8), .child = view.widget() }).widget());
}
