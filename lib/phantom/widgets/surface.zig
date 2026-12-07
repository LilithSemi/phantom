//! Surface widget. Provides a SurfaceLevel to descendants, which read the
//! matching fill through `Theme.surfaceFill`.
const std = @import("std");
const widget_mod = @import("../widget.zig");
const Widget = widget_mod.Widget;
const Element = widget_mod.Element;
const typeId = widget_mod.typeId;
const depthOf = widget_mod.depthOf;
const BuildContext = @import("../BuildContext.zig");
const theme_mod = @import("../theme.zig");
const SurfaceLevel = theme_mod.SurfaceLevel;

/// The levels `inherited_data` points at. The widget lives in a build arena that is reset each frame.
const levels = [_]SurfaceLevel{ .background, .container, .container_high };

pub const Surface = struct {
    level: SurfaceLevel,
    child: Widget,

    const vtable = Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const Surface) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const Surface = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const el = try gpa.create(Element);
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(Surface),
            .render_object = null,
            .inherited_id = typeId(SurfaceLevel),
            .inherited_data = &levels[@backingInt(self.level)],
            .depth = depthOf(parent),
        };
        errdefer el.deinit(gpa);
        el.child = try el.updateChild(null, self.child, bctx);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const Surface = @ptrCast(@alignCast(ptr));
        el.inherited_data = &levels[@backingInt(self.level)];
        el.child = try el.updateChild(el.child, self.child, bctx);
    }
};

const FaultSink = @import("../FaultSink.zig");
const BuildOwner = @import("../BuildOwner.zig");
const ColoredBox = @import("colored_box.zig").ColoredBox;
const Theme = theme_mod.Theme;
const geom = @import("../geometry.zig");

test "Surface nested twice gives the container then the container_high fill" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = BuildContext{ .arena = arena.allocator(), .owner = &owner };
    const data = theme_mod.defaultTheme(&owner);

    try std.testing.expectEqual(data.colors.bg, Theme.surfaceFill(&bctx));

    var box = ColoredBox{ .color = geom.Color.rgb(0, 0, 1), .radius = 0 };
    var inner = Surface{ .level = .container_high, .child = box.widget() };
    var outer = Surface{ .level = .container, .child = inner.widget() };
    const el = try outer.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    bctx.element = el;
    try std.testing.expectEqual(data.color(.surface), Theme.surfaceFill(&bctx));
    bctx.element = el.child;
    try std.testing.expectEqual(data.color(.surface_high), Theme.surfaceFill(&bctx));
}

test "Surface keeps its level outside the build arena" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = BuildContext{ .arena = arena.allocator(), .owner = &owner };
    var box = ColoredBox{ .color = geom.Color.rgb(0, 0, 1), .radius = 0 };
    var surface = Surface{ .level = .container_high, .child = box.widget() };
    const el = try surface.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    const level: *const SurfaceLevel = @ptrCast(@alignCast(el.inherited_data.?));
    try std.testing.expect(level != &surface.level);
    try std.testing.expectEqual(SurfaceLevel.container_high, level.*);
}
