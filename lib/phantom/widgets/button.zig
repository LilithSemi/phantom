const std = @import("std");
const phantom = @import("../../phantom.zig");
const theme_mod = @import("../theme.zig");
const testing = @import("../testing.zig");
const tooltip_mod = @import("tooltip.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const Canvas = phantom.Canvas;
const Widget = phantom.Widget;
const Element = phantom.Element;
const RenderObject = phantom.RenderObject;
const BuildContext = phantom.BuildContext;
const pointer = phantom.pointer;

const RenderButton = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    child: ?*RenderObject = null,
    element: *Element = undefined,
    tooltip: ?*tooltip_mod.Tooltip = null,
    handlers: pointer.PointerHandlers,
    variant: Button.Variant,
    menu_item: bool = false,
    menu_expanded: ?bool = null,
    dialog_expanded: ?bool = null,
    option_selected: ?bool = null,
    autofocus: bool = false,
    column_header: ?phantom.semantics.ColumnHeader = null,
    tab: ?phantom.semantics.Tab = null,
    radio: ?phantom.semantics.Radio = null,
    disclosure: ?Button.Disclosure = null,
    on_key: ?*const fn (*anyopaque, phantom.input.KeyEvent) bool = null,
    on_focus: ?*const fn (*anyopaque) void = null,
    enabled: bool,
    on_tap: ?*const fn (*anyopaque) void,
    user_ctx: *anyopaque,
    base_color: geom.Color,
    hover_color: geom.Color,
    pressed_color: geom.Color,
    disabled_color: geom.Color,
    focus_color: geom.Color = undefined,
    focus_width: f32 = 0,
    radius: f32,
    /// Inherited by the label and icon below the button.
    content: theme_mod.ContentColor = .{ .color = .{}, .wrap = true, .overflow = .ellipsis },
    border_width: f32,
    physical_radius: f32 = 0,
    physical_border: f32 = 0,
    physical_focus: f32 = 0,
    hovered: bool = false,
    pressed: bool = false,
    focus_handlers: phantom.FocusHandlers = .{ .ctx = undefined },
    /// The copy of the config id that `focus_handlers.id` points at. Owned,
    /// because the config it comes from lives in the per-frame build arena.
    id: phantom.focus.OwnedId = .{},
    focused: bool = false,
    select_label: phantom.focus.OwnedId = .{},
    select_value: phantom.focus.OwnedId = .{},
    select_expanded: ?bool = null,

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderButton = @fieldParentPtr("base", base);
        if (self.tooltip) |tooltip| tooltip.scale = c.scale;
        self.physical_border = self.border_width * c.scale;
        self.physical_focus = self.focus_width * c.scale;
        const size = if (self.child) |ch| ch.layout(c) else c.constrain(geom.PhysicalSize.zero);
        self.physical_radius = @min(self.radius * c.scale, @min(size.width, size.height) / 2);
        return size;
    }

    fn paintColor(self: *RenderButton) geom.Color {
        if (!self.enabled) return self.disabled_color;
        if (self.pressed) return self.pressed_color;
        // A keyboard focus ring must be as visible as a mouse hover, or a keyboard
        // user cannot tell where the focus is, so focused shares the hover colour.
        if (self.hovered or self.focused) return self.hover_color;
        return self.base_color;
    }

    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderButton = @fieldParentPtr("base", base);
        const rect = geom.PhysicalRect.fromOriginSize(offset, base.size);
        const col = self.paintColor();
        if (self.border_width > 0) {
            if (self.enabled) {
                try cv.strokeRRectStates(rect, self.physical_radius, self.physical_border, col, self.hover_color, self.pressed_color);
            } else {
                try cv.strokeRRect(rect, self.physical_radius, self.physical_border, col);
            }
        } else {
            if (self.enabled) {
                try cv.fillRRectStates(rect, self.physical_radius, col, self.hover_color, self.pressed_color);
            } else {
                try cv.fillRRect(rect, self.physical_radius, col);
            }
        }
        if (self.enabled and self.focused and self.physical_focus > 0) {
            try cv.strokeRRect(rect, self.physical_radius, self.physical_focus, self.focus_color);
        }
        if (self.child) |ch| try ch.paint(cv, offset);
        if (self.tooltip) |tooltip| {
            const allowed = if (tooltip.owner.focus) |focus| focus.allowsInteraction(self.base.focus) else true;
            if (self.enabled and allowed) tooltip.offer(cv, self.element, rect);
        }
    }

    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderButton = @fieldParentPtr("base", base);
        self.dropTooltip();
        self.id.deinit(gpa);
        self.select_label.deinit(gpa);
        self.select_value.deinit(gpa);
        gpa.destroy(self);
    }

    fn dropTooltip(self: *RenderButton) void {
        if (self.tooltip) |tooltip| {
            tooltip.deinit();
            self.gpa.destroy(tooltip);
            self.tooltip = null;
        }
    }

    fn adopt(base: *RenderObject, child: ?*RenderObject) void {
        const self: *RenderButton = @fieldParentPtr("base", base);
        self.child = child;
    }

    fn enterThunk(ctx: *anyopaque, _: pointer.PointerEvent) void {
        const s: *RenderButton = @ptrCast(@alignCast(ctx));
        s.hovered = true;
        if (s.tooltip) |tooltip| tooltip.setHovered(true);
    }

    fn leaveThunk(ctx: *anyopaque, _: pointer.PointerEvent) void {
        const s: *RenderButton = @ptrCast(@alignCast(ctx));
        s.hovered = false;
        if (s.tooltip) |tooltip| tooltip.setHovered(false);
        s.pressed = false;
    }

    fn downThunk(ctx: *anyopaque, _: pointer.PointerEvent) void {
        const s: *RenderButton = @ptrCast(@alignCast(ctx));
        s.pressed = true;
        if (s.tooltip) |tooltip| _ = tooltip.dismiss();
    }

    fn upThunk(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const s: *RenderButton = @ptrCast(@alignCast(ctx));
        s.pressed = false;
        const o = s.base.origin;
        const sz = s.base.size;
        const inside = ev.position.x >= o.x and ev.position.x < o.x + sz.width and
            ev.position.y >= o.y and ev.position.y < o.y + sz.height;
        if (inside) if (s.on_tap) |f| f(s.user_ctx);
    }

    /// Enter and Space operate a button. This matches what a screen reader user and a
    /// keyboard user expect from a button on every other platform.
    fn onKey(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
        const self: *RenderButton = @ptrCast(@alignCast(ctx));
        if (ev.action == .release) return false;
        // A modifier held means the user is reaching for a shortcut and not pressing
        // this button, so only the bare key activates.
        if (!ev.mods.none()) return false;
        if (!self.enabled) return false;
        if (ev.keysym == .escape) if (self.tooltip) |tooltip| {
            if (tooltip.dismiss()) return true;
        };
        if (self.on_key) |callback| if (callback(self.user_ctx, ev)) return true;
        const space = phantom.input.Keysym.fromCodepoint(' ');
        const is_activate = ev.keysym == .enter or ev.keysym == space;
        if (!is_activate) return false;
        if (self.tooltip) |tooltip| _ = tooltip.dismiss();
        if (self.on_tap) |f| f(self.user_ctx);
        return true;
    }

    fn onFocusChange(ctx: *anyopaque, focused: bool) void {
        const self: *RenderButton = @ptrCast(@alignCast(ctx));
        self.focused = focused;
        if (self.tooltip) |tooltip| tooltip.setFocused(focused);
        if (focused) if (self.on_focus) |callback| callback(self.user_ctx);
    }

    fn activateAccessible(ctx: *anyopaque) void {
        const self: *RenderButton = @ptrCast(@alignCast(ctx));
        if (self.tooltip) |tooltip| _ = tooltip.dismiss();
        if (self.enabled) if (self.on_tap) |tap| tap(self.user_ctx);
    }

    /// A disabled button must not join the Tab order, the same way it is skipped by
    /// a pointer hit test: nothing happens when it is reached, and a keyboard user
    /// deserves the same "this control is unavailable" signal a mouse user gets for
    /// free from the cursor never landing on it.
    fn isAvailable(ctx: *anyopaque) bool {
        const self: *RenderButton = @ptrCast(@alignCast(ctx));
        return self.enabled;
    }

    fn installHandlers(self: *RenderButton, autofocus_pending: bool) void {
        if (self.enabled) {
            self.handlers = .{
                .ctx = self,
                .on_down = downThunk,
                .on_up = upThunk,
                .on_enter = enterThunk,
                .on_leave = leaveThunk,
            };
            self.base.pointer = &self.handlers;
        } else {
            self.base.pointer = null;
        }
        self.focus_handlers = .{
            .ctx = self,
            .on_key = onKey,
            .on_focus_change = onFocusChange,
            .available = isAvailable,
            .node = &self.base,
            .id = self.id.text,
            .autofocus_pending = autofocus_pending,
        };
        self.base.focus = &self.focus_handlers;
        self.base.semantics = .{
            .role = if (self.radio != null) .radio_button else if (self.tab != null) .tab else if (self.column_header != null) .column_header else if (self.option_selected != null) .option else if (self.menu_item) .menu_item else .button,
            .name = self.select_label.text orelse "",
            .value = self.select_value.text orelse "",
            .has_menu = self.menu_expanded != null,
            .has_dialog = self.dialog_expanded != null,
            .has_listbox = self.select_expanded != null,
            .disabled = !self.enabled,
            .header = self.column_header,
            .tab = self.tab,
            .expanded = if (self.disclosure) |disclosure| disclosure.expanded else self.select_expanded orelse self.menu_expanded orelse self.dialog_expanded,
            .disclosure_id = if (self.disclosure) |disclosure| disclosure.id else null,
            .radio_index = if (self.radio) |radio| radio.index else null,
            .checked = if (self.radio) |radio| radio.checked else false,
            .selected = if (self.tab) |tab| tab.selected else self.option_selected,
            .activate = if (self.on_tap != null) activateAccessible else null,
            .context = self,
        };
    }
};

pub const Button = struct {
    /// `primary` is filled, `tonal` uses the secondary container, `secondary` is an
    /// outline and `text` has no fill until hovered.
    pub const Variant = enum { primary, tonal, secondary, text };
    pub const Disclosure = struct { id: phantom.semantics.Id, expanded: bool };
    pub const SelectTrigger = struct { label: []const u8, value: []const u8, expanded: bool };

    variant: Variant = .primary,
    /// Expose this button as an item of an enclosing menu.
    menu_item: bool = false,
    option_selected: ?bool = null,
    autofocus: bool = false,
    select_trigger: ?SelectTrigger = null,
    menu_expanded: ?bool = null,
    dialog_expanded: ?bool = null,
    column_header: ?phantom.semantics.ColumnHeader = null,
    tab: ?phantom.semantics.Tab = null,
    radio: ?phantom.semantics.Radio = null,
    disclosure: ?Disclosure = null,
    on_key: ?*const fn (*anyopaque, phantom.input.KeyEvent) bool = null,
    on_focus: ?*const fn (*anyopaque) void = null,
    padding: phantom.LogicalEdgeInsets = phantom.LogicalEdgeInsets.symmetric(24, 12),
    /// Corner radius in logical units. A pill from the theme shape when unset.
    radius: ?f32 = null,
    enabled: bool = true,
    on_tap: ?*const fn (*anyopaque) void = null,
    ctx: *anyopaque = undefined,
    /// Accessible name for a button whose child is an icon or a short symbol.
    label: ?[]const u8 = null,
    /// A name the application can move the focus to. See `FocusManager.focusById`.
    id: ?[]const u8 = null,
    /// A visual label shown on hover and focus. Give the child its accessible name separately.
    tooltip: ?[]const u8 = null,
    child: Widget,

    const vtable = Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const Button) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn colorsFor(self: *const Button, bctx: *BuildContext, anchor: ?*Element, ro: *RenderButton) !void {
        const theme = phantom.inheritedOf(anchor, theme_mod.ThemeData) orelse theme_mod.defaultTheme(bctx.owner);
        ro.variant = self.variant;
        ro.menu_item = self.menu_item;
        ro.menu_expanded = self.menu_expanded;
        ro.dialog_expanded = self.dialog_expanded;
        ro.option_selected = self.option_selected;
        try ro.select_label.set(ro.gpa, if (self.select_trigger) |select| select.label else self.label);
        try ro.select_value.set(ro.gpa, if (self.select_trigger) |select| select.value else null);
        ro.select_expanded = if (self.select_trigger) |select| select.expanded else null;
        const pending = self.enabled and (ro.focus_handlers.autofocus_pending or (self.autofocus and !ro.autofocus));
        ro.autofocus = self.autofocus;
        ro.column_header = self.column_header;
        ro.tab = self.tab;
        ro.radio = self.radio;
        ro.disclosure = self.disclosure;
        ro.on_key = self.on_key;
        ro.on_focus = self.on_focus;
        ro.enabled = self.enabled;
        ro.on_tap = self.on_tap;
        ro.user_ctx = self.ctx;
        ro.radius = self.radius orelse if (theme.controls.radius != (theme_mod.ControlStyle{}).radius) theme.controls.radius else theme.shape.full;
        ro.focus_color = if (self.variant == .primary and theme.roles.focus == null) theme.onPrimaryFill() else theme.color(.focus);
        ro.focus_width = theme.controls.focus_width;
        ro.content.wrap_slack = self.padding.right;
        const on_surface = theme.color(.on_surface);
        const clear: geom.Color = .{ .r = on_surface.r, .g = on_surface.g, .b = on_surface.b, .a = 0 };
        const hovered: theme_mod.State = .{ .hovered = true };
        const pressed: theme_mod.State = .{ .pressed = true };
        ro.disabled_color = if (self.variant == .text) clear else theme.roles.disabled orelse switch (self.variant) {
            .primary, .tonal => theme_mod.stateFill(on_surface, on_surface, .{ .disabled = true }),
            .secondary => theme_mod.stateContent(on_surface, .{ .disabled = true }),
            .text => unreachable,
        };
        switch (self.variant) {
            .primary, .tonal => {
                const filled = self.variant == .primary;
                const base = if (filled) theme.primaryFill() else theme.color(.secondary_container);
                const on = if (filled) theme.onPrimaryFill() else theme.color(.on_secondary_container);
                ro.border_width = 0;
                ro.base_color = base;
                ro.content.color = on;
                ro.hover_color = theme_mod.stateFill(base, on, hovered);
                ro.pressed_color = theme_mod.stateFill(base, on, pressed);
            },
            .secondary => {
                const border = theme.roles.border orelse theme.color(.outline);
                const on = theme.color(.primary);
                ro.border_width = 1;
                ro.base_color = border;
                ro.content.color = on;
                ro.hover_color = theme_mod.stateFill(border, on, hovered);
                ro.pressed_color = theme_mod.stateFill(border, on, pressed);
            },
            .text => {
                ro.border_width = 0;
                ro.base_color = clear;
                ro.content.color = on_surface;
                ro.hover_color = theme_mod.stateFill(clear, on_surface, hovered);
                ro.pressed_color = theme_mod.stateFill(clear, on_surface, pressed);
            },
        }
        if (!self.enabled) ro.content.color = theme_mod.stateContent(on_surface, .{ .disabled = true });
        ro.installHandlers(pending);
    }

    fn syncTooltip(self: *const Button, el: *Element, b: *BuildContext, ro: *RenderButton) !void {
        const message = self.tooltip orelse "";
        if (message.len == 0 or !self.enabled) {
            ro.dropTooltip();
            return el.updateChildren(&.{}, b);
        }
        const theme = phantom.inheritedOf(el.parent, theme_mod.ThemeData) orelse theme_mod.defaultTheme(b.owner);
        try el.updateChildren(&.{tooltip_mod.surface(b, theme, message)}, b);
        if (el.children.items.len == 0) return;
        const visual = el.children.items[0];
        visual.inert = true;
        const tooltip = ro.tooltip orelse start: {
            const tooltip = try ro.gpa.create(tooltip_mod.Tooltip);
            tooltip.init(b.owner);
            ro.tooltip = tooltip;
            break :start tooltip;
        };
        tooltip.visual = visual.renderObject();
        tooltip.setDuration(theme.motion.duration(theme.motion.control_duration));
        tooltip.setFocused(ro.focused);
        tooltip.setHovered(ro.hovered);
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const Button = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const ro = try gpa.create(RenderButton);
        ro.* = .{
            .base = .{
                .layoutFn = RenderButton.layoutFn,
                .paintFn = RenderButton.paintFn,
                .destroyFn = RenderButton.destroyFn,
                .adoptChildFn = RenderButton.adopt,
            },
            .gpa = gpa,
            .handlers = .{ .ctx = undefined },
            .variant = self.variant,
            .enabled = self.enabled,
            .on_tap = self.on_tap,
            .user_ctx = self.ctx,
            .base_color = geom.Color{},
            .hover_color = geom.Color{},
            .pressed_color = geom.Color{},
            .disabled_color = geom.Color{},
            .radius = 4,
            .border_width = 0,
        };
        const el = blk: {
            errdefer ro.base.destroy(gpa);
            try ro.id.set(gpa, self.id);
            try self.colorsFor(bctx, parent, ro);
            break :blk try gpa.create(Element);
        };
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(Button),
            .render_object = &ro.base,
            .inherited_id = phantom.typeId(theme_mod.ContentColor),
            .inherited_data = &ro.content,
            .depth = phantom.widget.depthOf(parent),
        };
        errdefer el.deinit(gpa);
        ro.element = el;
        try self.syncTooltip(el, bctx, ro);
        const pad = bctx.new(phantom.Padding{
            .insets = self.padding,
            .child = self.child,
        });
        el.child = try el.updateChild(null, pad.widget(), bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const Button = @ptrCast(@alignCast(ptr));
        const ro: *RenderButton = @fieldParentPtr("base", el.render_object.?);
        try ro.id.set(ro.gpa, self.id);
        try self.colorsFor(bctx, el.parent, ro);
        try self.syncTooltip(el, bctx, ro);
        const pad = bctx.new(phantom.Padding{
            .insets = self.padding,
            .child = self.child,
        });
        el.child = try el.updateChild(el.child, pad.widget(), bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
    }
};

fn firstRRect(list: phantom.display_list.DisplayList) ?phantom.display_list.RRect {
    for (list.primitives.items) |p| switch (p) {
        .rrect => |r| return r,
        else => {},
    };
    return null;
}

fn paintedButton(gpa: std.mem.Allocator, owner: *phantom.BuildOwner, button: Button, canvas: *phantom.Canvas) !*Element {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = owner };
    const el = try button.widget().mount(&bctx, null);
    _ = el.renderObject().?.layout(phantom.BoxConstraints.tight(.{ .width = 200, .height = 80 }));
    try el.renderObject().?.paint(canvas, phantom.PhysicalOffset.zero);
    return el;
}

test "Button variants take their fill and state colors from the tonal roles" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    const theme = theme_mod.defaultTheme(&owner);
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };

    const filled = theme.color(.primary);
    const tonal = theme.color(.secondary_container);
    const cases = [_]struct { variant: Button.Variant, base: geom.Color, on: geom.Color, stroke: bool }{
        .{ .variant = .primary, .base = filled, .on = theme.color(.on_primary), .stroke = false },
        .{ .variant = .tonal, .base = tonal, .on = theme.color(.on_secondary_container), .stroke = false },
        .{ .variant = .secondary, .base = theme.color(.outline), .on = theme.color(.primary), .stroke = true },
    };
    for (cases) |case| {
        var canvas = phantom.Canvas.init(gpa);
        defer canvas.deinit();
        const el = try paintedButton(gpa, &owner, .{ .variant = case.variant, .child = leaf.widget() }, &canvas);
        defer el.deinit(gpa);
        const rr = firstRRect(canvas.list) orelse return error.NoRRect;
        try std.testing.expectEqual(case.base, rr.color);
        try std.testing.expectEqual(theme_mod.stateFill(case.base, case.on, .{ .hovered = true }), rr.hover_color.?);
        try std.testing.expectEqual(theme_mod.stateFill(case.base, case.on, .{ .pressed = true }), rr.active_color.?);
        try std.testing.expectEqual(case.stroke, rr.stroke_width > 0);
    }
}

test "Button defaults to a pill and clamps the radius to half the height" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    const el = try paintedButton(gpa, &owner, .{ .child = leaf.widget() }, &canvas);
    defer el.deinit(gpa);
    const rr = firstRRect(canvas.list) orelse return error.NoRRect;
    try std.testing.expectEqual(@as(f32, 40), rr.radius);

    var square = phantom.Canvas.init(gpa);
    defer square.deinit();
    const el2 = try paintedButton(gpa, &owner, .{ .radius = 8, .child = leaf.widget() }, &square);
    defer el2.deinit(gpa);
    try std.testing.expectEqual(@as(f32, 8), (firstRRect(square.list) orelse return error.NoRRect).radius);
}

test "Button text variant is clear until hovered and a disabled button uses the faded on_surface" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    const theme = theme_mod.defaultTheme(&owner);
    const on_surface = theme.color(.on_surface);
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };

    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    const el = try paintedButton(gpa, &owner, .{ .variant = .text, .child = leaf.widget() }, &canvas);
    defer el.deinit(gpa);
    const rr = firstRRect(canvas.list) orelse return error.NoRRect;
    try std.testing.expectEqual(@as(f32, 0), rr.color.a);
    try std.testing.expectApproxEqAbs(@as(f32, 0.08), rr.hover_color.?.a, 0.0001);
    try std.testing.expectEqual(on_surface.r, rr.hover_color.?.r);

    var off = phantom.Canvas.init(gpa);
    defer off.deinit();
    const el2 = try paintedButton(gpa, &owner, .{ .enabled = false, .child = leaf.widget() }, &off);
    defer el2.deinit(gpa);
    const dr = firstRRect(off.list) orelse return error.NoRRect;
    try std.testing.expectEqual(theme_mod.stateFill(on_surface, on_surface, .{ .disabled = true }), dr.color);

    var off_outline = phantom.Canvas.init(gpa);
    defer off_outline.deinit();
    const el3 = try paintedButton(gpa, &owner, .{ .variant = .secondary, .enabled = false, .child = leaf.widget() }, &off_outline);
    defer el3.deinit(gpa);
    const orr = firstRRect(off_outline.list) orelse return error.NoRRect;
    try std.testing.expectEqual(theme_mod.stateContent(on_surface, .{ .disabled = true }), orr.color);
}

test "Button role overrides win over the tonal roles" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    _ = theme_mod.defaultTheme(&owner);
    const action = geom.Color.rgb(1, 0, 0);
    const edge = geom.Color.rgb(0, 1, 0);
    const dim = geom.Color.rgb(0, 0, 1);
    owner.default_theme.?.roles.primary_action = action;
    owner.default_theme.?.roles.border = edge;
    owner.default_theme.?.roles.disabled = dim;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };

    var a = phantom.Canvas.init(gpa);
    defer a.deinit();
    const el = try paintedButton(gpa, &owner, .{ .child = leaf.widget() }, &a);
    defer el.deinit(gpa);
    try std.testing.expectEqual(action, (firstRRect(a.list) orelse return error.NoRRect).color);

    var b = phantom.Canvas.init(gpa);
    defer b.deinit();
    const el2 = try paintedButton(gpa, &owner, .{ .variant = .secondary, .child = leaf.widget() }, &b);
    defer el2.deinit(gpa);
    try std.testing.expectEqual(edge, (firstRRect(b.list) orelse return error.NoRRect).color);

    var c = phantom.Canvas.init(gpa);
    defer c.deinit();
    const el3 = try paintedButton(gpa, &owner, .{ .enabled = false, .child = leaf.widget() }, &c);
    defer el3.deinit(gpa);
    try std.testing.expectEqual(dim, (firstRRect(c.list) orelse return error.NoRRect).color);
}

test "Button primary enabled: first display-list primitive is a filled rrect in the primary role with state layer hover and active colors" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };
    var font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    var label = phantom.Text{ .text = "OK", .font = &font, .size = 14, .color = geom.Color.rgb(1, 1, 1) };
    var b = Button{ .variant = .primary, .child = label.widget() };
    const el = try b.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    _ = el.renderObject().?.layout(phantom.BoxConstraints.tight(.{ .width = 200, .height = 80 }));
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try el.renderObject().?.paint(&canvas, phantom.PhysicalOffset.zero);

    const prims = canvas.list.primitives.items;
    try std.testing.expect(prims.len >= 1);
    const rr = prims[0].rrect;

    const blue = theme_mod.defaultTheme(&owner).color(.primary);
    try std.testing.expectApproxEqAbs(blue.r, rr.color.r, 0.01);
    try std.testing.expectApproxEqAbs(blue.g, rr.color.g, 0.01);
    try std.testing.expectApproxEqAbs(blue.b, rr.color.b, 0.01);
    try std.testing.expectEqual(@as(f32, 0), rr.stroke_width);

    const expected_hover = theme_mod.stateFill(blue, theme_mod.defaultTheme(&owner).color(.on_primary), .{ .hovered = true });
    const expected_active = theme_mod.stateFill(blue, theme_mod.defaultTheme(&owner).color(.on_primary), .{ .pressed = true });
    try std.testing.expect(rr.hover_color != null);
    try std.testing.expect(rr.active_color != null);
    try std.testing.expectApproxEqAbs(expected_hover.r, rr.hover_color.?.r, 0.01);
    try std.testing.expectApproxEqAbs(expected_hover.g, rr.hover_color.?.g, 0.01);
    try std.testing.expectApproxEqAbs(expected_active.r, rr.active_color.?.r, 0.01);
    try std.testing.expectApproxEqAbs(expected_active.g, rr.active_color.?.g, 0.01);
}

test "Button secondary uses the theme outline and moves its hover color toward primary" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };
    var font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    var label = phantom.Text{ .text = "OK", .font = &font, .size = 14, .color = geom.Color.rgb(0, 0, 0) };
    var b = Button{ .variant = .secondary, .child = label.widget() };
    const el = try b.widget().mount(&bctx, null);
    defer el.deinit(gpa);

    _ = el.renderObject().?.layout(phantom.BoxConstraints.tight(.{ .width = 200, .height = 80 }));
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try el.renderObject().?.paint(&canvas, phantom.PhysicalOffset.zero);

    const prims = canvas.list.primitives.items;
    try std.testing.expect(prims.len >= 1);
    const rr = prims[0].rrect;

    try std.testing.expect(rr.stroke_width > 0);
    const theme = theme_mod.defaultTheme(&owner);
    try std.testing.expectEqual(theme.color(.outline), rr.color);
    try std.testing.expectEqual(theme_mod.stateFill(theme.color(.outline), theme.color(.primary), .{ .hovered = true }), rr.hover_color.?);
}

test "Button enabled installs handlers; disabled installs none and paints plain rrect" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };
    var font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    {
        var label = phantom.Text{ .text = "X", .font = &font, .size = 14, .color = geom.Color.rgb(1, 1, 1) };
        var b = Button{ .enabled = true, .child = label.widget() };
        const el = try b.widget().mount(&bctx, null);
        defer el.deinit(gpa);
        const ro = el.renderObject().?;
        _ = ro.layout(phantom.BoxConstraints.tight(.{ .width = 100, .height = 50 }));
        var canvas = phantom.Canvas.init(gpa);
        defer canvas.deinit();
        try ro.paint(&canvas, phantom.PhysicalOffset.zero);
        try std.testing.expect(ro.pointer != null);
        const h = ro.pointer.?;
        try std.testing.expect(h.on_enter != null);
        try std.testing.expect(h.on_leave != null);
        try std.testing.expect(h.on_down != null);
        try std.testing.expect(h.on_up != null);
    }

    arena.deinit();
    arena = std.heap.ArenaAllocator.init(gpa);
    bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };

    {
        var label = phantom.Text{ .text = "X", .font = &font, .size = 14, .color = geom.Color.rgb(1, 1, 1) };
        var b = Button{ .enabled = false, .child = label.widget() };
        const el = try b.widget().mount(&bctx, null);
        defer el.deinit(gpa);
        const ro = el.renderObject().?;
        _ = ro.layout(phantom.BoxConstraints.tight(.{ .width = 100, .height = 50 }));
        var canvas = phantom.Canvas.init(gpa);
        defer canvas.deinit();
        try ro.paint(&canvas, phantom.PhysicalOffset.zero);
        try std.testing.expect(ro.pointer == null);
        const prims = canvas.list.primitives.items;
        try std.testing.expect(prims.len >= 1);
        const rr = prims[0].rrect;
        try std.testing.expect(rr.hover_color == null);
        try std.testing.expect(rr.active_color == null);
    }
}

// `Button.child` is required and has no default, so every test needs a leaf.
// `ColoredBox` is the leaf widget in this codebase: one colour, no child.
test "Enter on a focused button fires the tap callback" {
    const gpa = std.testing.allocator;
    const Counter = struct {
        var count: u32 = 0;
        fn onTap(_: *anyopaque) void {
            count += 1;
        }
    };
    Counter.count = 0;

    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var dummy: u8 = 0;
    var b = Button{ .on_tap = Counter.onTap, .ctx = &dummy, .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    const ro = h.root.renderObject().?;
    const handlers = findFocus(ro) orelse return error.NoFocusHandlers;
    _ = handlers.on_key.?(handlers.ctx, .{ .keysym = .enter });
    try std.testing.expectEqual(@as(u32, 1), Counter.count);
}

test "Space on a focused button fires the tap callback" {
    const gpa = std.testing.allocator;
    const Counter = struct {
        var count: u32 = 0;
        fn onTap(_: *anyopaque) void {
            count += 1;
        }
    };
    Counter.count = 0;

    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var dummy: u8 = 0;
    var b = Button{ .on_tap = Counter.onTap, .ctx = &dummy, .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    const handlers = findFocus(h.root.renderObject().?) orelse return error.NoFocusHandlers;
    _ = handlers.on_key.?(handlers.ctx, .{ .keysym = phantom.input.Keysym.fromCodepoint(' ') });
    try std.testing.expectEqual(@as(u32, 1), Counter.count);
}

test "a key the button does not use is not consumed" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var b = Button{ .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    const handlers = findFocus(h.root.renderObject().?) orelse return error.NoFocusHandlers;
    try std.testing.expect(!handlers.on_key.?(handlers.ctx, .{ .keysym = phantom.input.Keysym.fromCodepoint('q') }));
}

test "Enter with a modifier held does not fire the tap callback" {
    // A modifier held means the user is reaching for a shortcut, not pressing this
    // button, so only the bare key may activate it.
    const gpa = std.testing.allocator;
    const Counter = struct {
        var count: u32 = 0;
        fn onTap(_: *anyopaque) void {
            count += 1;
        }
    };
    Counter.count = 0;

    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var dummy: u8 = 0;
    var b = Button{ .on_tap = Counter.onTap, .ctx = &dummy, .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    const handlers = findFocus(h.root.renderObject().?) orelse return error.NoFocusHandlers;
    try std.testing.expect(!handlers.on_key.?(handlers.ctx, .{ .keysym = .enter, .mods = .{ .ctrl = true } }));
    try std.testing.expectEqual(@as(u32, 0), Counter.count);
}

test "Enter on a disabled focused button does not fire the tap callback" {
    // A disabled button ignores the keyboard for the same reason it ignores a
    // click, so the enabled check belongs on the key path too.
    const gpa = std.testing.allocator;
    const Counter = struct {
        var count: u32 = 0;
        fn onTap(_: *anyopaque) void {
            count += 1;
        }
    };
    Counter.count = 0;

    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var dummy: u8 = 0;
    var b = Button{ .enabled = false, .on_tap = Counter.onTap, .ctx = &dummy, .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    const handlers = findFocus(h.root.renderObject().?) orelse return error.NoFocusHandlers;
    try std.testing.expect(!handlers.on_key.?(handlers.ctx, .{ .keysym = .enter }));
    try std.testing.expectEqual(@as(u32, 0), Counter.count);
}

test "a disabled button leaves the traversal order, and rejoins when re-enabled" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var b = Button{ .enabled = true, .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    try mgr.collect(gpa, h.root);
    try std.testing.expectEqual(@as(usize, 1), mgr.order.items.len);

    // Flip to disabled through an update (the button stays mounted; this is the
    // `enabled` field changing between rebuilds, not a remount) and recollect.
    var leaf2 = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var disabled = Button{ .enabled = false, .child = leaf2.widget() };
    var bctx = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try disabled.widget().update(h.root, &bctx);
    try mgr.collect(gpa, h.root);
    try std.testing.expectEqual(@as(usize, 0), mgr.order.items.len);

    // Flip back to enabled and recollect: it must rejoin the order.
    var leaf3 = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var enabled_again = Button{ .enabled = true, .child = leaf3.widget() };
    try enabled_again.widget().update(h.root, &bctx);
    try mgr.collect(gpa, h.root);
    try std.testing.expectEqual(@as(usize, 1), mgr.order.items.len);
}

test "disabling a focused button clears its focused state so a stale ring cannot return" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var b = Button{ .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    try mgr.collect(gpa, h.root);
    mgr.focusNext();

    const ro: *RenderButton = @fieldParentPtr("base", h.root.renderObject().?);
    try std.testing.expect(ro.focused);

    var leaf2 = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var disabled = Button{ .enabled = false, .child = leaf2.widget() };
    var bctx = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try disabled.widget().update(h.root, &bctx);
    // Recollect drops the now-unavailable button from `order`, which must also fire
    // on_focus_change(false), or `focused` stays stale true and a re-enabled button
    // would show a ring before Tab ever reaches it again.
    try mgr.collect(gpa, h.root);

    try std.testing.expect(mgr.current == null);
    try std.testing.expect(!ro.focused);
}

test "gaining focus paints an outline button ring in the focus role" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var b = Button{ .variant = .secondary, .child = leaf.widget() };
    var h = try testing.mount(gpa, b.widget());
    defer h.deinit();

    const handlers = findFocus(h.root.renderObject().?) orelse return error.NoFocusHandlers;
    handlers.on_focus_change.?(handlers.ctx, true);
    try h.pump();
    const theme = theme_mod.defaultTheme(h.owner);
    const outline = h.canvas.list.primitives.items[1].rrect;
    try std.testing.expectEqual(theme.color(.focus), outline.color);
    try std.testing.expectEqual(theme.controls.focus_width, outline.stroke_width);
    // The focused state must reach the display list as a different colour than the
    // resting state, or the user cannot see where the focus is.
    const focused_color = firstRRectColor(h.canvas.list) orelse return error.NoRRect;
    handlers.on_focus_change.?(handlers.ctx, false);
    try h.pump();
    const resting_color = firstRRectColor(h.canvas.list) orelse return error.NoRRect;
    try std.testing.expect(focused_color.r != resting_color.r or
        focused_color.g != resting_color.g or
        focused_color.b != resting_color.b);
}

fn findFocus(ro: *RenderObject) ?*phantom.FocusHandlers {
    if (ro.focus) |h| return h;
    return null;
}

fn firstRRectColor(list: phantom.display_list.DisplayList) ?geom.Color {
    for (list.primitives.items) |p| {
        switch (p) {
            .rrect => |r| return r.color,
            else => {},
        }
    }
    return null;
}

test "Button tap fires on_tap via down+up in bounds" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = &owner };
    var font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    var taps: u32 = 0;
    var label = phantom.Text{ .text = "+", .font = &font, .size = 24, .color = geom.Color.rgb(1, 1, 1) };
    var b = Button{ .ctx = &taps, .on_tap = struct {
        fn f(ctx: *anyopaque) void {
            const c: *u32 = @ptrCast(@alignCast(ctx));
            c.* += 1;
        }
    }.f, .child = label.widget() };
    const el = try b.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    const ro = el.renderObject().?;
    _ = ro.layout(phantom.BoxConstraints.tight(.{ .width = 200, .height = 80 }));
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    try ro.paint(&canvas, phantom.PhysicalOffset.zero);
    try std.testing.expect(ro.pointer != null);
    var d = phantom.input.Dispatcher{};
    d.down(el, .{ .x = 20, .y = 20 });
    d.up(el, .{ .x = 20, .y = 20 });
    try std.testing.expectEqual(@as(u32, 1), taps);
}

test "button tooltip uses a hover delay, survives pointer travel, and leaves focus on Escape" {
    const icon = phantom.Icon{ .id = .menu, .label = "Navigation" };
    const button = Button{ .id = "opener", .tooltip = "Open navigation", .child = icon.widget() };
    const center = phantom.Center(.{ .child = button.widget() });
    var h = try testing.mount(std.testing.allocator, center.widget());
    defer h.deinit();
    try h.collectFocus();
    try h.pump();
    try h.moveAt(.{ .x = 400, .y = 300 });
    h.owner.scheduler.tick(0);
    h.owner.scheduler.tick(499 * std.time.ns_per_ms);
    try h.pump();
    try std.testing.expect(h.focus.tooltip == null);
    h.owner.scheduler.tick(500 * std.time.ns_per_ms);
    h.owner.scheduler.tick(std.time.ns_per_s);
    try h.pump();
    const tooltip = h.focus.tooltip orelse return error.TooltipNotShown;
    try std.testing.expectEqual(@as(f32, 1), tooltip.opacity.value);
    const surface = tooltip.hover_bounds.?;
    try h.moveAt(.{ .x = surface.x + 2, .y = surface.y + surface.height - 2 });
    try std.testing.expect(tooltip.shown);
    try std.testing.expect(tooltip.surface_hovered);
    try std.testing.expect(phantom.input.hitTest(h.root, .{ .x = surface.x + 2, .y = surface.y + surface.height - 2 }) == null);

    try std.testing.expect(h.focus.focusById("opener"));
    try h.pump();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .escape }));
    try h.pump();
    try std.testing.expectEqualStrings("opener", h.focus.focusedId().?);
    try std.testing.expect(h.focus.tooltip == null);
    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqualStrings("Navigation", nodes[0].properties.name);

    try h.moveAt(.zero);
    h.focus.clear();
    h.owner.default_theme.?.motion.reduce_motion = true;
    var b = BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try center.widget().update(h.root, &b);
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("opener"));
    try h.pump();
    const reduced_tooltip = h.focus.tooltip orelse return error.ReducedMotionTooltipNotShown;
    try std.testing.expectEqual(@as(f32, 1), reduced_tooltip.opacity.value);
    try std.testing.expect(!reduced_tooltip.opacity.isRunning());
    h.focus.clear();
    try h.pump();
    try std.testing.expect(h.focus.tooltip == null);
}

fn firstTextColor(list: phantom.display_list.DisplayList) ?geom.Color {
    for (list.primitives.items) |p| switch (p) {
        .text => |t| return t.color,
        else => {},
    };
    return null;
}

test "Button gives its label the content color of its variant and an explicit color still wins" {
    const gpa = std.testing.allocator;
    var plain = phantom.Text{ .text = "Go" };
    var explicit = phantom.Text{ .text = "Go", .color = geom.Color.rgb(1, 0, 0) };
    const cases = [_]struct { variant: Button.Variant, enabled: bool = true, fixed: bool = false, role: enum { on_primary, on_secondary_container, primary, on_surface, faded } }{
        .{ .variant = .primary, .role = .on_primary },
        .{ .variant = .tonal, .role = .on_secondary_container },
        .{ .variant = .secondary, .role = .primary },
        .{ .variant = .text, .role = .on_surface },
        .{ .variant = .primary, .enabled = false, .role = .faded },
        .{ .variant = .primary, .fixed = true, .role = .on_primary },
    };
    for (cases) |case| {
        const button = Button{ .variant = case.variant, .enabled = case.enabled, .child = if (case.fixed) explicit.widget() else plain.widget() };
        var h = try testing.mount(gpa, button.widget());
        defer h.deinit();
        h.viewport = .{ .width = 200, .height = 100 };
        try h.pump();
        const theme = theme_mod.defaultTheme(h.owner);
        const expected = if (case.fixed) geom.Color.rgb(1, 0, 0) else switch (case.role) {
            .on_primary => theme.color(.on_primary),
            .on_secondary_container => theme.color(.on_secondary_container),
            .primary => theme.color(.primary),
            .on_surface => theme.color(.on_surface),
            .faded => theme_mod.stateContent(theme.color(.on_surface), .{ .disabled = true }),
        };
        try std.testing.expectEqual(expected, firstTextColor(h.canvas.list) orelse return error.NoText);
    }
}

test "Button gives an Icon label its content color" {
    const gpa = std.testing.allocator;
    const icon = phantom.Icon{ .id = .menu, .label = "Menu" };
    const button = Button{ .child = icon.widget() };
    var h = try testing.mount(gpa, button.widget());
    defer h.deinit();
    h.viewport = .{ .width = 200, .height = 100 };
    try h.pump();
    const theme = theme_mod.defaultTheme(h.owner);
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .icon => |i| return try std.testing.expectEqual(theme.color(.on_primary), i.color),
        else => {},
    };
    return error.NoIcon;
}

test "the focus ring of a filled button is the on color so it shows against the fill" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    const button = Button{ .child = leaf.widget() };
    var h = try testing.mount(gpa, button.widget());
    defer h.deinit();
    const handlers = findFocus(h.root.renderObject().?) orelse return error.NoFocusHandlers;
    handlers.on_focus_change.?(handlers.ctx, true);
    try h.pump();
    const theme = theme_mod.defaultTheme(h.owner);
    const ring = h.canvas.list.primitives.items[1].rrect;
    try std.testing.expectEqual(theme.color(.on_primary), ring.color);
    try std.testing.expect(!std.meta.eql(ring.color, theme.color(.primary)));
}

test "a disabled text button stays clear even with a disabled role override" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    _ = theme_mod.defaultTheme(&owner);
    owner.default_theme.?.roles.disabled = geom.Color.rgb(0.4, 0.4, 0.4);
    var leaf = phantom.ColoredBox{ .color = geom.Color.rgb(0, 0, 1) };
    var canvas = phantom.Canvas.init(gpa);
    defer canvas.deinit();
    const el = try paintedButton(gpa, &owner, .{ .variant = .text, .enabled = false, .child = leaf.widget() }, &canvas);
    defer el.deinit(gpa);
    try std.testing.expectEqual(@as(f32, 0), (firstRRect(canvas.list) orelse return error.NoRRect).color.a);
}

test "a primary_action override alone gets a readable on color" {
    const gpa = std.testing.allocator;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    _ = theme_mod.defaultTheme(&owner);
    const light_fill = geom.Color.rgb(1, 1, 0.8);
    owner.default_theme.?.roles.primary_action = light_fill;
    const theme = &owner.default_theme.?;
    try std.testing.expectEqual(geom.Color.rgb(0, 0, 0), theme.onPrimaryFill());
    theme.roles.on_primary_action = geom.Color.rgb(1, 0, 0);
    try std.testing.expectEqual(geom.Color.rgb(1, 0, 0), theme.onPrimaryFill());
}

fn textRuns(list: phantom.display_list.DisplayList) usize {
    var n: usize = 0;
    for (list.primitives.items) |p| switch (p) {
        .text => n += 1,
        else => {},
    };
    return n;
}

fn rightmostGlyph(list: phantom.display_list.DisplayList) f32 {
    var right: f32 = 0;
    for (list.primitives.items) |p| switch (p) {
        .text => |t| for (t.glyphs) |g| {
            right = @max(right, t.origin.x + g.x);
        },
        else => {},
    };
    return right;
}

test "a long Button label wraps inside a 224 wide rail and the box stays inside the rail" {
    const gpa = std.testing.allocator;
    const label = phantom.Text{ .text = "New client-hosted session" };
    const button = Button{ .variant = .secondary, .padding = phantom.LogicalEdgeInsets.symmetric(12, 8), .child = label.widget() };
    const rail = phantom.SizedBox{
        .width = 224,
        .child = phantom.Column(.{ .children = &.{button.widget()} }).widget(),
    };
    var h = try testing.mount(gpa, rail.widget());
    defer h.deinit();
    h.viewport = .{ .width = 224, .height = 200 };
    try h.pump();
    const rr = firstRRect(h.canvas.list) orelse return error.NoRRect;
    try std.testing.expect(rr.rect.x + rr.rect.width <= 224);
    try std.testing.expect(textRuns(h.canvas.list) > 1);
    try std.testing.expect(rightmostGlyph(h.canvas.list) <= 224 - 12);
}

test "a short Button label stays on one line" {
    const gpa = std.testing.allocator;
    const label = phantom.Text{ .text = "Plan" };
    const button = Button{ .variant = .secondary, .child = label.widget() };
    var h = try testing.mount(gpa, button.widget());
    defer h.deinit();
    h.viewport = .{ .width = 224, .height = 200 };
    try h.pump();
    try std.testing.expectEqual(@as(usize, 1), textRuns(h.canvas.list));
}

fn railLabels(gpa: std.mem.Allocator, label: []const u8, rail: f32) !struct { lines: usize, broke: bool, shortened: bool } {
    const text = phantom.Text{ .text = label };
    const button = Button{ .variant = .secondary, .padding = phantom.LogicalEdgeInsets.symmetric(12, 8), .child = text.widget() };
    const row = phantom.Row(.{ .children = &.{
        (phantom.Expanded(.{ .child = button.widget() })).widget(),
        (phantom.Expanded(.{ .child = (phantom.Padding{ .insets = .{ .left = 8 }, .child = (phantom.Text{ .text = "" }).widget() }).widget() })).widget(),
    } });
    const box = phantom.SizedBox{ .width = rail, .child = row.widget() };
    var h = try testing.mount(gpa, box.widget());
    defer h.deinit();
    h.viewport = .{ .width = rail, .height = 200 };
    try h.pump();
    var n: usize = 0;
    var broke = false;
    var shortened = false;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| {
            n += 1;
            if (t.text.len < label.len and std.mem.indexOfScalar(u8, label, ' ') == null) shortened = true;
            const stem = std.mem.trimEnd(u8, t.text, ".\u{2026}");
            if (!std.mem.startsWith(u8, label, stem)) broke = true;
        },
        else => {},
    };
    return .{ .lines = n, .broke = broke, .shortened = shortened };
}

test "a one word label that only misses the padded width keeps its line" {
    const r = try railLabels(std.testing.allocator, "Sessions", 232);
    try std.testing.expectEqual(@as(usize, 1), r.lines);
    try std.testing.expect(!r.broke);
}

test "a label with spaces still wraps on spaces in a narrow box" {
    const r = try railLabels(std.testing.allocator, "New client-hosted session", 232);
    try std.testing.expect(r.lines > 1);
}

test "a word far wider than the box is cut with an ellipsis and not broken" {
    const r = try railLabels(std.testing.allocator, "Supercalifragilisticexpialidocious", 232);
    try std.testing.expectEqual(@as(usize, 1), r.lines);
    try std.testing.expect(r.shortened);
}
