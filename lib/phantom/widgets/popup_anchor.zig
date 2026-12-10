const std = @import("std");
const phantom = @import("../../phantom.zig");

pub const PopupAnchor = struct {
    trigger: phantom.Widget,
    panel: ?phantom.Widget,
    /// Null lays out the panel against the full root viewport at its origin.
    anchor_id: ?[]const u8 = null,
    dismiss: *const fn (*anyopaque) void,
    ctx: *anyopaque,
    on_width: ?*const fn (*anyopaque, f32) void = null,

    const Render = struct {
        base: phantom.RenderObject,
        element: *phantom.Element,
        ctx: *anyopaque = undefined,
        on_width: ?*const fn (*anyopaque, f32) void = null,

        fn layout(base: *phantom.RenderObject, constraints: phantom.BoxConstraints) phantom.PhysicalSize {
            const self: *Render = @fieldParentPtr("base", base);
            if (self.element.owner.popup) |*popup| {
                if (popup.element.parent == self.element) popup.scale = constraints.scale;
            }
            if (self.on_width) |callback| callback(self.ctx, constraints.max_width / constraints.scale);
            const trigger = if (self.element.child) |el| el.renderObject() else null;
            return if (trigger) |ro| ro.layout(constraints) else constraints.constrain(.zero);
        }

        fn paint(base: *phantom.RenderObject, canvas: *phantom.Canvas, origin: phantom.PhysicalOffset) anyerror!void {
            const self: *Render = @fieldParentPtr("base", base);
            if (self.element.child) |el| if (el.renderObject()) |trigger| try trigger.paint(canvas, origin);
        }

        fn destroy(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
            const self: *Render = @fieldParentPtr("base", base);
            gpa.destroy(self);
        }
    };

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const PopupAnchor) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const gpa = b.owner.gpa;
        const el = try gpa.create(phantom.Element);
        const render = gpa.create(Render) catch |err| {
            gpa.destroy(el);
            return err;
        };
        render.* = .{
            .base = .{ .layoutFn = Render.layout, .paintFn = Render.paint, .destroyFn = Render.destroy },
            .element = el,
        };
        el.* = .{
            .owner = b.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(PopupAnchor),
            .render_object = &render.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer el.deinit(gpa);
        try update(ptr, el, b);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const PopupAnchor = @ptrCast(@alignCast(ptr));
        const render: *Render = @fieldParentPtr("base", el.render_object.?);
        render.ctx = self.ctx;
        render.on_width = self.on_width;
        el.child = try el.updateChild(el.child, self.trigger, b);
        const panels: []const phantom.Widget = if (self.panel) |panel| &.{panel} else &.{};
        try el.updateChildren(panels, b);
        if (el.children.items.len == 0) return;
        const panel = el.children.items[0];
        panel.detached_focus = true;
        if (b.owner.popup) |previous| {
            if (previous.element != panel) previous.dismiss(previous.ctx);
        }
        b.owner.popup = .{
            .element = panel,
            .anchor_id = self.anchor_id,
            .scale = 1,
            .dismiss = self.dismiss,
            .ctx = self.ctx,
        };
    }
};
