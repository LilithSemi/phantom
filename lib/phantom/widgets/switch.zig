//! A compact boolean control with pointer and keyboard operation.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const theme_mod = phantom.theme;

const RenderSwitch = struct {
    base: phantom.RenderObject,
    owner: *phantom.BuildOwner,
    progress: phantom.Animation(f32),
    handlers: phantom.PointerHandlers = .{ .ctx = undefined },
    focus_handlers: phantom.FocusHandlers = .{ .ctx = undefined },
    label: phantom.focus.OwnedId = .{},
    value: bool,
    enabled: bool,
    focused: bool = false,
    width: f32,
    height: f32,
    scale: f32 = 1,
    active: geom.Color,
    inactive: geom.Color,
    knob: geom.Color,
    active_knob: geom.Color = undefined,
    disabled: geom.Color,
    disabled_knob: geom.Color = undefined,
    focus_color: geom.Color = undefined,
    focus_width: f32 = 0,
    on_changed: ?*const fn (*anyopaque, bool) void,
    user_ctx: *anyopaque,

    fn layoutFn(base: *phantom.RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderSwitch = @alignCast(@fieldParentPtr("base", base));
        self.scale = c.scale;
        return c.constrain(.{ .width = self.width * c.scale, .height = self.height * c.scale });
    }
    fn paintFn(base: *phantom.RenderObject, cv: *phantom.Canvas, origin: geom.PhysicalOffset) anyerror!void {
        const self: *RenderSwitch = @alignCast(@fieldParentPtr("base", base));
        const track = geom.PhysicalRect.fromOriginSize(origin, base.size);
        const t = self.progress.value;
        const color = if (!self.enabled) self.disabled else geom.Color.mix(self.inactive, self.active, t);
        try cv.fillRRect(track, track.height / 2, color);
        if (self.enabled and self.focused and self.focus_width > 0) {
            try cv.strokeRRect(track, track.height / 2, self.focus_width * self.scale, self.focus_color);
        }
        const inset = 3 * self.scale;
        const diameter = @max(0, track.height - inset * 2);
        const x = track.x + inset + @max(0, track.width - inset * 2 - diameter) * t;
        const knob = if (!self.enabled) self.disabled_knob else geom.Color.mix(self.knob, self.active_knob, t);
        try cv.fillRRect(.{ .x = x, .y = track.y + inset, .width = diameter, .height = diameter }, diameter / 2, knob);
    }
    fn animationChanged(ctx: *anyopaque) void {
        const self: *RenderSwitch = @ptrCast(@alignCast(ctx));
        self.owner.repaint = true;
    }

    fn destroyFn(base: *phantom.RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderSwitch = @alignCast(@fieldParentPtr("base", base));
        self.progress.deinit();
        self.label.deinit(gpa);
        gpa.destroy(self);
    }
    fn activate(self: *RenderSwitch) void {
        if (self.enabled) if (self.on_changed) |callback| callback(self.user_ctx, !self.value);
    }
    fn activateAccessible(ctx: *anyopaque) void {
        const self: *RenderSwitch = @ptrCast(@alignCast(ctx));
        self.activate();
    }
    fn up(ctx: *anyopaque, event: phantom.PointerEvent) void {
        const self: *RenderSwitch = @ptrCast(@alignCast(ctx));
        const o = self.base.origin;
        const s = self.base.size;
        if (event.position.x >= o.x and event.position.x < o.x + s.width and event.position.y >= o.y and event.position.y < o.y + s.height) self.activate();
    }
    fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
        const self: *RenderSwitch = @ptrCast(@alignCast(ctx));
        if (!self.enabled or event.action == .release or !event.mods.none()) return false;
        if (event.keysym != .enter and event.keysym != phantom.input.Keysym.fromCodepoint(' ')) return false;
        self.activate();
        return true;
    }
    fn focus(ctx: *anyopaque, value: bool) void {
        const self: *RenderSwitch = @ptrCast(@alignCast(ctx));
        self.focused = value;
    }
    fn available(ctx: *anyopaque) bool {
        return (@as(*RenderSwitch, @ptrCast(@alignCast(ctx)))).enabled;
    }
    fn install(self: *RenderSwitch) void {
        self.handlers = .{ .ctx = self, .on_up = up };
        self.base.pointer = if (self.enabled) &self.handlers else null;
        self.focus_handlers = .{ .ctx = self, .on_key = key, .on_focus_change = focus, .available = available, .node = &self.base };
        self.base.focus = &self.focus_handlers;
        self.base.semantics = .{
            .role = .switch_control,
            .name = self.label.text orelse "",
            .checked = self.value,
            .disabled = !self.enabled,
            .activate = if (self.on_changed != null) activateAccessible else null,
            .context = self,
        };
    }
};

pub const Switch = struct {
    value: bool,
    enabled: bool = true,
    width: f32 = 44,
    height: f32 = 24,
    /// Accessible name spoken by assistive technology.
    label: ?[]const u8 = null,
    on_changed: ?*const fn (*anyopaque, bool) void = null,
    ctx: *anyopaque = undefined,

    const vtable = phantom.Widget.VTable{ .mount = mount, .update = update };
    pub fn widget(self: *const Switch) phantom.Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn configure(self: *const Switch, b: *phantom.BuildContext, anchor: ?*phantom.Element, ro: *RenderSwitch) !void {
        try ro.label.set(b.owner.gpa, self.label);
        const theme = phantom.inheritedOf(anchor, phantom.ThemeData) orelse phantom.theme.defaultTheme(b.owner);
        const target: f32 = if (self.value) 1 else 0;
        const duration = if (self.enabled and ro.enabled) theme.motion.duration(theme.motion.control_duration) else 0;
        ro.progress.animateTo(b.owner.gpa, target, duration, .ease_out_cubic) catch ro.progress.jumpTo(target);
        ro.value = self.value;
        ro.enabled = self.enabled;
        ro.width = self.width;
        ro.height = self.height;
        ro.on_changed = self.on_changed;
        ro.user_ctx = self.ctx;
        const on_surface = theme.color(.on_surface);
        ro.active = theme.roles.primary_action orelse theme.color(.primary);
        ro.inactive = theme.color(.surface_high);
        ro.knob = theme.color(.outline);
        ro.active_knob = theme.roles.on_primary_action orelse theme.color(.on_primary);
        ro.disabled = theme.roles.disabled orelse theme_mod.stateFill(on_surface, on_surface, .{ .disabled = true });
        ro.disabled_knob = if (theme.roles.disabled) |d| geom.Color.mix(d, on_surface, 0.5) else theme_mod.stateContent(on_surface, .{ .disabled = true });
        ro.focus_color = theme.color(.focus);
        ro.focus_width = theme.controls.focus_width;
        ro.install();
    }
    fn mount(ptr: *const anyopaque, b: *phantom.BuildContext, parent: ?*phantom.Element) anyerror!*phantom.Element {
        const self: *const Switch = @ptrCast(@alignCast(ptr));
        const ro = try b.owner.gpa.create(RenderSwitch);
        errdefer b.owner.gpa.destroy(ro);
        ro.* = .{ .owner = b.owner, .progress = undefined, .base = .{ .layoutFn = RenderSwitch.layoutFn, .paintFn = RenderSwitch.paintFn, .destroyFn = RenderSwitch.destroyFn }, .value = self.value, .enabled = self.enabled, .width = self.width, .height = self.height, .active = undefined, .inactive = undefined, .knob = undefined, .disabled = undefined, .on_changed = self.on_changed, .user_ctx = self.ctx };
        ro.progress.init(&b.owner.scheduler, if (self.value) 1 else 0, ro, RenderSwitch.animationChanged);
        errdefer ro.progress.deinit();
        errdefer ro.label.deinit(b.owner.gpa);
        try self.configure(b, parent, ro);
        const el = try b.owner.gpa.create(phantom.Element);
        el.* = .{ .owner = b.owner, .parent = parent, .vtable = &vtable, .type_name = @typeName(Switch), .render_object = &ro.base, .depth = phantom.widget.depthOf(parent) };
        return el;
    }
    fn update(ptr: *const anyopaque, el: *phantom.Element, b: *phantom.BuildContext) anyerror!void {
        const self: *const Switch = @ptrCast(@alignCast(ptr));
        try self.configure(b, el.parent, @alignCast(@fieldParentPtr("base", el.render_object.?)));
    }
};

test "Switch toggles by pointer and disabled switches do not install a pointer handler" {
    const Changed = struct {
        value: ?bool = null,
        fn call(ctx: *anyopaque, value: bool) void {
            (@as(*@This(), @ptrCast(@alignCast(ctx)))).value = value;
        }
    };
    var changed = Changed{};
    var control = Switch{ .value = false, .on_changed = Changed.call, .ctx = &changed };
    var harness = try phantom.testing.mount(std.testing.allocator, control.widget());
    defer harness.deinit();
    harness.viewport = .{ .width = 44, .height = 24 };
    try harness.pump();
    var dispatcher = phantom.input.Dispatcher{};
    dispatcher.down(harness.root, .{ .x = 10, .y = 10 });
    dispatcher.up(harness.root, .{ .x = 10, .y = 10 });
    try std.testing.expectEqual(@as(?bool, true), changed.value);
    try std.testing.expect(harness.root.renderObject().?.pointer != null);
    const theme = phantom.theme.defaultTheme(harness.owner);
    const focus = harness.root.renderObject().?.focus.?;
    focus.on_focus_change.?(focus.ctx, true);
    try harness.pump();
    const outline = harness.canvas.list.primitives.items[1].rrect;
    try std.testing.expectEqual(theme.color(.focus), outline.color);
    try std.testing.expectEqual(theme.controls.focus_width, outline.stroke_width);

    var disabled = Switch{ .value = false, .enabled = false, .on_changed = Changed.call, .ctx = &changed };
    var disabled_harness = try phantom.testing.mount(std.testing.allocator, disabled.widget());
    defer disabled_harness.deinit();
    disabled_harness.viewport = .{ .width = 44, .height = 24 };
    try disabled_harness.pump();
    try std.testing.expectEqual(phantom.theme.stateFill(theme.color(.on_surface), theme.color(.on_surface), .{ .disabled = true }), disabled_harness.canvas.list.primitives.items[0].rrect.color);
    changed.value = null;
    dispatcher.down(disabled_harness.root, .{ .x = 10, .y = 10 });
    dispatcher.up(disabled_harness.root, .{ .x = 10, .y = 10 });
    try std.testing.expectEqual(@as(?bool, null), changed.value);
    try std.testing.expect(disabled_harness.root.renderObject().?.pointer == null);
}

test "Switch updates checked state immediately and snaps an active transition when motion is reduced" {
    const gpa = std.testing.allocator;
    var control: Switch = .{ .value = false };
    var h = try phantom.testing.mount(gpa, control.widget());
    defer h.deinit();
    h.viewport = .{ .width = 44, .height = 24 };
    try h.pump();
    var build_context = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    const knob = struct {
        fn x(harness: *const phantom.testing.Harness) f32 {
            const items = harness.canvas.list.primitives.items;
            return items[items.len - 1].rrect.rect.x;
        }
    }.x;
    const start = knob(&h);

    control.value = true;
    try control.widget().update(h.root, &build_context);
    try h.pump();
    try std.testing.expect(h.root.renderObject().?.semantics.?.checked);
    try std.testing.expectEqual(start, knob(&h));

    h.owner.scheduler.tick(0);
    h.owner.scheduler.tick(@divExact(h.owner.default_theme.?.motion.control_duration, 2));
    try h.pump();
    const in_flight = knob(&h);
    try std.testing.expect(in_flight > start);

    h.owner.default_theme.?.motion.reduce_motion = true;
    try control.widget().update(h.root, &build_context);
    try h.pump();
    try std.testing.expect(knob(&h) > in_flight);
    const render: *RenderSwitch = @alignCast(@fieldParentPtr("base", h.root.renderObject().?));
    try std.testing.expect(!render.progress.isRunning());
}

test "Switch track and thumb follow the primary and surface roles" {
    const gpa = std.testing.allocator;
    var off: Switch = .{ .value = false };
    var h = try phantom.testing.mount(gpa, off.widget());
    defer h.deinit();
    h.viewport = .{ .width = 44, .height = 24 };
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    const items = h.canvas.list.primitives.items;
    try std.testing.expectEqual(theme.color(.surface_high), items[0].rrect.color);
    try std.testing.expectEqual(theme.color(.outline), items[items.len - 1].rrect.color);

    var on: Switch = .{ .value = true };
    var h_on = try phantom.testing.mount(gpa, on.widget());
    defer h_on.deinit();
    h_on.viewport = .{ .width = 44, .height = 24 };
    try h_on.pump();
    const on_items = h_on.canvas.list.primitives.items;
    try std.testing.expectEqual(theme.color(.primary), on_items[0].rrect.color);
    try std.testing.expectEqual(theme.color(.on_primary), on_items[on_items.len - 1].rrect.color);
}

test "Switch keeps track and thumb apart when a disabled role override is set" {
    var control: Switch = .{ .value = false, .enabled = false };
    var h = try phantom.testing.mount(std.testing.allocator, control.widget());
    defer h.deinit();
    h.owner.default_theme.?.roles.disabled = geom.Color.rgb(0.4, 0.4, 0.4);
    var b = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try control.widget().update(h.root, &b);
    h.viewport = .{ .width = 44, .height = 24 };
    try h.pump();
    const items = h.canvas.list.primitives.items;
    try std.testing.expect(!std.meta.eql(items[0].rrect.color, items[items.len - 1].rrect.color));
}
