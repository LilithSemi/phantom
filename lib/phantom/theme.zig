//! PhantomUI theme module. Provides Color helpers, Tokyo Night ColorScheme,
//! ThemeData, the Theme component widget, and Theme.of for resolving the
//! nearest ancestor theme from the element tree.
//! Direct imports are used instead of the top-level phantom.zig re-export so
//! that BuildOwner.zig can import this file without creating a circular dependency.
const std = @import("std");
const widget_mod = @import("widget.zig");
const Widget = widget_mod.Widget;
const Element = widget_mod.Element;
const typeId = widget_mod.typeId;
const inheritedOf = widget_mod.inheritedOf;
const depthOf = widget_mod.depthOf;
const BuildContext = @import("BuildContext.zig");
const BuildOwner = @import("BuildOwner.zig");
const geom = @import("geometry.zig");
const Color = geom.Color;
const panic = @import("panic.zig").panic;
const Font = @import("text/Font.zig");
const builtin_fonts = @import("text/builtin.zig");

/// Parse a "#rrggbb" hex string to a Color at comptime.
pub fn hex(comptime s: []const u8) Color {
    const p = struct {
        fn v(comptime a: u8, comptime b: u8) f32 {
            const hi = std.fmt.charToDigit(a, 16) catch unreachable;
            const lo = std.fmt.charToDigit(b, 16) catch unreachable;
            return @as(f32, @floatFromInt(hi * 16 + lo)) / 255.0;
        }
    };
    return .{ .r = p.v(s[1], s[2]), .g = p.v(s[3], s[4]), .b = p.v(s[5], s[6]), .a = 1 };
}

pub const ColorScheme = struct {
    bg: Color,
    /// The recess behind a surface. Darker than `bg` so a panel drawn over the
    /// background stays visible without a border.
    bg_dark: Color,
    /// The raised surface between `bg` and `bg_dark`.
    bg_medium: Color,
    fg: Color,
    /// The brand's Primary body text. `fg` stays the brighter Bright.
    fg_primary: Color,
    fg_muted: Color,
    fg_dim: Color,
    blue: Color,
    blue_light: Color,
    cyan: Color,
    teal: Color,
    red: Color,
    red_dark: Color,
    green: Color,
    yellow: Color,
    orange: Color,
    purple: Color,
    purple_dark: Color,

    pub fn tokyoNight() ColorScheme {
        return .{
            .bg = hex("#1a1b26"),
            .bg_dark = hex("#16161e"),
            .bg_medium = hex("#1e202e"),
            .fg = hex("#c0caf5"),
            .fg_primary = hex("#a9b1d6"),
            .fg_muted = hex("#787c99"),
            .fg_dim = hex("#545c7e"),
            .blue = hex("#7aa2f7"),
            .blue_light = hex("#7dcfff"),
            .cyan = hex("#2ac3de"),
            .teal = hex("#73daca"),
            .red = hex("#f7768e"),
            .red_dark = hex("#db4b4b"),
            .green = hex("#9ece6a"),
            .yellow = hex("#e0af68"),
            .orange = hex("#ff9e64"),
            .purple = hex("#bb9af7"),
            .purple_dark = hex("#9d7cd8"),
        };
    }

    pub fn light() ColorScheme {
        return .{
            .bg = hex("#f1f4fa"),
            .bg_dark = hex("#e5eaf3"),
            .bg_medium = hex("#ffffff"),
            .fg = hex("#172641"),
            .fg_primary = hex("#283851"),
            .fg_muted = hex("#4e5b73"),
            .fg_dim = hex("#64728a"),
            .blue = hex("#2452ac"),
            .blue_light = hex("#214da5"),
            .cyan = hex("#036778"),
            .teal = hex("#00685f"),
            .red = hex("#a72943"),
            .red_dark = hex("#841932"),
            .green = hex("#32631e"),
            .yellow = hex("#735409"),
            .orange = hex("#893b10"),
            .purple = hex("#6335a0"),
            .purple_dark = hex("#49257c"),
        };
    }

    pub fn highContrast() ColorScheme {
        return .{
            .bg = hex("#000000"),
            .bg_dark = hex("#000000"),
            .bg_medium = hex("#111111"),
            .fg = hex("#ffffff"),
            .fg_primary = hex("#ffffff"),
            .fg_muted = hex("#d2d2d2"),
            .fg_dim = hex("#ababab"),
            .blue = hex("#84c9ff"),
            .blue_light = hex("#ffee60"),
            .cyan = hex("#5cf6ff"),
            .teal = hex("#78ffd4"),
            .red = hex("#ff9ba8"),
            .red_dark = hex("#ff7689"),
            .green = hex("#b2ff89"),
            .yellow = hex("#ffee60"),
            .orange = hex("#ffb277"),
            .purple = hex("#e3b6ff"),
            .purple_dark = hex("#c79aff"),
        };
    }
};

/// Semantic color overrides. Omitted roles follow the theme's palette.
pub const ColorRoles = struct {
    surface: ?Color = null,
    border: ?Color = null,
    primary_action: ?Color = null,
    on_primary_action: ?Color = null,
    focus: ?Color = null,
    disabled: ?Color = null,
    validation_error: ?Color = null,
    scrollbar_thumb: ?Color = null,
    scrollbar_track: ?Color = null,
    primary: ?Color = null,
    on_primary: ?Color = null,
    primary_container: ?Color = null,
    on_primary_container: ?Color = null,
    secondary: ?Color = null,
    on_secondary: ?Color = null,
    secondary_container: ?Color = null,
    on_secondary_container: ?Color = null,
    tertiary: ?Color = null,
    on_tertiary: ?Color = null,
    tertiary_container: ?Color = null,
    on_tertiary_container: ?Color = null,
    error_color: ?Color = null,
    on_error: ?Color = null,
    error_container: ?Color = null,
    on_error_container: ?Color = null,
    surface_low: ?Color = null,
    surface_high: ?Color = null,
    on_surface: ?Color = null,
    on_surface_variant: ?Color = null,
    outline: ?Color = null,
    outline_variant: ?Color = null,
};

/// Logical font sizes for common text roles. Body text uses ThemeData.text_size.
pub const Typography = struct {
    page_title: f32 = 40,
    heading: f32 = 20,
    section_title: f32 = 17,
    label: f32 = 17,
    caption: f32 = 16,
    display: f32 = 48,
    headline: f32 = 28,
    title: f32 = 20,
    body: f32 = 17,
};

/// Corner radii in logical units, from square to a full pill.
pub const Shape = struct {
    none: f32 = 0,
    xs: f32 = 4,
    s: f32 = 8,
    m: f32 = 16,
    l: f32 = 28,
    full: f32 = 9999,
};

pub const Spacing = struct {
    xs: f32 = 4,
    s: f32 = 8,
    m: f32 = 12,
    l: f32 = 16,
    xl: f32 = 24,
    xxl: f32 = 32,
};

/// Which elevation layer a surface sits on. `Surface` provides it to descendants.
pub const SurfaceLevel = enum { background, container, container_high };

/// How high a surface floats over the one below it. `e0` is flat.
pub const Elevation = enum(u3) { e0, e1, e2, e3, e4, e5 };

/// One black shadow in logical units. `dy` moves it down.
pub const ShadowSpec = struct { dy: f32, blur: f32, spread: f32, alpha: f32 };

/// A contact shadow and a soft shadow for each level above `e0`.
const elevation_shadows = [_][2]ShadowSpec{
    .{ .{ .dy = 1, .blur = 2, .spread = 0, .alpha = 0.30 }, .{ .dy = 1, .blur = 3, .spread = 1, .alpha = 0.15 } },
    .{ .{ .dy = 1, .blur = 3, .spread = 0, .alpha = 0.30 }, .{ .dy = 2, .blur = 6, .spread = 2, .alpha = 0.15 } },
    .{ .{ .dy = 2, .blur = 4, .spread = 0, .alpha = 0.30 }, .{ .dy = 4, .blur = 8, .spread = 3, .alpha = 0.15 } },
    .{ .{ .dy = 2, .blur = 5, .spread = 0, .alpha = 0.30 }, .{ .dy = 6, .blur = 10, .spread = 4, .alpha = 0.15 } },
    .{ .{ .dy = 3, .blur = 6, .spread = 0, .alpha = 0.30 }, .{ .dy = 8, .blur = 12, .spread = 6, .alpha = 0.15 } },
};

comptime {
    std.debug.assert(elevation_shadows.len == std.enums.values(Elevation).len - 1);
}

pub const State = struct {
    hovered: bool = false,
    pressed: bool = false,
    focused: bool = false,
    disabled: bool = false,
};

/// Fill for a control in `state`. `on` is the content color drawn over `base`.
pub fn stateFill(base: Color, on: Color, state: State) Color {
    if (state.disabled) {
        var faded = base;
        faded.a = 0.12;
        return faded;
    }
    if (state.pressed) return Color.mix(base, on, 0.10);
    if (state.focused) return Color.mix(base, on, 0.10);
    if (state.hovered) return Color.mix(base, on, 0.08);
    return base;
}

pub fn stateContent(on: Color, state: State) Color {
    var result = on;
    if (state.disabled) result.a = 0.38;
    return result;
}

/// `c` moved toward `toward` until it has `min` contrast against every color of `against`.
fn reach(c: Color, against: []const Color, min: f32, toward: Color) Color {
    var t: f32 = 0;
    while (t < 1) : (t += 0.05) {
        const mixed = Color.mix(c, toward, t);
        for (against) |other| {
            if (mixed.contrastRatio(other) < min) break;
        } else return mixed;
    }
    return toward;
}

fn onColor(c: Color) Color {
    const black = Color.rgb(0, 0, 0);
    const white = Color.rgb(1, 1, 1);
    return if (c.contrastRatio(black) >= c.contrastRatio(white)) black else white;
}

/// Default color for text and icons inside a control. A Text or Icon with its
/// own color ignores it. A control sets `wrap` so its label breaks to the
/// control width instead of running past it. `wrap_slack` is how far a word
/// that does not fit may run into the padding before it breaks mid-word.
/// `overflow` is what a Text does with text that does not fit its box.
pub const ContentColor = struct { color: Color, wrap: bool = false, wrap_slack: f32 = 0, overflow: TextOverflow = .clip };

/// What a Text paints when its text does not fit. `.clip` keeps all of it and
/// `.ellipsis` ends the visible text with an ellipsis.
pub const TextOverflow = enum { clip, ellipsis };

pub const ControlStyle = struct {
    radius: f32 = (Shape{}).s,
    focus_width: f32 = 2,
};

pub const MotionStyle = struct {
    reduce_motion: bool = false,
    control_duration: i96 = 140 * std.time.ns_per_ms,
    panel_duration: i96 = 200 * std.time.ns_per_ms,

    pub fn duration(self: MotionStyle, requested: i96) i96 {
        return if (self.reduce_motion) 0 else requested;
    }
};

pub const ThemeData = struct {
    colors: ColorScheme,
    roles: ColorRoles = .{},
    typography: Typography = .{},
    controls: ControlStyle = .{},
    motion: MotionStyle = .{},
    shape: Shape = .{},
    spacing: Spacing = .{},
    heading_font: *Font,
    body_font: *Font,
    body_bold_font: *Font,
    /// Monospace faces for code. NK57 Monospace by default.
    code_font: *Font,
    code_bold_font: *Font,
    code_italic_font: *Font,
    text_size: f32,
    text_color: Color,
    /// The color that marks the focused or active element. A theme variant
    /// changes this without touching the rest of the scheme.
    accent: Color,
    code_color: Color,
    /// Drawn behind inline code and code blocks.
    code_background: Color,
    /// Corner radius in logical units for panels and surfaces.
    radius: f32,
    /// Opacity of a panel drawn over the wallpaper. 0 is invisible, 1 is opaque.
    surface_alpha: f32,
    /// Sigma in logical units of the blur behind an overlay surface. 0 turns
    /// the blur off. Set it only with see-through surfaces: the GPU backend
    /// reads back the frame for each blur.
    surface_blur: f32 = 0,
    /// Show elevation with an outline in place of shadows.
    elevation_outline: bool = false,

    /// The contact and soft shadow for `level`, or nulls when the level is
    /// flat or the theme uses outlines.
    pub fn shadowsFor(self: *const ThemeData, level: Elevation) [2]?ShadowSpec {
        if (level == .e0 or self.elevation_outline) return .{ null, null };
        const pair = elevation_shadows[@backingInt(level) - 1];
        return .{ pair[0], pair[1] };
    }

    pub fn color(self: *const ThemeData, comptime role: std.meta.FieldEnum(ColorRoles)) Color {
        return @field(self.roles, @tagName(role)) orelse switch (role) {
            .surface => self.colors.bg_medium,
            .border => self.colors.fg_dim,
            .primary_action => self.colors.blue,
            .on_primary_action => self.colors.bg_dark,
            .focus => self.accent,
            .disabled => Color.mix(self.colors.fg_dim, self.colors.bg, 0.6),
            .validation_error => self.colors.red,
            .scrollbar_thumb => self.colors.fg_muted,
            .scrollbar_track => self.colors.bg_dark,
            .primary => self.accent,
            .on_primary => onColor(self.color(.primary)),
            .primary_container => self.container(self.color(.primary)),
            .on_primary_container => onColor(self.color(.primary_container)),
            .secondary => Color.mix(self.accent, self.colors.fg_muted, 0.5),
            .on_secondary => onColor(self.color(.secondary)),
            .secondary_container => self.container(self.color(.secondary)),
            .on_secondary_container => onColor(self.color(.secondary_container)),
            .tertiary => self.colors.purple,
            .on_tertiary => onColor(self.color(.tertiary)),
            .tertiary_container => self.container(self.color(.tertiary)),
            .on_tertiary_container => onColor(self.color(.tertiary_container)),
            .error_color => self.colors.red,
            .on_error => onColor(self.color(.error_color)),
            .error_container => self.container(self.color(.error_color)),
            .on_error_container => onColor(self.color(.error_container)),
            .surface_low => self.colors.bg_dark,
            .surface_high => Color.mix(self.colors.bg_medium, self.colors.fg, 0.06),
            .on_surface => self.colors.fg,
            .on_surface_variant => reach(self.colors.fg_muted, &.{ self.colors.bg, self.color(.surface_low), self.color(.surface_high) }, 4.5, self.colors.fg),
            .outline => reach(self.colors.fg_dim, &.{ self.colors.bg, self.color(.surface_low), self.color(.surface_high) }, 3.0, self.colors.fg),
            .outline_variant => Color.mix(self.colors.fg_dim, self.colors.bg, 0.5),
        };
    }

    /// The fill of a primary control. The older `primary_action` override wins.
    pub fn primaryFill(self: *const ThemeData) Color {
        return self.roles.primary_action orelse self.color(.primary);
    }

    /// The content color on `primaryFill`. When only the fill is overridden, the
    /// content is the readable black or white for that fill.
    pub fn onPrimaryFill(self: *const ThemeData) Color {
        if (self.roles.on_primary_action) |c| return c;
        if (self.roles.primary_action) |fill| {
            if (self.roles.on_primary == null) return onColor(fill);
        }
        return self.color(.on_primary);
    }

    /// A fill for `base` mixed toward the background.
    fn container(self: *const ThemeData, base: Color) Color {
        const light = onColor(self.colors.bg).r == 0;
        return Color.mix(base, self.colors.bg, if (light) 0.85 else 0.78);
    }

    /// The fill a control takes while the pointer is over it.
    pub fn hoverFill(self: *const ThemeData, base: Color, on: Color) Color {
        _ = self;
        return stateFill(base, on, .{ .hovered = true });
    }

    /// The fill a control takes while pressed.
    pub fn activeFill(self: *const ThemeData, base: Color, on: Color) Color {
        _ = self;
        return stateFill(base, on, .{ .pressed = true });
    }

    /// Fill for a field or a table row that sits on `level`: one step below it,
    /// so the control stays visible. The background layer gives `surface_low`.
    pub fn controlFill(self: *const ThemeData, level: SurfaceLevel) Color {
        return switch (level) {
            .background => self.roles.surface orelse self.color(.surface_low),
            .container => self.surfaceFill(.background),
            .container_high => self.surfaceFill(.container),
        };
    }

    /// Fill for the surface layer the current element sits on.
    pub fn surfaceFill(self: *const ThemeData, level: SurfaceLevel) Color {
        return switch (level) {
            .background => self.colors.bg,
            .container => self.color(.surface),
            .container_high => self.color(.surface_high),
        };
    }

    /// Use an opaque accent for primary actions and focus outlines.
    pub fn withAccent(self: ThemeData, accent: Color) ThemeData {
        var result = self;
        result.accent = accent;
        result.roles.focus = accent;
        result.roles.primary_action = accent;
        result.roles.on_primary_action = onColor(accent);
        result.roles.primary = accent;
        result.roles.on_primary = onColor(accent);
        return result;
    }

    /// Recolor this theme while keeping its fonts and typography.
    pub fn withPalette(self: ThemeData, palette: Palette) ThemeData {
        var result = self;
        result.colors = switch (palette) {
            .dark => ColorScheme.tokyoNight(),
            .light => ColorScheme.light(),
            .high_contrast => ColorScheme.highContrast(),
        };
        result.text_color = result.colors.fg;
        result.accent = result.colors.blue_light;
        result.code_color = result.colors.teal;
        result.code_background = result.colors.bg_dark;
        result.roles = switch (palette) {
            .dark => .{},
            .light => .{ .on_primary_action = hex("#ffffff") },
            .high_contrast => .{
                .border = hex("#ffffff"),
                .disabled = hex("#646464"),
            },
        };
        if (palette == .high_contrast) result.controls.focus_width = @max(result.controls.focus_width, 3);
        result.elevation_outline = self.elevation_outline or palette == .high_contrast;
        return result;
    }
};

pub const Palette = enum { dark, light, high_contrast };

/// The built-in Tokyo Night theme with Neuropol (heading) and Mesmerize Rg (body).
/// Instance-owned: fonts are loaded into the BuildOwner on first call and freed when
/// the owner deinits. Single-threaded per owner instance. No global state.
/// A font load failure is a corrupt-binary programmer error, routed through panic.
pub fn defaultTheme(owner: *BuildOwner) *const ThemeData {
    if (owner.default_theme != null) return &owner.default_theme.?;
    if (owner.default_heading_font == null) {
        // Through the loader, not `Font.load` on the raw bytes: the loader is
        // what records where the font is served from, and a font with nowhere
        // to be fetched from is embedded in the stylesheet as a `data:` URL,
        // which `font-src 'self'` refuses. See `text.Font.url`.
        owner.default_heading_font = builtin_fonts.neuropol(owner.gpa) catch
            panic("default theme: Neuropol failed to load (corrupt embed)", .{});
    }
    if (owner.default_body_font == null) {
        owner.default_body_font = builtin_fonts.mesmerize_rg(owner.gpa) catch
            panic("default theme: Mesmerize failed to load (corrupt embed)", .{});
    }
    if (owner.default_body_bold_font == null) {
        owner.default_body_bold_font = builtin_fonts.mesmerize_sb(owner.gpa) catch
            panic("default theme: Mesmerize Sb failed to load (corrupt embed)", .{});
    }
    if (owner.default_code_font == null) {
        owner.default_code_font = builtin_fonts.nk57_rg(owner.gpa) catch
            panic("default theme: NK57 failed to load (corrupt embed)", .{});
    }
    if (owner.default_code_bold_font == null) {
        owner.default_code_bold_font = builtin_fonts.nk57_bd(owner.gpa) catch
            panic("default theme: NK57 Bd failed to load (corrupt embed)", .{});
    }
    if (owner.default_code_italic_font == null) {
        owner.default_code_italic_font = builtin_fonts.nk57_it(owner.gpa) catch
            panic("default theme: NK57 It failed to load (corrupt embed)", .{});
    }
    const colors = ColorScheme.tokyoNight();
    owner.default_theme = .{
        .colors = colors,
        .heading_font = &owner.default_heading_font.?,
        .body_font = &owner.default_body_font.?,
        .body_bold_font = &owner.default_body_bold_font.?,
        .code_font = &owner.default_code_font.?,
        .code_bold_font = &owner.default_code_bold_font.?,
        .code_italic_font = &owner.default_code_italic_font.?,
        .text_size = 24,
        .text_color = colors.fg,
        .accent = colors.blue_light,
        .code_color = colors.teal,
        .code_background = colors.bg_dark,
        .radius = 18,
        .surface_alpha = 0.72,
    };
    return &owner.default_theme.?;
}

pub const Theme = struct {
    data: *const ThemeData,
    child: Widget,

    const vtable = Widget.VTable{ .mount = mount, .update = update };

    pub fn widget(self: *const Theme) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// The nearest ancestor ThemeData at the current build/mount point, else the
    /// built-in default (instance-owned via the BuildOwner).
    pub fn of(bctx: *BuildContext) *const ThemeData {
        return inheritedOf(bctx.element, ThemeData) orelse defaultTheme(bctx.owner);
    }

    /// The fill for a field or a table row on the nearest `Surface` level.
    pub fn controlFill(bctx: *BuildContext) Color {
        const level = inheritedOf(bctx.element, SurfaceLevel) orelse &SurfaceLevel.background;
        return of(bctx).controlFill(level.*);
    }

    /// The fill for the nearest `Surface` level, or the background without one.
    pub fn surfaceFill(bctx: *BuildContext) Color {
        const level = inheritedOf(bctx.element, SurfaceLevel) orelse &SurfaceLevel.background;
        return of(bctx).surfaceFill(level.*);
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const Theme = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const el = try gpa.create(Element);
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(Theme),
            .render_object = null,
            .inherited_id = typeId(ThemeData),
            .inherited_data = self.data,
            .depth = depthOf(parent),
        };
        errdefer el.deinit(bctx.owner.gpa);
        el.child = try el.updateChild(null, self.child, bctx);
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const Theme = @ptrCast(@alignCast(ptr));
        el.inherited_data = self.data;
        el.child = try el.updateChild(el.child, self.child, bctx);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const FaultSink = @import("FaultSink.zig");
const ColoredBox = @import("widgets/colored_box.zig").ColoredBox;

test "tokyoNight colors match the branding hex values" {
    const c = ColorScheme.tokyoNight();
    // bg #1a1b26 -> 26,27,38
    try std.testing.expectApproxEqAbs(@as(f32, 26.0 / 255.0), c.bg.r, 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 38.0 / 255.0), c.bg.b, 0.005);
    // blue #7aa2f7
    try std.testing.expectApproxEqAbs(@as(f32, 122.0 / 255.0), c.blue.r, 0.005);
}

test "defaultTheme loads built-in fonts and Tokyo Night colors" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    const t = defaultTheme(&owner);
    try std.testing.expect(t.text_size > 0);
    // Exercise the real cache path: glyph allocates into the owner's font cache
    // and is freed when owner.deinit() runs at the end of this test.
    const g = try t.body_font.glyph(owner.gpa, 'A', 24);
    try std.testing.expect(g.w > 0);
    try std.testing.expectEqual(t.colors.fg, t.text_color);
}

test "defaultTheme returns the same pointer on repeated calls (cache hit)" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    const t1 = defaultTheme(&owner);
    const t2 = defaultTheme(&owner);
    try std.testing.expect(t1 == t2);
}

test "defaultTheme body_bold_font is loaded and distinct from body_font" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    const t = defaultTheme(&owner);
    // body_bold_font must be non-null and point to a different Font instance than body_font
    try std.testing.expect(t.body_bold_font != t.body_font);
    // exercise a glyph load to confirm the font is functional
    const g = try t.body_bold_font.glyph(owner.gpa, 'A', 24);
    try std.testing.expect(g.w > 0);
}

test "defaultTheme loads the three code faces, distinct from the body faces" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    const t = defaultTheme(&owner);
    try std.testing.expect(t.code_font != t.body_font);
    try std.testing.expect(t.code_italic_font.isItalic());
    try std.testing.expect(t.code_bold_font.weight() >= 600);
}

test "defaultTheme body_bold_font is instance-scoped (two owners get independent caches)" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner1 = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner1.deinit();
    var owner2 = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner2.deinit();
    const t1 = defaultTheme(&owner1);
    const t2 = defaultTheme(&owner2);
    // each owner has its own Font allocation so the pointers must differ
    try std.testing.expect(t1.body_bold_font != t2.body_bold_font);
    try std.testing.expect(t1.body_font != t2.body_font);
}

test "Theme.of returns the default when unwrapped and the ancestor data when wrapped" {
    const gpa = std.testing.allocator;
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var bctx = BuildContext{ .arena = arena.allocator(), .owner = &owner };
    // unwrapped: default
    try std.testing.expect(Theme.of(&bctx) == defaultTheme(&owner));
    // wrapped: a Theme wrapping a ColoredBox; from the child element, Theme.of finds it
    var custom = defaultTheme(&owner).*; // copy
    custom.text_size = 99;
    var box = ColoredBox{ .color = Color.rgb(0, 0, 1), .radius = 0 };
    var th = Theme{ .data = &custom, .child = box.widget() };
    const el = try th.widget().mount(&bctx, null);
    defer el.deinit(gpa);
    // the Theme element carries the inherited slot; its child can find it
    try std.testing.expectEqual(@as(f32, 99), inheritedOf(el.child, ThemeData).?.text_size);
}

test "tokyoNight carries the four board swatches the nine roles omit" {
    const c = ColorScheme.tokyoNight();
    try std.testing.expectEqual(hex("#16161e"), c.bg_dark);
    try std.testing.expectEqual(hex("#7dcfff"), c.blue_light);
    try std.testing.expectEqual(hex("#2ac3de"), c.cyan);
    try std.testing.expectEqual(hex("#ff9e64"), c.orange);
}

test "bg_dark is darker than bg so a surface over the background is visible" {
    const c = ColorScheme.tokyoNight();
    try std.testing.expect(c.bg_dark.r < c.bg.r);
    try std.testing.expect(c.bg_dark.g < c.bg.g);
    try std.testing.expect(c.bg_dark.b < c.bg.b);
}

test "defaultTheme accents with blue_light and carries the Aurora shape" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();

    const data = defaultTheme(&owner);
    try std.testing.expectEqual(hex("#7dcfff"), data.accent);
    try std.testing.expectEqual(@as(f32, 18), data.radius);
    try std.testing.expectEqual(@as(f32, 0.72), data.surface_alpha);
    try std.testing.expectEqual(@as(f32, 0), data.surface_blur);
}

test "surface_alpha stays inside the 0 to 1 range the compositor blends with" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();

    const data = defaultTheme(&owner);
    try std.testing.expect(data.surface_alpha > 0);
    try std.testing.expect(data.surface_alpha <= 1);
}

test "tokyoNight carries every colour the Midstall brand palette defines" {
    // Source: branding/pkgs/midstall-color-palette/colors.toml
    const c = ColorScheme.tokyoNight();
    try std.testing.expectEqual(hex("#1e202e"), c.bg_medium);
    try std.testing.expectEqual(hex("#a9b1d6"), c.fg_primary);
    try std.testing.expectEqual(hex("#73daca"), c.teal);
    try std.testing.expectEqual(hex("#9d7cd8"), c.purple_dark);
    try std.testing.expectEqual(hex("#db4b4b"), c.red_dark);
}

test "fg stays the brand's Bright, not its Primary" {
    // Deliberate: fg was NOT renamed. The brand calls #c0caf5 "Bright" and
    // #a9b1d6 "Primary". Phantom keeps fg meaning Bright so no existing code
    // moves, and Primary arrives as fg_primary. Pinned so a later "tidy up"
    // does not silently darken every app's default text.
    const c = ColorScheme.tokyoNight();
    try std.testing.expectEqual(hex("#c0caf5"), c.fg);
    try std.testing.expect(!std.meta.eql(c.fg, c.fg_primary));
}

test "bg_medium sits between bg and bg_dark" {
    // The three backgrounds must order darkest to lightest or a raised
    // surface drawn on bg_medium would disappear into the background.
    const c = ColorScheme.tokyoNight();
    try std.testing.expect(c.bg_dark.r < c.bg.r);
    try std.testing.expect(c.bg.r < c.bg_medium.r);
}

fn themeFor(owner: *BuildOwner, palette: Palette) ThemeData {
    return defaultTheme(owner).*.withPalette(palette);
}

test "every on role keeps 4.5 contrast against its role in each palette" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const palettes = [_]Palette{ .dark, .light, .high_contrast };
    inline for (palettes) |palette| {
        const t = themeFor(&owner, palette);
        inline for (.{
            .{ .primary, .on_primary, .primary_container, .on_primary_container },
            .{ .secondary, .on_secondary, .secondary_container, .on_secondary_container },
            .{ .tertiary, .on_tertiary, .tertiary_container, .on_tertiary_container },
            .{ .error_color, .on_error, .error_container, .on_error_container },
        }) |set| {
            try std.testing.expect(t.color(set[1]).contrastRatio(t.color(set[0])) >= 4.5);
            try std.testing.expect(t.color(set[3]).contrastRatio(t.color(set[2])) >= 4.5);
        }
    }
}

test "derived roles follow the accent and the palette" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const t = themeFor(&owner, .dark);
    try std.testing.expectEqual(t.accent, t.color(.primary));
    try std.testing.expectEqual(Color.mix(t.accent, t.colors.fg_muted, 0.5), t.color(.secondary));
    try std.testing.expectEqual(t.colors.purple, t.color(.tertiary));
    try std.testing.expectEqual(t.colors.red, t.color(.error_color));
    try std.testing.expectEqual(t.colors.bg_dark, t.color(.surface_low));
    try std.testing.expectEqual(Color.mix(t.colors.bg_medium, t.colors.fg, 0.06), t.color(.surface_high));
    try std.testing.expectEqual(t.colors.fg, t.color(.on_surface));
    try std.testing.expectEqual(reach(t.colors.fg_muted, &.{ t.colors.bg, t.color(.surface_low), t.color(.surface_high) }, 4.5, t.colors.fg), t.color(.on_surface_variant));
    try std.testing.expectEqual(reach(t.colors.fg_dim, &.{ t.colors.bg, t.color(.surface_low), t.color(.surface_high) }, 3.0, t.colors.fg), t.color(.outline));
    try std.testing.expectEqual(Color.mix(t.colors.fg_dim, t.colors.bg, 0.5), t.color(.outline_variant));
    try std.testing.expectEqual(Color.mix(t.accent, t.colors.bg, 0.78), t.color(.primary_container));
    const light = themeFor(&owner, .light);
    try std.testing.expectEqual(Color.mix(light.color(.primary), light.colors.bg, 0.85), light.color(.primary_container));
}

test "a role override beats the derived default" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    var t = themeFor(&owner, .dark);
    t.roles.tertiary = hex("#123456");
    try std.testing.expectEqual(hex("#123456"), t.color(.tertiary));
}

test "withAccent sets primary and on_primary and keeps focus and primary_action" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const accent = hex("#e0af68");
    const t = themeFor(&owner, .dark).withAccent(accent);
    try std.testing.expectEqual(accent, t.roles.primary.?);
    try std.testing.expectEqual(accent, t.roles.focus.?);
    try std.testing.expectEqual(accent, t.roles.primary_action.?);
    try std.testing.expectEqual(t.roles.on_primary_action.?, t.roles.on_primary.?);
    const back = t.withPalette(.light);
    try std.testing.expect(back.roles.primary == null);
    try std.testing.expect(back.roles.on_primary == null);
}

test "shape, spacing and type scale defaults" {
    const shape = Shape{};
    try std.testing.expectEqual(@as(f32, 0), shape.none);
    try std.testing.expectEqual(@as(f32, 4), shape.xs);
    try std.testing.expectEqual(@as(f32, 8), shape.s);
    try std.testing.expectEqual(@as(f32, 16), shape.m);
    try std.testing.expectEqual(@as(f32, 28), shape.l);
    try std.testing.expectEqual(@as(f32, 9999), shape.full);
    try std.testing.expectEqual((ControlStyle{}).radius, shape.s);
    const spacing = Spacing{};
    try std.testing.expectEqual(@as(f32, 4), spacing.xs);
    try std.testing.expectEqual(@as(f32, 12), spacing.m);
    try std.testing.expectEqual(@as(f32, 32), spacing.xxl);
    const type_scale = Typography{};
    try std.testing.expectEqual(@as(f32, 48), type_scale.display);
    try std.testing.expectEqual(@as(f32, 28), type_scale.headline);
    try std.testing.expectEqual(@as(f32, 20), type_scale.title);
    try std.testing.expectEqual(@as(f32, 17), type_scale.body);
}

test "state layers" {
    const base = hex("#102030");
    const on = hex("#f0e0d0");
    try std.testing.expectEqual(base, stateFill(base, on, .{}));
    try std.testing.expectEqual(Color.mix(base, on, 0.08), stateFill(base, on, .{ .hovered = true }));
    try std.testing.expectEqual(Color.mix(base, on, 0.10), stateFill(base, on, .{ .pressed = true }));
    try std.testing.expectEqual(Color.mix(base, on, 0.10), stateFill(base, on, .{ .focused = true }));
    try std.testing.expectEqual(Color.mix(base, on, 0.10), stateFill(base, on, .{ .hovered = true, .pressed = true }));
    const off = stateFill(base, on, .{ .disabled = true, .hovered = true });
    try std.testing.expectEqual(@as(f32, 0.12), off.a);
    try std.testing.expectEqual(base.r, off.r);
    try std.testing.expectEqual(@as(f32, 1), stateContent(on, .{}).a);
    try std.testing.expectEqual(@as(f32, 0.38), stateContent(on, .{ .disabled = true }).a);
}

test "hoverFill and activeFill match the state table" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const t = themeFor(&owner, .dark);
    const base = t.colors.blue;
    const on = t.colors.bg_dark;
    try std.testing.expectEqual(stateFill(base, on, .{ .hovered = true }), t.hoverFill(base, on));
    try std.testing.expectEqual(stateFill(base, on, .{ .pressed = true }), t.activeFill(base, on));
}

test "e0 casts no shadow and every higher level blurs more than the one below" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const t = themeFor(&owner, .dark);
    const flat = t.shadowsFor(.e0);
    try std.testing.expect(flat[0] == null and flat[1] == null);

    var previous = [2]f32{ 0, 0 };
    for ([_]Elevation{ .e1, .e2, .e3, .e4, .e5 }) |level| {
        const pair = t.shadowsFor(level);
        for (pair, &previous) |spec, *last| {
            const s = spec.?;
            try std.testing.expect(s.blur > last.*);
            try std.testing.expect(s.alpha > 0 and s.alpha <= 1);
            last.* = s.blur;
        }
    }
}

test "the high contrast palette casts no shadow at any level" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const t = themeFor(&owner, .high_contrast);
    try std.testing.expect(t.elevation_outline);
    for ([_]Elevation{ .e0, .e1, .e2, .e3, .e4, .e5 }) |level| {
        const pair = t.shadowsFor(level);
        try std.testing.expect(pair[0] == null and pair[1] == null);
    }
    try std.testing.expect(!themeFor(&owner, .dark).elevation_outline);
}

test "withPalette keeps an elevation outline that was set by hand" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    var t = themeFor(&owner, .dark);
    t.elevation_outline = true;
    try std.testing.expect(t.withPalette(.light).elevation_outline);
}

test "borders, tracks and secondary text keep their contrast in every palette" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    for (std.enums.values(Palette)) |palette| {
        const t = themeFor(&owner, palette);
        const bg = t.colors.bg;
        const low = t.color(.surface_low);
        const high = t.color(.surface_high);
        try std.testing.expect(t.color(.outline).contrastRatio(bg) >= 3.0);
        try std.testing.expect(t.color(.outline).contrastRatio(low) >= 3.0);
        try std.testing.expect(t.color(.outline).contrastRatio(high) >= 3.0);
        for ([_]Color{ bg, low, high }) |fill| {
            try std.testing.expect(t.color(.on_surface_variant).contrastRatio(fill) >= 4.5);
            try std.testing.expect(t.color(.on_surface).contrastRatio(fill) >= 4.5);
        }
        try std.testing.expect(t.color(.error_color).contrastRatio(low) >= 4.5);
    }
}

test "the older roles still default to usable colors" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const t = themeFor(&owner, .dark);
    try std.testing.expectEqual(t.colors.bg_medium, t.color(.surface));
    try std.testing.expectEqual(t.colors.fg_dim, t.color(.border));
    try std.testing.expectEqual(t.colors.blue, t.color(.primary_action));
    try std.testing.expectEqual(t.colors.bg_dark, t.color(.on_primary_action));
    try std.testing.expectEqual(t.accent, t.color(.focus));
    try std.testing.expectEqual(t.colors.red, t.color(.validation_error));
    try std.testing.expectEqual(t.colors.fg_muted, t.color(.scrollbar_thumb));
    try std.testing.expectEqual(t.colors.bg_dark, t.color(.scrollbar_track));
    for (std.enums.values(Palette)) |palette| {
        const p = themeFor(&owner, palette);
        try std.testing.expect(p.color(.on_primary_action).contrastRatio(p.color(.primary_action)) >= 3.0);
        try std.testing.expect(p.color(.disabled).a == 1);
    }
}

test "controlFill sits one step below its surface and keeps the default without one" {
    var sink = FaultSink{};
    var owner = BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    const t = themeFor(&owner, .dark);
    try std.testing.expectEqual(t.color(.surface_low), t.controlFill(.background));
    try std.testing.expectEqual(t.colors.bg, t.controlFill(.container));
    try std.testing.expectEqual(t.color(.surface), t.controlFill(.container_high));
    var custom = t;
    custom.roles.surface = hex("#123456");
    try std.testing.expectEqual(hex("#123456"), custom.controlFill(.background));
}
