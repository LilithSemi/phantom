//! Keeps an overlay visible while it exits, with its input and semantics disabled.
const std = @import("std");
const phantom = @import("../../phantom.zig");

const Render = struct {
    base: phantom.RenderObject,
    element: *phantom.Element,
    progress: phantom.Animation(f32) = undefined,
    from: phantom.LogicalOffset = .zero,
    fade: bool = true,
    scale: f32 = 1,

    fn changed(ctx: *anyopaque) void {
        const self: *Render = @ptrCast(@alignCast(ctx));
        self.element.owner.repaint = true;
        self.removeWhenClosed();
    }

    fn removeWhenClosed(self: *Render) void {
        if (!self.element.inert or self.progress.value != 0) return;
        if (self.element.child) |child| {
            self.element.child = null;
            child.deinit(self.element.owner.gpa);
        }
    }

    fn layout(base: *phantom.RenderObject, constraints: phantom.BoxConstraints) phantom.PhysicalSize {
        const self: *Render = @alignCast(@fieldParentPtr("base", base));
        self.scale = constraints.scale;
        const child = if (self.element.child) |el| el.renderObject() else null;
        return if (child) |ro| ro.layout(constraints) else constraints.constrain(.zero);
    }

    fn paint(base: *phantom.RenderObject, canvas: *phantom.Canvas, origin: phantom.PhysicalOffset) anyerror!void {
        const self: *Render = @alignCast(@fieldParentPtr("base", base));
        const child = (self.element.child orelse return).renderObject() orelse return;
        const progress = self.progress.value;
        const distance = (1 - progress) * self.scale;
        base.origin = origin.add(.{ .x = self.from.x * distance, .y = self.from.y * distance });
        const previous_opacity = canvas.opacity;
        const previous_hidden = canvas.accessibility_hidden;
        const previous_inert = canvas.inert;
        defer {
            canvas.opacity = previous_opacity;
            canvas.accessibility_hidden = previous_hidden;
            canvas.inert = previous_inert;
        }
        if (self.fade) canvas.opacity *= progress;
        canvas.inert = previous_inert or self.element.inert;
        canvas.accessibility_hidden = previous_hidden or canvas.inert;
        try child.paint(canvas, base.origin);
    }

    fn destroy(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
        const self: *Render = @alignCast(@fieldParentPtr("base", base));
        self.progress.deinit();
        gpa.destroy(self);
    }
};

pub const OverlayTransition = struct {
    child: ?phantom.Widget,
    from: phantom.LogicalOffset = .zero,
    fade: bool = true,

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const OverlayTransition) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const gpa = b.owner.gpa;
        const el = try gpa.create(phantom.Element);
        const ro = gpa.create(Render) catch |err| {
            gpa.destroy(el);
            return err;
        };
        ro.* = .{
            .base = .{ .layoutFn = Render.layout, .paintFn = Render.paint, .destroyFn = Render.destroy },
            .element = el,
        };
        ro.progress.init(&b.owner.scheduler, 0, ro, Render.changed);
        el.* = .{
            .owner = b.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(OverlayTransition),
            .render_object = &ro.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer el.deinit(gpa);
        try update(ptr, el, b);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const OverlayTransition = @ptrCast(@alignCast(ptr));
        const ro: *Render = @alignCast(@fieldParentPtr("base", el.render_object.?));
        const open = self.child != null;
        if (open) {
            // A new presentation gets fresh widget state even if it reverses
            // a still-visible exit.
            if (el.inert) {
                if (el.child) |child| child.deinit(b.owner.gpa);
                el.child = null;
            }
            el.child = try el.updateChild(el.child, self.child, b);
        } else if (!el.inert) {
            if (el.child) |child| child.releaseInput();
        }
        el.inert = el.child == null or !open;
        ro.from = self.from;
        ro.fade = self.fade;
        const theme = phantom.inheritedOf(el.parent, phantom.ThemeData) orelse phantom.theme.defaultTheme(b.owner);
        const target: f32 = if (el.inert) 0 else 1;
        ro.progress.animateTo(b.owner.gpa, target, theme.motion.duration(theme.motion.panel_duration), .ease_out_cubic) catch ro.progress.jumpTo(target);
        ro.removeWhenClosed();
    }
};
