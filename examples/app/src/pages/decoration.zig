const phantom = @import("phantom");
const gallery = @import("../app.zig");

const wallpaper_png = @embedFile("../wallpaper.png");

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    return gallery.page(b, "Decoration", &.{
        gallery.section(b, "DecoratedBox paints a colour, a corner radius and a border behind its child", boxes(b)),
        gallery.section(b, "ClipRRect cuts its child to a rounded rectangle", clips(b)),
        gallery.section(b, "ColoredBox swatches of the theme colours", swatches(b)),
        gallery.section(b, "Gradient fills at three angles", gradients(b)),
        gallery.section(b, "Per-corner radii", corners(b)),
        gallery.section(b, "Backdrop blur behind a translucent surface", blur_demo.widget()),
    });
}

fn decorated(
    b: *phantom.BuildContext,
    caption: []const u8,
    color: ?phantom.Color,
    radius: f32,
    border: ?phantom.Color,
) phantom.Widget {
    const box = b.new(phantom.DecoratedBox{
        .color = color,
        .radius = radius,
        .border_color = border,
        .border_width = if (border != null) 2 else 0,
        .child = b.new(phantom.SizedBox{
            .width = 140,
            .height = 80,
            .child = b.new(phantom.Center(.{ .child = gallery.text(b, caption, .{ .size = 16 }) })).widget(),
        }).widget(),
    });
    return box.widget();
}

fn boxes(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    return gallery.wrappedRow(b, 16, .center, &.{
        decorated(b, "colour", c.bg_medium, 0, null),
        decorated(b, "radius 16", c.bg_medium, 16, null),
        decorated(b, "border", null, 0, c.blue),
        decorated(b, "all three", c.bg_medium, 24, c.purple),
    });
}

fn clips(b: *phantom.BuildContext) phantom.Widget {
    const radii = [_]f32{ 0, 16, 60 };
    var images: [radii.len]phantom.Widget = undefined;
    for (radii, &images) |radius, *out| {
        const image = b.new(phantom.Image{ .bytes = wallpaper_png, .width = 180, .height = 120 });
        out.* = b.new(phantom.ClipRRect{ .radius = radius, .child = image.widget() }).widget();
    }
    return gallery.wrappedRow(b, 16, .center, &images);
}

fn swatches(b: *phantom.BuildContext) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    const Named = struct { name: []const u8, color: phantom.Color };
    const named = [_]Named{
        .{ .name = "bg", .color = c.bg },
        .{ .name = "bg_medium", .color = c.bg_medium },
        .{ .name = "bg_dark", .color = c.bg_dark },
        .{ .name = "fg", .color = c.fg },
        .{ .name = "fg_muted", .color = c.fg_muted },
        .{ .name = "blue", .color = c.blue },
        .{ .name = "cyan", .color = c.cyan },
        .{ .name = "teal", .color = c.teal },
        .{ .name = "green", .color = c.green },
        .{ .name = "yellow", .color = c.yellow },
        .{ .name = "orange", .color = c.orange },
        .{ .name = "red", .color = c.red },
        .{ .name = "purple", .color = c.purple },
    };
    var tiles: [named.len]phantom.Widget = undefined;
    for (named, &tiles) |n, *out| {
        const box = b.new(phantom.SizedBox{
            .width = 96,
            .height = 56,
            .child = b.new(phantom.ColoredBox{ .color = n.color, .radius = 8 }).widget(),
        });
        out.* = gallery.spacedColumn(b, 4, &.{
            outlined(b, box.widget()),
            gallery.text(b, n.name, .{ .size = 14, .color = c.fg_muted }),
        });
    }
    return gallery.wrappedRow(b, 12, .center, &tiles);
}

/// The darkest swatches vanish on the page background, so each gets an outline.
fn outlined(b: *phantom.BuildContext, child: phantom.Widget) phantom.Widget {
    const c = phantom.Theme.of(b).colors;
    return b.new(phantom.DecoratedBox{
        .border_color = c.fg_dim,
        .border_width = 1,
        .radius = 8,
        .child = child,
    }).widget();
}

fn gradients(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const angles = [_]f32{ 90, 135, 180 };
    const stops = b.newSlice(phantom.display_list.GradientStop, &.{
        .{ .offset = 0, .color = theme.color(.primary) },
        .{ .offset = 1, .color = theme.color(.tertiary) },
    });
    var tiles: [angles.len]phantom.Widget = undefined;
    for (angles, &tiles) |angle, *out| {
        const caption = b.arena.print("{d} degrees", .{@as(u32, @intFromFloat(angle))}) catch "angle";
        out.* = b.new(phantom.DecoratedBox{
            .gradient = .{ .angle = angle, .stops = stops },
            .radius = theme.shape.m,
            .child = b.new(phantom.SizedBox{
                .width = 160,
                .height = 96,
                .child = b.new(phantom.Center(.{ .child = gallery.text(b, caption, .{ .size = 15, .color = theme.color(.on_primary) }) })).widget(),
            }).widget(),
        }).widget();
    }
    return gallery.wrappedRow(b, 16, .center, &tiles);
}

fn corners(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const Case = struct { name: []const u8, radii: phantom.display_list.CornerRadii };
    const l = theme.shape.l;
    const cases = [_]Case{
        .{ .name = "all", .radii = .{ .tl = l, .tr = l, .br = l, .bl = l } },
        .{ .name = "top", .radii = .{ .tl = l, .tr = l, .br = 0, .bl = 0 } },
        .{ .name = "one", .radii = .{ .tl = l, .tr = 0, .br = 0, .bl = 0 } },
        .{ .name = "mixed", .radii = .{ .tl = l, .tr = 4, .br = l, .bl = 4 } },
    };
    var tiles: [cases.len]phantom.Widget = undefined;
    for (cases, &tiles) |case, *out| {
        out.* = b.new(phantom.DecoratedBox{
            .color = theme.color(.secondary_container),
            .corners = case.radii,
            .child = b.new(phantom.SizedBox{
                .width = 120,
                .height = 80,
                .child = b.new(phantom.Center(.{ .child = gallery.text(b, case.name, .{ .size = 15, .color = theme.color(.on_secondary_container) }) })).widget(),
            }).widget(),
        }).widget();
    }
    return gallery.wrappedRow(b, 16, .center, &tiles);
}

const BlurDemo = struct {
    pub fn widget(self: *const BlurDemo) phantom.Widget {
        return phantom.StatefulWidget(BlurDemo, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        theme: phantom.ThemeData = undefined,

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            s.theme = phantom.Theme.of(b).*;
            s.theme.surface_blur = 12;
            return b.new(phantom.Theme{ .data = &s.theme, .child = b.new(BlurScene{}).widget() }).widget();
        }
    };
};
var blur_demo: BlurDemo = .{};

const BlurScene = struct {
    pub fn widget(self: *const BlurScene) phantom.Widget {
        return phantom.StatefulWidget(BlurScene, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},

        pub fn build(_: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            var fill = theme.color(.surface_high);
            fill.a = 0.55;
            const image = b.new(phantom.Image{ .bytes = wallpaper_png, .width = 420, .height = 220 });
            const panel = b.new(phantom.DecoratedBox{
                .color = fill,
                .radius = theme.shape.l,
                .elevation = .e3,
                .blur = theme.surface_blur,
                .child = b.new(phantom.Padding{
                    .insets = .all(20),
                    .child = gallery.text(b, "A translucent surface blurs the picture behind it", .{ .size = theme.typography.label, .wrap = true }),
                }).widget(),
            });
            return b.new(phantom.Stack{ .children = b.newSlice(phantom.Widget, &.{
                image.widget(),
                b.new(phantom.Positioned{
                    .left = 90,
                    .top = 50,
                    .child = b.new(phantom.SizedBox{ .width = 240, .child = panel.widget() }).widget(),
                }).widget(),
            }) }).widget();
        }
    };
};
