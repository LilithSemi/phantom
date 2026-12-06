//! A scrolling grid of equally sized children with fixed or width-dependent columns.
//!
//! What it borrows rather than reinvents:
//!   * `flex.zig` for the multi-child handling: the children element slot, the
//!     `updateChildren` reconcile, the render object child list and the offsets
//!     list that paint walks.
//!   * `scroll_view.zig` for the scrolling: the same offset clamp and the same
//!     key distances, called rather than copied, so the two scrollers cannot
//!     drift apart.
//!
//! Like `ScrollView`, every child is laid out AND painted, and the scroll region
//! in the display list is what cuts the rows below the viewport. The backends
//! already clip that region, so a grid needs no separate rule.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const Canvas = phantom.Canvas;
const Widget = phantom.Widget;
const Element = phantom.Element;
const RenderObject = phantom.RenderObject;
const BuildContext = phantom.BuildContext;
const pointer = phantom.pointer;
const scroll_view = @import("scroll_view.zig");
const testing = @import("../testing.zig");

/// The size of one tile and the step from one tile to the next, in physical
/// units. The step includes the gap, so a caller adds nothing of its own.
const Metrics = struct {
    item_width: f32,
    item_height: f32,
    step_x: f32,
    step_y: f32,
    columns: u32,
};

/// The tile geometry for a grid `columns` wide inside `width`. `columns` and
/// `aspect_ratio` come from a caller and are not trusted: a zero column count or
/// a negative ratio is a runtime fault in the configuration, recovered here
/// rather than reaching a division.
fn metricsFor(width: f32, columns: u32, spacing: f32, aspect_ratio: f32) Metrics {
    const cols = @max(@as(u32, 1), columns);
    const gaps: f32 = @floatFromInt(cols - 1);
    const cols_f: f32 = @floatFromInt(cols);
    const item_width = @max(@as(f32, 0), (width - spacing * gaps) / cols_f);
    const ratio = if (aspect_ratio > 0) aspect_ratio else 1;
    const item_height = item_width / ratio;
    return .{
        .item_width = item_width,
        .item_height = item_height,
        .step_x = item_width + spacing,
        .step_y = item_height + spacing,
        .columns = cols,
    };
}

/// The number of rows `count` items need in `columns` columns.
fn rowsFor(count: usize, columns: u32) usize {
    if (count == 0) return 0;
    return 1 + (count - 1) / columns;
}

const RenderGridView = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    /// Where an allocation failure during layout is reported. A dropped child is
    /// invisible on screen, so it must never fail silently.
    sink: ?*phantom.FaultSink = null,
    columns: u32,
    min_tile_width: ?f32 = null,
    laid_out_columns: u32 = 1,
    shrink_wrap: bool = false,
    /// Logical gap between tiles on both axes. layoutFn scales it.
    spacing: f32,
    aspect_ratio: f32,
    children: std.ArrayList(*RenderObject) = .empty,
    offsets: std.ArrayList(geom.PhysicalOffset) = .empty,
    offset: geom.PhysicalOffset = .zero,
    content: geom.PhysicalSize = geom.PhysicalSize.zero,
    viewport: geom.PhysicalSize = geom.PhysicalSize.zero,
    handlers: pointer.PointerHandlers,
    focus_handlers: phantom.FocusHandlers = undefined,
    element: ?*Element = null,
    /// The copy of the config id that `focus_handlers.id` points at. Owned,
    /// because the config it comes from lives in the per-frame build arena.
    id: phantom.focus.OwnedId = .{},
    /// The controller this grid is attached to, kept so `destroyFn` can detach.
    controller: ?*scroll_view.ScrollController = null,
    moved: u32 = 0,
    owner: ?*phantom.BuildOwner = null,
    bars: scroll_view.Scrollbars = .{},

    fn reportOom(self: *RenderGridView, msg: []const u8) void {
        if (self.sink) |s| s.report(.oom, msg);
    }

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderGridView = @fieldParentPtr("base", base);
        var vp = c.biggest();
        self.bars.scale = c.scale;
        self.offsets.clearRetainingCapacity();

        var spacing = self.spacing * c.scale;
        var columns = self.columns;
        var adaptive = false;
        if (self.min_tile_width) |logical_min| {
            const minimum = logical_min * c.scale;
            if (std.math.isFinite(minimum) and minimum > 0) {
                adaptive = true;
                spacing = if (std.math.isFinite(spacing)) @max(0, spacing) else 0;
                if (!std.math.isFinite(c.max_width)) vp.width = @max(vp.width, minimum);
                const fitting = @floor((@as(f64, vp.width) + spacing) / (@as(f64, minimum) + spacing));
                columns = @intFromFloat(std.math.clamp(fitting, 1, @as(f64, @floatFromInt(std.math.maxInt(u32)))));
            }
        }
        const m = metricsFor(vp.width, columns, spacing, self.aspect_ratio);
        const count = self.children.items.len;
        self.offsets.ensureTotalCapacity(self.gpa, count) catch {
            self.reportOom("out of memory reserving GridView tile offsets");
        };
        // Every tile is the same size, so each child gets the same tight box.
        const child_c = layout.BoxConstraints{
            .min_width = m.item_width,
            .max_width = m.item_width,
            .min_height = m.item_height,
            .max_height = m.item_height,
            .scale = c.scale,
        };
        for (self.children.items, 0..) |ch, i| {
            _ = ch.layout(child_c);
            const col: f32 = @floatFromInt(i % m.columns);
            const row: f32 = @floatFromInt(i / m.columns);
            // Capacity was reserved above; if that OOMed, append safely (a short
            // offsets list is tolerated by paintFn, which iterates by offsets len).
            self.offsets.append(self.gpa, .{ .x = col * m.step_x, .y = row * m.step_y }) catch {
                self.reportOom("out of memory recording a GridView tile offset, tile not painted");
            };
        }

        const rows = rowsFor(count, m.columns);
        // The gap sits between rows, so it contributes nothing after the last row.
        const height = if (rows == 0) 0 else @as(f32, @floatFromInt(rows)) * m.step_y - (m.step_y - m.item_height);
        if (self.shrink_wrap) vp.height = std.math.clamp(height, c.min_height, c.max_height);
        const current_content: geom.PhysicalSize = if (count == 0) .zero else .{
            .width = vp.width,
            .height = height,
        };
        if (adaptive and (m.columns != self.laid_out_columns or
            !std.meta.eql(vp, self.viewport) or !std.meta.eql(current_content, self.content)))
        {
            self.revealFocusedTile();
        }
        self.laid_out_columns = m.columns;
        self.viewport = vp;
        self.content = current_content;
        self.offset = scroll_view.clampOffset(self.offset, self.content, vp);
        return vp;
    }

    fn revealFocusedTile(self: *RenderGridView) void {
        const owner = self.owner orelse return;
        const manager = owner.focus orelse return;
        const current = manager.current orelse return;
        var ancestor = current.parent;
        while (ancestor) |handler| : (ancestor = handler.parent) {
            if (handler != &self.focus_handlers) continue;
            manager.reveal_pending = true;
            return;
        }
    }

    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderGridView = @fieldParentPtr("base", base);
        try cv.pushScroll(.{
            .viewport = geom.PhysicalRect.fromOriginSize(offset, base.size),
            .offset = self.offset,
            .content = self.content,
            .scrollbar = .{ .thumb = self.bars.thumb_color, .track = self.bars.track_color },
            .handlers = &self.handlers,
            .moved = self.moved,
        });
        // Iterate by offsets length so a short offsets list (OOM during layout)
        // never indexes out of bounds; tiles beyond it are skipped this frame.
        // Tiles paint at their unscrolled position and the backend applies the
        // scroll, which is what `RenderScrollView` does for its child too.
        for (self.offsets.items, 0..) |off, i| {
            try self.children.items[i].paint(cv, offset.add(off));
        }
        try cv.popScroll();
        try self.bars.paint(cv, self.scrollable());
    }

    /// Point the controller at this grid. The same reasoning as `ScrollView`: a
    /// controller that already drives another view is taken over, because the
    /// widget that named it here is the live one.
    fn attach(self: *RenderGridView, controller: ?*scroll_view.ScrollController) void {
        if (self.controller == controller) return;
        self.detach();
        self.controller = controller;
        if (controller) |c| c.view = self.scrollable();
    }

    fn scrollable(self: *RenderGridView) scroll_view.Scrollable {
        return .{
            .node = &self.base,
            .offset = &self.offset,
            .content = &self.content,
            .viewport = &self.viewport,
            .moved = &self.moved,
            .owner = self.owner,
        };
    }

    /// Clear the controller, but only while it still points here. A rebuild that
    /// moved the controller to another view must not have its new target erased
    /// by this grid being freed afterwards.
    fn detach(self: *RenderGridView) void {
        const c = self.controller orelse return;
        if (c.view) |v| {
            if (v.node == &self.base) c.view = null;
        }
        self.controller = null;
    }

    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderGridView = @fieldParentPtr("base", base);
        self.detach();
        self.id.deinit(gpa);
        // Frees only the lists (pointers), NOT the child render objects: those are
        // owned by the child Elements and freed by their deinit.
        self.children.deinit(gpa);
        self.offsets.deinit(gpa);
        gpa.destroy(self);
    }

    fn scrollThunk(ctx: *anyopaque, dx: f32, dy: f32) bool {
        const self: *RenderGridView = @ptrCast(@alignCast(ctx));
        return self.scrollable().set(.{ .x = self.offset.x + dx, .y = self.offset.y + dy });
    }

    fn scrollToThunk(ctx: *anyopaque, x: f32, y: f32) bool {
        const self: *RenderGridView = @ptrCast(@alignCast(ctx));
        const before = self.offset;
        self.offset = scroll_view.clampOffset(.{ .x = x, .y = y }, self.content, self.viewport);
        return self.offset.x != before.x or self.offset.y != before.y;
    }

    fn downThunk(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const self: *RenderGridView = @ptrCast(@alignCast(ctx));
        self.bars.down(self.scrollable(), ev.position);
    }

    fn moveThunk(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const self: *RenderGridView = @ptrCast(@alignCast(ctx));
        self.bars.move(self.scrollable(), ev.position);
    }

    fn upThunk(ctx: *anyopaque, _: pointer.PointerEvent) void {
        const self: *RenderGridView = @ptrCast(@alignCast(ctx));
        self.bars.up();
    }

    fn onKey(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
        const self: *RenderGridView = @ptrCast(@alignCast(ctx));
        if (ev.action == .release) return false;
        if (self.focus_handlers.tab_group and ev.mods.none() and self.moveCell(ev.keysym)) return true;
        const dy = scroll_view.keyScrollDelta(ev.keysym, self.base.size.height, self.content.height) orelse return false;
        _ = scrollThunk(self, 0, dy);
        return true;
    }

    fn moveCell(self: *RenderGridView, key: phantom.input.Keysym) bool {
        switch (key) {
            .up, .down, .left, .right => {},
            else => return false,
        }
        const grid = self.element orelse return false;
        const manager = grid.owner.focus orelse return false;
        const current = manager.current orelse return false;
        const cells = grid.children.items;
        if (current == &self.focus_handlers) {
            for (cells) |cell| {
                if (focusCell(manager, cell)) return true;
            }
            return false;
        }
        var cell = current.element orelse return false;
        while (cell.parent != grid) cell = cell.parent orelse return false;
        const rendered = self.children.items;
        const index = std.mem.indexOfScalar(*RenderObject, rendered, cell.renderObject() orelse return false) orelse return false;
        const columns: usize = self.laid_out_columns;
        var next = index;
        while (true) {
            next = switch (key) {
                .up => if (next >= columns) next - columns else break,
                .down => next +| columns,
                .left => if (next % columns != 0) next - 1 else break,
                .right => if (next % columns + 1 < columns) next + 1 else break,
                else => unreachable,
            };
            if (next >= rendered.len) break;
            for (cells) |target| {
                if (target.renderObject() == rendered[next] and focusCell(manager, target)) return true;
            }
        }
        return true;
    }

    fn focusCell(manager: *phantom.FocusManager, cell: *Element) bool {
        if (cell.render_object) |ro| if (ro.focus) |handler| {
            if (manager.focusNode(handler)) return true;
        };
        if (cell.child) |child| if (focusCell(manager, child)) return true;
        for (cell.children.items) |child| {
            if (focusCell(manager, child)) return true;
        }
        return false;
    }

    fn installHandlers(self: *RenderGridView, cell_navigation: bool) void {
        self.handlers = .{ .ctx = self, .on_scroll = scrollThunk, .on_scroll_to = scrollToThunk, .on_down = downThunk, .on_move = moveThunk, .on_up = upThunk };
        self.base.pointer = &self.handlers;
        self.base.scroll_offset = &self.offset;
        self.focus_handlers = .{ .ctx = self, .on_key = onKey, .reveal_child = revealChild, .node = &self.base, .id = self.id.text, .tab_group = cell_navigation };
        self.base.focus = &self.focus_handlers;
    }

    fn revealChild(ctx: *anyopaque, rect: geom.PhysicalRect) bool {
        const self: *RenderGridView = @ptrCast(@alignCast(ctx));
        return self.scrollable().reveal(rect);
    }
};

pub const GridView = struct {
    /// How many tiles fit across. Zero is read as one, because a grid with no
    /// columns has nowhere to put a tile.
    columns: u32 = 1,
    /// Fit as many columns as possible at this logical width, including the gaps.
    /// Below the minimum, one tile uses the available width.
    min_tile_width: ?f32 = null,
    /// Fit the content height up to the parent's height limit.
    shrink_wrap: bool = false,
    /// Logical gap between tiles, on both axes.
    spacing: f32 = 0,
    /// Tile width divided by tile height. The width comes from the columns and
    /// the space offered, so this is what fixes the height. Zero or less is read
    /// as one, which gives square tiles.
    aspect_ratio: f32 = 1,
    /// A name the application can move the focus to. See `FocusManager.focusById`.
    id: ?[]const u8 = null,
    /// Use one Tab stop for the grid and move between focusable tiles with arrows.
    cell_navigation: bool = false,
    /// The handle an application scrolls this grid through. `ScrollController`
    /// drives a `ScrollView` exactly the same way.
    controller: ?*scroll_view.ScrollController = null,
    children: []const Widget,

    const vtable = Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const GridView) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn syncChildren(rg: *RenderGridView, el: *Element, gpa: std.mem.Allocator) void {
        rg.children.clearRetainingCapacity();
        rg.children.ensureTotalCapacity(gpa, el.children.items.len) catch {
            rg.reportOom("out of memory reserving the GridView tile list");
        };
        for (el.children.items) |ch| {
            if (ch.renderObject()) |ro| rg.children.append(gpa, ro) catch {
                rg.reportOom("out of memory adding a GridView tile, tile not painted");
            };
        }
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const GridView = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const rg = try gpa.create(RenderGridView);
        rg.* = .{
            .base = .{
                .layoutFn = RenderGridView.layoutFn,
                .paintFn = RenderGridView.paintFn,
                .destroyFn = RenderGridView.destroyFn,
            },
            .gpa = gpa,
            .sink = bctx.owner.sink,
            .owner = bctx.owner,
            .columns = self.columns,
            .min_tile_width = self.min_tile_width,
            .shrink_wrap = self.shrink_wrap,
            .spacing = self.spacing,
            .aspect_ratio = self.aspect_ratio,
            .handlers = .{ .ctx = rg },
        };
        rg.bars.setColors(bctx, parent);
        // Before `installHandlers`, which reads the id into the focus handlers.
        rg.id.set(gpa, self.id) catch |e| {
            gpa.destroy(rg);
            return e;
        };
        rg.installHandlers(self.cell_navigation);
        rg.attach(self.controller);
        const el = gpa.create(Element) catch |e| {
            rg.detach();
            rg.id.deinit(gpa);
            gpa.destroy(rg);
            return e;
        };
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(GridView),
            .render_object = &rg.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer el.deinit(gpa);
        rg.element = el;
        try el.updateChildren(self.children, bctx);
        syncChildren(rg, el, gpa);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const GridView = @ptrCast(@alignCast(ptr));
        const rg: *RenderGridView = @fieldParentPtr("base", el.render_object.?);
        rg.columns = self.columns;
        rg.min_tile_width = self.min_tile_width;
        rg.shrink_wrap = self.shrink_wrap;
        rg.spacing = self.spacing;
        rg.aspect_ratio = self.aspect_ratio;
        rg.bars.setColors(bctx, el.parent);
        // Keep the focus handler and its remembered Tab target across rebuilds.
        try rg.id.set(bctx.owner.gpa, self.id);
        rg.focus_handlers.id = rg.id.text;
        if (!self.cell_navigation) rg.focus_handlers.tab_last = null;
        rg.focus_handlers.tab_group = self.cell_navigation;
        rg.attach(self.controller);
        try el.updateChildren(self.children, bctx);
        syncChildren(rg, el, bctx.owner.gpa);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// `count` coloured tiles, so a test can read each one's rect out of the display
/// list. The caller keeps the arrays alive for the whole test.
fn fillTiles(boxes: []phantom.ColoredBox, kids: []Widget) void {
    for (boxes, 0..) |*b, i| {
        b.* = .{ .color = phantom.Color.rgb(0, 0, 1) };
        kids[i] = b.widget();
    }
}

fn pushScrollOf(prims: []const phantom.Primitive) ?phantom.display_list.ScrollRegion {
    for (prims) |p| {
        switch (p) {
            .push_scroll => |sr| return sr,
            else => {},
        }
    }
    return null;
}

/// The rrect rects in paint order inside the scroll region. The scrollbar
/// after the region is not a tile.
fn tileRects(prims: []const phantom.Primitive, out: []geom.PhysicalRect) usize {
    var n: usize = 0;
    for (prims) |p| {
        switch (p) {
            .pop_scroll => break,
            .rrect => |r| {
                if (n < out.len) {
                    out[n] = r.rect;
                    n += 1;
                }
            },
            else => {},
        }
    }
    return n;
}

test "a fixed column count wraps tiles onto the next row" {
    const gpa = std.testing.allocator;
    var boxes: [5]phantom.ColoredBox = undefined;
    var kids: [5]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    // 200 wide, two columns, no gap: each tile is 100 wide and, at an aspect
    // ratio of one, 100 tall.
    h.viewport = .{ .width = 200, .height = 400 };
    try h.pump();

    var rects: [8]geom.PhysicalRect = undefined;
    const n = tileRects(h.canvas.list.primitives.items, &rects);
    try std.testing.expectEqual(@as(usize, 5), n);
    for (rects[0..n]) |r| {
        try std.testing.expectEqual(@as(f32, 100), r.width);
        try std.testing.expectEqual(@as(f32, 100), r.height);
    }
    // Row 0.
    try std.testing.expectEqual(@as(f32, 0), rects[0].x);
    try std.testing.expectEqual(@as(f32, 0), rects[0].y);
    try std.testing.expectEqual(@as(f32, 100), rects[1].x);
    try std.testing.expectEqual(@as(f32, 0), rects[1].y);
    // The third tile wraps.
    try std.testing.expectEqual(@as(f32, 0), rects[2].x);
    try std.testing.expectEqual(@as(f32, 100), rects[2].y);
    try std.testing.expectEqual(@as(f32, 100), rects[3].x);
    try std.testing.expectEqual(@as(f32, 100), rects[3].y);
    // Row 2 holds the odd one out, alone in the first column.
    try std.testing.expectEqual(@as(f32, 0), rects[4].x);
    try std.testing.expectEqual(@as(f32, 200), rects[4].y);
    try h.expectNoFaults();
}

test "the spacing sits between tiles and not after the last one" {
    const gpa = std.testing.allocator;
    var boxes: [4]phantom.ColoredBox = undefined;
    var kids: [4]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .spacing = 10, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    // 210 wide with one 10 unit gap: each tile is (210 - 10) / 2 = 100.
    h.viewport = .{ .width = 210, .height = 400 };
    try h.pump();

    var rects: [8]geom.PhysicalRect = undefined;
    const n = tileRects(h.canvas.list.primitives.items, &rects);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqual(@as(f32, 100), rects[0].width);
    try std.testing.expectEqual(@as(f32, 110), rects[1].x); // one tile plus the gap
    try std.testing.expectEqual(@as(f32, 110), rects[2].y);

    // Two rows of 100 with one gap between them is 210, not 220.
    const sr = pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll;
    try std.testing.expectEqual(@as(f32, 210), sr.content.height);
}

test "the tile count decides the content height and so the scroll extent" {
    const gpa = std.testing.allocator;
    var boxes: [9]phantom.ColoredBox = undefined;
    var kids: [9]Widget = undefined;
    fillTiles(&boxes, &kids);

    // Three columns of nine items is three rows, each 50 tall in a 150 wide box.
    var grid = GridView{ .columns = 3, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 150, .height = 100 };
    try h.pump();

    const nine = pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll;
    try std.testing.expectEqual(@as(f32, 150), nine.content.height); // three rows of 50
    try std.testing.expectEqual(@as(f32, 100), nine.viewport.height);

    // Six items are two rows, so the content and the scroll extent both shrink.
    var six_kids: [6]Widget = undefined;
    @memcpy(six_kids[0..], kids[0..6]);
    var smaller = GridView{ .columns = 3, .children = &six_kids };
    var bctx = BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try smaller.widget().update(h.root, &bctx);
    try h.pump();

    const six = pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll;
    try std.testing.expectEqual(@as(f32, 100), six.content.height); // two rows of 50
    try std.testing.expect(six.content.height < nine.content.height);
}

test "an empty grid collapses to no content and records no fault" {
    const gpa = std.testing.allocator;
    var grid = GridView{ .columns = 4, .children = &.{} };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 120 };
    try h.pump();

    const sr = pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll;
    try std.testing.expectEqual(@as(f32, 0), sr.content.height);
    try std.testing.expectEqual(@as(f32, 0), sr.offset.y);
    // Only the push and the pop: there is no tile to paint between them.
    try std.testing.expectEqual(@as(usize, 2), h.canvas.list.primitives.items.len);
    // The grid still fills the box it was given.
    try h.expectSize(testing.find.byType(GridView), 200, 120);
    try h.expectNoFaults();
}

test "a zero column count is read as one instead of dividing by zero" {
    // The column count comes from a caller and is not trusted.
    const gpa = std.testing.allocator;
    var boxes: [2]phantom.ColoredBox = undefined;
    var kids: [2]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 0, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 400 };
    try h.pump();

    var rects: [4]geom.PhysicalRect = undefined;
    const n = tileRects(h.canvas.list.primitives.items, &rects);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(f32, 100), rects[0].width); // one full width column
    try std.testing.expectEqual(@as(f32, 100), rects[1].y); // the second tile wrapped
    try h.expectNoFaults();
}

test "an aspect ratio of two makes a tile half as tall as it is wide" {
    const gpa = std.testing.allocator;
    var boxes: [2]phantom.ColoredBox = undefined;
    var kids: [2]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .aspect_ratio = 2, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();

    var rects: [4]geom.PhysicalRect = undefined;
    _ = tileRects(h.canvas.list.primitives.items, &rects);
    try std.testing.expectEqual(@as(f32, 100), rects[0].width);
    try std.testing.expectEqual(@as(f32, 50), rects[0].height);
}

test "the spacing scales with the layout scale" {
    // Without the scale multiply the gaps close up on a HiDPI display.
    const gpa = std.testing.allocator;
    var boxes: [2]phantom.ColoredBox = undefined;
    var kids: [2]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .spacing = 10, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 210, .height = 200 };

    try h.pump();
    var rects: [4]geom.PhysicalRect = undefined;
    _ = tileRects(h.canvas.list.primitives.items, &rects);
    try std.testing.expectEqual(@as(f32, 110), rects[1].x); // 100 tile plus a 10 gap

    // At scale two the box is 420 physical wide and the gap is 20 physical, so
    // each tile is 200 and the second starts at 220.
    h.dpr = 2.0;
    try h.pump();
    _ = tileRects(h.canvas.list.primitives.items, &rects);
    try std.testing.expectEqual(@as(f32, 200), rects[0].width);
    try std.testing.expectEqual(@as(f32, 220), rects[1].x);
}

test "tiles below the viewport are painted and the scroll region cuts them" {
    // This follows ScrollView, which also paints its whole child and leaves the
    // cutting to the region a backend clips.
    const gpa = std.testing.allocator;
    var boxes: [6]phantom.ColoredBox = undefined;
    var kids: [6]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    // Three rows of 50 in a viewport 60 tall: row 2 is entirely below it.
    h.viewport = .{ .width = 100, .height = 60 };
    try h.pump();

    var rects: [8]geom.PhysicalRect = undefined;
    const n = tileRects(h.canvas.list.primitives.items, &rects);
    try std.testing.expectEqual(@as(usize, 6), n); // every tile reached the list
    try std.testing.expectEqual(@as(f32, 100), rects[5].y); // the last row is off screen

    // The region names the viewport the backend clips to.
    const sr = pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll;
    try std.testing.expectEqual(@as(f32, 60), sr.viewport.height);
    try std.testing.expectEqual(@as(f32, 150), sr.content.height);
    try std.testing.expect(sr.content.height > sr.viewport.height);
}

test "the terminal backend draws only the rows inside the viewport" {
    const gpa = std.testing.allocator;
    var boxes: [4]phantom.ColoredBox = undefined;
    var kids: [4]Widget = undefined;
    for (&boxes, 0..) |*b, i| {
        // Two colours, so a row that leaked past the clip is visible as a colour
        // and not only as a missing cell.
        b.* = .{ .color = if (i < 2) phantom.Color.rgb(1, 0, 0) else phantom.Color.rgb(0, 1, 0) };
        kids[i] = b.widget();
    }

    var grid = GridView{ .columns = 2, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();

    // 16 cells across at 8 wide is 128 physical, so each tile is 64 by 64. The
    // grid is two rows of 64, and a viewport 64 tall shows only the first.
    var r = try h.tuiRender(16, 4, 8, 16);
    defer r.deinit();

    try r.expectBg(0, 0, phantom.Color.rgb(1, 0, 0));
    // Column 15 holds the scrollbar.
    try r.expectBg(14, 3, phantom.Color.rgb(1, 0, 0));
    // The green row starts at y 64, which is past the grid, so no cell holds it.
    var row: u16 = 0;
    while (row < 4) : (row += 1) {
        try r.expectBg(0, row, phantom.Color.rgb(1, 0, 0));
    }
    try h.expectNoFaults();
}

test "the wheel scrolls a grid and clamps at both ends" {
    const gpa = std.testing.allocator;
    var boxes: [6]phantom.ColoredBox = undefined;
    var kids: [6]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 60 };
    try h.pump();

    const ro = h.root.renderObject().?;
    const handlers = ro.pointer orelse return error.NoPointerHandlers;
    _ = handlers.on_scroll.?(handlers.ctx, 0, 40);
    try h.pump();
    try std.testing.expectApproxEqAbs(@as(f32, 40), (pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll).offset.y, 0.001);

    // Content 150 in a viewport 60 leaves 90 of travel, and no more.
    _ = handlers.on_scroll.?(handlers.ctx, 0, 999_999);
    try h.pump();
    try std.testing.expectApproxEqAbs(@as(f32, 90), (pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll).offset.y, 0.001);

    _ = handlers.on_scroll.?(handlers.ctx, 0, -999_999);
    try h.pump();
    try std.testing.expectEqual(@as(f32, 0), (pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll).offset.y);
}

test "End jumps a grid to the bottom and Home returns it to the top" {
    const gpa = std.testing.allocator;
    var boxes: [6]phantom.ColoredBox = undefined;
    var kids: [6]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 60 };
    try h.pump();

    const handlers = h.root.renderObject().?.focus orelse return error.NoFocusHandlers;
    try std.testing.expect(handlers.on_key.?(handlers.ctx, .{ .keysym = .end }));
    try h.pump();
    try std.testing.expectApproxEqAbs(@as(f32, 90), (pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll).offset.y, 0.001);

    try std.testing.expect(handlers.on_key.?(handlers.ctx, .{ .keysym = .home }));
    try h.pump();
    try std.testing.expectEqual(@as(f32, 0), (pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll).offset.y);
}

test "a grid reconciles its tile count on update, growing then shrinking" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    const two = [_]Widget{ box.widget(), box.widget() };
    var grid = GridView{ .columns = 2, .children = &two };
    const el = try grid.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    const rg: *RenderGridView = @fieldParentPtr("base", el.render_object.?);
    try std.testing.expectEqual(@as(usize, 2), rg.children.items.len);

    const five = [_]Widget{ box.widget(), box.widget(), box.widget(), box.widget(), box.widget() };
    var grown = GridView{ .columns = 2, .children = &five };
    try grown.widget().update(el, &bctx);
    try std.testing.expectEqual(@as(usize, 5), el.children.items.len);
    try std.testing.expectEqual(@as(usize, 5), rg.children.items.len);

    const one = [_]Widget{box.widget()};
    var shrunk = GridView{ .columns = 2, .children = &one };
    try shrunk.widget().update(el, &bctx);
    try std.testing.expectEqual(@as(usize, 1), el.children.items.len);
    try std.testing.expectEqual(@as(usize, 1), rg.children.items.len);
    try std.testing.expect(sink.ok());
}

test "a grid layout that cannot allocate its offsets reports oom and paints no tile" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var box_a = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0) };
    var box_b = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 1, 0) };
    var sink_owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer sink_owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = BuildContext{ .arena = arena.allocator(), .owner = &sink_owner };
    const a_el = try box_a.widget().mount(&bctx, null);
    defer a_el.deinit(gpa);
    const b_el = try box_b.widget().mount(&bctx, null);
    defer b_el.deinit(gpa);

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var rg = RenderGridView{
        .base = .{ .layoutFn = RenderGridView.layoutFn, .paintFn = RenderGridView.paintFn },
        .gpa = failing.allocator(),
        .sink = &sink,
        .columns = 2,
        .spacing = 0,
        .aspect_ratio = 1,
        .handlers = .{ .ctx = undefined },
    };
    // The tile list is filled through the working allocator, so only the offset
    // allocations inside layoutFn meet the refusing one.
    defer {
        rg.children.deinit(gpa);
        rg.offsets.deinit(gpa);
    }
    try rg.children.append(gpa, a_el.renderObject().?);
    try rg.children.append(gpa, b_el.renderObject().?);

    _ = rg.base.layout(layout.BoxConstraints.tight(.{ .width = 100, .height = 100 }));
    try std.testing.expect(!sink.ok());
    try std.testing.expectEqual(phantom.FaultCode.oom, sink.first.?.code);
    try std.testing.expectEqual(@as(usize, 0), rg.offsets.items.len);

    var canvas = Canvas.init(gpa);
    defer canvas.deinit();
    try rg.base.paint(&canvas, geom.PhysicalOffset.zero);
    // The push and the pop, with no tile between them.
    try std.testing.expectEqual(@as(usize, 2), canvas.list.primitives.items.len);
}

test "rowsFor rounds a partly filled last row up" {
    try std.testing.expectEqual(@as(usize, 0), rowsFor(0, 3));
    try std.testing.expectEqual(@as(usize, 1), rowsFor(1, 3));
    try std.testing.expectEqual(@as(usize, 1), rowsFor(3, 3));
    try std.testing.expectEqual(@as(usize, 2), rowsFor(4, 3));
    try std.testing.expectEqual(@as(usize, 3), rowsFor(9, 3));
}

test "metricsFor divides the width between the columns and the gaps" {
    const m = metricsFor(210, 2, 10, 1);
    try std.testing.expectEqual(@as(f32, 100), m.item_width);
    try std.testing.expectEqual(@as(f32, 100), m.item_height);
    try std.testing.expectEqual(@as(f32, 110), m.step_x);

    // A width too small for the gaps gives a zero tile rather than a negative one.
    const squeezed = metricsFor(10, 4, 20, 1);
    try std.testing.expectEqual(@as(f32, 0), squeezed.item_width);

    // A ratio of zero or less is read as one instead of dividing by zero.
    const guarded = metricsFor(100, 1, 0, 0);
    try std.testing.expectEqual(@as(f32, 100), guarded.item_height);
    try std.testing.expect(std.math.isFinite(metricsFor(100, 1, 0, -3).item_height));
}

test "a GridView scrolls through the same controller a ScrollView uses" {
    const gpa = std.testing.allocator;
    var ctl = scroll_view.ScrollController{};
    var kids: [12]Widget = undefined;
    var boxes: [12]phantom.ColoredBox = undefined;
    for (&boxes, 0..) |*b, i| {
        b.* = .{ .color = phantom.Color.rgb(@floatFromInt(i % 2), 0, 1) };
        kids[i] = b.widget();
    }
    var g = GridView{ .columns = 2, .controller = &ctl, .children = &kids };

    var h = try testing.mount(gpa, g.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 100 };
    try h.pump();

    // Attached by mounting, so the application never reaches into the tree.
    try std.testing.expect(ctl.attached());
    const max = ctl.maxOffset().?;
    try std.testing.expect(max.y > 0);

    try std.testing.expect(ctl.scrollBy(0, 30));
    try std.testing.expectEqual(@as(f32, 30), ctl.offset().?.y);
    // Clamped to what the content allows, exactly as a wheel event is.
    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = max.y + 1000 }));
    try std.testing.expectEqual(max.y, ctl.offset().?.y);
}

test "unmounting a GridView detaches its controller, so the app cannot scroll freed storage" {
    const gpa = std.testing.allocator;
    var ctl = scroll_view.ScrollController{};
    var box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 1, 1) };
    const kids = [_]Widget{box.widget()};
    var g = GridView{ .columns = 1, .controller = &ctl, .children = &kids };

    var h = try testing.mount(gpa, g.widget());
    try h.pump();
    try std.testing.expect(ctl.attached());

    h.deinit();
    try std.testing.expect(!ctl.attached());
    // Every method reports the miss rather than writing through a dead pointer.
    try std.testing.expect(!ctl.scrollBy(0, 10));
    try std.testing.expect(ctl.offset() == null);
}

test "a named GridView takes the focus by that name" {
    const gpa = std.testing.allocator;
    var box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 1, 1) };
    const kids = [_]Widget{box.widget()};
    var g = GridView{ .columns = 1, .id = "launcher", .children = &kids };

    var h = try testing.mount(gpa, g.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();

    try std.testing.expect(h.focus.focusById("launcher"));
    try std.testing.expectEqualStrings("launcher", h.focus.focusedId().?);
}

test "GridView uses one Tab stop and arrows skip disabled cells without leaving the row or column" {
    const gpa = std.testing.allocator;
    var box = phantom.ColoredBox{ .color = .{} };
    var tiles: [8]phantom.Focus = undefined;
    var children: [tiles.len]Widget = undefined;
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    for (&tiles, &children, ids, 0..) |*tile, *child, id, index| {
        tile.* = .{ .id = id, .enabled = index != 1 and index != 5, .child = box.widget() };
        child.* = tile.widget();
    }
    var controller: scroll_view.ScrollController = .{};
    var grid = GridView{ .columns = 3, .cell_navigation = true, .controller = &controller, .children = &children };
    var bounded = phantom.SizedBox{ .height = 100, .child = grid.widget() };
    var spacer = phantom.SizedBox{ .height = 20, .child = box.widget() };
    var before = phantom.Focus{ .id = "before", .child = spacer.widget() };
    var after = phantom.Focus{ .id = "after", .child = spacer.widget() };
    var root = phantom.Column(.{ .children = &.{ before.widget(), bounded.widget(), after.widget() } });
    var h = try testing.mount(gpa, root.widget());
    defer h.deinit();
    h.viewport = .{ .width = 300, .height = 140 };
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("before"));
    const Key = struct { key: phantom.input.Keysym, target: []const u8 };
    const sequence = [_]Key{
        .{ .key = .tab, .target = "a" },
        .{ .key = .right, .target = "c" },
        .{ .key = .right, .target = "c" },
        .{ .key = .down, .target = "c" },
        .{ .key = .left, .target = "a" },
        .{ .key = .down, .target = "d" },
        .{ .key = .down, .target = "g" },
        .{ .key = .right, .target = "h" },
        .{ .key = .tab, .target = "after" },
    };
    for (sequence) |step| {
        try std.testing.expect(h.focus.dispatch(.{ .keysym = step.key }));
        try std.testing.expectEqualStrings(step.target, h.focus.focusedId().?);
        try h.pump();
    }
    try std.testing.expectEqual(@as(f32, 200), controller.offset().?.y);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab, .mods = .{ .shift = true } }));
    try std.testing.expectEqualStrings("h", h.focus.focusedId().?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab, .mods = .{ .shift = true } }));
    try std.testing.expectEqualStrings("before", h.focus.focusedId().?);
}

test "an overflowing grid draws a scrollbar after its tiles" {
    const gpa = std.testing.allocator;
    var boxes: [6]phantom.ColoredBox = undefined;
    var kids: [6]Widget = undefined;
    fillTiles(&boxes, &kids);

    var grid = GridView{ .columns = 2, .children = &kids };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    // Three rows of 50 in a viewport 60 tall.
    h.viewport = .{ .width = 100, .height = 60 };
    try h.pump();

    const prims = h.canvas.list.primitives.items;
    try std.testing.expect(prims[prims.len - 3] == .pop_scroll);
    const track = prims[prims.len - 2].rrect.rect;
    const thumb = prims[prims.len - 1].rrect.rect;
    try std.testing.expectEqual(geom.PhysicalRect{ .x = 94, .y = 0, .width = 6, .height = 60 }, track);
    try std.testing.expectEqual(@as(f32, 24), thumb.height);

    // A press low on the track pages the grid down by one viewport.
    h.tapAt(.{ .x = 97, .y = 55 });
    try h.pump();
    try std.testing.expectEqual(@as(f32, 60), (pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll).offset.y);
}

test "adaptive columns reflow the focused tile and use the new row stride for arrows" {
    const gpa = std.testing.allocator;
    const box = phantom.ColoredBox{ .color = .{} };
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i" };
    var tiles: [ids.len]phantom.Focus = undefined;
    var children: [ids.len]Widget = undefined;
    for (&tiles, &children, ids) |*tile, *child, id| {
        tile.* = .{ .id = id, .child = box.widget() };
        child.* = tile.widget();
    }
    var scroll: scroll_view.ScrollController = .{};
    const grid = GridView{
        .min_tile_width = 100,
        .spacing = 10,
        .cell_navigation = true,
        .controller = &scroll,
        .children = &children,
    };
    var h = try testing.mount(gpa, grid.widget());
    defer h.deinit();
    h.viewport = .{ .width = 340, .height = 130 };
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("e"));
    try h.pump();
    const focused_tile = h.focus.currentNode().?;
    try std.testing.expect(h.focus.boundsById("e").?.x > 100);

    h.viewport.width = 240;
    try h.pump();
    try std.testing.expectEqual(focused_tile, h.focus.currentNode().?);
    try std.testing.expectEqualStrings("e", h.focus.focusedId().?);
    const bounds = h.focus.boundsById("e").?;
    try std.testing.expectEqual(@as(f32, 0), bounds.x);
    try std.testing.expect(bounds.y >= 0 and bounds.y + bounds.height <= h.viewport.height);
    try std.testing.expect(scroll.offset().?.y >= 235);

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expectEqualStrings("g", h.focus.focusedId().?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .right }));
    try std.testing.expectEqualStrings("h", h.focus.focusedId().?);

    h.viewport.width = 85;
    try h.pump();
    try std.testing.expectEqual(@as(f32, 85), h.focus.boundsById("h").?.width);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expectEqualStrings("i", h.focus.focusedId().?);
}

test "an adaptive shrink-wrapped grid uses the available width and height at view scale" {
    const box = phantom.ColoredBox{ .color = .{} };
    const child = box.widget();
    const grid = GridView{
        .min_tile_width = 100,
        .spacing = 10,
        .shrink_wrap = true,
        .children = &.{ child, child, child, child },
    };
    var h = try testing.mount(std.testing.allocator, grid.widget());
    defer h.deinit();
    const render = h.root.renderObject().?;
    try std.testing.expectEqual(geom.PhysicalSize{ .width = 640, .height = 420 }, render.layout(.{
        .max_width = 640,
        .scale = 2,
    }));
    try std.testing.expectEqual(@as(f32, 250), render.layout(.{ .max_width = 640, .max_height = 250, .scale = 2 }).height);
    try std.testing.expectEqual(geom.PhysicalSize{ .width = 100, .height = 430 }, render.layout(.{}));
}
