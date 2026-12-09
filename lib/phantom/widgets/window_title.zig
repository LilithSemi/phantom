// Sets the title of the window that shows the tree. The title applies while the
// widget is mounted. With nested widgets the innermost one wins, and when it
// unmounts the next one out shows again. A backend with no window title ignores it.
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

const RenderWindowTitle = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    owner: *BuildOwner,
    child: ?*RenderObject = null,
    text: []const u8,

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderWindowTitle = @fieldParentPtr("base", base);
        if (self.child) |ch| return ch.layout(c);
        return c.constrain(geom.PhysicalSize.zero);
    }
    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderWindowTitle = @fieldParentPtr("base", base);
        if (self.child) |ch| try ch.paint(cv, offset);
    }
    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderWindowTitle = @fieldParentPtr("base", base);
        const titles = &self.owner.window_titles;
        for (titles.items, 0..) |entry, i| {
            if (entry == &self.text) {
                _ = titles.orderedRemove(i);
                break;
            }
        }
        gpa.free(self.text);
        gpa.destroy(self);
    }
    fn adopt(base: *RenderObject, child: ?*RenderObject) void {
        const self: *RenderWindowTitle = @fieldParentPtr("base", base);
        self.child = child;
    }
};

pub const WindowTitle = struct {
    title: []const u8,
    child: Widget,

    const vtable = Widget.VTable{ .mount = mount, .update = update };
    pub fn widget(self: *const WindowTitle) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const WindowTitle = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const text = try gpa.dupe(u8, self.title);
        errdefer gpa.free(text);
        const ro = try gpa.create(RenderWindowTitle);
        errdefer gpa.destroy(ro);
        ro.* = .{
            .base = .{
                .layoutFn = RenderWindowTitle.layoutFn,
                .paintFn = RenderWindowTitle.paintFn,
                .destroyFn = RenderWindowTitle.destroyFn,
                .adoptChildFn = RenderWindowTitle.adopt,
            },
            .gpa = gpa,
            .owner = bctx.owner,
            .text = text,
        };
        try bctx.owner.window_titles.append(gpa, &ro.text);
        errdefer _ = bctx.owner.window_titles.pop();
        const el = try gpa.create(Element);
        errdefer gpa.destroy(el);
        el.* = .{ .owner = bctx.owner, .parent = parent, .vtable = &vtable, .type_name = @typeName(WindowTitle), .render_object = &ro.base, .depth = phantom.widget.depthOf(parent) };
        errdefer el.deinit(gpa);
        el.child = try el.updateChild(null, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const WindowTitle = @ptrCast(@alignCast(ptr));
        const ro: *RenderWindowTitle = @fieldParentPtr("base", el.render_object.?);
        if (!std.mem.eql(u8, ro.text, self.title)) {
            const text = try ro.gpa.dupe(u8, self.title);
            ro.gpa.free(ro.text);
            ro.text = text;
        }
        el.child = try el.updateChild(el.child, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
    }
};

test "a WindowTitle sets the title while it is mounted" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var wt = WindowTitle{ .title = "The Foam Pit", .child = leaf.widget() };
    var h = try testing.mount(gpa, wt.widget());
    defer h.deinit();
    try std.testing.expectEqualStrings("The Foam Pit", h.owner.windowTitle().?);
}

test "the innermost WindowTitle wins" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var inner = WindowTitle{ .title = "inner", .child = leaf.widget() };
    var outer = WindowTitle{ .title = "outer", .child = inner.widget() };
    var h = try testing.mount(gpa, outer.widget());
    defer h.deinit();
    try std.testing.expectEqualStrings("inner", h.owner.windowTitle().?);
}

test "a changed title string shows at once and no title is null" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var first = WindowTitle{ .title = "one", .child = leaf.widget() };
    var h = try testing.mount(gpa, first.widget());
    defer h.deinit();
    try std.testing.expectEqualStrings("one", h.owner.windowTitle().?);

    var second = WindowTitle{ .title = "two", .child = leaf.widget() };
    var bctx = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try second.widget().vtable.update(second.widget().ptr, h.root, &bctx);
    try std.testing.expectEqualStrings("two", h.owner.windowTitle().?);

    var plain = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var h2 = try testing.mount(gpa, plain.widget());
    defer h2.deinit();
    try std.testing.expect(h2.owner.windowTitle() == null);
}
