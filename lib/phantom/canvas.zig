const std = @import("std");
const geom = @import("geometry.zig");
const dl = @import("display_list.zig");
const FaultSink = @import("FaultSink.zig");
const theme = @import("theme.zig");

pub const Canvas = struct {
    gpa: std.mem.Allocator,
    list: dl.DisplayList = .{},
    sink: ?*FaultSink = null,
    /// The backend will publish a separate accessibility snapshot for the frame.
    accessibility_enabled: bool = false,
    accessibility_hidden: bool = false,
    opacity: f32 = 1,
    inert: bool = false,
    tooltip: ?@import("widgets/tooltip.zig").Request = null,
    /// Holds the tinted gradient stops of the frame.
    stops: std.heap.ArenaAllocator.State = .init,

    pub fn init(gpa: std.mem.Allocator) Canvas {
        return .{ .gpa = gpa };
    }
    pub fn deinit(self: *Canvas) void {
        self.list.deinit(self.gpa);
        self.stops.promote(self.gpa).deinit();
    }
    pub fn clear(self: *Canvas) void {
        self.list.clear();
        var stops = self.stops.promote(self.gpa);
        _ = stops.reset(.retain_capacity);
        self.stops = stops.state;
        self.tooltip = null;
    }
    fn tint(self: *const Canvas, color: geom.Color) geom.Color {
        var result = color;
        result.a *= self.opacity;
        return result;
    }

    pub fn fillRRect(self: *Canvas, rect: geom.PhysicalRect, radius: f32, color: geom.Color) !void {
        try self.list.append(self.gpa, .{ .rrect = .{ .rect = rect, .radius = radius, .color = self.tint(color) } });
    }

    pub fn strokeRRect(self: *Canvas, rect: geom.PhysicalRect, radius: f32, width: f32, color: geom.Color) !void {
        try self.list.append(self.gpa, .{ .rrect = .{ .rect = rect, .radius = radius, .color = self.tint(color), .stroke_width = width } });
    }

    pub fn fillRRectStates(self: *Canvas, rect: geom.PhysicalRect, radius: f32, base: geom.Color, hover: geom.Color, active: geom.Color) !void {
        try self.list.append(self.gpa, .{ .rrect = .{ .rect = rect, .radius = radius, .color = self.tint(base), .hover_color = if (self.inert) null else self.tint(hover), .active_color = if (self.inert) null else self.tint(active) } });
    }

    pub fn strokeRRectStates(self: *Canvas, rect: geom.PhysicalRect, radius: f32, width: f32, base: geom.Color, hover: geom.Color, active: geom.Color) !void {
        try self.list.append(self.gpa, .{ .rrect = .{ .rect = rect, .radius = radius, .color = self.tint(base), .stroke_width = width, .hover_color = if (self.inert) null else self.tint(hover), .active_color = if (self.inert) null else self.tint(active) } });
    }

    pub fn fillRRectGradient(self: *Canvas, rect: geom.PhysicalRect, radius: f32, gradient: dl.Gradient) !void {
        try self.drawRRect(.{ .rect = rect, .radius = radius, .color = gradient.colorAt(0.5), .gradient = gradient });
    }

    /// `radius` gets the largest corner, for a backend that ignores corners.
    pub fn fillRRectCorners(self: *Canvas, rect: geom.PhysicalRect, corners: dl.CornerRadii, color: geom.Color) !void {
        try self.drawRRect(.{ .rect = rect, .radius = @max(corners.tl, corners.tr, corners.br, corners.bl), .color = color, .corners = corners });
    }

    /// Append `r` with every color tinted. The gradient stops are copied, so
    /// the caller can reuse its stop storage at once.
    pub fn drawRRect(self: *Canvas, r: dl.RRect) !void {
        var rr = r;
        rr.color = self.tint(r.color);
        rr.hover_color = if (self.inert) null else if (r.hover_color) |c| self.tint(c) else null;
        rr.active_color = if (self.inert) null else if (r.active_color) |c| self.tint(c) else null;
        rr.gradient = null;
        if (r.gradient) |g| if (g.stops.len >= 2) {
            var arena = self.stops.promote(self.gpa);
            defer self.stops = arena.state;
            const stops = try arena.allocator().alloc(dl.GradientStop, 2);
            const ends = [2]dl.GradientStop{ g.stops[0], g.stops[g.stops.len - 1] };
            for (stops, ends) |*to, from| to.* = .{ .offset = from.offset, .color = self.tint(from.color) };
            rr.gradient = .{ .angle = if (std.math.isFinite(g.angle)) g.angle else 0, .stops = stops };
        };
        try self.list.append(self.gpa, .{ .rrect = rr });
    }

    /// The opacity in steps of one eighth. A shadow or blur turns into a style
    /// rule on the web, so a fade must not make a new rule on every frame.
    fn effectOpacity(self: *const Canvas) f32 {
        return @round(self.opacity * 8) / 8;
    }

    pub fn drawShadow(self: *Canvas, s: dl.Shadow) !void {
        var shadow = s;
        shadow.color.a *= self.effectOpacity();
        try self.list.append(self.gpa, .{ .shadow = shadow });
    }

    /// Blur what is drawn behind `b.rect`. Call this before the surface is
    /// drawn. The opacity also scales the sigma, so a fade softens the blur.
    pub fn drawBackdropBlur(self: *Canvas, b: dl.BackdropBlur) !void {
        var blur = b;
        const opacity = self.effectOpacity();
        blur.sigma = b.sigma * opacity;
        blur.tint = b.tint;
        blur.tint.a *= opacity;
        try self.list.append(self.gpa, .{ .backdrop_blur = blur });
    }

    /// Draw the shadows of `level` for a surface at `rect`. Call this before
    /// the surface is drawn. `scale` turns the logical specs into physical px.
    /// A theme with outlines gets a ring just outside `rect` in place of shadows.
    pub fn drawElevation(self: *Canvas, rect: geom.PhysicalRect, radius: f32, level: theme.Elevation, data: *const theme.ThemeData, scale: f32) !void {
        if (level == .e0) return;
        const ring: ?geom.Color = if (data.elevation_outline) data.color(.outline) else null;
        return self.drawShadowPair(rect, radius, data.shadowsFor(level), ring, scale);
    }

    /// Draw `specs` under `rect`, or a ring of `ring` just outside it when `ring`
    /// is set. This is `drawElevation` for a caller that keeps a copy of the specs.
    pub fn drawShadowPair(self: *Canvas, rect: geom.PhysicalRect, radius: f32, specs: [2]?theme.ShadowSpec, ring: ?geom.Color, scale: f32) !void {
        if (ring) |color| {
            const w = scale;
            const outer: geom.PhysicalRect = .{ .x = rect.x - w, .y = rect.y - w, .width = rect.width + 2 * w, .height = rect.height + 2 * w };
            return self.strokeRRect(outer, radius + w, w, color);
        }
        for (specs) |spec| {
            const s = spec orelse continue;
            try self.drawShadow(.{
                .rect = rect,
                .radius = radius,
                .offset = .{ .x = 0, .y = s.dy * scale },
                .blur = s.blur * scale,
                .spread = s.spread * scale,
                .color = .{ .r = 0, .g = 0, .b = 0, .a = s.alpha },
            });
        }
    }

    pub fn drawText(self: *Canvas, run: dl.TextRun) !void {
        var text = run;
        text.color = self.tint(run.color);
        text.accessibility_hidden = self.accessibility_hidden or run.accessibility_hidden;
        try self.list.append(self.gpa, .{ .text = text });
    }

    pub fn pushScroll(self: *Canvas, region: dl.ScrollRegion) !void {
        var scroll = region;
        scroll.inert = scroll.inert or self.inert;
        if (scroll.scrollbar) |colors| scroll.scrollbar = .{
            .thumb = self.tint(colors.thumb),
            .track = self.tint(colors.track),
        };
        try self.list.append(self.gpa, .{ .push_scroll = scroll });
    }

    pub fn popScroll(self: *Canvas) !void {
        try self.list.append(self.gpa, .{ .pop_scroll = {} });
    }

    /// Bound everything drawn until the matching `popClip` to `region`. Every
    /// push needs its pop, or the rest of the frame stays clipped.
    pub fn pushClip(self: *Canvas, region: dl.ClipRegion) !void {
        try self.list.append(self.gpa, .{ .push_clip = region });
    }

    pub fn popClip(self: *Canvas) !void {
        try self.list.append(self.gpa, .{ .pop_clip = {} });
    }

    pub fn drawImage(self: *Canvas, prim: dl.ImagePrimitive) !void {
        var layer = prim;
        layer.opacity *= self.opacity;
        try self.list.append(self.gpa, .{ .image = layer });
    }

    pub fn drawTexture(self: *Canvas, prim: dl.TexturePrimitive) !void {
        var layer = prim;
        layer.opacity *= self.opacity;
        try self.list.append(self.gpa, .{ .texture = layer });
    }

    pub fn drawIcon(self: *Canvas, prim: dl.IconPrimitive) !void {
        var icon = prim;
        icon.color = self.tint(prim.color);
        if (self.accessibility_hidden) icon.label = null;
        try self.list.append(self.gpa, .{ .icon = icon });
    }
};

test "fillRRect records one primitive" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    try c.fillRRect(geom.PhysicalRect{ .x = 0, .y = 0, .width = 10, .height = 10 }, 4, geom.Color.rgb(0, 0, 1));
    try std.testing.expectEqual(@as(usize, 1), c.list.primitives.items.len);
    try std.testing.expectEqual(@as(f32, 4), c.list.primitives.items[0].rrect.radius);
}

test "pushScroll + fillRRect + popScroll appends 3 primitives in order" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const vp = geom.PhysicalRect{ .x = 10, .y = 20, .width = 100, .height = 50 };
    const off = geom.PhysicalOffset{ .x = 0, .y = 30 };
    const content = geom.PhysicalSize{ .width = 100, .height = 300 };
    try c.pushScroll(.{ .viewport = vp, .offset = off, .content = content });
    try c.fillRRect(geom.PhysicalRect{ .x = 10, .y = 25, .width = 80, .height = 20 }, 4, geom.Color.rgb(1, 0, 0));
    try c.popScroll();
    try std.testing.expectEqual(@as(usize, 3), c.list.primitives.items.len);
    // first: push_scroll with correct fields
    const sr = c.list.primitives.items[0].push_scroll;
    try std.testing.expectEqual(vp.x, sr.viewport.x);
    try std.testing.expectEqual(vp.y, sr.viewport.y);
    try std.testing.expectEqual(vp.width, sr.viewport.width);
    try std.testing.expectEqual(vp.height, sr.viewport.height);
    try std.testing.expectEqual(off.x, sr.offset.x);
    try std.testing.expectEqual(off.y, sr.offset.y);
    try std.testing.expectEqual(content.width, sr.content.width);
    try std.testing.expectEqual(content.height, sr.content.height);
    // second: rrect
    _ = c.list.primitives.items[1].rrect;
    // third: pop_scroll
    _ = c.list.primitives.items[2].pop_scroll;
}

test "pushClip records the rect and the radius the caller asked for" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const rect = geom.PhysicalRect{ .x = 4, .y = 8, .width = 60, .height = 30 };
    try c.pushClip(.{ .rect = rect, .radius = 12 });
    try c.fillRRect(rect, 0, geom.Color.rgb(1, 0, 0));
    try c.popClip();

    try std.testing.expectEqual(@as(usize, 3), c.list.primitives.items.len);
    const region = c.list.primitives.items[0].push_clip;
    try std.testing.expectEqual(@as(f32, 4), region.rect.x);
    try std.testing.expectEqual(@as(f32, 60), region.rect.width);
    try std.testing.expectEqual(@as(f32, 12), region.radius);
    _ = c.list.primitives.items[2].pop_clip;
}

test "drawImage appends an image primitive with the given rect and opacity" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    var dummy_image: u8 = 0;
    const rect = geom.PhysicalRect{ .x = 5, .y = 10, .width = 32, .height = 32 };
    try c.drawImage(.{ .image = &dummy_image, .rect = rect, .opacity = 0.5 });
    try std.testing.expectEqual(@as(usize, 1), c.list.primitives.items.len);
    const img = c.list.primitives.items[0].image;
    try std.testing.expectEqual(&dummy_image, @as(*u8, @ptrCast(@alignCast(img.image))));
    try std.testing.expectEqual(rect.x, img.rect.x);
    try std.testing.expectEqual(rect.y, img.rect.y);
    try std.testing.expectEqual(rect.width, img.rect.width);
    try std.testing.expectEqual(rect.height, img.rect.height);
    try std.testing.expectEqual(@as(f32, 0.5), img.opacity);
}

test "drawText records a text primitive carrying glyphs, string and color" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const glyphs = [_]dl.PositionedGlyph{ .{ .cp = 'H', .x = 0, .y = 0 }, .{ .cp = 'i', .x = 12, .y = 0 } };
    var dummy_font: u8 = 0;
    try c.drawText(.{ .glyphs = &glyphs, .text = "Hi", .font = &dummy_font, .size = 16, .color = geom.Color.rgb(1, 1, 1), .origin = geom.PhysicalOffset{ .x = 5, .y = 7 } });
    try std.testing.expectEqual(@as(usize, 1), c.list.primitives.items.len);
    const t = c.list.primitives.items[0].text;
    try std.testing.expectEqual(@as(usize, 2), t.glyphs.len);
    try std.testing.expectEqualStrings("Hi", t.text);
    try std.testing.expectEqual(@as(f32, 5), t.origin.x);
    try std.testing.expectEqual(geom.Color.rgb(1, 1, 1), t.color);
}

test "fillRRectGradient records a copy of the stops, tinted by the opacity" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    c.opacity = 0.5;
    var stops = [_]dl.GradientStop{
        .{ .offset = 0, .color = geom.Color.rgb(1, 0, 0) },
        .{ .offset = 1, .color = geom.Color.rgb(0, 0, 1) },
    };
    try c.fillRRectGradient(.{ .x = 0, .y = 0, .width = 10, .height = 10 }, 3, .{ .angle = 90, .stops = &stops });
    stops[0].color = geom.Color.rgb(0, 1, 0);

    const r = c.list.primitives.items[0].rrect;
    try std.testing.expectEqual(@as(f32, 3), r.radius);
    try std.testing.expectEqual(@as(?dl.CornerRadii, null), r.corners);
    const g = r.gradient.?;
    try std.testing.expectEqual(@as(f32, 90), g.angle);
    try std.testing.expectEqual(@as(usize, 2), g.stops.len);
    try std.testing.expectEqual(@as(f32, 1), g.stops[0].color.r);
    try std.testing.expectEqual(@as(f32, 0.5), g.stops[0].color.a);
    try std.testing.expectEqual(@as(f32, 0.5), g.stops[1].color.a);

    c.clear();
    try std.testing.expectEqual(@as(usize, 0), c.list.primitives.items.len);
}

test "fillRRectCorners records the four radii and no gradient" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const corners: dl.CornerRadii = .{ .tl = 0, .tr = 2, .br = 8, .bl = 4 };
    try c.fillRRectCorners(.{ .x = 0, .y = 0, .width = 20, .height = 20 }, corners, geom.Color.rgb(0, 1, 0));
    const r = c.list.primitives.items[0].rrect;
    try std.testing.expectEqual(@as(?dl.CornerRadii, corners), r.corners);
    try std.testing.expectEqual(@as(?dl.Gradient, null), r.gradient);
    try std.testing.expectEqual(@as(f32, 0), r.stroke_width);
}

test "drawShadow records the shadow with its color tinted by the opacity" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    c.opacity = 0.5;
    try c.drawShadow(.{
        .rect = .{ .x = 4, .y = 4, .width = 20, .height = 10 },
        .radius = 3,
        .offset = .{ .x = 0, .y = 2 },
        .blur = 6,
        .spread = 1,
        .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.4 },
    });
    const s = c.list.primitives.items[0].shadow;
    try std.testing.expectEqual(@as(f32, 6), s.blur);
    try std.testing.expectEqual(@as(f32, 1), s.spread);
    try std.testing.expectEqual(@as(f32, 2), s.offset.y);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), s.color.a, 0.0001);
}

test "drawBackdropBlur scales the tint alpha and the sigma by the opacity" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    c.opacity = 0.5;
    try c.drawBackdropBlur(.{
        .rect = .{ .x = 4, .y = 4, .width = 20, .height = 10 },
        .radius = 3,
        .sigma = 12,
        .tint = .{ .r = 1, .g = 1, .b = 1, .a = 0.4 },
    });
    const b = c.list.primitives.items[0].backdrop_blur;
    try std.testing.expectEqual(@as(f32, 6), b.sigma);
    try std.testing.expectEqual(@as(f32, 3), b.radius);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), b.tint.a, 0.0001);
}

fn testTheme(palette: theme.Palette) theme.ThemeData {
    const colors = theme.ColorScheme.tokyoNight();
    const base: theme.ThemeData = .{
        .colors = colors,
        .heading_font = undefined,
        .body_font = undefined,
        .body_bold_font = undefined,
        .code_font = undefined,
        .code_bold_font = undefined,
        .code_italic_font = undefined,
        .text_size = 16,
        .text_color = colors.fg,
        .accent = colors.blue_light,
        .code_color = colors.teal,
        .code_background = colors.bg_dark,
        .radius = 8,
        .surface_alpha = 1,
    };
    return base.withPalette(palette);
}

test "drawElevation appends two scaled shadows at e2 and none at e0" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const t = testTheme(.dark);
    const rect: geom.PhysicalRect = .{ .x = 10, .y = 10, .width = 40, .height = 30 };

    try c.drawElevation(rect, 8, .e0, &t, 2);
    try std.testing.expectEqual(@as(usize, 0), c.list.primitives.items.len);

    try c.drawElevation(rect, 8, .e2, &t, 2);
    try std.testing.expectEqual(@as(usize, 2), c.list.primitives.items.len);
    const specs = t.shadowsFor(.e2);
    for (c.list.primitives.items, specs) |p, spec| {
        const s = p.shadow;
        try std.testing.expectEqual(rect, s.rect);
        try std.testing.expectEqual(@as(f32, 8), s.radius);
        try std.testing.expectEqual(@as(f32, 0), s.offset.x);
        try std.testing.expectEqual(spec.?.dy * 2, s.offset.y);
        try std.testing.expectEqual(spec.?.blur * 2, s.blur);
        try std.testing.expectEqual(spec.?.spread * 2, s.spread);
        try std.testing.expectEqual(spec.?.alpha, s.color.a);
    }
}

test "drawElevation in high contrast draws an outline ring outside the rect and no shadow" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const t = testTheme(.high_contrast);
    const rect: geom.PhysicalRect = .{ .x = 10, .y = 10, .width = 40, .height = 30 };

    try c.drawElevation(rect, 8, .e0, &t, 2);
    try std.testing.expectEqual(@as(usize, 0), c.list.primitives.items.len);

    try c.drawElevation(rect, 8, .e3, &t, 2);
    try std.testing.expectEqual(@as(usize, 1), c.list.primitives.items.len);
    const r = c.list.primitives.items[0].rrect;
    try std.testing.expectEqual(@as(f32, 2), r.stroke_width);
    try std.testing.expectEqual(geom.PhysicalRect{ .x = 8, .y = 8, .width = 44, .height = 34 }, r.rect);
    try std.testing.expectEqual(@as(f32, 10), r.radius);
    try std.testing.expectEqual(t.color(.outline), r.color);
}

test "the high contrast elevation outline keeps 3.0 contrast against the background" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const t = testTheme(.high_contrast);
    try c.drawElevation(.{ .x = 0, .y = 0, .width = 10, .height = 10 }, 0, .e1, &t, 1);
    const ring = c.list.primitives.items[0].rrect.color;
    try std.testing.expect(ring.contrastRatio(t.colors.bg) >= 3.0);
}

test "a fade makes at most nine distinct shadow and blur values" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    var step: usize = 0;
    while (step <= 100) : (step += 1) {
        c.opacity = @as(f32, @floatFromInt(step)) / 100;
        try c.drawShadow(.{ .rect = .{ .x = 0, .y = 0, .width = 8, .height = 8 }, .radius = 2, .offset = .{ .x = 0, .y = 1 }, .blur = 2, .spread = 0, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.5 } });
        try c.drawBackdropBlur(.{ .rect = .{ .x = 0, .y = 0, .width = 8, .height = 8 }, .radius = 2, .sigma = 12, .tint = .{ .r = 1, .g = 1, .b = 1, .a = 0.5 } });
    }
    var alphas: [101]f32 = undefined;
    var sigmas: [101]f32 = undefined;
    var shadow_count: usize = 0;
    var blur_count: usize = 0;
    for (c.list.primitives.items) |p| switch (p) {
        .shadow => |s| {
            alphas[shadow_count] = s.color.a;
            shadow_count += 1;
        },
        .backdrop_blur => |b| {
            sigmas[blur_count] = b.sigma;
            blur_count += 1;
        },
        else => {},
    };
    for ([_][]f32{ alphas[0..shadow_count], sigmas[0..blur_count] }) |values| {
        std.mem.sort(f32, values, {}, std.sort.asc(f32));
        var distinct: usize = 1;
        for (values[1..], 0..) |v, i| distinct += @intFromBool(v != values[i]);
        try std.testing.expect(distinct <= 9);
    }
}

test "a gradient with more than two stops keeps the first and last, one stop is dropped, a bad angle is zero" {
    var c = Canvas.init(std.testing.allocator);
    defer c.deinit();
    const red: geom.Color = .{ .r = 1, .g = 0, .b = 0, .a = 1 };
    const green: geom.Color = .{ .r = 0, .g = 1, .b = 0, .a = 1 };
    const blue: geom.Color = .{ .r = 0, .g = 0, .b = 1, .a = 1 };
    const rect: geom.PhysicalRect = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    try c.drawRRect(.{ .rect = rect, .radius = 0, .color = red, .gradient = .{ .angle = std.math.nan(f32), .stops = &.{ .{ .offset = 0, .color = red }, .{ .offset = 0.5, .color = green }, .{ .offset = 1, .color = blue } } } });
    try c.drawRRect(.{ .rect = rect, .radius = 0, .color = red, .gradient = .{ .stops = &.{.{ .offset = 0, .color = red }} } });
    const first = c.list.primitives.items[0].rrect.gradient.?;
    try std.testing.expectEqual(@as(usize, 2), first.stops.len);
    try std.testing.expectEqual(red, first.stops[0].color);
    try std.testing.expectEqual(blue, first.stops[1].color);
    try std.testing.expectEqual(@as(f32, 0), first.angle);
    try std.testing.expect(c.list.primitives.items[1].rrect.gradient == null);
}
