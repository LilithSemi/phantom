//! Two side-by-side panes with a pointer and keyboard resizable divider.
const std = @import("std");
const phantom = @import("../../phantom.zig");

pub const SplitView = struct {
    primary: phantom.Widget,
    secondary: phantom.Widget,
    primary_min_width: f32 = 240,
    secondary_min_width: f32 = 160,
    initial_fraction: f32 = 0.65,
    /// Restore a preferred split from application state.
    fraction: ?f32 = null,
    /// Reports a completed drag or a keyboard or accessibility adjustment.
    on_fraction_changed: ?*const fn (*anyopaque, f32) void = null,
    ctx: *anyopaque = undefined,
    /// Hide the divider and secondary pane while keeping both panes mounted.
    show_secondary: bool = true,
    label: []const u8 = "Resize panes",
    id: ?[]const u8 = null,

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const SplitView) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn normalized(fraction: f32) f32 {
        return if (std.math.isFinite(fraction)) std.math.clamp(fraction, 0, 1) else 0.65;
    }

    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const self: *const SplitView = @ptrCast(@alignCast(ptr));
        const gpa = b.owner.gpa;
        const element = try gpa.create(phantom.Element);
        const render = gpa.create(RenderSplit) catch |err| {
            gpa.destroy(element);
            return err;
        };
        render.* = .{
            .base = .{ .layoutFn = RenderSplit.layout, .paintFn = RenderSplit.paint, .destroyFn = RenderSplit.destroy },
            .element = element,
            .fraction = normalized(self.fraction orelse self.initial_fraction),
        };
        element.* = .{
            .owner = b.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(SplitView),
            .render_object = &render.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer element.deinit(gpa);
        try update(ptr, element, b);
        return element;
    }

    fn update(ptr: *const anyopaque, element: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const SplitView = @ptrCast(@alignCast(ptr));
        const render: *RenderSplit = @fieldParentPtr("base", element.render_object.?);
        const configured = if (self.fraction) |value| normalized(value) else null;
        if (configured != render.configured_fraction) {
            render.configured_fraction = configured;
            if (configured) |value| render.fraction = value;
        }
        render.on_fraction_changed = self.on_fraction_changed;
        render.ctx = self.ctx;
        render.primary_min = if (std.math.isFinite(self.primary_min_width)) @max(0, self.primary_min_width) else 0;
        render.secondary_min = if (std.math.isFinite(self.secondary_min_width)) @max(0, self.secondary_min_width) else 0;
        render.split = self.show_secondary;
        const divider = Divider{ .split = render, .label = self.label, .id = self.id };
        try element.updateChildren(&.{ self.primary, divider.widget(), self.secondary }, b);
        for (element.children.items[@min(1, element.children.items.len)..]) |child| {
            if (!child.inert and !render.split) child.releaseInput();
            child.inert = !render.split;
        }
    }
};

const RenderSplit = struct {
    base: phantom.RenderObject,
    element: *phantom.Element,
    fraction: f64,
    configured_fraction: ?f32 = null,
    on_fraction_changed: @FieldType(SplitView, "on_fraction_changed") = null,
    ctx: *anyopaque = undefined,
    primary_min: f32 = 0,
    secondary_min: f32 = 0,
    split: bool = true,
    scale: f32 = 1,
    primary_width: f32 = 0,
    divider_width: f32 = 0,
    pane_width: f32 = 0,
    limits: Limits = .{ .min = 0, .max = 0 },

    const Limits = struct { min: f32, max: f32 };
    const gutter = 16;

    fn widthLimits(total: f32, primary: f32, secondary: f32) Limits {
        const minimum = @as(f64, primary) + secondary;
        if (total < minimum) {
            const proportional: f32 = @floatCast(total * (@as(f64, primary) / minimum));
            return .{ .min = proportional, .max = proportional };
        }
        return .{ .min = primary, .max = total - secondary };
    }

    fn childAt(self: *const RenderSplit, index: usize) ?*phantom.RenderObject {
        if (index >= self.element.children.items.len) return null;
        return self.element.children.items[index].renderObject();
    }

    fn layoutPane(child: ?*phantom.RenderObject, width: f32, constraints: phantom.BoxConstraints) f32 {
        const render = child orelse return 0;
        var box = constraints;
        box.min_width = width;
        box.max_width = width;
        return render.layout(box).height;
    }

    fn layout(base: *phantom.RenderObject, constraints: phantom.BoxConstraints) phantom.PhysicalSize {
        const self: *RenderSplit = @fieldParentPtr("base", base);
        self.scale = constraints.scale;
        const width = if (std.math.isFinite(constraints.max_width))
            constraints.max_width
        else
            @max(constraints.min_width, (self.primary_min + if (self.split) self.secondary_min + gutter else 0) * self.scale);
        self.divider_width = if (self.split) @min(width, gutter * self.scale) else 0;
        self.pane_width = width - self.divider_width;
        self.limits = widthLimits(self.pane_width, self.primary_min * self.scale, self.secondary_min * self.scale);
        self.primary_width = if (self.split)
            self.requestedWidth()
        else
            width;
        const primary_height = layoutPane(self.childAt(0), self.primary_width, constraints);
        const secondary_height = if (self.split)
            layoutPane(self.childAt(2), self.pane_width - self.primary_width, constraints)
        else
            0;
        const size = constraints.constrain(.{ .width = width, .height = @max(primary_height, secondary_height) });
        if (self.split) if (self.childAt(1)) |divider| {
            _ = divider.layout(.tightScaled(.{ .width = self.divider_width, .height = size.height }, self.scale));
        };
        return size;
    }

    fn paint(base: *phantom.RenderObject, canvas: *phantom.Canvas, origin: phantom.PhysicalOffset) anyerror!void {
        const self: *RenderSplit = @fieldParentPtr("base", base);
        if (self.childAt(0)) |primary| try primary.paint(canvas, origin);
        if (!self.split) return;
        const divider_origin = origin.add(.{ .x = self.primary_width, .y = 0 });
        if (self.childAt(2)) |secondary| try secondary.paint(canvas, divider_origin.add(.{ .x = self.divider_width, .y = 0 }));
        if (self.childAt(1)) |divider| try divider.paint(canvas, divider_origin);
    }

    fn requestedWidth(self: *const RenderSplit) f32 {
        const desired: f32 = @floatCast(self.fraction * self.pane_width);
        return std.math.clamp(desired, self.limits.min, self.limits.max);
    }

    fn moveTo(self: *RenderSplit, width: f32) bool {
        if (!self.split or self.pane_width <= 0 or !std.math.isFinite(width)) return false;
        const next = std.math.clamp(width, self.limits.min, self.limits.max);
        if (next == self.requestedWidth()) return false;
        self.fraction = @as(f64, next) / self.pane_width;
        self.element.owner.repaint = true;
        return true;
    }

    fn publish(self: *RenderSplit) void {
        const callback = self.on_fraction_changed orelse return;
        const fraction: f32 = @floatCast(self.fraction);
        if (self.configured_fraction != null) self.configured_fraction = fraction;
        callback(self.ctx, fraction);
    }

    fn destroy(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderSplit = @fieldParentPtr("base", base);
        gpa.destroy(self);
    }
};

const Divider = struct {
    split: *RenderSplit,
    label: []const u8,
    id: ?[]const u8,

    const Render = struct {
        base: phantom.RenderObject,
        split: *RenderSplit,
        label: phantom.focus.OwnedId = .{},
        id: phantom.focus.OwnedId = .{},
        pointer_handlers: phantom.PointerHandlers = .{ .ctx = undefined },
        focus_handlers: phantom.FocusHandlers = .{ .ctx = undefined },
        line: phantom.Color = .{},
        grip: phantom.Color = .{},
        accent: phantom.Color = .{},
        focused: bool = false,
        drag: ?struct { offset: f32, starting_fraction: f64 } = null,

        fn layout(base: *phantom.RenderObject, c: phantom.BoxConstraints) phantom.PhysicalSize {
            const self: *Render = @fieldParentPtr("base", base);
            const total = @max(1, self.split.pane_width);
            base.semantics.?.range = .{
                .minimum = percent(self.split.limits.min, total),
                .maximum = percent(self.split.limits.max, total),
                .current = percent(self.split.primary_width, total),
                .step = 0,
            };
            return c.biggest();
        }

        fn percent(width: f32, total: f32) f64 {
            return @round(1000 * @as(f64, width) / total) / 10;
        }

        fn paint(base: *phantom.RenderObject, cv: *phantom.Canvas, origin: phantom.PhysicalOffset) anyerror!void {
            const self: *Render = @fieldParentPtr("base", base);
            const scale = self.split.scale;
            const line_width = @min(base.size.width, scale);
            const grip_width = @min(base.size.width, 5 * scale);
            const grip_height = @min(base.size.height, 32 * scale);
            const center = origin.x + base.size.width / 2;
            try cv.fillRRect(.{ .x = center - line_width / 2, .y = origin.y, .width = line_width, .height = base.size.height }, 0, self.line);
            try cv.fillRRect(.{
                .x = center - grip_width / 2,
                .y = origin.y + (base.size.height - grip_height) / 2,
                .width = grip_width,
                .height = grip_height,
            }, grip_width / 2, if (self.focused or self.drag != null) self.accent else self.grip);
        }

        fn down(ctx: *anyopaque, event: phantom.PointerEvent) void {
            const self: *Render = @ptrCast(@alignCast(ctx));
            if (self.split.element.owner.focus) |focus| _ = focus.focusNode(&self.focus_handlers);
            self.drag = .{ .offset = event.position.x - self.split.primary_width, .starting_fraction = self.split.fraction };
        }

        fn move(ctx: *anyopaque, event: phantom.PointerEvent) void {
            const self: *Render = @ptrCast(@alignCast(ctx));
            if (self.drag) |drag| _ = self.split.moveTo(event.position.x - drag.offset);
        }

        fn up(ctx: *anyopaque, event: phantom.PointerEvent) void {
            const self: *Render = @ptrCast(@alignCast(ctx));
            const drag = self.drag orelse return;
            move(ctx, event);
            self.drag = null;
            if (drag.starting_fraction != self.split.fraction) self.split.publish();
        }

        fn cancel(ctx: *anyopaque) void {
            const self: *Render = @ptrCast(@alignCast(ctx));
            if (self.drag) |drag| {
                self.split.fraction = drag.starting_fraction;
                self.split.element.owner.repaint = true;
            }
            self.drag = null;
        }

        fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            const self: *Render = @ptrCast(@alignCast(ctx));
            if (event.action == .release or !event.mods.none()) return false;
            const split = self.split;
            const step = 16 * split.scale;
            const width = switch (event.keysym) {
                .left => split.requestedWidth() - step,
                .right => split.requestedWidth() + step,
                .home => split.limits.min,
                .end => split.limits.max,
                else => return false,
            };
            if (split.moveTo(width)) split.publish();
            return true;
        }

        fn focusChanged(ctx: *anyopaque, focused: bool) void {
            const self: *Render = @ptrCast(@alignCast(ctx));
            self.focused = focused;
        }

        fn setValue(ctx: *anyopaque, value: f64) bool {
            const self: *Render = @ptrCast(@alignCast(ctx));
            if (!std.math.isFinite(value)) return false;
            const width = @as(f32, @floatCast(std.math.clamp(value, 0, 100) / 100)) * self.split.pane_width;
            if (self.split.moveTo(width)) self.split.publish();
            return true;
        }

        fn destroy(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
            const self: *Render = @fieldParentPtr("base", base);
            self.label.deinit(gpa);
            self.id.deinit(gpa);
            gpa.destroy(self);
        }
    };

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };

    fn widget(self: *const Divider) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const self: *const Divider = @ptrCast(@alignCast(ptr));
        const gpa = b.owner.gpa;
        const render = try gpa.create(Render);
        render.* = .{
            .base = .{ .layoutFn = Render.layout, .paintFn = Render.paint, .destroyFn = Render.destroy },
            .split = self.split,
        };
        const element = gpa.create(phantom.Element) catch |err| {
            gpa.destroy(render);
            return err;
        };
        element.* = .{
            .owner = b.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(Divider),
            .render_object = &render.base,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer element.deinit(gpa);
        try update(ptr, element, b);
        return element;
    }

    fn update(ptr: *const anyopaque, element: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const Divider = @ptrCast(@alignCast(ptr));
        const render: *Render = @fieldParentPtr("base", element.render_object.?);
        try render.id.set(b.owner.gpa, self.id);
        try render.label.set(b.owner.gpa, self.label);
        const theme = phantom.Theme.of(b);
        render.line = theme.color(.border);
        render.grip = theme.colors.fg_muted;
        render.accent = theme.color(.focus);
        if (!self.split.split) Render.cancel(render);
        render.pointer_handlers = .{
            .ctx = render,
            .captures_drag = true,
            .on_down = Render.down,
            .on_move = Render.move,
            .on_up = Render.up,
            .on_cancel = Render.cancel,
        };
        render.focus_handlers = .{
            .ctx = render,
            .id = render.id.text,
            .node = &render.base,
            .on_key = Render.key,
            .on_focus_change = Render.focusChanged,
        };
        render.base.focus = &render.focus_handlers;
        render.base.pointer = &render.pointer_handlers;
        render.base.semantics = .{
            .role = .separator,
            .name = render.label.text orelse "",
            .set_value = Render.setValue,
            .context = render,
        };
    }
};

test "SplitView clamps drag, keyboard, and accessible resizing and retains hidden panes" {
    const Changes = struct {
        count: usize = 0,

        fn record(ctx: *anyopaque, _: f32) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    var changes: Changes = .{};
    const fill = phantom.ColoredBox{ .color = .{} };
    const primary = phantom.Focus{ .id = "list", .child = fill.widget() };
    const secondary = phantom.Focus{ .id = "detail", .child = fill.widget() };
    var split = SplitView{
        .primary = primary.widget(),
        .secondary = secondary.widget(),
        .fraction = 0.5,
        .on_fraction_changed = Changes.record,
        .ctx = &changes,
        .primary_min_width = 200,
        .secondary_min_width = 160,
        .id = "divider",
    };
    var h = try phantom.testing.mount(std.testing.allocator, split.widget());
    defer h.deinit();
    h.viewport = .{ .width = 600, .height = 200 };
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(f32, 292), h.focus.boundsById("divider").?.x);
    try std.testing.expect(h.focus.focusById("divider"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .left }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .left }));
    try h.pump();
    try std.testing.expectEqual(@as(f32, 260), h.focus.boundsById("divider").?.x);

    try h.moveAt(.{ .x = 268, .y = 100 });
    h.dispatcher.down(h.root, .{ .x = 268, .y = 100 });
    h.dispatcher.move(h.root, .{ .x = 590, .y = 100 });
    try std.testing.expectEqual(@as(usize, 2), changes.count);
    h.dispatcher.up(h.root, .{ .x = 590, .y = 100 });
    try std.testing.expectEqual(@as(usize, 3), changes.count);
    try h.pump();
    try std.testing.expectEqual(@as(f32, 424), h.focus.boundsById("divider").?.x);
    try std.testing.expectEqual(@as(f32, 160), h.focus.boundsById("detail").?.width);

    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    try std.testing.expectEqual(phantom.semantics.Role.separator, nodes[0].properties.role);
    try std.testing.expect(phantom.semantics.perform(h.root, h.focus, nodes[0].id, .{ .set_value = 0 }));
    try h.pump();
    try std.testing.expectEqual(@as(f32, 200), h.focus.boundsById("list").?.width);

    h.dispatcher.down(h.root, .{ .x = 208, .y = 100 });
    h.dispatcher.move(h.root, .{ .x = 330, .y = 100 });
    h.dispatcher.cancel();
    try h.pump();
    try std.testing.expectEqual(@as(usize, 4), changes.count);
    try std.testing.expectEqual(@as(f32, 200), h.focus.boundsById("list").?.width);

    var b = phantom.BuildContext{ .owner = h.owner, .arena = h.arena.allocator() };
    try split.widget().update(h.root, &b);
    try h.pump();
    try std.testing.expectEqual(@as(f32, 292), h.focus.boundsById("list").?.width);

    const detail_element = h.root.children.items[2];
    split.show_secondary = false;
    try split.widget().update(h.root, &b);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(f32, 600), h.focus.boundsById("list").?.width);
    try std.testing.expectEqual(null, h.focus.boundsById("detail"));
    try std.testing.expectEqual(detail_element, h.root.children.items[2]);

    split.show_secondary = true;
    try split.widget().update(h.root, &b);
    h.viewport.width = 196;
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(f32, 100), h.focus.boundsById("list").?.width);
    try std.testing.expectEqual(@as(f32, 80), h.focus.boundsById("detail").?.width);
}
