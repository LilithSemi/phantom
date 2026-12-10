//! Places an overlay against a trigger after the background has been painted.
const std = @import("std");
const phantom = @import("../../phantom.zig");

const Render = struct {
    base: phantom.RenderObject,
    owner: *phantom.BuildOwner,
    id: phantom.focus.OwnedId = .{},
    child: ?*phantom.RenderObject = null,
    scale: f32 = 1,
    last_anchor: ?phantom.PhysicalRect = null,

    fn layout(base: *phantom.RenderObject, constraints: phantom.BoxConstraints) phantom.PhysicalSize {
        const self: *Render = @fieldParentPtr("base", base);
        self.scale = constraints.scale;
        const size = constraints.biggest();
        if (self.child) |child| {
            const margin = margins(size, self.scale);
            _ = child.layout(.{
                .max_width = size.width - 2 * margin.x,
                .max_height = size.height - 2 * margin.y,
                .scale = self.scale,
            });
        }
        return size;
    }

    fn paint(base: *phantom.RenderObject, canvas: *phantom.Canvas, origin: phantom.PhysicalOffset) anyerror!void {
        const self: *Render = @fieldParentPtr("base", base);
        const child = self.child orelse return;
        const anchor = if (self.owner.focus) |focus| focus.boundsById(self.id.text.?) else null;
        // Browser scrolling moves its own content without patching the DOM.
        // The panel is outside that scroll region and needs a frame of its own.
        if (!std.meta.eql(anchor, self.last_anchor)) {
            self.last_anchor = anchor;
            self.owner.repaint = true;
        }
        const viewport = phantom.PhysicalRect.fromOriginSize(origin, base.size);
        try child.paint(canvas, position(viewport, anchor, child.size, self.scale));
    }

    fn destroy(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
        const self: *Render = @fieldParentPtr("base", base);
        self.id.deinit(gpa);
        gpa.destroy(self);
    }
};

pub fn margins(size: phantom.PhysicalSize, scale: f32) phantom.PhysicalOffset {
    return .{ .x = @min(8 * scale, size.width / 2), .y = @min(8 * scale, size.height / 2) };
}

pub fn position(viewport: phantom.PhysicalRect, anchor: ?phantom.PhysicalRect, size: phantom.PhysicalSize, scale: f32) phantom.PhysicalOffset {
    const margin = margins(.{ .width = viewport.width, .height = viewport.height }, scale);
    const left = viewport.x + margin.x;
    const top = viewport.y + margin.y;
    const right = viewport.x + viewport.width - margin.x;
    const bottom = viewport.y + viewport.height - margin.y;
    const trigger = anchor orelse return .{
        .x = viewport.center().x - size.width / 2,
        .y = viewport.center().y - size.height / 2,
    };
    const gap = 8 * scale;
    const below = trigger.y + trigger.height + gap;
    const above = trigger.y - gap;
    const space_below = bottom - below;
    const space_above = above - top;
    const y = if (space_below >= size.height or space_below >= space_above) below else above - size.height;
    return .{
        .x = std.math.clamp(trigger.x, left, @max(left, right - size.width)),
        .y = std.math.clamp(y, top, @max(top, bottom - size.height)),
    };
}

pub const AnchoredPanel = struct {
    id: []const u8,
    child: phantom.Widget,

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const AnchoredPanel) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const gpa = b.owner.gpa;
        const render = try gpa.create(Render);
        render.* = .{
            .base = .{ .layoutFn = Render.layout, .paintFn = Render.paint, .destroyFn = Render.destroy },
            .owner = b.owner,
        };
        const el = gpa.create(phantom.Element) catch |err| {
            gpa.destroy(render);
            return err;
        };
        el.* = .{
            .owner = b.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(AnchoredPanel),
            .render_object = &render.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer el.deinit(gpa);
        try update(ptr, el, b);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const AnchoredPanel = @ptrCast(@alignCast(ptr));
        const render: *Render = @fieldParentPtr("base", el.render_object.?);
        try render.id.set(b.owner.gpa, self.id);
        el.child = try el.updateChild(el.child, self.child, b);
        render.child = if (el.child) |child| child.renderObject() else null;
    }
};

test "anchored placement uses the available side and clamps to the viewport" {
    const viewport: phantom.PhysicalRect = .{ .x = 20, .y = 40, .width = 300, .height = 200 };
    const panel: phantom.PhysicalSize = .{ .width = 100, .height = 80 };
    var anchor: phantom.PhysicalRect = .{ .x = 120, .y = 70, .width = 30, .height = 20 };
    try std.testing.expectEqual(phantom.PhysicalOffset{ .x = 120, .y = 98 }, position(viewport, anchor, panel, 1));
    anchor.x = 250;
    anchor.y = 200;
    try std.testing.expectEqual(phantom.PhysicalOffset{ .x = 212, .y = 112 }, position(viewport, anchor, panel, 1));
    anchor.y = 130;
    try std.testing.expectEqual(phantom.PhysicalOffset{ .x = 204, .y = 144 }, position(viewport, anchor, panel, 2));
    try std.testing.expectEqual(viewport.center().x - 50, position(viewport, null, panel, 1).x);
}
