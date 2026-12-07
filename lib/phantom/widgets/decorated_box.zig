const std = @import("std");
const phantom = @import("../../phantom.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const Canvas = phantom.Canvas;
const Widget = phantom.Widget;
const Element = phantom.Element;
const RenderObject = phantom.RenderObject;
const BuildContext = phantom.BuildContext;
const dl = phantom.display_list;

const RenderDecoratedBox = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    child: ?*RenderObject = null,
    color: ?geom.Color,
    radius: f32, // logical
    border_color: ?geom.Color,
    hover_color: ?geom.Color = null,
    border_width: f32, // logical
    physical_radius: f32 = 0,
    physical_border: f32 = 0,
    /// A copy of the stops, because the widget can live in a build arena.
    gradient_stops: [2]dl.GradientStop = undefined,
    gradient_angle: ?f32 = null,
    corners: ?dl.CornerRadii = null,
    physical_corners: ?dl.CornerRadii = null,
    /// A copy of the shadow specs, because the theme can change between frames.
    shadows: [2]?phantom.theme.ShadowSpec = .{ null, null },
    ring: ?geom.Color = null,
    scale: f32 = 1,
    blur: f32 = 0, // logical

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderDecoratedBox = @fieldParentPtr("base", base);
        const size = if (self.child) |ch| ch.layout(c) else c.constrain(geom.PhysicalSize.zero);
        // A radius larger than half the short side draws nothing on some backends.
        const limit = @min(size.width, size.height) / 2;
        self.physical_radius = @min(self.radius * c.scale, limit);
        self.scale = c.scale;
        self.physical_border = self.border_width * c.scale;
        self.physical_corners = if (self.corners) |k| .{ .tl = @min(k.tl * c.scale, limit), .tr = @min(k.tr * c.scale, limit), .br = @min(k.br * c.scale, limit), .bl = @min(k.bl * c.scale, limit) } else null;
        return size;
    }
    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderDecoratedBox = @fieldParentPtr("base", base);
        const rect = geom.PhysicalRect.fromOriginSize(offset, base.size);
        if (self.shadows[0] != null or self.shadows[1] != null or self.ring != null) try cv.drawShadowPair(rect, self.physical_radius, self.shadows, self.ring, self.scale);
        if (self.blur > 0) try cv.drawBackdropBlur(.{
            .rect = rect,
            .radius = if (self.physical_corners) |k| @max(k.tl, k.tr, k.br, k.bl) else self.physical_radius,
            .sigma = self.blur * self.scale,
            .tint = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .corners = self.physical_corners,
        });
        const gradient: ?dl.Gradient = if (self.gradient_angle) |angle| .{ .angle = angle, .stops = &self.gradient_stops } else null;
        if (gradient != null or self.color != null) try cv.drawRRect(.{
            .rect = rect,
            .radius = self.physical_radius,
            .color = if (gradient) |g| g.colorAt(0.5) else self.color.?,
            .hover_color = self.hover_color,
            .gradient = gradient,
            .corners = self.physical_corners,
        });
        if (self.border_color) |bc| if (self.physical_border > 0) try cv.drawRRect(.{
            .rect = rect,
            .radius = self.physical_radius,
            .color = bc,
            .stroke_width = self.physical_border,
            .corners = self.physical_corners,
        });
        if (self.child) |ch| try ch.paint(cv, offset); // child on top of decoration
    }
    fn adopt(base: *RenderObject, child: ?*RenderObject) void {
        const self: *RenderDecoratedBox = @fieldParentPtr("base", base);
        self.child = child;
    }
    fn setGradient(self: *RenderDecoratedBox, gradient: ?dl.Gradient) void {
        const g = gradient orelse {
            self.gradient_angle = null;
            return;
        };
        if (g.stops.len < 2) {
            self.gradient_angle = null;
            return;
        }
        self.gradient_stops = .{ g.stops[0], g.stops[g.stops.len - 1] };
        self.gradient_angle = g.angle;
    }
    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderDecoratedBox = @fieldParentPtr("base", base);
        gpa.destroy(self);
    }
};

pub const DecoratedBox = struct {
    color: ?geom.Color = null,
    radius: f32 = 0,
    border_color: ?geom.Color = null,
    border_width: f32 = 0,
    /// Fills in place of `color`. The border stays solid.
    gradient: ?dl.Gradient = null,
    /// Logical radii for each corner in place of `radius`, for the fill and the border.
    corners: ?dl.CornerRadii = null,
    /// Fill while the pointer is over the box. Only the DOM backend shows it, and there it replaces a gradient.
    hover_color: ?geom.Color = null,
    /// Shadows drawn under the fill. `e0` draws none.
    elevation: phantom.theme.Elevation = .e0,
    /// Logical sigma of a blur behind the box. 0 draws none.
    blur: f32 = 0,
    child: Widget,

    const vtable = Widget.VTable{ .mount = mount, .update = update };
    pub fn widget(self: *const DecoratedBox) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn applyElevation(self: *const DecoratedBox, ro: *RenderDecoratedBox, anchor: ?*Element, bctx: *BuildContext) void {
        ro.shadows = .{ null, null };
        ro.ring = null;
        if (self.elevation == .e0) return;
        const data = phantom.inheritedOf(anchor, phantom.theme.ThemeData) orelse phantom.theme.defaultTheme(bctx.owner);
        ro.shadows = data.shadowsFor(self.elevation);
        if (data.elevation_outline) ro.ring = data.color(.outline);
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const DecoratedBox = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const ro = try gpa.create(RenderDecoratedBox);
        ro.* = .{
            .base = .{
                .layoutFn = RenderDecoratedBox.layoutFn,
                .paintFn = RenderDecoratedBox.paintFn,
                .destroyFn = RenderDecoratedBox.destroyFn,
                .adoptChildFn = RenderDecoratedBox.adopt,
            },
            .gpa = gpa,
            .color = self.color,
            .radius = self.radius,
            .border_color = self.border_color,
            .border_width = self.border_width,
            .corners = self.corners,
            .blur = self.blur,
        };
        ro.hover_color = self.hover_color;
        ro.setGradient(self.gradient);
        self.applyElevation(ro, parent, bctx);
        const el = gpa.create(Element) catch |e| {
            gpa.destroy(ro);
            return e;
        };
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(DecoratedBox),
            .render_object = &ro.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer el.deinit(gpa);
        el.child = try el.updateChild(null, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const DecoratedBox = @ptrCast(@alignCast(ptr));
        const ro: *RenderDecoratedBox = @fieldParentPtr("base", el.render_object.?);
        ro.color = self.color;
        ro.radius = self.radius;
        ro.border_color = self.border_color;
        ro.border_width = self.border_width;
        ro.corners = self.corners;
        ro.blur = self.blur;
        ro.hover_color = self.hover_color;
        ro.setGradient(self.gradient);
        self.applyElevation(ro, el.parent, bctx);
        el.child = try el.updateChild(el.child, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
    }
};

test "DecoratedBox with fill color: proxy sizes to child, first primitive is filled rrect, child primitive follows" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const scale = 2.0;
    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0), .radius = 0 };
    var db = DecoratedBox{
        .color = phantom.Color.rgb(0, 0, 1),
        .radius = 4,
        .child = box.widget(),
    };
    const el = try db.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    const constraints = layout.BoxConstraints.tightScaled(.{ .width = 80, .height = 40 }, scale);
    const size = el.render_object.?.layout(constraints);

    // proxy: DecoratedBox size == child size (ColoredBox fills)
    try std.testing.expectEqual(@as(f32, 80), size.width);
    try std.testing.expectEqual(@as(f32, 40), size.height);
    try std.testing.expectEqual(@as(f32, 80), el.child.?.render_object.?.size.width);

    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    const offset = phantom.PhysicalOffset{ .x = 0, .y = 0 };
    try el.render_object.?.paint(&canvas, offset);

    // first primitive is the decoration rrect (filled: stroke_width == 0)
    const prims = canvas.list.primitives.items;
    try std.testing.expect(prims.len >= 2);
    const deco_rr = prims[0].rrect;
    try std.testing.expectEqual(@as(f32, 0), deco_rr.color.r);
    try std.testing.expectEqual(@as(f32, 0), deco_rr.color.g);
    try std.testing.expectEqual(@as(f32, 1), deco_rr.color.b);
    try std.testing.expectEqual(@as(f32, 0), deco_rr.stroke_width); // filled
    try std.testing.expectEqual(@as(f32, 4 * scale), deco_rr.radius);
    try std.testing.expectEqual(@as(f32, 0), deco_rr.rect.x);
    try std.testing.expectEqual(@as(f32, 0), deco_rr.rect.y);

    // second primitive is the child's own rrect
    const child_rr = prims[1].rrect;
    try std.testing.expectEqual(@as(f32, 1), child_rr.color.r);
    try std.testing.expectEqual(@as(f32, 0), child_rr.color.g);
}

test "DecoratedBox with border only: single stroked rrect, no filled rrect" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const scale = 1.0;
    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 1, 0), .radius = 0 };
    const border_col = phantom.Color.rgb(0.5, 0, 0.5);
    var db = DecoratedBox{
        .border_color = border_col,
        .border_width = 1,
        .child = box.widget(),
    };
    const el = try db.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    _ = el.render_object.?.layout(layout.BoxConstraints.tightScaled(.{ .width = 60, .height = 30 }, scale));

    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try el.render_object.?.paint(&canvas, phantom.PhysicalOffset.zero);

    const prims = canvas.list.primitives.items;
    // exactly 2: the stroked border rrect + the child's filled rrect
    try std.testing.expect(prims.len == 2);
    const border_rr = prims[0].rrect;
    // stroke_width == 1 * scale (physical)
    try std.testing.expectEqual(@as(f32, 1 * scale), border_rr.stroke_width);
    // no fill (color is the border_color, not a fill)
    try std.testing.expectEqual(border_col.r, border_rr.color.r);
    // the second primitive is the child (green fill)
    const child_rr = prims[1].rrect;
    try std.testing.expectEqual(@as(f32, 1), child_rr.color.g);
    // no additional filled rrect (color was null so only one pre-child primitive)
    try std.testing.expectEqual(@as(usize, 2), prims.len);
}

test "DecoratedBox with a gradient and corners fills with both and gives the border the same corners" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const scale = 2.0;
    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 1, 0), .radius = 0 };
    const stops = [_]phantom.display_list.GradientStop{
        .{ .offset = 0, .color = phantom.Color.rgb(1, 0, 0) },
        .{ .offset = 1, .color = phantom.Color.rgb(0, 0, 1) },
    };
    var db = DecoratedBox{
        .gradient = .{ .angle = 90, .stops = &stops },
        .corners = .{ .tl = 0, .tr = 1, .br = 2, .bl = 3 },
        .border_color = phantom.Color.rgb(1, 1, 1),
        .border_width = 1,
        .child = box.widget(),
    };
    const el = try db.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    _ = el.render_object.?.layout(layout.BoxConstraints.tightScaled(.{ .width = 60, .height = 30 }, scale));

    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try el.render_object.?.paint(&canvas, phantom.PhysicalOffset.zero);

    const prims = canvas.list.primitives.items;
    try std.testing.expectEqual(@as(usize, 3), prims.len);
    const fill = prims[0].rrect;
    try std.testing.expectEqual(@as(f32, 0), fill.stroke_width);
    try std.testing.expectEqual(@as(f32, 90), fill.gradient.?.angle);
    try std.testing.expectEqual(@as(f32, 1), fill.gradient.?.stops[0].color.r);
    try std.testing.expectEqual(@as(f32, 1), fill.gradient.?.stops[1].color.b);
    const want: phantom.display_list.CornerRadii = .{ .tl = 0, .tr = 2, .br = 4, .bl = 6 };
    try std.testing.expectEqual(@as(?phantom.display_list.CornerRadii, want), fill.corners);
    const border = prims[1].rrect;
    try std.testing.expectEqual(@as(f32, 2), border.stroke_width);
    try std.testing.expectEqual(@as(?phantom.display_list.Gradient, null), border.gradient);
    try std.testing.expectEqual(@as(?phantom.display_list.CornerRadii, want), border.corners);
}

test "DecoratedBox draws its elevation shadows before the fill" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0), .radius = 0 };
    var db = DecoratedBox{ .color = phantom.Color.rgb(0, 0, 1), .radius = 4, .elevation = .e3, .child = box.widget() };
    const el = try db.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    _ = el.render_object.?.layout(layout.BoxConstraints.tightScaled(.{ .width = 80, .height = 40 }, 2));
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try el.render_object.?.paint(&canvas, phantom.PhysicalOffset.zero);

    const prims = canvas.list.primitives.items;
    try std.testing.expectEqual(@as(usize, 4), prims.len);
    try std.testing.expectEqual(@as(f32, 8), prims[0].shadow.radius);
    try std.testing.expectEqual(@as(f32, 8), prims[1].shadow.radius);
    try std.testing.expectEqual(phantom.Color.rgb(0, 0, 1), prims[2].rrect.color);
}

test "DecoratedBox with a blur draws it after the shadows and before the fill" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0), .radius = 0 };
    var db = DecoratedBox{ .color = phantom.Color.rgb(0, 0, 1), .radius = 4, .elevation = .e3, .blur = 12, .child = box.widget() };
    const el = try db.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    _ = el.render_object.?.layout(layout.BoxConstraints.tightScaled(.{ .width = 80, .height = 40 }, 2));
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try el.render_object.?.paint(&canvas, phantom.PhysicalOffset.zero);

    const prims = canvas.list.primitives.items;
    try std.testing.expectEqual(@as(usize, 5), prims.len);
    try std.testing.expect(prims[1] == .shadow);
    const blur = prims[2].backdrop_blur;
    try std.testing.expectEqual(@as(f32, 24), blur.sigma);
    try std.testing.expectEqual(@as(f32, 8), blur.radius);
    try std.testing.expectEqual(el.render_object.?.size.width, blur.rect.width);
    try std.testing.expectEqual(@as(f32, 0), blur.tint.a);
    try std.testing.expectEqual(phantom.Color.rgb(0, 0, 1), prims[3].rrect.color);
}

test "DecoratedBox limits a huge radius to half its short side" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };
    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0), .radius = 0 };
    var db = DecoratedBox{ .color = phantom.Color.rgb(0, 0, 1), .radius = 9999, .child = box.widget() };
    const el = try db.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    _ = el.render_object.?.layout(layout.BoxConstraints.tightScaled(.{ .width = 80, .height = 40 }, 2));
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try el.render_object.?.paint(&canvas, phantom.PhysicalOffset.zero);
    try std.testing.expectEqual(@as(f32, 20), canvas.list.primitives.items[0].rrect.radius);
}
