//! Slides newly mounted content into place without changing its layout size.
const phantom = @import("../../phantom.zig");

const RenderSlide = struct {
    base: phantom.RenderObject,
    owner: *phantom.BuildOwner,
    child: ?*phantom.RenderObject = null,
    offset: phantom.Animation(phantom.LogicalOffset),
    scale: f32 = 1,

    fn changed(ctx: *anyopaque) void {
        const self: *RenderSlide = @ptrCast(@alignCast(ctx));
        self.owner.repaint = true;
    }

    fn layout(base: *phantom.RenderObject, constraints: phantom.BoxConstraints) phantom.PhysicalSize {
        const self: *RenderSlide = @alignCast(@fieldParentPtr("base", base));
        self.scale = constraints.scale;
        return if (self.child) |child| child.layout(constraints) else constraints.constrain(.zero);
    }

    fn paint(base: *phantom.RenderObject, canvas: *phantom.Canvas, origin: phantom.PhysicalOffset) anyerror!void {
        const self: *RenderSlide = @alignCast(@fieldParentPtr("base", base));
        const value = self.offset.value;
        const translated = origin.add(.{ .x = value.x * self.scale, .y = value.y * self.scale });
        base.origin = translated;
        if (self.child) |child| try child.paint(canvas, translated);
    }

    fn adopt(base: *phantom.RenderObject, child: ?*phantom.RenderObject) void {
        const self: *RenderSlide = @alignCast(@fieldParentPtr("base", base));
        self.child = child;
    }

    fn destroy(base: *phantom.RenderObject, gpa: @import("std").mem.Allocator) void {
        const self: *RenderSlide = @alignCast(@fieldParentPtr("base", base));
        self.offset.deinit();
        gpa.destroy(self);
    }
};

pub const SlideIn = struct {
    /// Where the content starts, in logical pixels relative to its final position.
    from: phantom.LogicalOffset,
    duration: ?phantom.Ticker.Nanos = null,
    curve: phantom.Curve = .ease_out_cubic,
    child: phantom.Widget,

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const SlideIn) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn effectiveDuration(self: *const SlideIn, b: *phantom.BuildContext, parent: ?*phantom.Element) phantom.Ticker.Nanos {
        const theme = phantom.inheritedOf(parent, phantom.ThemeData) orelse phantom.theme.defaultTheme(b.owner);
        return theme.motion.duration(self.duration orelse theme.motion.panel_duration);
    }

    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const self: *const SlideIn = @ptrCast(@alignCast(ptr));
        const gpa = b.owner.gpa;
        const ro = try gpa.create(RenderSlide);
        ro.* = .{
            .base = .{ .layoutFn = RenderSlide.layout, .paintFn = RenderSlide.paint, .adoptChildFn = RenderSlide.adopt, .destroyFn = RenderSlide.destroy },
            .owner = b.owner,
            .offset = undefined,
        };
        const duration = self.effectiveDuration(b, parent);
        ro.offset.init(&b.owner.scheduler, if (duration > 0) self.from else .zero, ro, RenderSlide.changed);
        const el = gpa.create(phantom.Element) catch |err| {
            ro.base.destroy(gpa);
            return err;
        };
        el.* = .{ .owner = b.owner, .parent = parent, .vtable = &vtable, .type_name = @typeName(SlideIn), .render_object = &ro.base, .depth = phantom.widget.depthOf(parent) };
        errdefer el.deinit(gpa);
        el.child = try el.updateChild(null, self.child, b);
        ro.base.adoptChild(if (el.child) |child| child.renderObject() else null);
        ro.offset.animateTo(gpa, .zero, duration, self.curve) catch ro.offset.jumpTo(.zero);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const SlideIn = @ptrCast(@alignCast(ptr));
        const ro: *RenderSlide = @alignCast(@fieldParentPtr("base", el.render_object.?));
        if (self.effectiveDuration(b, el.parent) <= 0) ro.offset.jumpTo(.zero);
        el.child = try el.updateChild(el.child, self.child, b);
        ro.base.adoptChild(if (el.child) |child| child.renderObject() else null);
    }
};

test "SlideIn moves the painted bounds without postponing focus and honors reduced motion" {
    const std = @import("std");
    const text = phantom.Text{ .text = "Target" };
    const button = phantom.Button{ .id = "target", .child = text.widget() };
    const slide = SlideIn{ .from = .{ .x = -20, .y = 0 }, .duration = 100, .curve = .linear, .child = button.widget() };
    var h = try phantom.testing.mount(std.testing.allocator, slide.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("target"));
    try std.testing.expectEqual(@as(f32, -20), h.focus.currentNode().?.origin.x);
    h.owner.scheduler.tick(0);
    h.owner.scheduler.tick(50);
    try h.pump();
    try std.testing.expectEqual(@as(f32, -10), h.focus.currentNode().?.origin.x);
    h.owner.scheduler.tick(100);
    try h.pump();
    try std.testing.expectEqual(@as(f32, 0), h.focus.currentNode().?.origin.x);
    try std.testing.expectEqual(@as(usize, 0), h.owner.scheduler.entries.items.len);

    var theme = phantom.theme.defaultTheme(h.owner).*;
    theme.motion.reduce_motion = true;
    const themed = phantom.Theme{ .data = &theme, .child = slide.widget() };
    var reduced = try phantom.testing.mount(std.testing.allocator, themed.widget());
    defer reduced.deinit();
    try reduced.pump();
    try reduced.collectFocus();
    try std.testing.expect(reduced.focus.focusById("target"));
    try std.testing.expectEqual(@as(f32, 0), reduced.focus.currentNode().?.origin.x);
    try std.testing.expectEqual(@as(usize, 0), reduced.owner.scheduler.entries.items.len);
}
