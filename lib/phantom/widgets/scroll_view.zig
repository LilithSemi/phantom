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
const testing = @import("../testing.zig");

/// The scroll offset that `content` inside `viewport` allows. Shared with
/// `GridView`, so the two scrolling widgets can never disagree about where the
/// ends of a scroll are.
pub fn clampOffset(
    offset: geom.PhysicalOffset,
    content: geom.PhysicalSize,
    viewport: geom.PhysicalSize,
) geom.PhysicalOffset {
    const max_x = @max(@as(f32, 0), content.width - viewport.width);
    const max_y = @max(@as(f32, 0), content.height - viewport.height);
    return .{
        .x = std.math.clamp(offset.x, 0, max_x),
        .y = std.math.clamp(offset.y, 0, max_y),
    };
}

/// How far one key scrolls, or null when the key does not scroll. One arrow press
/// moves one line, and one page key moves most of a viewport. The overlap of one
/// line keeps a reader's place across a page jump, which is what every document
/// viewer does. Home and End pass the whole content, which the clamp turns into
/// exactly the top or the bottom.
pub fn keyScrollDelta(
    keysym: phantom.input.Keysym,
    viewport_height: f32,
    content_height: f32,
) ?f32 {
    const line: f32 = 16;
    const page = @max(viewport_height - line, line);
    return switch (keysym) {
        .down => line,
        .up => -line,
        .page_down => page,
        .page_up => -page,
        .home => -content_height,
        .end => content_height,
        else => null,
    };
}

/// The least offset that shows all of `rect`. Both are in content coordinates, so
/// the caller has already taken the viewport's own position out. A rect larger than
/// the viewport lines up with its start edge, because the start of an item is what a
/// reader needs first.
pub fn offsetToShow(
    offset: geom.PhysicalOffset,
    rect: geom.PhysicalRect,
    viewport: geom.PhysicalSize,
) geom.PhysicalOffset {
    return .{
        .x = axisOffsetToShow(offset.x, rect.x, rect.width, viewport.width),
        .y = axisOffsetToShow(offset.y, rect.y, rect.height, viewport.height),
    };
}

fn axisOffsetToShow(offset: f32, start: f32, extent: f32, viewport: f32) f32 {
    if (start < offset) return start;
    // Showing the end of a rect this long would push its start out of sight, and a
    // reader needs the start first.
    if (extent > viewport) return start;
    const end = start + extent;
    if (end > offset + viewport) return end - viewport;
    // Already in view, so the reader's place is kept.
    return offset;
}

/// The parts of a scrolling render object a `ScrollController` drives, without
/// naming which widget owns them.
///
/// `ScrollView` and `GridView` scroll identically: both clamp `offset + delta`
/// against the same content and viewport, through the same `clampOffset`.
/// Pointing the controller at the fields rather than at one render object type
/// is what lets one controller serve both, instead of `GridView` growing a
/// second copy of the same methods.
///
/// The pointers reach into the render object, so a handle is valid only while
/// that object is mounted. `detach` is what keeps that true.
pub const Scrollable = struct {
    node: *RenderObject,
    offset: *geom.PhysicalOffset,
    content: *const geom.PhysicalSize,
    viewport: *const geom.PhysicalSize,
    reveal_top: ?*const f32 = null,
    /// Goes up by one on each offset change made through `set`. Copied into
    /// `ScrollRegion.moved`.
    moved: *u32,
    /// Told to repaint when `set` moves the offset. Null in a test that has
    /// no owner.
    owner: ?*phantom.BuildOwner,

    /// Clamp `to` and make it the offset. Returns true when the offset changed.
    /// A backend that reports where the host scrolled to sets the offset
    /// directly instead, because that change is already on screen.
    pub fn set(self: Scrollable, to: geom.PhysicalOffset) bool {
        return self.setLayoutOffset(clampOffset(to, self.content.*, self.viewport.*));
    }

    /// Correct the offset while laying out new content. The scroll view clamps
    /// it once the new content size and viewport are both known.
    pub fn setLayoutOffset(self: Scrollable, next: geom.PhysicalOffset) bool {
        if (next.x == self.offset.x and next.y == self.offset.y) return false;
        self.offset.* = next;
        self.moved.* +%= 1;
        if (self.owner) |o| o.repaint = true;
        return true;
    }

    pub fn revealInset(self: Scrollable) f32 {
        const top = self.reveal_top orelse return 0;
        return @min(top.*, @max(0, self.viewport.height - 1));
    }

    pub fn reveal(self: Scrollable, rect: geom.PhysicalRect) bool {
        const top = self.revealInset();
        var origin = self.offset.*;
        var visible = self.viewport.*;
        origin.y += top;
        visible.height -= top;
        var next = offsetToShow(origin, rect, visible);
        next.y -= top;
        return self.set(next);
    }
};

/// Where a scrollbar thumb sits, in physical px along its track.
pub const Thumb = struct { start: f32, length: f32 };

/// The thumb on a track `track` long, or null when the content fits. Its length
/// is the visible share of the content, but at least two thicknesses so it stays
/// easy to grab.
pub fn thumbFor(viewport: f32, content: f32, offset: f32, track: f32, thickness: f32) ?Thumb {
    if (content <= viewport or track <= 0) return null;
    const length = std.math.clamp(viewport / content * track, @min(2 * thickness, track), track);
    const travel = content - viewport;
    return .{ .start = std.math.clamp(offset / travel, 0, 1) * (track - length), .length = length };
}

/// The offset that puts a thumb `length` long at `start` on its track.
fn offsetForThumb(start: f32, length: f32, track: f32, travel: f32) f32 {
    const room = track - length;
    if (room <= 0) return 0;
    return std.math.clamp(start / room, 0, 1) * travel;
}

/// The bars `ScrollView` and `GridView` draw over the edges of their viewport
/// when the content overflows, and the drag that moves a thumb.
pub const Scrollbars = struct {
    track_color: geom.Color = geom.Color.rgb(0.5, 0.5, 0.5),
    thumb_color: geom.Color = geom.Color.rgb(0.5, 0.5, 0.5),
    /// Physical px per logical px at the last layout.
    scale: f32 = 1,
    drag: ?Drag = null,

    const Axis = enum(u1) { vertical, horizontal };
    /// `grab` is the distance from the thumb start to the pointer.
    const Drag = struct { axis: Axis, grab: f32 };
    const empty: geom.PhysicalRect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

    pub fn setColors(self: *Scrollbars, b: *BuildContext, parent: ?*Element) void {
        const theme = phantom.inheritedOf(parent, phantom.ThemeData) orelse phantom.theme.defaultTheme(b.owner);
        self.track_color = theme.color(.scrollbar_track);
        self.thumb_color = theme.color(.scrollbar_thumb);
    }

    /// One bar on one axis: its track in the space of the view's origin, and
    /// its thumb along that track.
    const Bar = struct { track: geom.PhysicalRect, thumb: Thumb };

    fn cell(view: Scrollable) ?geom.PhysicalSize {
        const owner = view.owner orelse return null;
        return switch (owner.text_metrics) {
            .proportional => null,
            .mono => |m| .{ .width = m.advance, .height = m.line },
        };
    }

    fn native(view: Scrollable) bool {
        const owner = view.owner orelse return false;
        return owner.platform.native_scrollbars;
    }

    fn overflows(view: Scrollable, axis: Axis) bool {
        return switch (axis) {
            .vertical => view.content.height > view.viewport.height,
            .horizontal => view.content.width > view.viewport.width,
        };
    }

    fn along(p: geom.PhysicalOffset, axis: Axis) f32 {
        return switch (axis) {
            .vertical => p.y,
            .horizontal => p.x,
        };
    }

    fn barFor(self: *const Scrollbars, view: Scrollable, axis: Axis) ?Bar {
        if (native(view) or !overflows(view, axis)) return null;
        const o = view.node.origin;
        const s = view.node.size;
        const term = cell(view);
        // A terminal bar is one cell thick, and its thumb moves in whole cells.
        const thickness, const unit: f32 = switch (axis) {
            .vertical => if (term) |c| .{ c.width, c.height } else .{ 6 * self.scale, 0 },
            .horizontal => if (term) |c| .{ c.height, c.width } else .{ 6 * self.scale, 0 },
        };
        const other: Axis = if (axis == .vertical) .horizontal else .vertical;
        const corner = if (overflows(view, other)) thickness else 0;
        const track: geom.PhysicalRect = switch (axis) {
            .vertical => .{ .x = o.x + s.width - thickness, .y = o.y, .width = thickness, .height = s.height - corner },
            .horizontal => .{ .x = o.x, .y = o.y + s.height - thickness, .width = s.width - corner, .height = thickness },
        };
        const length = if (axis == .vertical) track.height else track.width;
        var thumb = switch (axis) {
            .vertical => thumbFor(view.viewport.height, view.content.height, view.offset.y, length, thickness),
            .horizontal => thumbFor(view.viewport.width, view.content.width, view.offset.x, length, thickness),
        } orelse return null;
        if (unit > 0) {
            thumb.length = std.math.clamp(@round(thumb.length / unit) * unit, @min(unit, length), length);
            thumb.start = std.math.clamp(@round(thumb.start / unit) * unit, 0, length - thumb.length);
        }
        return .{ .track = track, .thumb = thumb };
    }

    /// Draw the bars after the content, and record their tracks for hit testing.
    pub fn paint(self: *const Scrollbars, cv: *Canvas, view: Scrollable) !void {
        const radius: f32 = if (cell(view) == null) 3 * self.scale else 0;
        for ([_]Axis{ .vertical, .horizontal }) |axis| {
            const slot = &view.node.scroll_bars[@backingInt(axis)];
            slot.* = empty;
            const bar = self.barFor(view, axis) orelse continue;
            slot.* = bar.track;
            var thumb = bar.track;
            switch (axis) {
                .vertical => {
                    thumb.y += bar.thumb.start;
                    thumb.height = bar.thumb.length;
                },
                .horizontal => {
                    thumb.x += bar.thumb.start;
                    thumb.width = bar.thumb.length;
                },
            }
            try cv.fillRRect(bar.track, radius, self.track_color);
            try cv.fillRRect(thumb, radius, self.thumb_color);
        }
    }

    /// A press on a thumb starts a drag. A press on a track outside the thumb
    /// pages one viewport toward the press.
    pub fn down(self: *Scrollbars, view: Scrollable, p: geom.PhysicalOffset) void {
        self.drag = null;
        for ([_]Axis{ .vertical, .horizontal }) |axis| {
            const bar = self.barFor(view, axis) orelse continue;
            const t = bar.track;
            if (p.x < t.x or p.x >= t.x + t.width or p.y < t.y or p.y >= t.y + t.height) continue;
            const pos = along(p, axis) - along(.{ .x = t.x, .y = t.y }, axis);
            if (pos >= bar.thumb.start and pos < bar.thumb.start + bar.thumb.length) {
                self.drag = .{ .axis = axis, .grab = pos - bar.thumb.start };
                return;
            }
            const sign: f32 = if (pos < bar.thumb.start) -1 else 1;
            var to = view.offset.*;
            switch (axis) {
                .vertical => to.y += sign * view.viewport.height,
                .horizontal => to.x += sign * view.viewport.width,
            }
            _ = view.set(to);
            return;
        }
    }

    pub fn move(self: *Scrollbars, view: Scrollable, p: geom.PhysicalOffset) void {
        const drag = self.drag orelse return;
        const bar = self.barFor(view, drag.axis) orelse return;
        const t = bar.track;
        const start = along(p, drag.axis) - along(.{ .x = t.x, .y = t.y }, drag.axis) - drag.grab;
        var to = view.offset.*;
        switch (drag.axis) {
            .vertical => to.y = offsetForThumb(start, bar.thumb.length, t.height, view.content.height - view.viewport.height),
            .horizontal => to.x = offsetForThumb(start, bar.thumb.length, t.width, view.content.width - view.viewport.width),
        }
        _ = view.set(to);
    }

    pub fn up(self: *Scrollbars) void {
        self.drag = null;
    }
};

/// The handle an application holds to reach a mounted scrolling widget. The scroll
/// offset lives on the render object, which the widget tree owns and rebuilds, so a
/// controller is the only stable thing a caller can keep across frames. It does not
/// own the view: the view attaches itself while it is mounted and detaches before it
/// is freed, which is why every method reports whether it reached anything.
///
/// One controller drives one view. Giving the same controller to two mounted
/// scrolling widgets leaves it pointing at whichever mounted last.
pub const ScrollController = struct {
    view: ?Scrollable = null,

    /// True while a mounted `ScrollView` uses this controller.
    pub fn attached(self: *const ScrollController) bool {
        return self.view != null;
    }

    /// Where the content is scrolled to, or null while detached.
    pub fn offset(self: *const ScrollController) ?geom.PhysicalOffset {
        const v = self.view orelse return null;
        return v.offset.*;
    }

    /// The furthest the content can scroll, or null while detached. Zero on both
    /// axes until the first layout, because nothing is known about the content yet.
    pub fn maxOffset(self: *const ScrollController) ?geom.PhysicalOffset {
        const v = self.view orelse return null;
        return .{
            .x = @max(@as(f32, 0), v.content.width - v.viewport.width),
            .y = @max(@as(f32, 0), v.content.height - v.viewport.height),
        };
    }

    /// Scroll to an absolute offset, clamped to what the content allows. Returns
    /// false while detached.
    pub fn jumpTo(self: *ScrollController, to: geom.PhysicalOffset) bool {
        const v = self.view orelse return false;
        _ = v.set(to);
        return true;
    }

    /// Add to the offset, clamped the same way a wheel event is. Returns false while
    /// detached.
    pub fn scrollBy(self: *ScrollController, dx: f32, dy: f32) bool {
        const v = self.view orelse return false;
        _ = v.set(.{ .x = v.offset.x + dx, .y = v.offset.y + dy });
        return true;
    }

    /// Scroll the least amount that puts `rect` in view. The rect is in content
    /// coordinates, where the top left of the content is the origin. Returns false
    /// while detached.
    pub fn scrollIntoView(self: *ScrollController, rect: geom.PhysicalRect) bool {
        const v = self.view orelse return false;
        _ = v.reveal(rect);
        return true;
    }

    /// Scroll the least amount that puts one render object of the content in view.
    /// Returns false while detached, or when the view and the child have not both
    /// been painted yet: a render object learns where it sits from the paint pass,
    /// so there is nothing to aim at before the first frame.
    ///
    /// `child` must be inside this view. A render object from elsewhere in the tree
    /// gives a meaningless rectangle rather than an error, because the render tree
    /// holds no upward link to check it against.
    pub fn showChild(self: *ScrollController, child: *RenderObject) bool {
        const v = self.view orelse return false;
        // The child is painted at the view's own paint origin plus its position in
        // the content. The scroll offset is applied by the backend from the pushed
        // scroll region, not by the paint offset, so the difference of the two
        // origins is the content coordinate with no offset to undo.
        return self.scrollIntoView(.{
            .x = child.origin.x - v.node.origin.x,
            .y = child.origin.y - v.node.origin.y,
            .width = child.size.width,
            .height = child.size.height,
        });
    }
};

const RenderScrollView = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    child: ?*RenderObject = null,
    offset: geom.PhysicalOffset = .zero,
    content: geom.PhysicalSize = geom.PhysicalSize.zero,
    viewport: geom.PhysicalSize = geom.PhysicalSize.zero,
    handlers: pointer.PointerHandlers,
    focus_handlers: phantom.FocusHandlers = undefined,
    /// The copy of the config's id that `focus_handlers.id` points at.
    id: phantom.focus.OwnedId = .{},
    /// The controller this view is attached to, kept so `destroyFn` can detach.
    controller: ?*ScrollController = null,
    axis: ScrollView.Axis = .vertical,
    fill_viewport: bool = false,
    shrink_wrap: bool = false,
    reveal_top_inset: f32 = 0,
    reveal_top: f32 = 0,
    keyboard_navigation: bool = true,
    arrow_focus: bool = false,
    moved: u32 = 0,
    owner: ?*phantom.BuildOwner = null,
    bars: Scrollbars = .{},

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderScrollView = @fieldParentPtr("base", base);
        self.bars.scale = c.scale;
        self.reveal_top = self.reveal_top_inset * c.scale;
        var vp = c.biggest();
        if (self.child) |ch| {
            const child_constraints: layout.BoxConstraints = switch (self.axis) {
                .vertical => .{
                    .min_width = 0,
                    .max_width = vp.width,
                    .min_height = if (self.fill_viewport) vp.height else 0,
                    .max_height = std.math.inf(f32),
                    .scale = c.scale,
                },
                // The height comes from the content, clamped to the constraints.
                .horizontal => .{
                    .min_width = 0,
                    .max_width = std.math.inf(f32),
                    .min_height = 0,
                    .max_height = c.max_height,
                    .scale = c.scale,
                },
                .both => .{
                    .min_width = 0,
                    .max_width = std.math.inf(f32),
                    .min_height = 0,
                    .max_height = std.math.inf(f32),
                    .scale = c.scale,
                },
            };
            const child_size = ch.layout(child_constraints);
            self.content = child_size;
        } else {
            self.content = geom.PhysicalSize.zero;
        }
        if (self.axis == .horizontal) vp.height = std.math.clamp(self.content.height, c.min_height, c.max_height);
        if (self.axis == .vertical and self.shrink_wrap and !self.fill_viewport) {
            vp.height = std.math.clamp(self.content.height, c.min_height, c.max_height);
        }
        self.viewport = vp;
        self.offset = clampOffset(self.offset, self.content, vp);
        return vp;
    }

    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderScrollView = @fieldParentPtr("base", base);
        try cv.pushScroll(.{
            .viewport = geom.PhysicalRect.fromOriginSize(offset, base.size),
            .offset = self.offset,
            .content = self.content,
            .scrollbar = .{ .thumb = self.bars.thumb_color, .track = self.bars.track_color },
            .handlers = &self.handlers,
            .moved = self.moved,
            .host_scroll_anchor = self.reveal_top_inset == 0,
        });
        if (self.child) |ch| try ch.paint(cv, offset);
        try cv.popScroll();
        try self.bars.paint(cv, self.scrollable());
    }

    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderScrollView = @fieldParentPtr("base", base);
        self.detach();
        self.id.deinit(gpa);
        gpa.destroy(self);
    }

    /// Point the controller at this view. A controller that already drives another
    /// view is taken over, because the widget that named it here is the live one.
    fn attach(self: *RenderScrollView, controller: ?*ScrollController) void {
        if (self.controller == controller) return;
        self.detach();
        self.controller = controller;
        if (controller) |c| c.view = self.scrollable();
    }

    fn scrollable(self: *RenderScrollView) Scrollable {
        return .{
            .node = &self.base,
            .offset = &self.offset,
            .content = &self.content,
            .viewport = &self.viewport,
            .reveal_top = &self.reveal_top,
            .moved = &self.moved,
            .owner = self.owner,
        };
    }

    /// Clear the controller, but only while it still points here. A rebuild that
    /// moved the controller to another view must not have its new target erased by
    /// this view being freed afterwards.
    fn detach(self: *RenderScrollView) void {
        const c = self.controller orelse return;
        if (c.view) |v| {
            if (v.node == &self.base) c.view = null;
        }
        self.controller = null;
    }

    fn adopt(base: *RenderObject, child: ?*RenderObject) void {
        const self: *RenderScrollView = @fieldParentPtr("base", base);
        self.child = child;
    }

    fn scrollThunk(ctx: *anyopaque, dx: f32, dy: f32) bool {
        const self: *RenderScrollView = @ptrCast(@alignCast(ctx));
        return self.scrollable().set(.{ .x = self.offset.x + dx, .y = self.offset.y + dy });
    }

    fn scrollToThunk(ctx: *anyopaque, x: f32, y: f32) bool {
        const self: *RenderScrollView = @ptrCast(@alignCast(ctx));
        const before = self.offset;
        self.offset = clampOffset(.{ .x = x, .y = y }, self.content, self.viewport);
        return self.offset.x != before.x or self.offset.y != before.y;
    }

    fn downThunk(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const self: *RenderScrollView = @ptrCast(@alignCast(ctx));
        self.bars.down(self.scrollable(), ev.position);
    }

    fn moveThunk(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const self: *RenderScrollView = @ptrCast(@alignCast(ctx));
        self.bars.move(self.scrollable(), ev.position);
    }

    fn upThunk(ctx: *anyopaque, _: pointer.PointerEvent) void {
        const self: *RenderScrollView = @ptrCast(@alignCast(ctx));
        self.bars.up();
    }

    fn onKey(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
        const self: *RenderScrollView = @ptrCast(@alignCast(ctx));
        if (ev.action == .release) return false;
        const dy = keyScrollDelta(ev.keysym, self.base.size.height, self.content.height) orelse return false;
        // The wheel handler already adds the delta and clamps against the content and
        // the viewport. Call it rather than repeating the clamp, so one path cannot
        // drift from the other.
        _ = scrollThunk(self, 0, dy);
        return true;
    }

    fn installHandlers(self: *RenderScrollView) void {
        self.handlers = .{ .ctx = self, .on_scroll = scrollThunk, .on_scroll_to = scrollToThunk, .on_down = downThunk, .on_move = moveThunk, .on_up = upThunk };
        self.base.pointer = &self.handlers;
        self.base.scroll_offset = &self.offset;
        self.focus_handlers = .{
            .ctx = self,
            .sequential = self.keyboard_navigation,
            .on_key = if (self.keyboard_navigation) onKey else null,
            .reveal_child = revealChild,
            .arrow_navigation = if (!self.arrow_focus) null else switch (self.axis) {
                .vertical => .vertical,
                .horizontal => .horizontal,
                .both => .both,
            },
            .id = self.id.text,
            .node = &self.base,
        };
        self.base.focus = &self.focus_handlers;
    }

    fn revealChild(ctx: *anyopaque, rect: geom.PhysicalRect) bool {
        const self: *RenderScrollView = @ptrCast(@alignCast(ctx));
        return self.scrollable().reveal(rect);
    }
};

pub const ScrollView = struct {
    child: Widget,
    /// Let this viewport take focus and handle arrow keys. Focused children
    /// are revealed even when the containing UI handles its own navigation.
    keyboard_navigation: bool = true,
    /// Move focus among children with unmodified arrows along the scroll axis.
    /// Children can consume an arrow themselves before the view moves focus.
    arrow_focus: bool = false,
    axis: Axis = .vertical,
    /// Make vertical content at least as tall as the viewport, so short content
    /// can be aligned within the viewport while taller content still scrolls.
    fill_viewport: bool = false,
    /// Let a vertical viewport fit short content and scroll when constrained.
    shrink_wrap: bool = false,
    /// Logical pixels at the top covered by fixed content, such as a section header.
    reveal_top_inset: f32 = 0,
    /// The handle an application scrolls this view through. The view attaches itself
    /// to it on mount and detaches on unmount, so the caller only has to keep the
    /// controller alive for as long as the widget is mounted.
    controller: ?*ScrollController = null,
    /// The name `FocusManager.focusById` moves the keyboard focus here by. A view
    /// with no focusable children needs this to be reached by the arrow keys. The
    /// text is copied on mount, so a caller may build it in the frame arena.
    id: ?[]const u8 = null,

    pub const Axis = enum { vertical, horizontal, both };

    const vtable = Widget.VTable{ .mount = mount, .update = update };
    pub fn widget(self: *const ScrollView) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const ScrollView = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const ro = try gpa.create(RenderScrollView);
        ro.* = .{
            .base = .{
                .layoutFn = RenderScrollView.layoutFn,
                .paintFn = RenderScrollView.paintFn,
                .destroyFn = RenderScrollView.destroyFn,
                .adoptChildFn = RenderScrollView.adopt,
            },
            .gpa = gpa,
            .handlers = .{ .ctx = ro },
            .axis = self.axis,
            .fill_viewport = self.fill_viewport,
            .shrink_wrap = self.shrink_wrap,
            .reveal_top_inset = if (std.math.isFinite(self.reveal_top_inset)) @max(0, self.reveal_top_inset) else 0,
            .keyboard_navigation = self.keyboard_navigation,
            .arrow_focus = self.arrow_focus,
            .owner = bctx.owner,
        };
        ro.bars.setColors(bctx, parent);
        ro.id.set(gpa, self.id) catch |e| {
            gpa.destroy(ro);
            return e;
        };
        ro.installHandlers();
        ro.attach(self.controller);
        const el = gpa.create(Element) catch |e| {
            ro.detach();
            ro.id.deinit(gpa);
            gpa.destroy(ro);
            return e;
        };
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(ScrollView),
            .render_object = &ro.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer el.deinit(gpa);
        el.child = try el.updateChild(null, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const ScrollView = @ptrCast(@alignCast(ptr));
        const ro: *RenderScrollView = @fieldParentPtr("base", el.render_object.?);
        ro.axis = self.axis;
        ro.fill_viewport = self.fill_viewport;
        ro.shrink_wrap = self.shrink_wrap;
        ro.reveal_top_inset = if (std.math.isFinite(self.reveal_top_inset)) @max(0, self.reveal_top_inset) else 0;
        ro.keyboard_navigation = self.keyboard_navigation;
        ro.arrow_focus = self.arrow_focus;
        try ro.id.set(ro.gpa, self.id);
        ro.bars.setColors(bctx, el.parent);
        ro.installHandlers();
        ro.attach(self.controller);
        el.child = try el.updateChild(el.child, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
    }
};

test "ScrollView layout: viewport == tight constraints, content == child natural size, size == viewport" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    // Text with unbounded constraints reports its natural size (c.constrain clamps to
    // [0, inf] which is just the natural width/height). Font size 200 gives height > 100.
    var font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    var tall_text = phantom.Text{ .text = "Tall", .font = &font, .size = 200, .color = phantom.Color.rgb(1, 1, 1) };
    var sv = ScrollView{ .child = tall_text.widget() };
    const el = try sv.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    const c = layout.BoxConstraints.tight(.{ .width = 100, .height = 100 });
    const size = el.render_object.?.layout(c);

    const ro: *RenderScrollView = @fieldParentPtr("base", el.render_object.?);

    // Reported size == viewport (100x100)
    try std.testing.expectEqual(@as(f32, 100), size.width);
    try std.testing.expectEqual(@as(f32, 100), size.height);

    // viewport field stored on the RO
    try std.testing.expectEqual(@as(f32, 100), ro.viewport.width);
    try std.testing.expectEqual(@as(f32, 100), ro.viewport.height);

    // content is the child's natural height (Text at size 200 > 100px)
    try std.testing.expect(ro.content.height > 100);
}

test "a vertical ScrollView can fill its viewport for short aligned content" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 1, 1) };
    const short_content = phantom.SizedBox{ .width = 20, .height = 20, .child = box.widget() };
    var sv = ScrollView{ .fill_viewport = true, .child = short_content.widget() };
    const el = try sv.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    _ = el.render_object.?.layout(layout.BoxConstraints.tight(.{ .width = 100, .height = 100 }));
    const ro: *RenderScrollView = @fieldParentPtr("base", el.render_object.?);
    try std.testing.expectEqual(@as(f32, 100), ro.content.height);
}

test "a shrink-wrapped vertical ScrollView fits its content up to its height limit" {
    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 1, 1) };
    const content = phantom.SizedBox{ .width = 20, .height = 60, .child = box.widget() };
    const view = ScrollView{ .shrink_wrap = true, .child = content.widget() };
    var harness = try phantom.testing.mount(std.testing.allocator, view.widget());
    defer harness.deinit();
    const render = harness.root.renderObject().?;
    try std.testing.expectEqual(@as(f32, 60), render.layout(.{ .max_width = 100 }).height);
    try std.testing.expectEqual(@as(f32, 60), render.layout(.{ .max_width = 100, .max_height = 100 }).height);
    try std.testing.expectEqual(@as(f32, 40), render.layout(.{ .max_width = 100, .max_height = 40 }).height);
}

test "a horizontal ScrollView takes the height of its content, inside the constraints" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 1, 1) };
    const strip = phantom.SizedBox{ .width = 300, .height = 20, .child = box.widget() };
    var sv = ScrollView{ .axis = .horizontal, .child = strip.widget() };
    const el = try sv.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    const ro: *RenderScrollView = @fieldParentPtr("base", el.render_object.?);

    const loose = layout.BoxConstraints{ .max_width = 100, .max_height = 500 };
    try std.testing.expectEqual(geom.PhysicalSize{ .width = 100, .height = 20 }, el.render_object.?.layout(loose));
    try std.testing.expectEqual(@as(f32, 300), ro.content.width);

    const unbounded = layout.BoxConstraints{ .max_width = 100, .max_height = std.math.inf(f32) };
    try std.testing.expectEqual(@as(f32, 20), el.render_object.?.layout(unbounded).height);

    const tight = layout.BoxConstraints.tight(.{ .width = 100, .height = 50 });
    try std.testing.expectEqual(@as(f32, 50), el.render_object.?.layout(tight).height);
}

test "ScrollView paint: display list starts push_scroll (viewport==bounds, offset==zero) and ends pop_scroll" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    // ColoredBox fills the unbounded constraint (returns 0,0 but that is fine for
    // the paint structure test; we only check push_scroll + pop_scroll positions).
    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 1, 0) };
    var sv = ScrollView{ .child = box.widget() };
    const el = try sv.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    _ = el.render_object.?.layout(layout.BoxConstraints.tight(.{ .width = 100, .height = 100 }));

    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    const paint_offset = geom.PhysicalOffset{ .x = 5, .y = 10 };
    try el.render_object.?.paint(&canvas, paint_offset);

    const prims = canvas.list.primitives.items;
    // Must have at least push_scroll + child (rrect from ColoredBox) + pop_scroll = 3
    try std.testing.expect(prims.len >= 3);

    // First primitive: push_scroll
    const sr = prims[0].push_scroll;
    // viewport rect == ScrollView bounds (offset arg + base.size)
    try std.testing.expectEqual(@as(f32, 5), sr.viewport.x);
    try std.testing.expectEqual(@as(f32, 10), sr.viewport.y);
    try std.testing.expectEqual(@as(f32, 100), sr.viewport.width);
    try std.testing.expectEqual(@as(f32, 100), sr.viewport.height);
    // offset starts at zero
    try std.testing.expectEqual(@as(f32, 0), sr.offset.x);
    try std.testing.expectEqual(@as(f32, 0), sr.offset.y);
    // content == the child's natural size (stored on the RO)
    const ro: *RenderScrollView = @fieldParentPtr("base", el.render_object.?);
    try std.testing.expectEqual(ro.content.width, sr.content.width);
    try std.testing.expectEqual(ro.content.height, sr.content.height);

    // Last primitive: pop_scroll
    _ = prims[prims.len - 1].pop_scroll;
}

test "ScrollView on_scroll: dy=50 clamps; huge dy clamps to max; negative clamps to 0" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    var font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    // Text at size 200 has natural height > 100 viewport
    var tall_text = phantom.Text{ .text = "Tall", .font = &font, .size = 200, .color = phantom.Color.rgb(1, 1, 1) };
    var sv = ScrollView{ .child = tall_text.widget() };
    const el = try sv.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    _ = el.render_object.?.layout(layout.BoxConstraints.tight(.{ .width = 100, .height = 100 }));
    const ro: *RenderScrollView = @fieldParentPtr("base", el.render_object.?);

    // Content must be taller than viewport for these assertions to be meaningful
    try std.testing.expect(ro.content.height > 100);
    const max_y = ro.content.height - ro.viewport.height;

    // Fire on_scroll with dy=50 (within range) -> offset.y == 50
    const h = ro.base.pointer.?;
    _ = h.on_scroll.?(h.ctx, 0, 50);
    try std.testing.expectEqual(@as(f32, 50), ro.offset.y);

    // Huge dy -> clamps to content.height - viewport.height
    _ = h.on_scroll.?(h.ctx, 0, 999999);
    try std.testing.expectApproxEqAbs(max_y, ro.offset.y, 0.001);

    // Negative -> clamps to 0
    _ = h.on_scroll.?(h.ctx, 0, -999999);
    try std.testing.expectEqual(@as(f32, 0), ro.offset.y);
}

test "ScrollView pointer slot: base.pointer is non-null with on_scroll set" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0) };
    var sv = ScrollView{ .child = box.widget() };
    const el = try sv.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    const ro = el.render_object.?;
    _ = ro.layout(layout.BoxConstraints.tight(.{ .width = 100, .height = 100 }));

    try std.testing.expect(ro.pointer != null);
    try std.testing.expect(ro.pointer.?.on_scroll != null);
}

// `SizedBox.child` and `ScrollView.child` are both required, so the tall content
// is a SizedBox wrapping a ColoredBox leaf.
fn tallContent(leaf: *const phantom.ColoredBox) phantom.SizedBox {
    return .{ .width = 100, .height = 1000, .child = leaf.widget() };
}

fn scrollOffsetOf(ro: *RenderObject) f32 {
    const self: *RenderScrollView = @fieldParentPtr("base", ro);
    return self.offset.y;
}

test "the down arrow scrolls a focused scroll view" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    var sv = ScrollView{ .child = child.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    try h.pump();

    const ro = h.root.renderObject().?;
    const handlers = ro.focus orelse return error.NoFocusHandlers;
    const before = scrollOffsetOf(ro);
    try std.testing.expect(handlers.on_key.?(handlers.ctx, .{ .keysym = .down }));
    try std.testing.expect(scrollOffsetOf(ro) > before);
}

test "page down scrolls further than the down arrow" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    var sv = ScrollView{ .child = child.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    try h.pump();

    const ro = h.root.renderObject().?;
    const handlers = ro.focus orelse return error.NoFocusHandlers;
    _ = handlers.on_key.?(handlers.ctx, .{ .keysym = .down });
    const one_line = scrollOffsetOf(ro);
    _ = handlers.on_key.?(handlers.ctx, .{ .keysym = .page_down });
    const one_page = scrollOffsetOf(ro) - one_line;
    try std.testing.expect(one_page > one_line);
}

test "the scroll offset never goes above the top" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    var sv = ScrollView{ .child = child.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    try h.pump();

    const ro = h.root.renderObject().?;
    const handlers = ro.focus orelse return error.NoFocusHandlers;
    _ = handlers.on_key.?(handlers.ctx, .{ .keysym = .up });
    // `scrollThunk` clamps to zero, so scrolling up at the top is a no-op and
    // never produces a negative offset.
    try std.testing.expectEqual(@as(f32, 0), scrollOffsetOf(ro));
}

test "End jumps to the bottom and clamps there, Home returns to the top" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    var sv = ScrollView{ .child = child.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    try h.pump();

    const ro = h.root.renderObject().?;
    const handlers = ro.focus orelse return error.NoFocusHandlers;
    const self: *RenderScrollView = @fieldParentPtr("base", ro);

    // End passes a delta far larger than the content, so this proves scrollThunk's
    // clamp holds rather than assuming it: the offset lands exactly at the bottom,
    // never past it.
    try std.testing.expect(handlers.on_key.?(handlers.ctx, .{ .keysym = .end }));
    const max_y = self.content.height - self.viewport.height;
    try std.testing.expectApproxEqAbs(max_y, scrollOffsetOf(ro), 0.001);

    // Home passes an equally oversized delta upward; the same clamp must hold at
    // exactly zero in the other direction.
    try std.testing.expect(handlers.on_key.?(handlers.ctx, .{ .keysym = .home }));
    try std.testing.expectEqual(@as(f32, 0), scrollOffsetOf(ro));
}

test "offsetToShow leaves the offset alone when the rect is already in view" {
    const vp = geom.PhysicalSize{ .width = 100, .height = 100 };
    const got = offsetToShow(.{ .x = 0, .y = 500 }, .{ .x = 0, .y = 520, .width = 100, .height = 40 }, vp);
    try std.testing.expectEqual(@as(f32, 500), got.y);
}

test "offsetToShow moves down by the least amount that shows the end of the rect" {
    const vp = geom.PhysicalSize{ .width = 100, .height = 100 };
    // The rect runs 500..600 and the view shows 0..100, so the bottom edge decides.
    const got = offsetToShow(.zero, .{ .x = 0, .y = 500, .width = 100, .height = 100 }, vp);
    try std.testing.expectEqual(@as(f32, 500), got.y);
}

test "offsetToShow moves up to the start of a rect above the view" {
    const vp = geom.PhysicalSize{ .width = 100, .height = 100 };
    const got = offsetToShow(.{ .x = 0, .y = 500 }, .{ .x = 0, .y = 220, .width = 100, .height = 40 }, vp);
    try std.testing.expectEqual(@as(f32, 220), got.y);
}

test "offsetToShow lines a rect taller than the viewport up with its start" {
    const vp = geom.PhysicalSize{ .width = 100, .height = 100 };
    // Neither edge fits, so showing the end would hide the start. The start wins.
    const got = offsetToShow(.zero, .{ .x = 0, .y = 200, .width = 100, .height = 400 }, vp);
    try std.testing.expectEqual(@as(f32, 200), got.y);
}

test "offsetToShow scrolls each axis on its own" {
    const vp = geom.PhysicalSize{ .width = 100, .height = 100 };
    // The rect is right of the view and already inside it vertically.
    const got = offsetToShow(.{ .x = 0, .y = 50 }, .{ .x = 300, .y = 60, .width = 20, .height = 20 }, vp);
    try std.testing.expectEqual(@as(f32, 220), got.x);
    try std.testing.expectEqual(@as(f32, 50), got.y);
}

// ---------------------------------------------------------------------------
// Reaching a mounted view through a ScrollController
// ---------------------------------------------------------------------------

/// Ten stacked rows of 100 physical units each, so the content is 1000 tall inside
/// a 100 tall viewport and every row has a known content coordinate.
const RowList = struct {
    leaf: phantom.ColoredBox = .{ .color = geom.Color.rgb(0, 1, 0) },
    rows: [10]phantom.SizedBox = undefined,
    widgets: [10]phantom.Widget = undefined,

    fn column(self: *RowList) phantom.Flex {
        for (&self.rows, 0..) |*row, i| {
            row.* = .{ .width = 100, .height = 100, .child = self.leaf.widget() };
            self.widgets[i] = row.widget();
        }
        return phantom.Column(.{ .main = .start, .cross = .start, .children = &self.widgets });
    }
};

fn pushScrollOffset(prims: []const phantom.Primitive) ?geom.PhysicalOffset {
    for (prims) |p| {
        switch (p) {
            .push_scroll => |sr| return sr.offset,
            else => {},
        }
    }
    return null;
}

test "a ScrollController moves the offset of the view it is attached to, and the paint follows" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    try std.testing.expect(ctl.attached());
    try std.testing.expectEqual(@as(f32, 0), ctl.offset().?.y);

    try std.testing.expect(ctl.scrollBy(0, 250));
    try std.testing.expectEqual(@as(f32, 250), ctl.offset().?.y);
    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 40 }));
    try std.testing.expectEqual(@as(f32, 40), ctl.offset().?.y);

    // The offset is only worth anything if the next frame draws at it.
    try h.pump();
    try std.testing.expectEqual(@as(f32, 40), pushScrollOffset(h.canvas.list.primitives.items).?.y);
}

test "a ScrollController reports the last offset the content allows and clamps to it" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    // Ten rows of 100 in a viewport of 100 leaves 900 to scroll through.
    try std.testing.expectEqual(@as(f32, 900), ctl.maxOffset().?.y);
    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 99999 }));
    try std.testing.expectEqual(@as(f32, 900), ctl.offset().?.y);
    try std.testing.expect(ctl.scrollBy(0, -99999));
    try std.testing.expectEqual(@as(f32, 0), ctl.offset().?.y);
}

test "a ScrollController that no view uses reports nothing and refuses every move" {
    var ctl = ScrollController{};
    try std.testing.expect(!ctl.attached());
    try std.testing.expect(ctl.offset() == null);
    try std.testing.expect(ctl.maxOffset() == null);
    // An application that built its controller before the first build must be told
    // the call did nothing, rather than believing it scrolled.
    try std.testing.expect(!ctl.jumpTo(.{ .x = 0, .y = 10 }));
    try std.testing.expect(!ctl.scrollBy(0, 10));
    try std.testing.expect(!ctl.scrollIntoView(.{ .x = 0, .y = 0, .width = 10, .height = 10 }));
}

test "unmounting a ScrollView detaches its controller" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();
    try std.testing.expect(ctl.scrollBy(0, 100));

    h.deinit();
    // The render object is freed now, so a controller that still pointed at it
    // would write through a dangling pointer on the next scroll.
    try std.testing.expect(!ctl.attached());
    try std.testing.expect(!ctl.scrollBy(0, 100));
}

test "scrollIntoView brings a row below the viewport just inside the bottom edge" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    // Row 5 covers content y 500..600.
    try std.testing.expect(ctl.scrollIntoView(.{ .x = 0, .y = 500, .width = 100, .height = 100 }));
    try std.testing.expectEqual(@as(f32, 500), ctl.offset().?.y);
    // Asking again for a row that is now in view must not move anything.
    try std.testing.expect(ctl.scrollIntoView(.{ .x = 0, .y = 500, .width = 100, .height = 100 }));
    try std.testing.expectEqual(@as(f32, 500), ctl.offset().?.y);
    // Row 0 is above the view, so it comes back to the top.
    try std.testing.expect(ctl.scrollIntoView(.{ .x = 0, .y = 0, .width = 100, .height = 100 }));
    try std.testing.expectEqual(@as(f32, 0), ctl.offset().?.y);
}

test "focus reveals its target through both scroll views and leaves manual scrolling alone" {
    const gpa = std.testing.allocator;
    var outer_ctl: ScrollController = .{};
    var inner_ctl: ScrollController = .{};
    var blank = phantom.ColoredBox{ .color = .{} };
    var short = phantom.SizedBox{ .height = 20, .child = blank.widget() };
    var lead = phantom.SizedBox{ .height = 140, .child = blank.widget() };
    var inner_lead = phantom.SizedBox{ .height = 180, .child = blank.widget() };
    var tail = phantom.SizedBox{ .height = 100, .child = blank.widget() };
    var near = phantom.Focus{ .id = "near", .child = short.widget() };
    var far = phantom.Focus{ .id = "far", .child = short.widget() };
    var inner_content = phantom.Column(.{ .children = &.{ inner_lead.widget(), far.widget(), tail.widget() } });
    var inner = ScrollView{ .controller = &inner_ctl, .keyboard_navigation = false, .child = inner_content.widget() };
    var bounded = phantom.SizedBox{ .height = 80, .child = inner.widget() };
    var outer_content = phantom.Column(.{ .children = &.{ near.widget(), lead.widget(), bounded.widget(), tail.widget() } });
    var outer = ScrollView{ .controller = &outer_ctl, .child = outer_content.widget() };
    var harness = try phantom.testing.mount(gpa, outer.widget());
    defer harness.deinit();
    harness.viewport = .{ .width = 200, .height = 100 };
    try harness.collectFocus();
    try std.testing.expect(harness.focus.focusById("far"));
    // This target is focused before it has geometry from its first paint.
    try harness.pump();
    try std.testing.expectEqual(@as(f32, 120), inner_ctl.offset().?.y);
    try std.testing.expectEqual(@as(f32, 140), outer_ctl.offset().?.y);

    try std.testing.expect(outer_ctl.jumpTo(.zero));
    try harness.pump();
    try std.testing.expectEqual(@as(f32, 0), outer_ctl.offset().?.y);
    try std.testing.expectEqualStrings("far", harness.focus.focusedId().?);

    try std.testing.expect(harness.focus.focusById("near"));
    try std.testing.expect(harness.focus.dispatch(.{ .keysym = .tab }));
    try harness.pump();
    try std.testing.expectEqualStrings("far", harness.focus.focusedId().?);
    try std.testing.expectEqual(@as(f32, 140), outer_ctl.offset().?.y);
    try std.testing.expect(harness.focus.dispatch(.{ .keysym = .tab, .mods = .{ .shift = true } }));
    try harness.pump();
    try std.testing.expectEqualStrings("near", harness.focus.focusedId().?);
    try std.testing.expectEqual(@as(f32, 0), outer_ctl.offset().?.y);
}

test "showChild scrolls a child render object into view and lands on the same offset twice" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    const column_el = h.root.child orelse return error.NoColumnElement;
    const row7 = column_el.children.items[7].renderObject() orelse return error.NoRowRenderObject;

    try std.testing.expect(ctl.showChild(row7));
    // Row 7 covers content y 700..800, so its bottom edge decides the offset.
    try std.testing.expectEqual(@as(f32, 700), ctl.offset().?.y);

    // A second frame repaints at the new offset. The child's recorded origin must
    // still be a content coordinate, or the view would creep further on each call.
    try h.pump();
    try std.testing.expect(ctl.showChild(row7));
    try std.testing.expectEqual(@as(f32, 700), ctl.offset().?.y);
}

// ---------------------------------------------------------------------------
// Reaching a mounted view through the keyboard
// ---------------------------------------------------------------------------

test "a ScrollView with an id takes the focus by name and then scrolls on the arrow keys" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    var sv = ScrollView{ .id = "log", .child = child.widget() };
    // The manager is torn down after the tree, because unmounting the tree calls
    // back into it to forget each freed focus node.
    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    try h.pump();

    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);

    try std.testing.expect(mgr.focusById("log"));
    try std.testing.expect(mgr.dispatch(.{ .keysym = .down }));
    try std.testing.expect(scrollOffsetOf(h.root.renderObject().?) > 0);
}

test "a rebuilt ScrollView answers to its new id and no longer to the old one" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    var before = ScrollView{ .id = "old", .child = child.widget() };
    var h = try testing.mount(gpa, before.widget());
    defer h.deinit();
    try h.pump();
    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);
    try std.testing.expect(mgr.focusById("old"));

    var bctx = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    var after = ScrollView{ .id = "new", .child = child.widget() };
    try after.widget().update(h.root, &bctx);
    try mgr.collect(gpa, h.root);

    try std.testing.expect(mgr.focusById("new"));
    try std.testing.expect(!mgr.focusById("old"));
}

test "a rebuilt ScrollView moves its controller to the widget that names it" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    var ctl = ScrollController{};
    var before = ScrollView{ .child = child.widget() };
    var h = try testing.mount(gpa, before.widget());
    defer h.deinit();
    try h.pump();
    // A view built with no controller must not be reachable through one.
    try std.testing.expect(!ctl.attached());

    var bctx = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    var after = ScrollView{ .controller = &ctl, .child = child.widget() };
    try after.widget().update(h.root, &bctx);
    try h.pump();

    // A rebuild that adds a controller has to attach it, or an application that
    // wires one up after the first frame never reaches the view.
    try std.testing.expect(ctl.attached());
    try std.testing.expect(ctl.scrollBy(0, 40));
    try std.testing.expectEqual(@as(f32, 40), ctl.offset().?.y);
}

test "a key the focused child refuses scrolls the ScrollView that encloses it" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    var child = tallContent(&leaf);
    // The row takes the focus and handles no keys of its own, which is the shape of
    // a selectable list item.
    var row = phantom.Focus{ .id = "row", .child = child.widget() };
    var sv = ScrollView{ .child = row.widget() };
    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    try h.pump();

    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);

    try std.testing.expect(mgr.focusById("row"));
    try std.testing.expect(mgr.dispatch(.{ .keysym = .page_down }));
    try std.testing.expect(scrollOffsetOf(h.root.renderObject().?) > 0);
    // The key scrolled the view, and the row kept the focus.
    try std.testing.expectEqualStrings("row", mgr.focusedId().?);
}

test "ScrollView vertical axis: Column child lays out to natural stacked height, not 0" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    var font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    var t1 = phantom.Text{ .text = "Line 1", .font = &font, .size = 20, .color = phantom.Color.rgb(1, 1, 1) };
    var t2 = phantom.Text{ .text = "Line 2", .font = &font, .size = 20, .color = phantom.Color.rgb(1, 1, 1) };
    var t3 = phantom.Text{ .text = "Line 3", .font = &font, .size = 20, .color = phantom.Color.rgb(1, 1, 1) };
    var t4 = phantom.Text{ .text = "Line 4", .font = &font, .size = 20, .color = phantom.Color.rgb(1, 1, 1) };
    var t5 = phantom.Text{ .text = "Line 5", .font = &font, .size = 20, .color = phantom.Color.rgb(1, 1, 1) };
    const children = [_]phantom.Widget{
        t1.widget(), t2.widget(), t3.widget(), t4.widget(), t5.widget(),
    };
    var col = phantom.Column(.{ .children = &children });
    var sv = ScrollView{ .child = col.widget() };
    const el = try sv.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    const viewport_height: f32 = 30;
    _ = el.render_object.?.layout(layout.BoxConstraints.tight(.{ .width = 200, .height = viewport_height }));
    const ro: *RenderScrollView = @fieldParentPtr("base", el.render_object.?);

    // The Column stacks 5 text rows; total height must exceed the 30px viewport.
    try std.testing.expect(ro.content.height > viewport_height);
}

fn innerScrollView(el: *phantom.Element, root: *phantom.Element) ?*RenderScrollView {
    if (el != root) if (el.render_object) |ro| if (ro.pointer) |h| if (h.on_scroll != null) {
        return @fieldParentPtr("base", ro);
    };
    if (el.child) |c| if (innerScrollView(c, root)) |found| return found;
    for (el.children.items) |c| if (innerScrollView(c, root)) |found| return found;
    return null;
}

test "a wheel the inner view cannot use goes to the outer view" {
    const gpa = std.testing.allocator;
    const box = phantom.ColoredBox{ .color = geom.Color.rgb(1, 1, 1) };
    const strip = phantom.SizedBox{ .width = 300, .height = 20, .child = box.widget() };
    const inner = ScrollView{ .axis = .horizontal, .child = strip.widget() };
    const filler = phantom.SizedBox{ .width = 100, .height = 1000, .child = box.widget() };
    const col = phantom.Column(.{ .children = &.{ inner.widget(), filler.widget() } });
    const outer = ScrollView{ .child = col.widget() };
    var h = try testing.mount(gpa, outer.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();
    const outer_ro: *RenderScrollView = @fieldParentPtr("base", h.root.render_object.?);
    const inner_ro = innerScrollView(h.root, h.root) orelse return error.NoInnerScrollView;

    try h.scrollAt(.{ .x = 10, .y = 10 }, 30, 0);
    try std.testing.expectEqual(@as(f32, 30), inner_ro.offset.x);
    try std.testing.expectEqual(@as(f32, 0), outer_ro.offset.x);

    // The inner view only scrolls across, so the outer view takes this one.
    try h.scrollAt(.{ .x = 10, .y = 10 }, 0, 30);
    try std.testing.expectEqual(@as(f32, 30), outer_ro.offset.y);
    try std.testing.expectEqual(@as(f32, 0), inner_ro.offset.y);
}

// ---------------------------------------------------------------------------
// Hit testing inside scrolled content
// ---------------------------------------------------------------------------

/// Ten rows of 100 that each record their index when tapped.
const TapRows = struct {
    leaf: phantom.ColoredBox = .{ .color = geom.Color.rgb(0, 1, 0) },
    boxes: [10]phantom.SizedBox = undefined,
    taps: [10]Tap = undefined,
    detectors: [10]phantom.GestureDetector = undefined,
    widgets: [10]phantom.Widget = undefined,
    tapped: ?usize = null,

    const Tap = struct { rows: *TapRows, index: usize };

    fn onTap(ctx: *anyopaque) void {
        const tap: *Tap = @ptrCast(@alignCast(ctx));
        tap.rows.tapped = tap.index;
    }

    fn column(self: *TapRows) phantom.Flex {
        for (0..10) |i| {
            self.boxes[i] = .{ .width = 100, .height = 100, .child = self.leaf.widget() };
            self.taps[i] = .{ .rows = self, .index = i };
            self.detectors[i] = .{ .on_tap = onTap, .ctx = &self.taps[i], .child = self.boxes[i].widget() };
            self.widgets[i] = self.detectors[i].widget();
        }
        return phantom.Column(.{ .main = .start, .cross = .start, .children = &self.widgets });
    }
};

test "a tap after a scroll lands on the row drawn under the pointer" {
    const gpa = std.testing.allocator;
    var rows = TapRows{};
    var col = rows.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 300 }));
    try h.pump();
    h.tapAt(.{ .x = 50, .y = 50 });
    try std.testing.expectEqual(@as(?usize, 3), rows.tapped);
}

test "a tap below a scroll view does not reach a row scrolled into that area" {
    const gpa = std.testing.allocator;
    var rows = TapRows{};
    var col = rows.column();
    var sv = ScrollView{ .child = col.widget() };
    const frame = phantom.SizedBox{ .width = 100, .height = 100, .child = sv.widget() };
    const filler_box = phantom.ColoredBox{ .color = geom.Color.rgb(1, 0, 0) };
    const filler = phantom.SizedBox{ .width = 100, .height = 100, .child = filler_box.widget() };
    const page = phantom.Column(.{ .main = .start, .cross = .start, .children = &.{ frame.widget(), filler.widget() } });
    var h = try testing.mount(gpa, page.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 200 };
    try h.pump();

    // Row 1 is laid out at y 100 to 200, below the viewport, where the filler shows.
    h.tapAt(.{ .x = 50, .y = 150 });
    try std.testing.expectEqual(@as(?usize, null), rows.tapped);
    h.tapAt(.{ .x = 50, .y = 50 });
    try std.testing.expectEqual(@as(?usize, 0), rows.tapped);
}

test "a wheel over a scrolled outer view reaches the inner view drawn there" {
    const gpa = std.testing.allocator;
    const box = phantom.ColoredBox{ .color = geom.Color.rgb(1, 1, 1) };
    const filler = phantom.SizedBox{ .width = 100, .height = 200, .child = box.widget() };
    const strip = phantom.SizedBox{ .width = 300, .height = 50, .child = box.widget() };
    const inner = ScrollView{ .axis = .horizontal, .child = strip.widget() };
    const tail = phantom.SizedBox{ .width = 100, .height = 1000, .child = box.widget() };
    const col = phantom.Column(.{ .children = &.{ filler.widget(), inner.widget(), tail.widget() } });
    var ctl = ScrollController{};
    const outer = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, outer.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();
    const inner_ro = innerScrollView(h.root, h.root) orelse return error.NoInnerScrollView;

    // The inner view sits at content y 200 to 250, so a scroll of 200 draws it at the top.
    try std.testing.expect(ctl.jumpTo(.{ .x = 0, .y = 200 }));
    try h.pump();
    try h.scrollAt(.{ .x = 10, .y = 10 }, 30, 0);
    try std.testing.expectEqual(@as(f32, 30), inner_ro.offset.x);
}

// ---------------------------------------------------------------------------
// Scrollbars
// ---------------------------------------------------------------------------

test "the thumb shows the visible share of the content at the scroll position" {
    // A quarter of the content shows, so the thumb is a quarter of the track.
    const top = thumbFor(100, 400, 0, 100, 6).?;
    try std.testing.expectEqual(@as(f32, 0), top.start);
    try std.testing.expectEqual(@as(f32, 25), top.length);
    const middle = thumbFor(100, 400, 150, 100, 6).?;
    try std.testing.expectEqual(@as(f32, 37.5), middle.start);
    const end = thumbFor(100, 400, 300, 100, 6).?;
    try std.testing.expectEqual(@as(f32, 75), end.start);
}

test "a thumb for very long content keeps a length of two thicknesses" {
    const top = thumbFor(100, 100_000, 0, 100, 6).?;
    try std.testing.expectEqual(@as(f32, 12), top.length);
    const end = thumbFor(100, 100_000, 99_900, 100, 6).?;
    try std.testing.expectEqual(@as(f32, 88), end.start);
}

test "content that fits needs no thumb" {
    try std.testing.expect(thumbFor(100, 100, 0, 100, 6) == null);
    try std.testing.expect(thumbFor(100, 40, 0, 100, 6) == null);
}

/// The rects drawn after the last scroll region closes, which is where the bars go.
fn barRects(prims: []const phantom.Primitive, out: []geom.PhysicalRect) usize {
    var last_pop: usize = 0;
    for (prims, 0..) |p, i| {
        if (p == .pop_scroll) last_pop = i + 1;
    }
    var n: usize = 0;
    for (prims[last_pop..]) |p| {
        switch (p) {
            .rrect => |r| {
                if (n < out.len) out[n] = r.rect;
                n += 1;
            },
            else => {},
        }
    }
    return n;
}

test "an overflowing ScrollView draws a track and a thumb on its right edge" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var sv = ScrollView{ .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    var rects: [4]geom.PhysicalRect = undefined;
    try std.testing.expectEqual(@as(usize, 2), barRects(h.canvas.list.primitives.items, &rects));
    // The track runs the full height, 6 wide. The thumb is the 12 unit minimum.
    try std.testing.expectEqual(geom.PhysicalRect{ .x = 94, .y = 0, .width = 6, .height = 100 }, rects[0]);
    try std.testing.expectEqual(geom.PhysicalRect{ .x = 94, .y = 0, .width = 6, .height = 12 }, rects[1]);
    // The bar covers the content edge, so the content keeps its full width.
    const ro: *RenderScrollView = @fieldParentPtr("base", h.root.render_object.?);
    try std.testing.expectEqual(@as(f32, 100), ro.content.width);
}

test "a ScrollView whose content fits draws no bar" {
    const gpa = std.testing.allocator;
    const leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 1, 0) };
    const short = phantom.SizedBox{ .width = 100, .height = 50, .child = leaf.widget() };
    var sv = ScrollView{ .child = short.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    var rects: [4]geom.PhysicalRect = undefined;
    try std.testing.expectEqual(@as(usize, 0), barRects(h.canvas.list.primitives.items, &rects));
}

test "a backend with its own scrollbars gets no drawn bar" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var sv = ScrollView{ .child = col.widget() };
    var h = try testing.mountWithPlatform(gpa, sv.widget(), .{ .native_scrollbars = true });
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    var rects: [4]geom.PhysicalRect = undefined;
    try std.testing.expectEqual(@as(usize, 0), barRects(h.canvas.list.primitives.items, &rects));
    // With no bar drawn, the content edge takes taps again.
    try std.testing.expectEqual(@as(f32, 0), h.root.render_object.?.scroll_bars[0].width);
}

test "dragging the thumb from its top to the track bottom scrolls to the end" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();
    h.owner.dispatcher = &h.dispatcher;

    h.dispatcher.down(h.root, .{ .x = 97, .y = 0 });
    h.dispatcher.move(h.root, .{ .x = 97, .y = 50 });
    const halfway = ctl.offset().?.y;
    try std.testing.expect(halfway > 0 and halfway < 900);
    // The pointer leaves the bar and the view, and the drag still follows it.
    h.dispatcher.move(h.root, .{ .x = 40, .y = 300 });
    h.dispatcher.up(h.root, .{ .x = 40, .y = 300 });
    try std.testing.expectEqual(@as(f32, 900), ctl.offset().?.y);

    // After the release a move over the bar scrolls nothing.
    h.dispatcher.move(h.root, .{ .x = 97, .y = 0 });
    try std.testing.expectEqual(@as(f32, 900), ctl.offset().?.y);
}

test "a press on the track outside the thumb pages toward the press" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var ctl = ScrollController{};
    var sv = ScrollView{ .controller = &ctl, .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();
    h.viewport = .{ .width = 100, .height = 100 };
    try h.pump();

    h.tapAt(.{ .x = 97, .y = 80 });
    try std.testing.expectEqual(@as(f32, 100), ctl.offset().?.y);
    try h.pump();
    // The thumb now sits below y 0, so a press at the top pages back up.
    h.tapAt(.{ .x = 97, .y = 0 });
    try std.testing.expectEqual(@as(f32, 0), ctl.offset().?.y);
}

test "the terminal draws the bar as one column of cells" {
    const gpa = std.testing.allocator;
    var list = RowList{};
    var col = list.column();
    var sv = ScrollView{ .child = col.widget() };
    var h = try testing.mount(gpa, sv.widget());
    defer h.deinit();

    // Ten cells of 8 by 16 across, four rows down. The thumb is one cell.
    var r = try h.tuiRender(10, 4, 8, 16);
    defer r.deinit();
    const scheme = phantom.ColorScheme.tokyoNight();
    try r.expectBg(9, 0, scheme.fg_muted);
    try r.expectBg(8, 0, geom.Color.rgb(0, 1, 0));
    try r.expectBg(8, 2, geom.Color.rgb(0, 1, 0));
    // The track tints the rest of the column.
    const track = (r.grid.cellAt(9, 2) orelse return error.CellOutOfRange).bg;
    const Rgb = @TypeOf(track);
    try std.testing.expect(!track.eql(Rgb.fromColor(geom.Color.rgb(0, 1, 0))));
    try std.testing.expect(!track.eql(Rgb.fromColor(scheme.fg_muted)));
}
