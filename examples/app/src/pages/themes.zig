const phantom = @import("phantom");
const gallery = @import("../app.zig");

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    return gallery.page(b, "Themes", &.{
        gallery.section(b, "Gallery theme", gallery.themePicker(b)),
        gallery.wrappedRow(b, 12, .start, &.{
            b.new(Preview{ .palette = .dark }).widget(),
            b.new(Preview{ .palette = .light }).widget(),
            b.new(Preview{ .palette = .high_contrast }).widget(),
        }),
        gallery.section(b, "Accent color", gallery.accentPicker(b)),
        gallery.section(b, "Tonal roles and their on colors", roles(b)),
        gallery.section(b, "Surface ladder: Surface nests container and container_high", ladder(b)),
        gallery.section(b, "Shape scale", shapes(b)),
        gallery.section(b, "Elevation e0 to e5", elevations(b)),
        gallery.section(b, "State layers", stateLayers(b)),
    });
}

const Preview = struct {
    palette: phantom.Palette,

    pub fn widget(self: *const Preview) phantom.Widget {
        return phantom.StatefulWidget(Preview, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        palette: phantom.Palette = undefined,
        theme: phantom.ThemeData = undefined,

        pub fn initState(s: *State, config: *const Preview) !void {
            s.palette = config.palette;
        }

        pub fn didUpdateWidget(s: *State, config: *const Preview) !void {
            s.palette = config.palette;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            s.theme = phantom.Theme.of(b).*.withPalette(s.palette);
            return b.new(phantom.Theme{
                .data = &s.theme,
                .child = b.new(Samples{ .palette = s.palette }).widget(),
            }).widget();
        }
    };
};

const Samples = struct {
    palette: phantom.Palette,

    pub fn widget(self: *const Samples) phantom.Widget {
        return phantom.StatefulWidget(Samples, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        palette: phantom.Palette = undefined,
        notifications: bool = true,

        pub fn initState(s: *State, config: *const Samples) !void {
            s.palette = config.palette;
        }

        pub fn didUpdateWidget(s: *State, config: *const Samples) !void {
            s.palette = config.palette;
        }

        fn setNotifications(ctx: *anyopaque, value: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.notifications = value;
            phantom.markNeedsBuild(s);
        }

        fn toggleNotifications(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            setNotifications(ctx, !s.notifications);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const title = switch (s.palette) {
                .dark => "Dark",
                .light => "Light",
                .high_contrast => "High contrast",
            };
            const children = b.newSlice(phantom.Widget, &.{
                gallery.text(b, title, .{ .font = theme.body_bold_font, .size = theme.typography.heading }),
                b.new(phantom.TextField{
                    .outlined = true,
                    .label = "Display name",
                    .placeholder = "e.g. Ada",
                }).widget(),
                gallery.wrappedRow(b, 8, .center, &.{
                    b.new(phantom.Switch{
                        .value = s.notifications,
                        .label = "Notifications",
                        .on_changed = setNotifications,
                        .ctx = s,
                    }).widget(),
                    gallery.text(b, "Notifications", .{ .size = theme.typography.label }),
                }),
                b.new(phantom.Button{
                    .on_tap = toggleNotifications,
                    .ctx = s,
                    .child = gallery.text(b, if (s.notifications) "Turn off" else "Turn on", .{
                        .font = theme.body_bold_font,
                        .size = theme.typography.label,
                        .color = theme.color(.on_primary_action),
                    }),
                }).widget(),
            });
            return b.new(phantom.SizedBox{
                .max_width = 272,
                .child = b.new(phantom.DecoratedBox{
                    .color = theme.colors.bg,
                    .radius = theme.radius,
                    .border_color = theme.color(.border),
                    .border_width = 1,
                    .child = b.new(phantom.Padding{
                        .insets = .all(16),
                        .child = b.new(phantom.Column(.{ .gap = 14, .children = children })).widget(),
                    }).widget(),
                }).widget(),
            }).widget();
        }
    };
};

fn roles(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const Pair = struct { name: []const u8, fill: phantom.Color, on: phantom.Color };
    const pairs = [_]Pair{
        .{ .name = "primary", .fill = theme.color(.primary), .on = theme.color(.on_primary) },
        .{ .name = "primary_container", .fill = theme.color(.primary_container), .on = theme.color(.on_primary_container) },
        .{ .name = "secondary", .fill = theme.color(.secondary), .on = theme.color(.on_secondary) },
        .{ .name = "secondary_container", .fill = theme.color(.secondary_container), .on = theme.color(.on_secondary_container) },
        .{ .name = "tertiary", .fill = theme.color(.tertiary), .on = theme.color(.on_tertiary) },
        .{ .name = "tertiary_container", .fill = theme.color(.tertiary_container), .on = theme.color(.on_tertiary_container) },
        .{ .name = "error_color", .fill = theme.color(.error_color), .on = theme.color(.on_error) },
        .{ .name = "error_container", .fill = theme.color(.error_container), .on = theme.color(.on_error_container) },
    };
    var tiles: [pairs.len]phantom.Widget = undefined;
    for (pairs, &tiles) |pair, *out| {
        out.* = b.new(phantom.DecoratedBox{
            .color = pair.fill,
            .radius = theme.shape.s,
            .child = b.new(phantom.SizedBox{
                .width = 168,
                .height = 56,
                .child = b.new(phantom.Center(.{ .child = gallery.text(b, pair.name, .{ .size = 15, .color = pair.on }) })).widget(),
            }).widget(),
        }).widget();
    }
    return gallery.wrappedRow(b, 12, .center, &tiles);
}

const LevelCard = struct {
    label: []const u8,
    child: ?phantom.Widget = null,

    pub fn widget(self: *const LevelCard) phantom.Widget {
        return phantom.StatefulWidget(LevelCard, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: []const u8 = "",
        child: ?phantom.Widget = null,

        pub fn initState(s: *State, config: *const LevelCard) !void {
            s.label = config.label;
            s.child = config.child;
        }

        pub fn didUpdateWidget(s: *State, config: *const LevelCard) !void {
            s.label = config.label;
            s.child = config.child;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const inner = if (s.child) |child| gallery.spacedColumn(b, 10, &.{
                gallery.text(b, s.label, .{ .size = 15 }),
                child,
            }) else gallery.text(b, s.label, .{ .size = 15 });
            return b.new(phantom.DecoratedBox{
                .color = phantom.Theme.surfaceFill(b),
                .radius = theme.shape.m,
                .child = b.new(phantom.Padding{ .insets = .all(14), .child = inner }).widget(),
            }).widget();
        }
    };
};

fn ladder(b: *phantom.BuildContext) phantom.Widget {
    const high = b.new(phantom.Surface{
        .level = .container_high,
        .child = b.new(LevelCard{ .label = "container_high" }).widget(),
    });
    const outer = b.new(phantom.Surface{
        .level = .container,
        .child = b.new(LevelCard{ .label = "container", .child = b.new(phantom.SizedBox{ .width = 300, .child = high.widget() }).widget() }).widget(),
    });
    return b.new(phantom.SizedBox{ .width = 340, .child = outer.widget() }).widget();
}

fn shapes(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const Step = struct { name: []const u8, radius: f32 };
    const steps = [_]Step{
        .{ .name = "none", .radius = theme.shape.none },
        .{ .name = "xs", .radius = theme.shape.xs },
        .{ .name = "s", .radius = theme.shape.s },
        .{ .name = "m", .radius = theme.shape.m },
        .{ .name = "l", .radius = theme.shape.l },
        .{ .name = "full", .radius = theme.shape.full },
    };
    var boxes: [steps.len]phantom.Widget = undefined;
    for (steps, &boxes) |step, *out| {
        out.* = b.new(phantom.DecoratedBox{
            .color = theme.color(.primary_container),
            .radius = step.radius,
            .child = b.new(phantom.SizedBox{
                .width = 84,
                .height = 72,
                .child = b.new(phantom.Center(.{ .child = gallery.text(b, step.name, .{ .size = 15, .color = theme.color(.on_primary_container) }) })).widget(),
            }).widget(),
        }).widget();
    }
    return gallery.wrappedRow(b, 16, .center, &boxes);
}

fn elevations(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const levels = [_]phantom.theme.Elevation{ .e0, .e1, .e2, .e3, .e4, .e5 };
    var cards: [levels.len]phantom.Widget = undefined;
    for (levels, &cards) |level, *out| {
        out.* = b.new(phantom.Padding{
            .insets = .all(4),
            .child = b.new(phantom.DecoratedBox{
                .color = theme.color(.surface_high),
                .radius = theme.shape.m,
                .elevation = level,
                .child = b.new(phantom.SizedBox{
                    .width = 84,
                    .height = 72,
                    .child = b.new(phantom.Center(.{ .child = gallery.text(b, @tagName(level), .{ .size = 15 }) })).widget(),
                }).widget(),
            }).widget(),
        }).widget();
    }
    return gallery.wrappedRow(b, 8, .center, &cards);
}

fn stateLayers(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const Sample = struct { name: []const u8, state: phantom.theme.State };
    const samples = [_]Sample{
        .{ .name = "Rest", .state = .{} },
        .{ .name = "Hover", .state = .{ .hovered = true } },
        .{ .name = "Pressed", .state = .{ .pressed = true } },
        .{ .name = "Disabled", .state = .{ .disabled = true } },
    };
    const primary = theme.color(.primary);
    const on_primary = theme.color(.on_primary);
    const on_surface = theme.color(.on_surface);
    var pills: [samples.len]phantom.Widget = undefined;
    for (samples, &pills) |sample, *out| {
        const fill = if (sample.state.disabled)
            phantom.theme.stateFill(on_surface, on_surface, sample.state)
        else
            phantom.theme.stateFill(primary, on_primary, sample.state);
        const label = if (sample.state.disabled) phantom.theme.stateContent(on_surface, sample.state) else on_primary;
        out.* = b.new(phantom.DecoratedBox{
            .color = fill,
            .radius = theme.shape.full,
            .child = b.new(phantom.Padding{
                .insets = .symmetric(24, 12),
                .child = gallery.text(b, sample.name, .{ .size = theme.typography.label, .color = label }),
            }).widget(),
        }).widget();
    }
    return gallery.wrappedRow(b, 12, .center, &pills);
}
