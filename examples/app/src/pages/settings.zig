const phantom = @import("phantom");
const gallery = @import("../app.zig");

const intervals = [_]phantom.Select.Option{
    .{ .label = "Immediately" },
    .{ .label = "Hourly", .enabled = false },
    .{ .label = "Daily" },
    .{ .label = "Weekly" },
};

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    return b.new(Settings{}).widget();
}

const Settings = struct {
    pub fn widget(self: *const Settings) phantom.Widget {
        return phantom.StatefulWidget(Settings, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        overlay: enum { closed, reset } = .closed,
        interval: usize = 2,
        text_size: f32 = 100,
        advanced: phantom.Disclosure.Controller = .{},

        fn showReset(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.base.element.owner.focus) |focus| _ = focus.focusById("settings-reset");
            s.overlay = .reset;
            phantom.markNeedsBuild(s);
        }

        fn close(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.overlay = .closed;
            phantom.markNeedsBuild(s);
        }

        fn select(ctx: *anyopaque, index: usize) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.interval = index;
            phantom.markNeedsBuild(s);
        }

        fn reset(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.interval = 2;
            s.text_size = 100;
            close(ctx);
        }

        fn changeTextSize(ctx: *anyopaque, value: f32) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.text_size = value;
            phantom.markNeedsBuild(s);
        }

        fn textSizePreview(s: *State, b: *phantom.BuildContext) phantom.Widget {
            const theme = phantom.Theme.of(b);
            return gallery.spacedColumn(b, 8, &.{
                gallery.wrappedRow(b, 12, .center, &.{
                    b.new(phantom.Slider{
                        .label = "Text size",
                        .id = "settings-text-size",
                        .value = s.text_size,
                        .min = 75,
                        .max = 150,
                        .step = 5,
                        .width = 224,
                        .value_text = gallery.format(b, "{d} percent", .{s.text_size}),
                        .on_changed = changeTextSize,
                        .ctx = s,
                    }).widget(),
                    gallery.text(b, gallery.format(b, "{d}%", .{s.text_size}), .{ .size = theme.typography.label }),
                }),
                gallery.text(b, "The quick brown fox jumps over the lazy dog.", .{
                    .size = theme.text_size * (s.text_size / 100),
                    .wrap = true,
                }),
            });
        }

        fn resetFrequency(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.interval = 2;
            _ = s.advanced.setExpanded(false);
            phantom.markNeedsBuild(s);
        }

        fn notificationDefaults(ctx: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            return b.new(phantom.Button{
                .variant = .secondary,
                .on_tap = resetFrequency,
                .ctx = ctx.?,
                .child = gallery.text(b, "Reset frequency to Daily", .{}),
            }).widget();
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const background = gallery.page(b, "Settings", &.{
                gallery.section(b, "Notification frequency", b.new(phantom.Select{
                    .id = "settings-interval",
                    .label = "Notification frequency",
                    .options = &intervals,
                    .selected = s.interval,
                    .on_changed = select,
                    .ctx = s,
                }).widget()),
                gallery.section(b, "Defaults", gallery.wrappedRow(b, 8, .center, &.{
                    b.new(phantom.Button{
                        .id = "settings-reset",
                        .variant = .secondary,
                        .on_tap = showReset,
                        .ctx = s,
                        .child = gallery.text(b, "Reset preferences", .{}),
                    }).widget(),
                    gallery.resetAppearanceButton(b),
                })),
                gallery.section(b, "Text size", s.textSizePreview(b)),
                gallery.section(b, "Motion", gallery.wrappedRow(b, 10, .center, &.{
                    gallery.motionToggle(b),
                    gallery.text(b, "Reduce motion", .{}),
                })),
                gallery.section(b, "Advanced settings", b.new(phantom.Disclosure{
                    .label = "Notification defaults",
                    .controller = &s.advanced,
                    .content = .{ .ctx = s, .build = notificationDefaults },
                }).widget()),
            });
            return phantom.Dialog(b, .{
                .background = background,
                .panel = if (s.overlay == .reset) s.resetPanel(b) else null,
                .title = "Reset preferences?",
                .on_dismiss = close,
                .ctx = s,
            });
        }

        fn resetPanel(s: *State, b: *phantom.BuildContext) phantom.Widget {
            const theme = phantom.Theme.of(b);
            const content = b.new(phantom.Column(.{
                .main_size = .min,
                .gap = 14,
                .children = b.newSlice(phantom.Widget, &.{
                    gallery.text(b, "Reset preferences?", .{ .font = theme.body_bold_font, .size = theme.typography.heading, .wrap = true }),
                    gallery.text(b, "Notification frequency will return to Daily and text size to 100%.", .{ .size = theme.typography.label, .wrap = true }),
                    gallery.wrappedRow(b, 8, .center, &.{
                        b.new(phantom.Button{
                            .id = "settings-cancel",
                            .variant = .secondary,
                            .on_tap = close,
                            .ctx = s,
                            .child = gallery.text(b, "Cancel", .{}),
                        }).widget(),
                        b.new(phantom.Button{
                            .id = "settings-confirm",
                            .on_tap = reset,
                            .ctx = s,
                            .child = gallery.text(b, "Reset", .{ .color = theme.color(.on_primary_action) }),
                        }).widget(),
                    }),
                }),
            })).widget();
            return b.new(phantom.Padding{
                .insets = .all(12),
                .child = panel(b, 360, content),
            }).widget();
        }
    };
};

fn panel(b: *phantom.BuildContext, width: f32, child: phantom.Widget) phantom.Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.SizedBox{
        .width = width,
        .child = b.new(phantom.DecoratedBox{
            .color = theme.color(.surface),
            .border_color = theme.color(.border),
            .border_width = 1,
            .radius = theme.radius,
            .child = b.new(phantom.Padding{ .insets = .all(16), .child = child }).widget(),
        }).widget(),
    }).widget();
}
