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
