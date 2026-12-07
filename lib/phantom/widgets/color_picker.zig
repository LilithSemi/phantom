const std = @import("std");
const phantom = @import("../../phantom.zig");
const PopupAnchor = @import("popup_anchor.zig").PopupAnchor;

/// Edits an opaque sRGB accent. The caller owns the applied value.
pub const ColorPicker = struct {
    pub const Rgb = u24;

    id: []const u8,
    label: []const u8,
    value: Rgb,
    on_apply: *const fn (*anyopaque, Rgb) void,
    ctx: *anyopaque,

    pub fn widget(self: *const ColorPicker) phantom.Widget {
        return phantom.StatefulWidget(ColorPicker, self);
    }

    pub fn color(rgb: Rgb) phantom.Color {
        return phantom.Color.rgb(channel(rgb, 16), channel(rgb, 8), channel(rgb, 0));
    }

    pub fn fromColor(value: phantom.Color) Rgb {
        return (@as(Rgb, byte(value.r)) << 16) | (@as(Rgb, byte(value.g)) << 8) | byte(value.b);
    }

    fn byte(value: f32) u8 {
        return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
    }

    fn channel(rgb: Rgb, shift: u5) f32 {
        return @as(f32, @floatFromInt((rgb >> shift) & 255)) / 255;
    }

    fn parseHex(input: []const u8) ?Rgb {
        const text = std.mem.trim(u8, input, " \t\r\n");
        const digits = if (std.mem.startsWith(u8, text, "#")) text[1..] else text;
        if (digits.len != 6) return null;
        for (digits) |digit| if (!std.ascii.isHex(digit)) return null;
        return std.fmt.parseInt(Rgb, digits, 16) catch null;
    }

    fn hex(buffer: []u8, rgb: Rgb) []const u8 {
        return std.fmt.bufPrint(buffer, "#{X:0>6}", .{rgb}) catch unreachable;
    }

    const presets = [_]struct { label: []const u8, value: Rgb }{
        .{ .label = "Blue", .value = 0x7aa2f7 },
        .{ .label = "Teal", .value = 0x2ac3a2 },
        .{ .label = "Amber", .value = 0xe0af68 },
        .{ .label = "Pink", .value = 0xf7768e },
        .{ .label = "Violet", .value = 0xbb9af7 },
    };

    pub const State = struct {
        base: phantom.StateBase = .{},
        id: phantom.focus.OwnedId = .{},
        label: phantom.focus.OwnedId = .{},
        applied: Rgb = 0,
        draft: Rgb = 0,
        open: bool = false,
        invalid: bool = false,
        field: phantom.TextFieldController = .{},
        on_apply: @FieldType(ColorPicker, "on_apply") = undefined,
        ctx: *anyopaque = undefined,
        swatches: [presets.len]Swatch = undefined,
        sliders: [3]Channel = undefined,

        const Swatch = struct {
            picker: *State,
            value: Rgb,

            fn choose(ctx: *anyopaque) void {
                const self: *Swatch = @ptrCast(@alignCast(ctx));
                self.picker.setDraft(self.value, true);
            }
        };

        const Channel = struct {
            picker: *State,
            shift: u5,

            fn changed(ctx: *anyopaque, value: f32) void {
                const self: *Channel = @ptrCast(@alignCast(ctx));
                const mask = @as(Rgb, 255) << self.shift;
                const next = @as(Rgb, @intFromFloat(@round(std.math.clamp(value, 0, 255)))) << self.shift;
                self.picker.setDraft((self.picker.draft & ~mask) | next, true);
            }
        };

        pub fn initState(s: *State, config: *const ColorPicker) !void {
            try s.id.set(s.base.gpa(), config.id);
            errdefer s.id.deinit(s.base.gpa());
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const ColorPicker) !void {
            try s.label.set(s.base.gpa(), config.label);
            s.applied = config.value;
            s.on_apply = config.on_apply;
            s.ctx = config.ctx;
        }

        pub fn dispose(s: *State) void {
            s.id.deinit(s.base.gpa());
            s.label.deinit(s.base.gpa());
        }

        fn show(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.open) return;
            s.draft = s.applied;
            s.invalid = false;
            s.open = true;
            s.base.element.owner.disclosure_revision +%= 1;
            phantom.markNeedsBuild(s);
        }

        fn close(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.open) return;
            s.open = false;
            s.base.element.owner.disclosure_revision +%= 1;
            if (s.base.element.owner.focus) |focus| focus.requestFocusById(s.base.gpa(), s.id.text.?) catch
                s.base.sink().report(.oom, "could not restore color picker focus");
            phantom.markNeedsBuild(s);
        }

        fn apply(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.open or s.invalid) return;
            close(ctx);
            s.on_apply(s.ctx, s.draft);
        }

        fn setDraft(s: *State, value: Rgb, sync_field: bool) void {
            var buffer: [7]u8 = undefined;
            if (sync_field) s.field.setText(hex(&buffer, value)) catch {
                s.base.sink().report(.oom, "could not update the hex field");
                return;
            };
            s.draft = value;
            s.invalid = false;
            phantom.markNeedsBuild(s);
        }

        fn editHex(ctx: *anyopaque, text: []const u8) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (parseHex(text)) |value| {
                s.setDraft(value, false);
            } else {
                s.invalid = true;
                phantom.markNeedsBuild(s);
            }
        }

        fn preview(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const accent = color(s.draft);
            const foreground = theme.withAccent(accent).color(.on_primary_action);
            const sample = b.new(phantom.DecoratedBox{
                .color = accent,
                .radius = theme.controls.radius,
                .child = b.new(phantom.Padding{
                    .insets = .symmetric(12, 6),
                    .child = b.new(phantom.Text{ .text = "Primary button", .color = foreground }).widget(),
                }).widget(),
            }).widget();
            const ring = b.new(phantom.DecoratedBox{
                .border_color = accent,
                .radius = theme.controls.radius,
                .border_width = theme.controls.focus_width,
                .child = b.new(phantom.Padding{
                    .insets = .symmetric(12, 6),
                    .child = b.new(phantom.Text{ .text = "Focus ring" }).widget(),
                }).widget(),
            }).widget();
            const contrast = try b.arena.print(
                "Accent on preview background {d:.2}:1\nButton text on accent {d:.2}:1",
                .{ accent.contrastRatio(theme.colors.bg), foreground.contrastRatio(accent) },
            );
            return b.new(phantom.DecoratedBox{
                .color = theme.color(.surface_low),
                .radius = theme.controls.radius,
                .child = b.new(phantom.Padding{
                    .insets = .all(12),
                    .child = b.new(phantom.Column(.{
                        .main_size = .min,
                        .gap = 8,
                        .children = b.newSlice(phantom.Widget, &.{
                            b.new(phantom.Text{ .text = "Accent text", .color = accent, .wrap = true }).widget(),
                            b.new(phantom.Wrap(.{
                                .gap = 8,
                                .run_gap = 8,
                                .children = b.newSlice(phantom.Widget, &.{ sample, ring }),
                            })).widget(),
                            b.new(phantom.Focus{
                                .enabled = false,
                                .semantics = .{ .role = .group, .name = contrast },
                                .child = b.new(phantom.Text{ .text = contrast, .size = theme.typography.caption, .wrap = true }).widget(),
                            }).widget(),
                        }),
                    })).widget(),
                }).widget(),
            }).widget();
        }

        fn panel(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            var swatches: [presets.len]phantom.Widget = undefined;
            for (&swatches, presets, &s.swatches) |*out, preset, *slot| {
                slot.* = .{ .picker = s, .value = preset.value };
                const swatch_color = color(preset.value);
                const selected = s.draft == preset.value and !s.invalid;
                const fill = b.new(phantom.ColoredBox{ .color = swatch_color, .radius = 5 }).widget();
                const sample = if (selected) b.new(phantom.Stack{
                    .children = b.newSlice(phantom.Widget, &.{
                        fill,
                        b.new(phantom.Center(.{ .child = b.new(phantom.Icon{
                            .id = .check,
                            .size = 16,
                            .color = theme.withAccent(swatch_color).color(.on_primary_action),
                        }).widget() })).widget(),
                    }),
                }).widget() else fill;
                out.* = b.new(phantom.Button{
                    .label = preset.label,
                    .variant = .secondary,
                    .radius = theme.shape.s,
                    .padding = .all(4),
                    .on_tap = Swatch.choose,
                    .ctx = slot,
                    .child = b.new(phantom.SizedBox{
                        .width = 34,
                        .height = 34,
                        .child = sample,
                    }).widget(),
                }).widget();
            }
            var channel_rows: [3]phantom.Widget = undefined;
            for (&channel_rows, &s.sliders, [_][]const u8{ "Red", "Green", "Blue" }, [_]u5{ 16, 8, 0 }) |*row, *slot, name, shift| {
                slot.* = .{ .picker = s, .shift = shift };
                const value = (s.draft >> shift) & 255;
                row.* = b.new(phantom.Row(.{
                    .cross = .center,
                    .gap = 8,
                    .children = b.newSlice(phantom.Widget, &.{
                        b.new(phantom.SizedBox{
                            .width = 88,
                            .child = b.new(phantom.Text{ .text = try b.arena.print("{s} {d}", .{ name, value }), .size = theme.typography.caption }).widget(),
                        }).widget(),
                        b.new(phantom.Expanded(.{ .child = b.new(phantom.Slider{
                            .label = name,
                            .value = @floatFromInt(value),
                            .max = 255,
                            .step = 1,
                            .on_changed = Channel.changed,
                            .ctx = slot,
                        }).widget() })).widget(),
                    }),
                })).widget();
            }
            var buffer: [7]u8 = undefined;
            const field = b.new(phantom.TextField{
                .label = "Hex color",
                .outlined = true,
                .autofocus = true,
                .text = try b.arena.dupe(u8, hex(&buffer, s.draft)),
                .error_text = if (s.invalid) "Enter six hex digits, such as #7AA2F7." else "",
                .controller = &s.field,
                .on_change = editHex,
                .ctx = s,
            }).widget();
            const actions = b.new(phantom.Wrap(.{
                .gap = 8,
                .run_gap = 8,
                .children = b.newSlice(phantom.Widget, &.{
                    b.new(phantom.Button{
                        .variant = .text,
                        .on_tap = close,
                        .ctx = s,
                        .child = b.new(phantom.Text{ .text = "Cancel" }).widget(),
                    }).widget(),
                    b.new(phantom.Button{
                        .enabled = !s.invalid,
                        .on_tap = apply,
                        .ctx = s,
                        .child = b.new(phantom.Text{ .text = "Apply" }).widget(),
                    }).widget(),
                }),
            })).widget();
            const contents = b.new(phantom.Column(.{
                .main_size = .min,
                .cross = .stretch,
                .gap = 8,
                .children = b.newSlice(phantom.Widget, &.{
                    b.new(phantom.Wrap(.{ .gap = 6, .run_gap = 6, .children = b.newSlice(phantom.Widget, &swatches) })).widget(),
                    field,
                    channel_rows[0],
                    channel_rows[1],
                    channel_rows[2],
                    try s.preview(b),
                    actions,
                }),
            })).widget();
            return b.new(phantom.Focus{
                .modal = true,
                .on_escape = close,
                .ctx = s,
                .semantics = .{ .role = .dialog, .name = s.label.text orelse "" },
                .child = b.new(phantom.SizedBox{
                    .width = 416,
                    .child = b.new(phantom.DecoratedBox{
                        .color = theme.color(.surface_high),
                        .radius = theme.shape.l,
                        .elevation = .e3,
                        .child = b.new(phantom.ScrollView{
                            .shrink_wrap = true,
                            .keyboard_navigation = false,
                            .child = b.new(phantom.Padding{ .insets = .all(12), .child = contents }).widget(),
                        }).widget(),
                    }).widget(),
                }).widget(),
            }).widget();
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            var buffer: [7]u8 = undefined;
            const trigger = b.new(phantom.Button{
                .id = s.id.text,
                .variant = .secondary,
                .radius = phantom.Theme.of(b).shape.s,
                .dialog_expanded = s.open,
                .label = s.label.text,
                .on_tap = show,
                .ctx = s,
                .child = b.new(phantom.Row(.{
                    .main_size = .min,
                    .cross = .center,
                    .gap = 8,
                    .children = b.newSlice(phantom.Widget, &.{
                        b.new(phantom.SizedBox{
                            .width = 16,
                            .height = 16,
                            .child = b.new(phantom.ColoredBox{ .color = color(s.applied), .radius = 4 }).widget(),
                        }).widget(),
                        b.new(phantom.Text{ .text = try b.arena.print("{s}  {s}", .{ s.label.text orelse "", hex(&buffer, s.applied) }), .wrap = true }).widget(),
                    }),
                })).widget(),
            }).widget();
            return b.new(PopupAnchor{
                .trigger = trigger,
                .panel = if (s.open) try s.panel(b) else null,
                .anchor_id = s.id.text,
                .dismiss = close,
                .ctx = s,
            }).widget();
        }
    };
};

test "ColorPicker parses opaque hex and computes contrast for preview pairs" {
    const Rgb = ColorPicker.Rgb;
    try std.testing.expectEqual(@as(?Rgb, 0x7aa2f7), ColorPicker.parseHex(" #7Aa2F7 "));
    try std.testing.expect(ColorPicker.parseHex("#123") == null);
    try std.testing.expect(ColorPicker.parseHex("#12_345") == null);
    try std.testing.expect(ColorPicker.parseHex("#12345g") == null);
    try std.testing.expectEqual(@as(Rgb, 0x12abef), ColorPicker.fromColor(ColorPicker.color(0x12abef)));
    try std.testing.expectApproxEqAbs(@as(f32, 21), ColorPicker.color(0).contrastRatio(ColorPicker.color(0xffffff)), 0.001);
    try std.testing.expectEqual(@as(f32, 1), ColorPicker.color(0x7aa2f7).contrastRatio(ColorPicker.color(0x7aa2f7)));
}

test "ColorPicker opens a surface_high panel with e3 shadows" {
    const Noop = struct {
        fn apply(_: *anyopaque, _: ColorPicker.Rgb) void {}
    };
    var ctx: u8 = 0;
    const config: ColorPicker = .{ .id = "accent", .label = "Accent", .value = 0x7aa2f7, .on_apply = Noop.apply, .ctx = &ctx };
    var h = try phantom.testing.mount(std.testing.allocator, config.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("accent"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var panel = false;
    var shadows: usize = 0;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .shadow => shadows += 1,
        .rrect => |r| if (std.meta.eql(r.color, theme.color(.surface_high))) {
            panel = true;
        },
        else => {},
    };
    try std.testing.expect(panel);
    try std.testing.expectEqual(@as(usize, 2), shadows);
}
