//! A visual label presented in the view's overlay after the trigger paints.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const placement = @import("anchored_panel.zig");

pub const Request = struct {
    tooltip: *Tooltip,
    anchor: phantom.PhysicalRect,
};

pub const Tooltip = struct {
    owner: *phantom.BuildOwner,
    visual: ?*phantom.RenderObject = null,
    delay: phantom.Ticker,
    opacity: phantom.Animation(f32) = undefined,
    duration: phantom.Ticker.Nanos = 0,
    scale: f32 = 1,
    focused: bool = false,
    hovered: bool = false,
    surface_hovered: bool = false,
    blocked: bool = false,
    shown: bool = false,
    hover_bounds: ?phantom.PhysicalRect = null,
    last_anchor: ?phantom.PhysicalRect = null,

    pub fn init(self: *Tooltip, owner: *phantom.BuildOwner) void {
        self.* = .{ .owner = owner, .delay = .{ .scheduler = &owner.scheduler, .ctx = self, .on_tick = tick } };
        self.opacity.init(&owner.scheduler, 0, self, changed);
    }

    pub fn deinit(self: *Tooltip) void {
        if (self.owner.focus) |focus| {
            if (focus.tooltip == self) focus.tooltip = null;
        }
        self.delay.deinit();
        self.opacity.deinit();
    }

    fn changed(ctx: *anyopaque) void {
        const self: *Tooltip = @ptrCast(@alignCast(ctx));
        self.owner.repaint = true;
    }

    fn tick(ctx: *anyopaque, elapsed: phantom.Ticker.Nanos) void {
        const self: *Tooltip = @ptrCast(@alignCast(ctx));
        if (elapsed < 500 * std.time.ns_per_ms) return;
        self.delay.stop();
        self.present(true);
    }

    pub fn setDuration(self: *Tooltip, duration: phantom.Ticker.Nanos) void {
        self.duration = duration;
        if (duration == 0) self.opacity.jumpTo(if (self.shown) 1 else 0);
    }

    pub fn setFocused(self: *Tooltip, focused: bool) void {
        if (self.focused == focused) return;
        self.focused = focused;
        if (focused) self.blocked = false;
        self.refresh();
    }

    pub fn setHovered(self: *Tooltip, hovered: bool) void {
        if (self.hovered == hovered) return;
        self.hovered = hovered;
        if (hovered) self.blocked = false;
        self.refresh();
    }

    pub fn pointerMoved(self: *Tooltip, point: ?phantom.PhysicalOffset) void {
        const hovered = inside: {
            const p = point orelse break :inside false;
            const r = self.hover_bounds orelse break :inside false;
            break :inside p.x >= r.x and p.x < r.x + r.width and p.y >= r.y and p.y < r.y + r.height;
        };
        if (self.surface_hovered == hovered) return;
        self.surface_hovered = hovered;
        self.refresh();
    }

    pub fn dismiss(self: *Tooltip) bool {
        if (!self.shown and self.opacity.value == 0 and !self.delay.isRunning()) return false;
        self.blocked = true;
        self.delay.stop();
        self.shown = false;
        self.surface_hovered = false;
        self.hover_bounds = null;
        self.opacity.jumpTo(0);
        self.owner.repaint = true;
        return true;
    }

    fn refresh(self: *Tooltip) void {
        if (self.blocked or (!self.focused and !self.hovered and !self.surface_hovered)) {
            self.delay.stop();
            self.present(false);
        } else if (self.focused or self.shown) {
            self.delay.stop();
            self.present(true);
        } else {
            self.delay.start(self.owner.gpa) catch self.present(true);
        }
    }

    fn present(self: *Tooltip, shown: bool) void {
        if (self.shown == shown) return;
        self.shown = shown;
        if (!shown) self.hover_bounds = null;
        const target: f32 = if (shown) 1 else 0;
        self.opacity.animateTo(self.owner.gpa, target, self.duration, .ease_out_cubic) catch self.opacity.jumpTo(target);
        self.owner.repaint = true;
    }

    pub fn offer(self: *Tooltip, canvas: *phantom.Canvas, el: *phantom.Element, bounds: phantom.PhysicalRect) void {
        if (canvas.inert or self.visual == null or (!self.shown and self.opacity.value == 0)) return;
        var anchor = bounds;
        var ancestor = el.parent;
        while (ancestor) |parent| : (ancestor = parent.parent) {
            if (self.owner.popup) |popup| if (popup.element == parent) break;
            const render = parent.render_object orelse continue;
            const offset = render.scroll_offset orelse continue;
            anchor.x -= offset.x;
            anchor.y -= offset.y;
            const right = @min(anchor.x + anchor.width, render.origin.x + render.size.width);
            const bottom = @min(anchor.y + anchor.height, render.origin.y + render.size.height);
            anchor.x = @max(anchor.x, render.origin.x);
            anchor.y = @max(anchor.y, render.origin.y);
            anchor.width = right - anchor.x;
            anchor.height = bottom - anchor.y;
            if (anchor.width <= 0 or anchor.height <= 0) return;
        }
        if (canvas.tooltip) |previous| {
            const other = previous.tooltip;
            if (other.shown and (!self.shown or ((other.hovered or other.surface_hovered) and !self.hovered))) return;
        }
        canvas.tooltip = .{ .tooltip = self, .anchor = anchor };
    }

    pub fn paint(self: *Tooltip, canvas: *phantom.Canvas, viewport_size: phantom.PhysicalSize, anchor: phantom.PhysicalRect) !void {
        const visual = self.visual orelse return;
        if (!std.meta.eql(self.last_anchor, anchor)) {
            self.last_anchor = anchor;
            self.owner.repaint = true;
        }
        const margin = placement.margins(viewport_size, self.scale);
        const size = visual.layout(.{
            .max_width = @min(240 * self.scale, viewport_size.width - 2 * margin.x),
            .max_height = viewport_size.height - 2 * margin.y,
            .scale = self.scale,
        });
        const origin = placement.position(.fromOriginSize(.zero, viewport_size), anchor, size, self.scale);
        if (self.shown) {
            // Include the gap between the trigger and label so hovering across
            // it keeps the label open. Only pointer motion uses these bounds.
            const y = @min(origin.y, anchor.y + anchor.height);
            const bottom = @max(origin.y + size.height, anchor.y);
            self.hover_bounds = .{ .x = origin.x, .y = y, .width = size.width, .height = bottom - y };
        }
        if (self.opacity.value == 0) return;
        const hidden = canvas.accessibility_hidden;
        const opacity = canvas.opacity;
        defer {
            canvas.accessibility_hidden = hidden;
            canvas.opacity = opacity;
        }
        canvas.accessibility_hidden = true;
        canvas.opacity *= self.opacity.value;
        try canvas.pushClip(.{
            .rect = .fromOriginSize(origin, size),
            .pointer_transparent = true,
        });
        visual.paint(canvas, origin) catch |err| {
            canvas.popClip() catch {};
            return err;
        };
        try canvas.popClip();
    }
};

pub fn surface(b: *phantom.BuildContext, theme: *const phantom.ThemeData, message: []const u8) phantom.Widget {
    return b.new(phantom.DecoratedBox{
        .color = theme.color(.surface_high),
        .radius = theme.shape.xs,
        .elevation = .e1,
        .child = b.new(phantom.Padding{
            .insets = .symmetric(10, 6),
            .child = b.new(phantom.Text{
                .text = message,
                .color = theme.color(.on_surface),
                .size = theme.typography.caption,
                .wrap = true,
            }).widget(),
        }).widget(),
    }).widget();
}

test "tooltip surface is surface_high with the e1 shadows and small corners" {
    var h = try phantom.testing.mount(std.testing.allocator, (phantom.Text{ .text = "x" }).widget());
    defer h.deinit();
    const theme = phantom.theme.defaultTheme(h.owner);
    var b = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    const visual = surface(&b, theme, "Hint");
    const el = try visual.mount(&b, null);
    defer el.deinit(h.gpa);
    _ = el.renderObject().?.layout(phantom.BoxConstraints.tight(.{ .width = 100, .height = 30 }));
    var canvas = phantom.Canvas.init(h.gpa);
    defer canvas.deinit();
    try el.renderObject().?.paint(&canvas, phantom.PhysicalOffset.zero);
    const items = canvas.list.primitives.items;
    try std.testing.expectEqual(theme.shadowsFor(.e1)[0].?.blur, items[0].shadow.blur);
    const fill = items[2].rrect;
    try std.testing.expectEqual(theme.color(.surface_high), fill.color);
    try std.testing.expectEqual(theme.shape.xs, fill.radius);
}

test "tooltip text is on_surface even inside a button" {
    const button = phantom.Button{ .id = "target", .tooltip = "Hint", .child = (phantom.Text{ .text = "x" }).widget() };
    var h = try phantom.testing.mount(std.testing.allocator, button.widget());
    defer h.deinit();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var b = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    const visual = surface(&b, theme, "Hint");
    const el = try visual.mount(&b, h.root);
    defer el.deinit(h.gpa);
    _ = el.renderObject().?.layout(phantom.BoxConstraints.tight(.{ .width = 100, .height = 30 }));
    var canvas = phantom.Canvas.init(h.gpa);
    defer canvas.deinit();
    try el.renderObject().?.paint(&canvas, phantom.PhysicalOffset.zero);
    for (canvas.list.primitives.items) |p| switch (p) {
        .text => |t| return try std.testing.expectEqual(theme.color(.on_surface), t.color),
        else => {},
    };
    return error.NoText;
}
