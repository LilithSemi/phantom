const std = @import("std");
const phantom = @import("phantom");
const gallery = @import("../app.zig");

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    return phantom.StatefulWidget(LayoutPage, b.new(LayoutPage{}));
}

const LayoutPage = struct {
    const split_breakpoint = 900;

    pub const State = struct {
        base: phantom.StateBase = .{},
        record: ?usize = null,
        compact: bool = false,
        details_open: bool = false,
        load_state: phantom.DataTable.LoadState = .ready,
        refresh_timer: ?phantom.Scheduler.Handle = null,
        refresh_result: phantom.DataTable.LoadState = .ready,

        pub fn dispose(s: *State) void {
            if (s.refresh_timer) |handle| s.base.scheduler().cancel(handle);
        }

        fn reload(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.refresh(.failed);
        }

        fn retry(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.refresh(.ready);
        }

        fn refresh(s: *State, result: phantom.DataTable.LoadState) void {
            if (s.refresh_timer != null) return;
            s.refresh_timer = s.base.scheduler().every(s.base.gpa(), 700 * std.time.ns_per_ms, s, finishRefresh) catch {
                s.base.sink().report(.oom, "out of memory scheduling a table refresh");
                return;
            };
            s.refresh_result = result;
            s.load_state = .loading;
            phantom.markNeedsBuild(s);
        }

        fn finishRefresh(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.base.scheduler().cancel(s.refresh_timer.?);
            s.refresh_timer = null;
            s.load_state = s.refresh_result;
            phantom.markNeedsBuild(s);
        }

        fn showDetails(ctx: *anyopaque, record: usize) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.record = record;
            s.details_open = s.compact;
            phantom.markNeedsBuild(s);
        }

        fn selectionChanged(ctx: *anyopaque, selection: phantom.DataTable.Selection) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const record = selection.changed_record orelse return;
            if (selection.contains(record)) {
                s.record = record;
            } else if (s.record == record) {
                s.record = null;
            }
            phantom.markNeedsBuild(s);
        }

        fn back(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.details_open = false;
            phantom.markNeedsBuild(s);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const viewport = phantom.MediaQuery.of(b).size;
            s.compact = viewport.width < split_breakpoint;
            if (!s.compact) s.details_open = false;
            const background = gallery.page(b, "Layout", &.{
                gallery.section(b, "Row spreads its children by its main alignment", rowAlignments(b)),
                gallery.section(b, "Row places children of different heights by its cross alignment", crossAlignments(b)),
                gallery.section(b, "Column does the same along the vertical axis", columnAlignments(b)),
                gallery.section(b, "Stack puts children on top of each other, Positioned pins them to an edge", stack(b)),
                gallery.section(b, "Align and Center move a child inside a bigger box", aligns(b)),
                gallery.section(b, "Padding adds space around its child", padding(b)),
                gallery.section(b, "SizedBox gives its child a fixed size", sizedBoxes(b)),
                gallery.section(b, "Expanded shares the free space by flex: 1, 2 and 3", expanded(b)),
                gallery.section(b, "Sortable table of 3,000 records", s.inspector(b)),
                gallery.section(b, "File browser", phantom.StatefulWidget(FileBrowser, b.new(FileBrowser{}))),
            });
            return phantom.Dialog(b, .{
                .background = background,
                .panel = if (s.compact and s.details_open) b.new(phantom.SizedBox{
                    .width = viewport.width,
                    .height = viewport.height,
                    .child = s.details(b, true),
                }).widget() else null,
                .title = "Record details",
                .on_dismiss = back,
                .ctx = s,
            });
        }

        fn inspector(s: *State, b: *phantom.BuildContext) phantom.Widget {
            const table = b.new(phantom.DataTable{
                .columns = &.{
                    .{ .label = "Batch", .weight = 2, .compare = compareBatch },
                    .{ .label = "Region" },
                    .{ .label = "Units", .compare = compareUnits },
                },
                .count = 3_000,
                .row_selection = true,
                .on_selection_change = selectionChanged,
                .on_row_activate = showDetails,
                .active_record = s.record,
                .load_state = s.load_state,
                .on_retry = retry,
                .filter = filterTable,
                .cell = tableCell,
                .ctx = s,
            });
            return gallery.spacedColumn(b, 12, &.{
                b.new(phantom.SizedBox{
                    .height = 320,
                    .child = gallery.recordsSplitView(b, frame(b, table.widget()), s.details(b, false), s.compact),
                }).widget(),
                b.new(phantom.Align{ .alignment = .center_left, .child = b.new(phantom.Button{
                    .variant = .secondary,
                    .on_tap = reload,
                    .ctx = s,
                    .child = gallery.text(b, "Simulate failed reload", .{}),
                }).widget() }).widget(),
            });
        }

        fn details(s: *State, b: *phantom.BuildContext, full_width: bool) phantom.Widget {
            const theme = phantom.Theme.of(b);
            var children: [4]phantom.Widget = undefined;
            var count: usize = 0;
            if (full_width) {
                children[count] = b.new(phantom.Align{ .alignment = .center_left, .child = b.new(phantom.Button{
                    .variant = .secondary,
                    .autofocus = true,
                    .on_tap = back,
                    .ctx = s,
                    .child = gallery.text(b, "Back to records", .{}),
                }).widget() }).widget();
                count += 1;
            }
            const title = if (s.record) |record| gallery.format(b, "Batch {d}", .{record + 1}) else "Record details";
            children[count] = gallery.text(b, title, .{
                .font = theme.body_bold_font,
                .size = theme.typography.heading,
                .heading_level = if (full_width) .h2 else .h3,
                .wrap = true,
            });
            count += 1;
            if (s.record) |record| {
                children[count] = gallery.text(b, gallery.format(b, "Region: {s}", .{region(record)}), .{ .wrap = true });
                children[count + 1] = gallery.text(b, gallery.format(b, "Units: {d}", .{units(record)}), .{ .wrap = true });
                count += 2;
            } else {
                children[count] = gallery.text(b, "Select a record to see its details.", .{ .color = theme.colors.fg_muted, .wrap = true });
                count += 1;
            }
            return b.new(phantom.DecoratedBox{
                .color = if (full_width) theme.color(.surface_high) else theme.color(.surface),
                .border_color = if (full_width) null else theme.color(.border),
                .border_width = 1,
                .radius = if (full_width) 0 else theme.radius,
                .child = b.new(phantom.ScrollView{
                    .keyboard_navigation = false,
                    .child = b.new(phantom.Padding{
                        .insets = .all(16),
                        .child = gallery.spacedColumn(b, 12, children[0..count]),
                    }).widget(),
                }).widget(),
            }).widget();
        }
    };
};

fn tableCell(_: *anyopaque, b: *phantom.BuildContext, record: usize, column: usize) []const u8 {
    return switch (column) {
        0 => gallery.format(b, "Batch {d}", .{record + 1}),
        1 => region(record),
        2 => gallery.format(b, "{d}", .{units(record)}),
        else => unreachable,
    };
}

fn region(record: usize) []const u8 {
    const regions = [_][]const u8{ "North", "South", "East", "West" };
    return regions[record % regions.len];
}

fn filterTable(_: *anyopaque, record: usize, query: []const u8) bool {
    var buffer: [32]u8 = undefined;
    const batch = std.fmt.bufPrint(&buffer, "Batch {d}", .{record + 1}) catch unreachable;
    return containsIgnoreCase(batch, query) or containsIgnoreCase(region(record), query);
}

fn containsIgnoreCase(text: []const u8, query: []const u8) bool {
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(text[start..][0..query.len], query)) return true;
    }
    return false;
}

fn units(record: usize) usize {
    return record * 37 % 997;
}

fn compareBatch(_: *anyopaque, a: usize, b: usize) std.math.Order {
    return std.math.order(a, b);
}

fn compareUnits(_: *anyopaque, a: usize, b: usize) std.math.Order {
    return std.math.order(units(a), units(b));
}

/// A thin outline that shows the bounds of a layout example.
fn frame(b: *phantom.BuildContext, child: phantom.Widget) phantom.Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.DecoratedBox{
        .border_color = theme.colors.fg_dim,
        .border_width = 1,
        .radius = 6,
        .child = child,
    }).widget();
}

fn label(b: *phantom.BuildContext, value: []const u8) phantom.Widget {
    const theme = phantom.Theme.of(b);
    return gallery.text(b, value, .{ .size = 14, .color = theme.colors.fg_muted });
}

fn rowAlignments(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const alignments = [_]phantom.MainAxisAlignment{ .start, .center, .end, .space_between, .space_around, .space_evenly };
    var rows: [alignments.len]phantom.Widget = undefined;
    for (alignments, &rows) |alignment, *out| {
        const row = b.new(phantom.Row(.{ .main = alignment, .children = b.newSlice(phantom.Widget, &.{
            gallery.swatch(b, c.blue, 48, 24),
            gallery.swatch(b, c.teal, 48, 24),
            gallery.swatch(b, c.green, 48, 24),
        }) }));
        out.* = gallery.spacedColumn(b, 4, &.{
            label(b, @tagName(alignment)),
            frame(b, row.widget()),
        });
    }
    return b.new(phantom.SizedBox{ .width = 480, .child = gallery.spacedColumn(b, 12, &rows) }).widget();
}

fn crossAlignments(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const alignments = [_]phantom.CrossAxisAlignment{ .start, .center, .end };
    var columns: [alignments.len]phantom.Widget = undefined;
    for (alignments, &columns) |alignment, *out| {
        const row = b.new(phantom.Row(.{ .cross = alignment, .main_size = .min, .children = b.newSlice(phantom.Widget, &.{
            gallery.swatch(b, c.orange, 32, 64),
            gallery.swatch(b, c.yellow, 32, 40),
            gallery.swatch(b, c.red, 32, 20),
        }) }));
        out.* = gallery.spacedColumn(b, 4, &.{ label(b, @tagName(alignment)), frame(b, row.widget()) });
    }
    return gallery.wrappedRow(b, 24, .center, &columns);
}

fn columnAlignments(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const alignments = [_]phantom.MainAxisAlignment{ .start, .center, .end, .space_between };
    var columns: [alignments.len]phantom.Widget = undefined;
    for (alignments, &columns) |alignment, *out| {
        // A column fills a bounded height, so the SizedBox gives the main
        // alignment some free space to share.
        const column = b.new(phantom.Column(.{ .main = alignment, .cross = .center, .children = b.newSlice(phantom.Widget, &.{
            gallery.swatch(b, c.purple, 40, 24),
            gallery.swatch(b, c.cyan, 64, 24),
        }) }));
        const box = b.new(phantom.SizedBox{ .width = 100, .height = 140, .child = frame(b, column.widget()) });
        out.* = gallery.spacedColumn(b, 4, &.{ label(b, @tagName(alignment)), box.widget() });
    }
    return gallery.wrappedRow(b, 16, .center, &columns);
}

fn stack(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    // The first child decides the size of the stack.
    return b.new(phantom.Stack{
        .children = b.newSlice(phantom.Widget, &.{
            gallery.swatch(b, c.bg_medium, 320, 160),
            b.new(phantom.Positioned{ .top = 12, .left = 12, .child = gallery.swatch(b, c.blue, 64, 40) }).widget(),
            b.new(phantom.Positioned{ .top = 12, .right = 12, .child = gallery.swatch(b, c.green, 64, 40) }).widget(),
            // Pinned to the left and the right, so it stretches between them.
            b.new(phantom.Positioned{ .bottom = 12, .left = 12, .right = 12, .child = b.new(phantom.SizedBox{
                .height = 32,
                .child = b.new(phantom.ColoredBox{ .color = c.red, .radius = 6 }).widget(),
            }).widget() }).widget(),
            b.new(phantom.Positioned{ .top = 40, .left = 120, .child = gallery.text(b, "on top", .{ .size = 18 }) }).widget(),
        }),
    }).widget();
}

fn aligns(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const alignments = [_]phantom.Alignment{ .top_left, .center_right, .bottom_center };
    var boxes: [alignments.len + 1]phantom.Widget = undefined;
    for (alignments, boxes[0..alignments.len]) |alignment, *out| {
        const aligned = b.new(phantom.Align{ .alignment = alignment, .child = gallery.swatch(b, c.teal, 32, 32) });
        out.* = gallery.spacedColumn(b, 4, &.{
            label(b, @tagName(alignment)),
            b.new(phantom.SizedBox{ .width = 120, .height = 96, .child = frame(b, aligned.widget()) }).widget(),
        });
    }
    const centered = b.new(phantom.Center(.{ .child = gallery.swatch(b, c.yellow, 32, 32) }));
    boxes[alignments.len] = gallery.spacedColumn(b, 4, &.{
        label(b, "Center"),
        b.new(phantom.SizedBox{ .width = 120, .height = 96, .child = frame(b, centered.widget()) }).widget(),
    });
    return gallery.wrappedRow(b, 16, .center, &boxes);
}

fn padding(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const insets = [_]f32{ 0, 8, 24 };
    var boxes: [insets.len]phantom.Widget = undefined;
    for (insets, &boxes) |inset, *out| {
        const padded = b.new(phantom.Padding{ .insets = .all(inset), .child = gallery.swatch(b, c.blue, 48, 48) });
        out.* = gallery.spacedColumn(b, 4, &.{
            label(b, gallery.format(b, "all({d})", .{inset})),
            frame(b, padded.widget()),
        });
    }
    return gallery.wrappedRow(b, 16, .start, &boxes);
}

fn sizedBoxes(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    return gallery.wrappedRow(b, 16, .center, &.{
        gallery.swatch(b, c.purple, 24, 24),
        gallery.swatch(b, c.purple, 48, 48),
        gallery.swatch(b, c.purple, 96, 48),
        gallery.swatch(b, c.purple, 48, 96),
    });
}

fn expanded(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const colors = [_]phantom.Color{ c.red, c.yellow, c.green };
    var parts: [colors.len]phantom.Widget = undefined;
    for (colors, &parts, 1..) |color, *out, flex| {
        const box = b.new(phantom.SizedBox{
            .height = 40,
            .child = b.new(phantom.ColoredBox{ .color = color, .radius = 6 }).widget(),
        });
        out.* = b.new(phantom.Expanded(.{ .flex = @intCast(flex), .child = box.widget() })).widget();
    }
    const row = b.new(phantom.Row(.{ .children = b.newSlice(phantom.Widget, &parts) }));
    return b.new(phantom.SizedBox{ .width = 480, .child = row.widget() }).widget();
}

const FileBrowser = struct {
    const Item = phantom.TreeView.Item;
    const initial = [_]Item{
        .{ .id = "files-project", .label = "Project", .expanded = true },
        .{ .id = "files-source", .label = "Source", .parent = 0, .expanded = false },
        .{ .id = "files-main", .label = "main.zig", .parent = 1 },
        .{ .id = "files-docs", .label = "Documentation", .parent = 0, .expanded = false },
        .{ .id = "files-guide", .label = "Guide.md", .parent = 3 },
        .{ .id = "files-readme", .label = "README.md", .parent = 0 },
        .{ .id = "files-license", .label = "LICENSE" },
    };

    pub const State = struct {
        base: phantom.StateBase = .{},
        items: [initial.len]Item = initial,
        selected: ?usize = null,

        fn select(ctx: *anyopaque, index: usize) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.selected = index;
            phantom.markNeedsBuild(s);
        }

        fn expand(ctx: *anyopaque, index: usize, is_open: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.items[index].expanded = is_open;
            phantom.markNeedsBuild(s);
        }

        fn toolbarAction(ctx: *anyopaque, index: usize) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            switch (index) {
                0, 1 => for (&s.items) |*item| {
                    if (item.expanded != null) item.expanded = index == 0;
                },
                2 => {
                    s.items[0].expanded = true;
                    s.selected = 5;
                },
                3 => s.selected = null,
                else => unreachable,
            }
            phantom.markNeedsBuild(s);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const tree = b.new(phantom.TreeView{
                .label = "Project files",
                .items = &s.items,
                .selected = s.selected,
                .on_select = select,
                .on_expand = expand,
                .ctx = s,
            }).widget();
            const toolbar = b.new(phantom.AdaptiveToolbar{
                .id = "file-toolbar-overflow",
                .label = "File actions",
                .actions = b.newSlice(phantom.AdaptiveToolbar.Action, &.{
                    .{ .label = "Expand all" },
                    .{ .label = "Collapse all" },
                    .{ .label = "Select README" },
                    .{ .label = "Clear selection", .enabled = s.selected != null },
                }),
                .on_action = toolbarAction,
                .ctx = s,
            }).widget();
            return b.new(phantom.Column(.{
                .cross = .stretch,
                .gap = 8,
                .children = b.newSlice(phantom.Widget, &.{ toolbar, tree }),
            })).widget();
        }
    };
};
