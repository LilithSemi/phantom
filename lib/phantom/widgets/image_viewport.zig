const std = @import("std");
const phantom = @import("../../phantom.zig");

pub const View = struct {
    mode: union(enum) { fit, actual, custom: f32 } = .fit,
    /// The desired center in normalized source coordinates.
    center: phantom.PhysicalOffset = .{ .x = 0.5, .y = 0.5 },
    stage: phantom.PhysicalSize = .zero,
    scale: f32 = 1,
    /// The positive, finite intrinsic size of the source in pixels.
    source: phantom.PhysicalSize = .{ .width = 1, .height = 1 },
    drag: ?phantom.PhysicalOffset = null,

    fn fitScale(s: View) f32 {
        if (s.stage.width <= 0 or s.stage.height <= 0) return 1;
        return @min(s.stage.width / s.source.width, s.stage.height / s.source.height);
    }

    pub fn magnification(s: View) f32 {
        return switch (s.mode) {
            .fit => s.fitScale(),
            .actual => 1,
            .custom => |factor| factor,
        };
    }

    pub fn step(s: *View, closer: bool) void {
        const fit = s.fitScale();
        const factor = s.magnification() * (if (closer) @as(f32, 1.25) else 0.8);
        const next = std.math.clamp(factor, @min(fit, 1) / 2, @max(fit, 1) * 4);
        if ((closer and next > s.magnification()) or (!closer and next < s.magnification())) {
            s.mode = .{ .custom = next };
        }
    }

    fn axisOrigin(stage: f32, extent: f32, center: f32) f32 {
        if (extent <= stage) return (stage - extent) / 2;
        return std.math.clamp(stage / 2 - extent * center, stage - extent, 0);
    }

    fn imageRect(s: View) phantom.PhysicalRect {
        const factor = s.magnification();
        const width = s.source.width * factor;
        const height = s.source.height * factor;
        return .{
            .x = axisOrigin(s.stage.width, width, s.center.x),
            .y = axisOrigin(s.stage.height, height, s.center.y),
            .width = width,
            .height = height,
        };
    }

    fn panAxis(stage: f32, extent: f32, origin: f32, delta: f32, center: f32) f32 {
        if (delta == 0 or extent <= stage) return center;
        return (stage / 2 - std.math.clamp(origin + delta, stage - extent, 0)) / extent;
    }

    /// Moves the image by a display-space delta while keeping its edges visible.
    pub fn pan(s: *View, dx: f32, dy: f32) bool {
        const image = s.imageRect();
        if (image.width <= s.stage.width and image.height <= s.stage.height) return false;
        s.center = .{
            .x = panAxis(s.stage.width, image.width, image.x, dx, s.center.x),
            .y = panAxis(s.stage.height, image.height, image.y, dy, s.center.y),
        };
        return true;
    }
};

/// Lays out the image at its zoomed size and clips it to the available stage.
pub const ImageViewport = struct {
    view: *View,
    background: phantom.Color,
    child: phantom.Widget,
    on_scale_changed: *const fn (*anyopaque) void,
    ctx: *anyopaque,

    const Render = struct {
        base: phantom.RenderObject,
        element: *phantom.Element,
        view: *View,
        background: phantom.Color,
        on_scale_changed: *const fn (*anyopaque) void,
        ctx: *anyopaque,

        fn layout(base: *phantom.RenderObject, c: phantom.BoxConstraints) phantom.PhysicalSize {
            const r: *Render = @fieldParentPtr("base", base);
            const previous = r.view.magnification();
            r.view.stage = c.constrain(.{
                .width = if (std.math.isFinite(c.max_width)) c.max_width else r.view.source.width,
                .height = if (std.math.isFinite(c.max_height)) c.max_height else r.view.source.height,
            });
            r.view.scale = c.scale;
            if (previous != r.view.magnification()) r.on_scale_changed(r.ctx);
            const image = r.view.imageRect();
            if (r.element.child) |element| {
                if (element.renderObject()) |child| _ = child.layout(phantom.BoxConstraints.tightScaled(.{
                    .width = image.width,
                    .height = image.height,
                }, c.scale));
            }
            return r.view.stage;
        }

        fn paint(base: *phantom.RenderObject, canvas: *phantom.Canvas, origin: phantom.PhysicalOffset) anyerror!void {
            const r: *Render = @fieldParentPtr("base", base);
            const stage = phantom.PhysicalRect.fromOriginSize(origin, base.size);
            try canvas.fillRRect(stage, 0, r.background);
            const element = r.element.child orelse return;
            const child = element.renderObject() orelse return;
            if (stage.width <= 0 or stage.height <= 0) return;
            try canvas.pushClip(.{ .rect = stage, .radius = 0 });
            defer canvas.popClip() catch |err|
                r.element.owner.sink.report(.render_failed, @errorName(err));
            const image = r.view.imageRect();
            try child.paint(canvas, origin.add(.{ .x = image.x, .y = image.y }));
        }

        fn destroy(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
            const r: *Render = @fieldParentPtr("base", base);
            gpa.destroy(r);
        }
    };

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const ImageViewport) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const self: *const ImageViewport = @ptrCast(@alignCast(ptr));
        const gpa = b.owner.gpa;
        const element = try gpa.create(phantom.Element);
        const render = gpa.create(Render) catch |err| {
            gpa.destroy(element);
            return err;
        };
        render.* = .{
            .base = .{ .layoutFn = Render.layout, .paintFn = Render.paint, .destroyFn = Render.destroy },
            .element = element,
            .view = self.view,
            .background = self.background,
            .on_scale_changed = self.on_scale_changed,
            .ctx = self.ctx,
        };
        element.* = .{
            .owner = b.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(ImageViewport),
            .render_object = &render.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer element.deinit(gpa);
        try update(ptr, element, b);
        return element;
    }

    fn update(ptr: *const anyopaque, element: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const ImageViewport = @ptrCast(@alignCast(ptr));
        const render: *Render = @fieldParentPtr("base", element.render_object.?);
        render.view = self.view;
        render.background = self.background;
        render.on_scale_changed = self.on_scale_changed;
        render.ctx = self.ctx;
        element.child = try element.updateChild(element.child, self.child, b);
    }
};

test "pan stays within image edges and preserves the source center on resize" {
    var view: View = .{
        .mode = .actual,
        .stage = .{ .width = 400, .height = 300 },
        .source = .{ .width = 800, .height = 500 },
    };
    try std.testing.expect(view.pan(-100, 0));
    try std.testing.expectEqual(@as(f32, 0.625), view.center.x);
    view.stage.width = 500;
    try std.testing.expectEqual(@as(f32, -250), view.imageRect().x);
    try std.testing.expect(view.pan(-800, 0));
    try std.testing.expectEqual(@as(f32, -300), view.imageRect().x);
    view.mode = .{ .custom = 0.5 };
    try std.testing.expectEqual(@as(f32, 50), view.imageRect().x);
    try std.testing.expect(!view.pan(20, 0));
}
