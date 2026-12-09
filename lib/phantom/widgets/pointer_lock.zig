// Locks the pointer to the window and hides the cursor while `locked` is set, so
// an app can read relative motion for first-person look. The window applies the
// lock after a build. Escape and the release itself stay with the app: set
// `locked` to false in a key handler. When the compositor drops the lock, for
// example on focus loss, `on_lost` runs and the app should set `locked` to false.
// With nested widgets the innermost one that is locked wins. A backend with no
// pointer lock ignores the widget. On Wayland the cursor comes back at the next
// pointer enter after an unlock.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const testing = @import("../testing.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const RenderObject = phantom.RenderObject;
const Canvas = phantom.Canvas;
const Widget = phantom.Widget;
const Element = phantom.Element;
const BuildContext = phantom.BuildContext;
const BuildOwner = phantom.BuildOwner;
const input = phantom.input;

const RenderPointerLock = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    owner: *BuildOwner,
    child: ?*RenderObject = null,
    entry: BuildOwner.PointerLockEntry,

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderPointerLock = @fieldParentPtr("base", base);
        if (self.child) |ch| return ch.layout(c);
        return c.constrain(geom.PhysicalSize.zero);
    }
    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderPointerLock = @fieldParentPtr("base", base);
        if (self.child) |ch| try ch.paint(cv, offset);
    }
    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderPointerLock = @fieldParentPtr("base", base);
        const locks = &self.owner.pointer_locks;
        for (locks.items, 0..) |e, i| {
            if (e == &self.entry) {
                _ = locks.orderedRemove(i);
                break;
            }
        }
        gpa.destroy(self);
    }
    fn adopt(base: *RenderObject, child: ?*RenderObject) void {
        const self: *RenderPointerLock = @fieldParentPtr("base", base);
        self.child = child;
    }
};

pub const PointerLock = struct {
    child: Widget,
    locked: bool = false,
    /// Called for each pointer movement while this widget holds the lock.
    on_relative: ?*const fn (ctx: *anyopaque, motion: input.RelativeMotion) void = null,
    /// Called when the compositor drops the lock. Set `locked` to false here.
    on_lost: ?*const fn (ctx: *anyopaque) void = null,
    ctx: *anyopaque = undefined,

    const vtable = Widget.VTable{ .mount = mount, .update = update };
    pub fn widget(self: *const PointerLock) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn entryOf(self: *const PointerLock) BuildOwner.PointerLockEntry {
        return .{ .locked = self.locked, .ctx = self.ctx, .on_relative = self.on_relative, .on_lost = self.on_lost };
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const PointerLock = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const ro = try gpa.create(RenderPointerLock);
        errdefer gpa.destroy(ro);
        ro.* = .{
            .base = .{
                .layoutFn = RenderPointerLock.layoutFn,
                .paintFn = RenderPointerLock.paintFn,
                .destroyFn = RenderPointerLock.destroyFn,
                .adoptChildFn = RenderPointerLock.adopt,
            },
            .gpa = gpa,
            .owner = bctx.owner,
            .entry = self.entryOf(),
        };
        try bctx.owner.pointer_locks.append(gpa, &ro.entry);
        errdefer _ = bctx.owner.pointer_locks.pop();
        const el = try gpa.create(Element);
        errdefer gpa.destroy(el);
        el.* = .{ .owner = bctx.owner, .parent = parent, .vtable = &vtable, .type_name = @typeName(PointerLock), .render_object = &ro.base, .depth = phantom.widget.depthOf(parent) };
        errdefer el.deinit(gpa);
        el.child = try el.updateChild(null, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const PointerLock = @ptrCast(@alignCast(ptr));
        const ro: *RenderPointerLock = @fieldParentPtr("base", el.render_object.?);
        ro.entry = self.entryOf();
        el.child = try el.updateChild(el.child, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
    }
};

test "an unlocked PointerLock owns nothing and a locked one owns the pointer" {
    const gpa = std.testing.allocator;
    var dummy: u8 = 0;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var off = PointerLock{ .child = leaf.widget(), .ctx = &dummy };
    var h = try testing.mount(gpa, off.widget());
    defer h.deinit();
    try std.testing.expect(h.owner.activePointerLock() == null);

    var on = PointerLock{ .child = leaf.widget(), .locked = true, .ctx = &dummy };
    var bctx = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try on.widget().vtable.update(on.widget().ptr, h.root, &bctx);
    try std.testing.expect(h.owner.activePointerLock() != null);
}

test "the innermost locked PointerLock wins" {
    const gpa = std.testing.allocator;
    const Mark = struct {
        var which: u8 = 0;
        fn outer(_: *anyopaque, _: input.RelativeMotion) void {
            which = 1;
        }
        fn inner(_: *anyopaque, _: input.RelativeMotion) void {
            which = 2;
        }
    };
    var dummy: u8 = 0;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var inner = PointerLock{ .child = leaf.widget(), .locked = true, .on_relative = Mark.inner, .ctx = &dummy };
    var outer = PointerLock{ .child = inner.widget(), .locked = true, .on_relative = Mark.outer, .ctx = &dummy };
    var h = try testing.mount(gpa, outer.widget());
    defer h.deinit();
    const e = h.owner.activePointerLock().?;
    e.on_relative.?(e.ctx, .{ .dx = 0, .dy = 0, .dx_unaccel = 0, .dy_unaccel = 0 });
    try std.testing.expectEqual(@as(u8, 2), Mark.which);
}
