//! A normalized or ranged slider with drag and arrow-key operation.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const theme_mod = phantom.theme;

const RenderSlider = struct {
    base: phantom.RenderObject,
    owner: *phantom.BuildOwner,
    label: phantom.focus.OwnedId = .{},
    id: phantom.focus.OwnedId = .{},
    value_text: phantom.focus.OwnedId = .{},
    handlers: phantom.PointerHandlers = .{ .ctx = undefined },
    focus_handlers: phantom.FocusHandlers = .{ .ctx = undefined },
    value: f32,
    min: f32,
    max: f32,
    step: f32,
    focus_width: f32 = 0,
    focus_color: geom.Color = undefined,
    width: f32,
    height: f32,
    enabled: bool,
    focused: bool = false,
    dragging: bool = false,
    scale: f32 = 1,
    accent: geom.Color,
    track: geom.Color,
    knob: geom.Color,
    disabled: geom.Color,
    disabled_active: geom.Color = undefined,
    on_changed: ?*const fn (*anyopaque, f32) void,
    user_ctx: *anyopaque,

    fn fraction(self: *const RenderSlider) f32 {
        return if (self.max <= self.min) 0 else @floatCast((@as(f64, self.value) - self.min) / (@as(f64, self.max) - self.min));
    }
    fn layoutFn(base: *phantom.RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderSlider = @fieldParentPtr("base", base);
        self.scale = c.scale;
        return c.constrain(.{ .width = self.width * c.scale, .height = self.height * c.scale });
    }
    fn paintFn(base: *phantom.RenderObject, cv: *phantom.Canvas, o: geom.PhysicalOffset) anyerror!void {
        const self: *RenderSlider = @fieldParentPtr("base", base);
        const rail_h = @min(4 * self.scale, base.size.height);
        const rail = geom.PhysicalRect{ .x = o.x, .y = o.y + (base.size.height - rail_h) / 2, .width = base.size.width, .height = rail_h };
        try cv.fillRRect(rail, rail_h / 2, if (self.enabled) self.track else self.disabled);
        const fill_w = rail.width * self.fraction();
        if (fill_w > 0) try cv.fillRRect(.{ .x = rail.x, .y = rail.y, .width = fill_w, .height = rail.height }, rail_h / 2, if (self.enabled) self.accent else self.disabled_active);
        const diameter = @min(18 * self.scale, @min(base.size.width, base.size.height));
        const cx = rail.x + std.math.clamp(fill_w, diameter / 2, rail.width - diameter / 2);
        const knob = geom.PhysicalRect{ .x = cx - diameter / 2, .y = o.y + (base.size.height - diameter) / 2, .width = diameter, .height = diameter };
        try cv.fillRRect(knob, diameter / 2, if (self.enabled) self.knob else self.disabled_active);
        if (self.enabled and self.focused) try cv.strokeRRect(knob, diameter / 2, self.focus_width * self.scale, self.focus_color);
    }
    fn destroyFn(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderSlider = @fieldParentPtr("base", base);
        self.label.deinit(gpa);
        self.id.deinit(gpa);
        self.value_text.deinit(gpa);
        gpa.destroy(self);
    }

    fn setValue(ctx: *anyopaque, requested: f64) bool {
        const self: *RenderSlider = @ptrCast(@alignCast(ctx));
        const callback = self.on_changed orelse return false;
        if (!self.enabled or self.max <= self.min or !std.math.isFinite(requested)) return false;
        const low: f64 = self.min;
        const high: f64 = self.max;
        const step: f64 = self.step;
        var value = std.math.clamp(requested, low, high);
        if (step > 0 and value > low and value < high) {
            const snapped = std.math.clamp(low + @round((value - low) / step) * step, low, high);
            value = if (high - value < @abs(snapped - value)) high else snapped;
        }
        const next: f32 = @floatCast(value);
        if (self.value == next) return true;
        self.value = next;
        if (self.base.semantics) |*properties| {
            properties.range.?.current = next;
            properties.range.?.text = "";
        }
        self.owner.repaint = true;
        callback(self.user_ctx, next);
        return true;
    }

    fn emitAt(self: *RenderSlider, x: f32) void {
        if (self.base.size.width <= 0) return;
        const portion = std.math.clamp((x - self.base.origin.x) / self.base.size.width, 0, 1);
        const span = @as(f64, self.max) - self.min;
        _ = setValue(self, @as(f64, self.min) + portion * span);
    }

    fn down(ctx: *anyopaque, event: phantom.PointerEvent) void {
        const self: *RenderSlider = @ptrCast(@alignCast(ctx));
        if (self.owner.focus) |manager| _ = manager.focusNode(&self.focus_handlers);
        self.dragging = true;
        self.emitAt(event.position.x);
    }
    fn move(ctx: *anyopaque, event: phantom.PointerEvent) void {
        const self: *RenderSlider = @ptrCast(@alignCast(ctx));
        if (self.dragging) self.emitAt(event.position.x);
    }
    fn up(ctx: *anyopaque, event: phantom.PointerEvent) void {
        const self: *RenderSlider = @ptrCast(@alignCast(ctx));
        if (self.dragging) self.emitAt(event.position.x);
        self.dragging = false;
    }
    fn cancel(ctx: *anyopaque) void {
        const self: *RenderSlider = @ptrCast(@alignCast(ctx));
        self.dragging = false;
    }

    fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
        const self: *RenderSlider = @ptrCast(@alignCast(ctx));
        if (!self.enabled or event.action == .release or !event.mods.none()) return false;
        const low: f64 = self.min;
        const high: f64 = self.max;
        const span = high - low;
        const step: f64 = if (self.step > 0) self.step else span / 20;
        const current: f64 = self.value;
        const next = switch (event.keysym) {
            .left, .down => if (self.value == self.max and self.step > 0)
                low + @floor((@as(f64, std.math.nextAfter(f32, self.max, self.min)) - low) / step) * step
            else
                current - step,
            .right, .up => current + step,
            .home => low,
            .end => high,
            else => return false,
        };
        _ = setValue(self, next);
        return true;
    }
    fn focus(ctx: *anyopaque, value: bool) void {
        (@as(*RenderSlider, @ptrCast(@alignCast(ctx)))).focused = value;
    }
    fn available(ctx: *anyopaque) bool {
        return (@as(*RenderSlider, @ptrCast(@alignCast(ctx)))).enabled;
    }
    fn install(self: *RenderSlider) void {
        self.handlers = .{ .ctx = self, .captures_drag = true, .on_down = down, .on_move = move, .on_up = up, .on_cancel = cancel };
        self.base.pointer = if (self.enabled) &self.handlers else null;
        self.focus_handlers = .{ .ctx = self, .on_key = key, .on_focus_change = focus, .available = available, .node = &self.base, .id = self.id.text };
        self.base.focus = &self.focus_handlers;
        self.base.semantics = .{
            .role = .slider,
            .name = self.label.text orelse "",
            .disabled = !self.enabled,
            .range = .{
                .minimum = self.min,
                .maximum = self.max,
                .step = self.step,
                .current = self.value,
                .text = self.value_text.text orelse "",
            },
            .set_value = if (self.enabled and self.on_changed != null) setValue else null,
            .context = self,
        };
    }
};

pub const Slider = struct {
    value: f32,
    min: f32 = 0,
    max: f32 = 1,
    step: f32 = 0,
    width: f32 = 180,
    height: f32 = 28,
    enabled: bool = true,
    label: ?[]const u8 = null,
    id: ?[]const u8 = null,
    /// Optional spoken value, such as "125 percent".
    value_text: []const u8 = "",
    on_changed: ?*const fn (*anyopaque, f32) void = null,
    ctx: *anyopaque = undefined,
    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };
    pub fn widget(self: *const Slider) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn configure(self: *const Slider, b: *phantom.BuildContext, anchor: ?*phantom.Element, ro: *RenderSlider) !void {
        try ro.label.set(b.owner.gpa, self.label);
        try ro.id.set(b.owner.gpa, self.id);
        if (ro.base.semantics) |*properties| properties.name = ro.label.text orelse "";
        try ro.value_text.set(b.owner.gpa, self.value_text);
        const theme = phantom.inheritedOf(anchor, phantom.ThemeData) orelse phantom.theme.defaultTheme(b.owner);
        ro.min = if (std.math.isFinite(self.min)) self.min else 0;
        ro.max = if (std.math.isFinite(self.max)) @max(ro.min, self.max) else ro.min;
        ro.value = if (std.math.isFinite(self.value)) std.math.clamp(self.value, ro.min, ro.max) else ro.min;
        ro.step = if (std.math.isFinite(self.step)) @max(0, self.step) else 0;
        ro.width = self.width;
        ro.height = self.height;
        ro.enabled = self.enabled;
        if (!ro.enabled) ro.dragging = false;
        ro.on_changed = self.on_changed;
        ro.user_ctx = self.ctx;
        const on_surface = theme.color(.on_surface);
        ro.accent = theme.roles.primary_action orelse theme.color(.primary);
        ro.focus_color = theme.color(.focus);
        ro.focus_width = theme.controls.focus_width;
        ro.track = theme.color(.surface_high);
        ro.knob = ro.accent;
        ro.disabled = theme.roles.disabled orelse theme_mod.stateFill(on_surface, on_surface, .{ .disabled = true });
        ro.disabled_active = if (theme.roles.disabled) |d| geom.Color.mix(d, on_surface, 0.5) else theme_mod.stateContent(on_surface, .{ .disabled = true });
        ro.install();
    }
    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const self: *const Slider = @ptrCast(@alignCast(ptr));
        const ro = try b.owner.gpa.create(RenderSlider);
        errdefer b.owner.gpa.destroy(ro);
        ro.* = .{ .owner = b.owner, .base = .{ .layoutFn = RenderSlider.layoutFn, .paintFn = RenderSlider.paintFn, .destroyFn = RenderSlider.destroyFn }, .value = self.value, .min = self.min, .max = self.max, .step = self.step, .width = self.width, .height = self.height, .enabled = self.enabled, .accent = undefined, .track = undefined, .knob = undefined, .disabled = undefined, .on_changed = self.on_changed, .user_ctx = self.ctx };
        errdefer ro.label.deinit(b.owner.gpa);
        errdefer ro.id.deinit(b.owner.gpa);
        errdefer ro.value_text.deinit(b.owner.gpa);
        try self.configure(b, parent, ro);
        const el = try b.owner.gpa.create(phantom.Element);
        el.* = .{ .owner = b.owner, .parent = parent, .vtable = &vtable, .type_name = @typeName(Slider), .render_object = &ro.base, .depth = phantom.widget.depthOf(parent) };
        return el;
    }
    fn update(ptr: *const anyopaque, el: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const Slider = @ptrCast(@alignCast(ptr));
        try self.configure(b, el.parent, @fieldParentPtr("base", el.render_object.?));
    }
};

test "Slider maps pointer position into its range and snaps to step" {
    const Changed = struct {
        value: f32 = -1,
        fn call(ctx: *anyopaque, value: f32) void {
            (@as(*@This(), @ptrCast(@alignCast(ctx)))).value = value;
        }
    };
    var changed = Changed{};
    var slider = Slider{ .value = 0, .min = 0, .max = 100, .step = 10, .width = 100, .on_changed = Changed.call, .ctx = &changed };
    var harness = try phantom.testing.mount(std.testing.allocator, slider.widget());
    defer harness.deinit();
    harness.viewport = .{ .width = 100, .height = 28 };
    try harness.pump();
    var dispatcher = phantom.input.Dispatcher{};
    dispatcher.down(harness.root, .{ .x = 74, .y = 14 });
    dispatcher.up(harness.root, .{ .x = 74, .y = 14 });
    try std.testing.expectEqual(@as(f32, 70), changed.value);
}

test "Slider shares bounds and steps across keyboard and accessibility input" {
    const Changed = struct {
        value: f32 = -1,
        fn call(ctx: *anyopaque, value: f32) void {
            (@as(*@This(), @ptrCast(@alignCast(ctx)))).value = value;
        }
    };
    var changed: Changed = .{};
    const slider: Slider = .{
        .label = "Size",
        .value = 1,
        .min = 0,
        .max = 9,
        .step = 2,
        .on_changed = Changed.call,
        .ctx = &changed,
    };
    var h = try phantom.testing.mount(std.testing.allocator, slider.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .end }));
    try std.testing.expectEqual(@as(f32, 9), changed.value);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .left }));
    try std.testing.expectEqual(@as(f32, 8), changed.value);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .left }));
    try std.testing.expectEqual(@as(f32, 6), changed.value);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .home }));
    try std.testing.expectEqual(@as(f32, 0), changed.value);
    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    try std.testing.expectEqualStrings("Size", nodes[0].properties.name);
    try std.testing.expect(nodes[0].focused);
    try std.testing.expect(phantom.semantics.perform(h.root, h.focus, nodes[0].id, .{ .set_value = 3.4 }));
    try std.testing.expectEqual(@as(f32, 4), changed.value);
    try std.testing.expect(!phantom.semantics.perform(h.root, h.focus, nodes[0].id, .{ .set_value = std.math.nan(f64) }));
    try std.testing.expectEqual(@as(f32, 4), changed.value);
}

test "Slider rail is surface_high and the active part is primary" {
    const slider: Slider = .{ .value = 0.5 };
    var h = try phantom.testing.mount(std.testing.allocator, slider.widget());
    defer h.deinit();
    h.viewport = .{ .width = 180, .height = 28 };
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    const items = h.canvas.list.primitives.items;
    try std.testing.expectEqual(theme.color(.surface_high), items[0].rrect.color);
    try std.testing.expectEqual(theme.color(.primary), items[1].rrect.color);
}

test "Slider keeps rail and fill apart when a disabled role override is set" {
    var slider: Slider = .{ .value = 0.5, .enabled = false };
    var h = try phantom.testing.mount(std.testing.allocator, slider.widget());
    defer h.deinit();
    h.owner.default_theme.?.roles.disabled = geom.Color.rgb(0.4, 0.4, 0.4);
    var b = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try slider.widget().update(h.root, &b);
    h.viewport = .{ .width = 180, .height = 28 };
    try h.pump();
    const items = h.canvas.list.primitives.items;
    try std.testing.expect(!std.meta.eql(items[0].rrect.color, items[1].rrect.color));
}
