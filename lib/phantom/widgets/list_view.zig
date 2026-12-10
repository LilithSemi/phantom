//! A scrolling list that builds only the rows near the viewport. The scrolling
//! comes from a `ScrollView`, so the wheel, the keys and a `ScrollController`
//! work on a `ListView` as they do on a `ScrollView`.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const Canvas = phantom.Canvas;
const Widget = phantom.Widget;
const Element = phantom.Element;
const RenderObject = phantom.RenderObject;
const BuildContext = phantom.BuildContext;
const scroll_view = @import("scroll_view.zig");
const ScrollView = scroll_view.ScrollView;
const ScrollController = scroll_view.ScrollController;
const testing = @import("../testing.zig");

pub const ListView = struct {
    pub const StickyHeaders = struct {
        /// Increasing row indices. The builder supplies the header at each index.
        /// Headers are noninteractive and can be mounted outside the row window.
        indices: []const usize,
        extent: f32,
    };

    count: usize,
    builder: *const fn (ctx: *anyopaque, b: *BuildContext, index: usize) Widget,
    ctx: *anyopaque = undefined,
    /// Every row this tall, in logical px. Null lets rows differ.
    item_extent: ?f32 = null,
    /// The height assumed for a row not laid out yet, in logical px.
    estimated_extent: f32 = 48,
    controller: ?*ScrollController = null,
    id: ?[]const u8 = null,
    /// Move focus vertically among mounted controls with Up and Down.
    arrow_focus: bool = false,
    /// Whether the viewport itself is a keyboard stop.
    keyboard_navigation: bool = true,
    /// Reveal this row when applying the configuration to a laid-out list.
    reveal_index: ?usize = null,
    sticky_headers: ?StickyHeaders = null,

    pub fn widget(self: *const ListView) Widget {
        return phantom.StatefulWidget(ListView, self);
    }

    /// Row indices, half open.
    const Range = struct { first: usize, last: usize };
    const Anchor = union(enum) {
        row: struct { index: usize, inset: f64, header_inset: f64 },
        end,
    };

    pub const State = struct {
        base: phantom.StateBase = .{},
        count: usize = 0,
        builder: *const fn (ctx: *anyopaque, b: *BuildContext, index: usize) Widget = undefined,
        ctx: *anyopaque = undefined,
        item_extent: ?f32 = null,
        estimated_extent: f32 = 48,
        controller: ?*ScrollController = null,
        arrow_focus: bool = false,
        keyboard_navigation: bool = true,
        reveal_index: ?usize = null,
        headers: std.ArrayList(usize) = .empty,
        header_extent: f32 = 0,
        /// A copy, because a rebuild from `markNeedsBuild` runs after the arena
        /// that held the config is reset.
        id: phantom.focus.OwnedId = .{},
        /// The scroll view uses this one when the caller gives none. The window
        /// reads the scroll offset through it.
        own_controller: ScrollController = .{},
        /// One logical height per row. NaN marks a row not laid out yet.
        heights: std.ArrayList(f32) = .empty,
        known_sum: f64 = 0,
        known_count: usize = 0,
        /// The built rows, half open.
        first: usize = 0,
        last: usize = 0,
        /// Physical px per logical px at the last layout.
        scale: f32 = 1,

        pub fn initState(s: *State, config: *const ListView) anyerror!void {
            try s.configure(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const ListView) anyerror!void {
            try s.configure(config);
        }

        pub fn dispose(s: *State) void {
            const gpa = s.base.gpa();
            s.heights.deinit(gpa);
            s.headers.deinit(gpa);
            s.id.deinit(gpa);
        }

        fn configure(s: *State, config: *const ListView) !void {
            try s.syncHeaders(config);
            s.count = config.count;
            s.builder = config.builder;
            s.ctx = config.ctx;
            // A size that is not a positive number cannot place a row. A bad
            // fixed extent falls back to rows of their own height, and a bad
            // estimate falls back to 1.
            s.item_extent = if (config.item_extent) |e| (if (usable(e)) e else null) else null;
            s.estimated_extent = if (usable(config.estimated_extent)) config.estimated_extent else 1;
            s.controller = config.controller;
            s.arrow_focus = config.arrow_focus;
            s.keyboard_navigation = config.keyboard_navigation;
            s.reveal_index = config.reveal_index;
            try s.id.set(s.base.gpa(), config.id);
        }

        fn syncHeaders(s: *State, config: *const ListView) !void {
            const headers = config.sticky_headers;
            const requested_extent = if (headers) |value| value.extent else 0;
            const source = if (usable(requested_extent)) headers.?.indices else &.{};
            var count: usize = 0;
            for (source, 0..) |index, i| {
                if (i > 0 and index <= source[i - 1]) return error.InvalidStickyHeaderOrder;
                if (index < config.count) count += 1;
            }
            const indices = source[0..count];
            const extent = if (count == 0) 0 else requested_extent;
            if (s.header_extent == extent and std.mem.eql(usize, s.headers.items, indices)) return;
            try s.headers.ensureTotalCapacity(s.base.gpa(), indices.len);
            s.headers.clearRetainingCapacity();
            s.headers.appendSliceAssumeCapacity(indices);
            s.header_extent = extent;
            s.clearMeasurements();
        }

        fn headerCountBefore(s: *const State, index: usize) usize {
            return std.sort.partitionPoint(usize, s.headers.items, index, struct {
                fn before(target: usize, candidate: usize) bool {
                    return candidate < target;
                }
            }.before);
        }

        fn isHeader(s: *const State, index: usize) bool {
            const position = s.headerCountBefore(index);
            return position < s.headers.items.len and s.headers.items[position] == index;
        }

        fn headerAt(s: *const State, offset: f32) ?usize {
            if (s.headers.items.len == 0) return null;
            const visible = s.rangeFor(offset, offset + 1) orelse return null;
            const count = s.headerCountBefore(visible.first + 1);
            return if (count == 0) null else count - 1;
        }

        fn usable(extent: f32) bool {
            return std.math.isFinite(extent) and extent > 0;
        }

        pub fn scrollController(s: *State) *ScrollController {
            return s.controller orelse &s.own_controller;
        }

        pub fn build(s: *State, b: *BuildContext) anyerror!Widget {
            if (s.item_extent == null) {
                try s.syncCount(s.base.gpa());
            } else if (s.heights.items.len != 0) {
                s.heights.clearAndFree(s.base.gpa());
                s.known_sum = 0;
                s.known_count = 0;
            }
            var offset: f32 = 0;
            var viewport: f32 = 0;
            if (s.scrollController().view) |v| {
                if (v.viewport.height > 0) {
                    // Compute the window against the new row count, even
                    // though ScrollView has yet to lay out its new content.
                    const content: geom.PhysicalSize = .{ .width = v.viewport.width, .height = s.totalExtent() * s.scale };
                    var next = v;
                    next.content = &content;
                    if (s.reveal_index) |index| {
                        if (index < s.count) _ = next.reveal(.{
                            .x = 0,
                            .y = s.startOf(index) * s.scale,
                            .width = v.viewport.width,
                            .height = s.extentOf(index) * s.scale,
                        });
                        s.reveal_index = null;
                    }
                    _ = next.set(v.offset.*);
                }
                offset = v.offset.y / s.scale;
                viewport = v.viewport.height / s.scale;
            }
            // Before the first layout the viewport is not known, so the size of
            // the window stands in for it.
            if (viewport <= 0) viewport = phantom.MediaQuery.of(b).size.height;
            const window = s.windowFor(offset - viewport, offset + 2 * viewport) orelse Range{ .first = 0, .last = 0 };

            const rows = try b.arena.alloc(Widget, window.last - window.first);
            for (rows, window.first..) |*row, index| row.* = s.builder(s.ctx, b, index);
            s.first = window.first;
            s.last = window.last;

            const header_count = s.headerCountBefore(window.first);
            const leading: ?ListWindow.Leading = if (header_count > 0) leading: {
                const index = s.headers.items[header_count - 1];
                break :leading .{ .index = index, .widget = s.builder(s.ctx, b, index) };
            } else null;
            const list_window = b.new(ListWindow{
                .state = s,
                .first = window.first,
                .rows = rows,
                .leading = leading,
            });
            return b.new(ScrollView{
                .controller = s.scrollController(),
                .id = s.id.text,
                .arrow_focus = s.arrow_focus,
                .keyboard_navigation = s.keyboard_navigation,
                .reveal_top_inset = if (s.headers.items.len != 0) s.header_extent else 0,
                .child = list_window.widget(),
            }).widget();
        }

        fn windowFor(s: *const State, lo: f32, hi: f32) ?Range {
            const range = s.rangeFor(lo, hi) orelse return null;
            // A single oversized row can fill the overscan region. Keep two
            // neighbors on each side so focus can take another step while the
            // frame after a reveal catches the window up.
            return .{ .first = range.first -| 2, .last = @min(s.count, range.last +| 2) };
        }

        /// Fit the height table to the row count. Rows past a lower count take
        /// their known heights with them.
        fn syncCount(s: *State, gpa: std.mem.Allocator) !void {
            const have = s.heights.items.len;
            if (s.count > have) {
                try s.heights.appendNTimes(gpa, std.math.nan(f32), s.count - have);
                return;
            }
            for (s.heights.items[s.count..]) |height| {
                if (std.math.isNan(height)) continue;
                s.known_sum -= height;
                s.known_count -= 1;
            }
            s.heights.shrinkRetainingCapacity(s.count);
        }

        fn record(s: *State, index: usize, height: f32) void {
            if (index >= s.heights.items.len) return;
            const old = s.heights.items[index];
            if (std.math.isNan(old)) {
                s.known_count += 1;
                s.known_sum += height;
            } else {
                s.known_sum += @as(f64, height) - old;
            }
            s.heights.items[index] = height;
        }

        fn extentOf(s: *const State, index: usize) f32 {
            return if (s.isHeader(index)) s.header_extent else s.rowExtent(index);
        }

        fn rowExtent(s: *const State, index: usize) f32 {
            if (s.item_extent) |e| return e;
            if (index >= s.heights.items.len) return s.estimated_extent;
            const height = s.heights.items[index];
            return if (std.math.isNan(height)) s.estimated_extent else height;
        }

        fn totalExtent(s: *const State) f32 {
            const count = s.count - s.headers.items.len;
            const headers = @as(f64, @floatFromInt(s.headers.items.len)) * s.header_extent;
            if (s.item_extent) |e| return @floatCast(headers + @as(f64, @floatFromInt(count)) * e);
            const unknown: f64 = @floatFromInt(count -| s.known_count);
            return @floatCast(headers + s.known_sum + unknown * s.estimated_extent);
        }

        fn clearMeasurements(s: *State) void {
            @memset(s.heights.items, std.math.nan(f32));
            s.known_sum = 0;
            s.known_count = 0;
        }

        fn startOf(s: *const State, index: usize) f32 {
            return @floatCast(s.logicalStartOf(index));
        }

        /// The top of a row before applying the display scale.
        fn logicalStartOf(s: *const State, index: usize) f64 {
            if (s.item_extent) |e| {
                const headers = s.headerCountBefore(index);
                return @as(f64, @floatFromInt(index - headers)) * e + @as(f64, @floatFromInt(headers)) * s.header_extent;
            }
            var y: f64 = 0;
            for (0..@min(index, s.count)) |i| y += s.extentOf(i);
            return y;
        }

        fn captureAnchor(s: *State, scale: f32) ?Anchor {
            const view = s.scrollController().view orelse return null;
            if (view.viewport.height <= 0 or view.offset.y <= 0) return null;
            if (view.offset.y == @max(0, view.content.height - view.viewport.height)) return .end;
            const offset = view.offset.y / scale;
            const header_inset = if (s.headerAt(offset) != null) @as(f64, view.revealInset()) / scale else 0;
            const y = @as(f64, offset) + header_inset;
            var top: f64 = 0;
            for (0..s.count) |index| {
                const bottom = top + s.extentOf(index);
                if (y < bottom) return .{ .row = .{ .index = index, .inset = y - top, .header_inset = header_inset } };
                top = bottom;
            }
            return null;
        }

        fn restoreAnchor(s: *State, anchor: Anchor) void {
            const view = s.scrollController().view orelse return;
            const y: f32 = switch (anchor) {
                // Let the parent clamp against its newly measured content and viewport.
                .end => std.math.floatMax(f32),
                .row => |row| y: {
                    const extent = @as(f64, s.extentOf(row.index));
                    const inset = if (row.inset < extent) row.inset else @max(0, extent - 1.0 / @as(f64, s.scale));
                    break :y @floatCast((s.logicalStartOf(row.index) + inset - row.header_inset) * s.scale);
                },
            };
            _ = view.setLayoutOffset(.{ .x = view.offset.x, .y = y });
        }

        /// The rows that cover part of `[lo, hi)`, or null when none do.
        fn rangeFor(s: *const State, lo: f32, hi: f32) ?Range {
            if (s.count == 0 or hi <= lo or hi <= 0) return null;
            var range: Range = undefined;
            if (s.item_extent != null and s.headers.items.len == 0) {
                const e = s.item_extent.?;
                range = .{ .first = s.rowAt(lo / e, .floor), .last = s.rowAt(hi / e, .ceil) };
            } else {
                var y: f64 = 0;
                var i: usize = 0;
                while (i < s.count and y + s.extentOf(i) <= lo) : (i += 1) y += s.extentOf(i);
                range.first = i;
                while (i < s.count and y < hi) : (i += 1) y += s.extentOf(i);
                range.last = i;
            }
            if (range.first >= range.last) return null;
            return range;
        }

        /// A row number from a position in rows, clamped to the list before the
        /// float becomes an integer.
        fn rowAt(s: *const State, rows: f32, comptime round: enum { floor, ceil }) usize {
            const count: f32 = @floatFromInt(s.count);
            const clamped = std.math.clamp(rows, 0, count);
            const whole = switch (round) {
                .floor => @floor(clamped),
                .ceil => @ceil(clamped),
            };
            if (whole >= count) return s.count;
            return @min(s.count, @as(usize, @intFromFloat(whole)));
        }

        /// Ask for a rebuild when the scroll offset nears the edge of the built
        /// rows. Half a viewport of margin asks for the next rows before a blank
        /// space can show.
        fn checkWindow(s: *State) void {
            const v = s.scrollController().view orelse return;
            const offset = v.offset.y / s.scale;
            const viewport = v.viewport.height / s.scale;
            const need = s.windowFor(offset - viewport / 2, offset + viewport * 1.5) orelse return;
            if (need.first < s.first or need.last > s.last) phantom.markNeedsBuild(s);
        }
    };
};

/// The rows a `ListView` built, placed at their y inside its scroll view.
const ListWindow = struct {
    state: *ListView.State,
    first: usize,
    rows: []const Widget,
    leading: ?Leading = null,

    const Leading = struct { index: usize, widget: Widget };

    const vtable = Widget.VTable{ .mount = mount, .update = update };

    fn widget(self: *const ListWindow) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const ListWindow = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const ro = try gpa.create(RenderListWindow);
        ro.* = .{
            .base = .{
                .layoutFn = RenderListWindow.layoutFn,
                .paintFn = RenderListWindow.paintFn,
                .destroyFn = RenderListWindow.destroyFn,
            },
            .state = self.state,
            .first = self.first,
            .element = undefined,
        };
        const el = gpa.create(Element) catch |e| {
            gpa.destroy(ro);
            return e;
        };
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(ListWindow),
            .render_object = &ro.base,
            .depth = phantom.widget.depthOf(parent),
        };
        ro.element = el;
        errdefer el.deinit(gpa);
        try reconcile(el, ro, self.first, self.rows, bctx);
        try self.reconcileLeading(el, ro, bctx);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const ListWindow = @ptrCast(@alignCast(ptr));
        const ro: *RenderListWindow = @fieldParentPtr("base", el.render_object.?);
        ro.state = self.state;
        try reconcile(el, ro, self.first, self.rows, bctx);
        try self.reconcileLeading(el, ro, bctx);
    }

    fn reconcileLeading(self: *const ListWindow, el: *Element, ro: *RenderListWindow, b: *BuildContext) !void {
        const index = if (self.leading) |leading| leading.index else null;
        if (index != ro.leading_index) el.child = try el.updateChild(el.child, null, b);
        el.child = try el.updateChild(el.child, if (self.leading) |leading| leading.widget else null, b);
        ro.leading_index = index;
    }

    /// Match the mounted rows to `rows`, which start at row `first`. A row that
    /// stays in the window keeps its element, so a stateful row keeps its state.
    fn reconcile(el: *Element, ro: *RenderListWindow, first: usize, rows: []const Widget, bctx: *BuildContext) !void {
        const gpa = bctx.owner.gpa;
        const kids = &el.children;
        const old_first = ro.first;
        const keep_first = @max(old_first, first);
        const keep_last = @min(old_first + kids.items.len, first + rows.len);
        ro.first = first;
        if (keep_first >= keep_last) {
            clear(kids, gpa);
        } else {
            while (old_first + kids.items.len > keep_last) kids.pop().?.deinit(gpa);
            const drop = keep_first - old_first;
            for (kids.items[0..drop]) |k| k.deinit(gpa);
            std.mem.copyForwards(*Element, kids.items, kids.items[drop..]);
            kids.shrinkRetainingCapacity(kids.items.len - drop);
        }
        // Every slot holds a live element at each step below, so a failure can
        // drop them all and leave an empty window that matches `ro.first`.
        // The state then has no rows, so the next paint asks for them again.
        errdefer {
            clear(kids, gpa);
            ro.state.first = 0;
            ro.state.last = 0;
        }

        const kept = kids.items.len;
        const head = if (kept == 0) rows.len else keep_first - first;
        for (kids.items, rows[head..][0..kept]) |*k, row| {
            if (row.canUpdate(k.*)) {
                try row.update(k.*, bctx);
            } else {
                const fresh = try row.mount(bctx, el);
                k.*.deinit(gpa);
                k.* = fresh;
            }
        }
        try kids.ensureUnusedCapacity(gpa, rows.len - kept);
        for (rows[0..head], 0..) |row, j| kids.insertAssumeCapacity(j, try row.mount(bctx, el));
        for (rows[head + kept ..]) |row| kids.appendAssumeCapacity(try row.mount(bctx, el));
    }

    fn clear(kids: *std.ArrayList(*Element), gpa: std.mem.Allocator) void {
        while (kids.pop()) |k| k.deinit(gpa);
    }
};

const RenderListWindow = struct {
    base: RenderObject,
    state: *ListView.State,
    /// The row the first child element holds.
    first: usize,
    /// The element that owns this object. Rows are read from its children, so
    /// a row that rebuilt into a new render object is never missed.
    element: *Element,
    /// The top of the first row in the content, in physical px.
    top: f32 = 0,
    measured_width: ?f32 = null,
    leading_index: ?usize = null,
    last_pinned: ?Pinned = null,

    const Pinned = struct { index: usize, y: f32 };

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderListWindow = @fieldParentPtr("base", base);
        const s = self.state;
        const previous_scale = s.scale;
        if (c.scale > 0) s.scale = c.scale;
        const width = c.max_width / s.scale;
        var changed = false;
        var anchor: ?ListView.Anchor = null;
        if (s.item_extent == null) {
            const width_changed = if (self.measured_width) |old| old != width else false;
            if (width_changed or previous_scale != s.scale) {
                anchor = s.captureAnchor(previous_scale);
                changed = true;
            }
            if (width_changed) s.clearMeasurements();
            self.measured_width = width;
        } else {
            self.measured_width = null;
        }
        const width_known = std.math.isFinite(c.max_width);
        var row_c = layout.BoxConstraints{
            .min_width = if (width_known) c.max_width else 0,
            .max_width = c.max_width,
            .min_height = 0,
            .max_height = std.math.inf(f32),
            .scale = c.scale,
        };
        if (s.item_extent) |e| {
            row_c.min_height = e * s.scale;
            row_c.max_height = e * s.scale;
        }
        var widest: f32 = 0;
        for (self.element.children.items, self.first..) |row, index| {
            const ro = row.renderObject() orelse continue;
            const header = s.isHeader(index);
            const size = ro.layout(if (header) self.headerConstraints(row_c) else row_c);
            widest = @max(widest, size.width);
            if (!header and s.item_extent == null) {
                const height = size.height / s.scale;
                if (!changed and height != s.extentOf(index)) {
                    anchor = s.captureAnchor(previous_scale);
                    changed = true;
                }
                s.record(index, height);
            }
        }
        if (self.element.child) |leading| if (leading.renderObject()) |render| {
            _ = render.layout(self.headerConstraints(row_c));
        };
        self.top = s.startOf(self.first) * s.scale;
        if (anchor) |position| s.restoreAnchor(position);
        return c.constrain(.{
            .width = if (width_known) c.max_width else widest,
            .height = s.totalExtent() * s.scale,
        });
    }

    fn headerConstraints(self: *const RenderListWindow, row: layout.BoxConstraints) layout.BoxConstraints {
        var constraints = row;
        constraints.min_height = self.state.header_extent * self.state.scale;
        constraints.max_height = constraints.min_height;
        return constraints;
    }

    fn pinnedHeader(self: *RenderListWindow) ?Pinned {
        const s = self.state;
        const view = s.scrollController().view orelse return null;
        const position = s.headerAt(view.offset.y / s.scale) orelse return null;
        const index = s.headers.items[position];
        const next_y = if (position + 1 < s.headers.items.len)
            s.startOf(s.headers.items[position + 1]) * s.scale
        else
            std.math.inf(f32);
        return .{ .index = index, .y = @min(view.offset.y, next_y - s.header_extent * s.scale) };
    }

    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderListWindow = @fieldParentPtr("base", base);
        const pinned = self.pinnedHeader();
        if (!std.meta.eql(pinned, self.last_pinned)) {
            // Browser scrolling moves the content directly. Pull the pinned
            // header back into position on the next animation frame.
            self.last_pinned = pinned;
            self.state.base.element.owner.repaint = true;
        }
        var active: ?*RenderObject = null;
        if (self.element.child) |leading| {
            const visible = pinned != null and pinned.?.index == self.leading_index;
            leading.inert = !visible;
            if (visible) active = leading.renderObject();
        }
        var y = self.top;
        for (self.element.children.items, self.first..) |row, index| {
            const ro = row.renderObject() orelse continue;
            if (pinned != null and pinned.?.index == index) {
                active = ro;
            } else {
                try ro.paint(cv, offset.add(.{ .x = 0, .y = y }));
            }
            y += ro.size.height;
        }
        if (active) |ro| try ro.paint(cv, offset.add(.{ .x = 0, .y = pinned.?.y }));
        // The parent scroll view has its final offset and viewport by now.
        self.state.checkWindow();
    }

    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderListWindow = @fieldParentPtr("base", base);
        gpa.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Counts the builder calls and makes rows that alternate between two heights.
const Rows = struct {
    calls: usize = 0,
    lowest: usize = std.math.maxInt(usize),
    highest: usize = 0,
    even: f32 = 20,
    odd: f32 = 20,
    first_height: ?f32 = null,

    fn reset(self: *Rows) void {
        self.calls = 0;
        self.lowest = std.math.maxInt(usize);
        self.highest = 0;
    }

    fn heightOf(self: *const Rows, index: usize) f32 {
        if (index == 0) if (self.first_height) |height| return height;
        return if (index % 2 == 0) self.even else self.odd;
    }

    fn build(ctx: *anyopaque, b: *BuildContext, index: usize) Widget {
        const self: *Rows = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.lowest = @min(self.lowest, index);
        self.highest = @max(self.highest, index);
        const box = b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) });
        return b.new(phantom.SizedBox{ .height = self.heightOf(index), .child = box.widget() }).widget();
    }
};

fn pushScrollOf(prims: []const phantom.Primitive) ?phantom.display_list.ScrollRegion {
    for (prims) |p| {
        switch (p) {
            .push_scroll => |sr| return sr,
            else => {},
        }
    }
    return null;
}

fn contentHeight(h: *testing.Harness) !f32 {
    const sr = pushScrollOf(h.canvas.list.primitives.items) orelse return error.NoPushScroll;
    return sr.content.height;
}

test "a ListView builds only the rows near the viewport" {
    const gpa = std.testing.allocator;
    var rows = Rows{};
    const list = ListView{ .count = 10_000, .builder = Rows.build, .ctx = &rows, .item_extent = 20 };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();

    // Ten rows show. One viewport of overscan on each side adds ten more each way.
    try std.testing.expect(rows.calls > 0);
    try std.testing.expect(rows.calls <= 40);
    try std.testing.expect(rows.highest < 40);
    try std.testing.expectEqual(@as(f32, 200_000), try contentHeight(&h));
    try h.expectNoFaults();
}

test "a jump far down builds the rows at the new offset and not the old ones" {
    const gpa = std.testing.allocator;
    var rows = Rows{};
    var ctl = ScrollController{};
    const list = ListView{ .count = 10_000, .builder = Rows.build, .ctx = &rows, .item_extent = 20, .controller = &ctl };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();

    rows.reset();
    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 50_000 }));
    // The first frame finds the window behind the offset, the second builds it.
    try h.pump();
    try h.pump();

    try std.testing.expect(rows.calls > 0);
    try std.testing.expect(rows.lowest <= 2500);
    try std.testing.expect(rows.highest >= 2510);
    // Row 0 is far above the overscan, so it was not built again.
    try std.testing.expect(rows.lowest >= 2480);
    try std.testing.expectEqual(@as(f32, 50_000), ctl.offset().?.y);
}

test "rows of different heights are recorded and the rest are estimated" {
    const gpa = std.testing.allocator;
    var rows = Rows{ .even = 20, .odd = 60 };
    const list = ListView{ .count = 1000, .builder = Rows.build, .ctx = &rows };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();
    try h.pump();

    const s = try h.stateOf(testing.find.byType(ListView), ListView.State);
    try std.testing.expect(s.last > s.first);
    try std.testing.expectEqual(@as(usize, 1000), s.heights.items.len);
    var known: f32 = 0;
    for (s.heights.items, 0..) |height, i| {
        if (i >= s.first and i < s.last) {
            try std.testing.expectEqual(rows.heightOf(i), height);
            known += height;
        } else {
            try std.testing.expect(std.math.isNan(height));
        }
    }
    const unknown: f32 = @floatFromInt(1000 - (s.last - s.first));
    try std.testing.expectEqual(known + unknown * 48, try contentHeight(&h));
}

test "growing and shrinking an overscan row leaves the first visible row in place" {
    const gpa = std.testing.allocator;
    var rows = Rows{ .even = 20, .odd = 40 };
    var ctl: ScrollController = .{};
    const list = ListView{ .count = 10_000, .builder = Rows.build, .ctx = &rows, .controller = &ctl };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 160 };
    try h.pump();
    try h.pump();
    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 125 }));
    try h.pump();
    try h.pump();

    const state = try h.stateOf(testing.find.byType(ListView), ListView.State);
    const window = h.root.child.?.child.?;
    try std.testing.expectEqual(@as(usize, 0), state.first);
    const anchor = window.children.items[4];
    const anchor_position = anchor.renderObject().?.origin.y - ctl.offset().?.y;
    var context: BuildContext = .{ .owner = h.owner, .arena = h.arena.allocator() };
    rows.first_height = 90;
    rows.reset();
    try list.widget().update(h.root, &context);
    try h.pump();
    try h.pump();
    try std.testing.expectEqual(@as(f32, 195), ctl.offset().?.y);
    try std.testing.expectEqual(anchor, window.children.items[4 - state.first]);
    try std.testing.expectEqual(anchor_position, anchor.renderObject().?.origin.y - ctl.offset().?.y);
    try std.testing.expect(rows.calls < 80);

    rows.first_height = null;
    try list.widget().update(h.root, &context);
    try h.pump();
    try h.pump();
    try std.testing.expectEqual(@as(f32, 125), ctl.offset().?.y);
    try std.testing.expectEqual(anchor_position, anchor.renderObject().?.origin.y - ctl.offset().?.y);
}

test "changing the width invalidates offscreen measurements without losing the anchor" {
    var rows = Rows{ .even = 20, .odd = 40 };
    var ctl: ScrollController = .{};
    const list = ListView{ .count = 10_000, .builder = Rows.build, .ctx = &rows, .controller = &ctl };
    var h = try testing.mount(std.testing.allocator, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 160 };
    try h.pump();
    try h.pump();
    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 5_000 }));
    for (0..4) |_| try h.pump();

    const state = try h.stateOf(testing.find.byType(ListView), ListView.State);
    try std.testing.expectEqual(@as(f32, 20), state.heights.items[0]);
    const anchor = (state.captureAnchor(1) orelse return error.NoAnchor).row;
    const window = h.root.child.?.child.?;
    const row = window.children.items[anchor.index - state.first];
    const previous_y = row.renderObject().?.origin.y - ctl.offset().?.y;

    h.viewport.width = 140;
    for (0..3) |_| try h.pump();
    try std.testing.expect(std.math.isNan(state.heights.items[0]));
    try std.testing.expectEqual(row, window.children.items[anchor.index - state.first]);
    try std.testing.expectEqual(previous_y, row.renderObject().?.origin.y - ctl.offset().?.y);
}

test "jumping to the end stays there when the last rows are measured" {
    var rows = Rows{ .even = 30, .odd = 70 };
    var ctl: ScrollController = .{};
    const list = ListView{ .count = 1_000, .builder = Rows.build, .ctx = &rows, .controller = &ctl, .estimated_extent = 20 };
    var h = try testing.mount(std.testing.allocator, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();
    try std.testing.expect(ctl.jumpTo(ctl.maxOffset().?));
    for (0..4) |_| try h.pump();

    const state = try h.stateOf(testing.find.byType(ListView), ListView.State);
    try std.testing.expectEqual(@as(usize, 1_000), state.last);
    try std.testing.expectEqual(ctl.maxOffset().?.y, ctl.offset().?.y);
    try std.testing.expect(state.last - state.first < 50);
}

test "the wheel and the End key scroll a ListView like a ScrollView" {
    const gpa = std.testing.allocator;
    var rows = Rows{};
    var ctl = ScrollController{};
    const list = ListView{ .count = 100, .builder = Rows.build, .ctx = &rows, .item_extent = 20, .controller = &ctl };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();

    try h.scrollAt(.{ .x = 10, .y = 10 }, 0, 30);
    try std.testing.expectEqual(@as(f32, 30), ctl.offset().?.y);

    const handlers = h.root.renderObject().?.focus orelse return error.NoFocusHandlers;
    try std.testing.expect(handlers.on_key.?(handlers.ctx, .{ .keysym = .end }));
    try h.pump();
    try h.pump();
    try std.testing.expectEqual(@as(f32, 1800), ctl.offset().?.y);
    try std.testing.expectEqual(@as(usize, 99), rows.highest);
}

test "an empty ListView builds nothing and has no content" {
    const gpa = std.testing.allocator;
    var rows = Rows{};
    const list = ListView{ .count = 0, .builder = Rows.build, .ctx = &rows };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();

    try std.testing.expectEqual(@as(usize, 0), rows.calls);
    try std.testing.expectEqual(@as(f32, 0), try contentHeight(&h));
    try h.expectNoFaults();
}

test "a row keeps its element when the window moves past it" {
    const gpa = std.testing.allocator;
    var rows = Rows{};
    var ctl = ScrollController{};
    const list = ListView{ .count = 100, .builder = Rows.build, .ctx = &rows, .item_extent = 20, .controller = &ctl };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();

    const s = try h.stateOf(testing.find.byType(ListView), ListView.State);
    const window = h.root.child.?.child orelse return error.NoWindow;
    const before_first = s.first;
    if (window.children.items.len <= 10) return error.WindowTooSmall;
    const row10 = window.children.items[10 - before_first];

    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 300 }));
    try h.pump();
    try h.pump();
    // The window now starts below row 0, so row 10 sits in an earlier slot.
    try std.testing.expect(s.first > before_first);
    try std.testing.expect(s.first <= 10);
    try std.testing.expectEqual(row10, window.children.items[10 - s.first]);
}

test "Tab and arrow focus cross recycled ListView rows even when every row exceeds the viewport" {
    const Fixture = struct {
        fn build(_: *anyopaque, b: *BuildContext, index: usize) Widget {
            const id = std.fmt.allocPrint(b.arena, "row-{d}", .{index}) catch unreachable;
            const box = b.new(phantom.ColoredBox{ .color = .{} });
            return b.new(phantom.Focus{ .id = id, .child = box.widget() }).widget();
        }

        fn expectRow(h: *testing.Harness, ctl: *ScrollController, index: usize) !void {
            var buffer: [32]u8 = undefined;
            const id = try std.fmt.bufPrint(&buffer, "row-{d}", .{index});
            var context: BuildContext = .{ .arena = h.arena.allocator(), .owner = h.owner };
            h.owner.flushDirty(&context);
            try h.collectFocus();
            try h.pump();
            try std.testing.expectEqualStrings(id, h.focus.focusedId() orelse return error.NoFocusedRow);
            try std.testing.expectEqual(@as(f32, @floatFromInt(index * 200)), ctl.offset().?.y);
        }
    };

    var ctl: ScrollController = .{};
    const list = ListView{ .count = 10_000, .builder = Fixture.build, .item_extent = 200, .controller = &ctl, .arrow_focus = true, .id = "list" };
    var h = try testing.mount(std.testing.allocator, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 60 };
    try h.pump();
    try h.pump();
    try h.collectFocus();

    try std.testing.expect(h.focus.focusById("list"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try Fixture.expectRow(&h, &ctl, 0);
    for (1..21) |index| {
        const key: phantom.input.Keysym = if (index % 2 == 0) .down else .tab;
        try std.testing.expect(h.focus.dispatch(.{ .keysym = key }));
        try Fixture.expectRow(&h, &ctl, index);
    }
    const state = try h.stateOf(testing.find.byType(ListView), ListView.State);
    try std.testing.expect(state.first > 0);
    try std.testing.expect(state.last - state.first <= 6);

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .up }));
    try Fixture.expectRow(&h, &ctl, 19);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab, .mods = .{ .shift = true } }));
    try Fixture.expectRow(&h, &ctl, 18);
    try h.expectNoFaults();
}

test "mounting, scrolling and unmounting a ListView frees everything" {
    const gpa = std.testing.allocator;
    var rows = Rows{ .even = 30, .odd = 70 };
    var ctl = ScrollController{};
    const list = ListView{ .count = 500, .builder = Rows.build, .ctx = &rows, .controller = &ctl, .id = "log" };
    var h = try testing.mount(gpa, list.widget());
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();
    var step: usize = 0;
    while (step < 20) : (step += 1) {
        try h.scrollAt(.{ .x = 10, .y = 10 }, 0, 400);
        try h.pump();
    }
    try std.testing.expect(ctl.offset().?.y > 0);
    try std.testing.expect(rows.highest > 100);

    h.deinit();
    try std.testing.expect(!ctl.attached());
}

/// Rows 20 tall that record their index when tapped.
const TapRows = struct {
    tapped: ?usize = null,

    const Tap = struct { rows: *TapRows, index: usize };

    fn onTap(ctx: *anyopaque) void {
        const tap: *Tap = @ptrCast(@alignCast(ctx));
        tap.rows.tapped = tap.index;
    }

    fn build(ctx: *anyopaque, b: *BuildContext, index: usize) Widget {
        const self: *TapRows = @ptrCast(@alignCast(ctx));
        const tap = b.new(Tap{ .rows = self, .index = index });
        const box = b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) });
        const sized = b.new(phantom.SizedBox{ .height = 20, .child = box.widget() });
        return b.new(phantom.GestureDetector{ .on_tap = onTap, .ctx = tap, .child = sized.widget() }).widget();
    }
};

test "a tap on a scrolled ListView lands on the row under the pointer" {
    const gpa = std.testing.allocator;
    var rows = TapRows{};
    var ctl = ScrollController{};
    const list = ListView{ .count = 1000, .builder = TapRows.build, .ctx = &rows, .item_extent = 20, .controller = &ctl };
    var h = try testing.mount(gpa, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 200 };
    try h.pump();
    try h.pump();

    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 2000 }));
    try h.pump();
    try h.pump();
    // Row 100 starts at content y 2000, so it is drawn at the top. y 50 is row 102.
    h.tapAt(.{ .x = 10, .y = 50 });
    try std.testing.expectEqual(@as(?usize, 102), rows.tapped);
}

test "a recycled section header pins, is pushed out, and leaves room for focused rows" {
    const Fixture = struct {
        fn build(_: *anyopaque, b: *BuildContext, index: usize) Widget {
            if (index % 100 == 0) return b.new(phantom.Text{
                .text = std.fmt.allocPrint(b.arena, "Section {d}", .{index / 100}) catch unreachable,
                .heading_level = .h3,
            }).widget();
            return b.new(phantom.Focus{
                .id = std.fmt.allocPrint(b.arena, "section-row-{d}", .{index}) catch unreachable,
                .child = b.new(phantom.ColoredBox{ .color = .{} }).widget(),
            }).widget();
        }

        fn headerY(h: *testing.Harness, text: []const u8) !f32 {
            const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
            defer h.gpa.free(nodes);
            var y: ?f32 = null;
            for (nodes) |node| {
                if (!std.mem.eql(u8, node.properties.name, text)) continue;
                try std.testing.expect(node.properties.role == .heading);
                try std.testing.expect(y == null);
                y = node.bounds.y;
            }
            return y orelse error.MissingHeader;
        }
    };

    var controller: ScrollController = .{};
    const list = ListView{
        .count = 240,
        .item_extent = 24,
        .sticky_headers = .{ .indices = &.{ 0, 100, 200 }, .extent = 20 },
        .builder = Fixture.build,
        .controller = &controller,
        .arrow_focus = true,
    };
    var h = try testing.mount(std.testing.allocator, list.widget());
    defer h.deinit();
    h.viewport = .{ .width = 240, .height = 110 };
    try h.pump();
    try h.pump();
    try std.testing.expectApproxEqAbs(@as(f32, 0), try Fixture.headerY(&h, "Section 0"), 0.01);

    try std.testing.expect(controller.jumpTo(.{ .x = 0, .y = 2_386 }));
    for (0..3) |_| try h.pump();
    const state = try h.stateOf(testing.find.byType(ListView), ListView.State);
    try std.testing.expect(state.first > 0);
    try std.testing.expect(state.last - state.first < 30);
    try std.testing.expectApproxEqAbs(@as(f32, -10), try Fixture.headerY(&h, "Section 0"), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 10), try Fixture.headerY(&h, "Section 1"), 0.01);

    try std.testing.expect(controller.jumpTo(.{ .x = 0, .y = 2_490 }));
    for (0..3) |_| try h.pump();
    try h.collectFocus();
    try std.testing.expectApproxEqAbs(@as(f32, 0), try Fixture.headerY(&h, "Section 1"), 0.01);
    try std.testing.expect(h.focus.focusById("section-row-101"));
    try h.pump();
    try std.testing.expectApproxEqAbs(@as(f32, 20), h.focus.boundsById("section-row-101").?.y, 0.01);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .up }));
    try h.pump();
    try std.testing.expectEqualStrings("section-row-99", h.focus.focusedId().?);
    try std.testing.expect(h.focus.boundsById("section-row-99").?.y >= 20);
}
