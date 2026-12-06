const phantom = @import("../../phantom.zig");
const std = @import("std");
const OverlayTransition = @import("overlay_transition.zig").OverlayTransition;
const AnchoredPanel = @import("anchored_panel.zig").AnchoredPanel;

/// Place a dismissible dialog over a stable background subtree. While open,
/// focus stays in the dialog and returns to the previous control on close.
pub fn Dialog(b: *phantom.BuildContext, opts: struct {
    background: phantom.Widget,
    panel: ?phantom.Widget,
    title: []const u8,
    on_dismiss: *const fn (*anyopaque) void,
    ctx: *anyopaque,
}) phantom.Widget {
    const panel = if (opts.panel) |child| b.new(phantom.GestureDetector{
        .on_tap = keepOpen,
        .ctx = opts.ctx,
        .child = b.new(phantom.Focus{
            .modal = true,
            .on_escape = opts.on_dismiss,
            .ctx = opts.ctx,
            .semantics = .{ .role = .dialog, .name = opts.title },
            .child = child,
        }).widget(),
    }).widget() else null;
    return b.new(phantom.Stack{ .children = b.newSlice(phantom.Widget, &.{
        opts.background,
        animatedScrim(b, panel != null, 0.56, opts.on_dismiss, opts.ctx),
        b.new(phantom.Center(.{
            .child = b.new(OverlayTransition{ .child = panel, .from = .{ .x = 0, .y = 10 } }).widget(),
        })).widget(),
    }) }).widget();
}

/// Place a panel over a stable subtree with a dismissible pointer scrim.
/// The panel supplies its own focus scope.
pub fn ModalLayer(b: *phantom.BuildContext, opts: struct {
    background: phantom.Widget,
    panel: ?phantom.Widget,
    /// ID of the focusable trigger in the background.
    anchor_id: ?[]const u8 = null,
    on_dismiss: *const fn (*anyopaque) void,
    ctx: *anyopaque,
}) phantom.Widget {
    var children: [3]phantom.Widget = undefined;
    children[0] = opts.background;
    var count: usize = 1;
    if (opts.panel) |panel| {
        const scrim = b.new(phantom.GestureDetector{
            .on_tap = opts.on_dismiss,
            .ctx = opts.ctx,
            .child = b.new(phantom.ColoredBox{ .color = .{ .a = 0.56 } }).widget(),
        });
        children[1] = b.new(phantom.Positioned{
            .top = 0,
            .right = 0,
            .bottom = 0,
            .left = 0,
            .child = scrim.widget(),
        }).widget();
        const surface = b.new(phantom.GestureDetector{
            .on_tap = keepOpen,
            .ctx = opts.ctx,
            .child = panel,
        }).widget();
        children[2] = if (opts.anchor_id) |id|
            b.new(phantom.Positioned{
                .top = 0,
                .right = 0,
                .bottom = 0,
                .left = 0,
                .child = b.new(AnchoredPanel{ .id = id, .child = surface }).widget(),
            }).widget()
        else
            b.new(phantom.Center(.{ .child = surface })).widget();
        count = 3;
    }
    return b.new(phantom.Stack{ .children = b.newSlice(phantom.Widget, children[0..count]) }).widget();
}

pub fn animatedScrim(b: *phantom.BuildContext, open: bool, alpha: f32, dismiss: *const fn (*anyopaque) void, ctx: *anyopaque) phantom.Widget {
    const scrim = if (open) b.new(phantom.GestureDetector{
        .on_tap = dismiss,
        .blocks_scroll = true,
        .ctx = ctx,
        .child = b.new(phantom.ColoredBox{ .color = .{ .a = alpha } }).widget(),
    }).widget() else null;
    return b.new(phantom.Positioned{
        .top = 0,
        .right = 0,
        .bottom = 0,
        .left = 0,
        .child = b.new(OverlayTransition{ .child = scrim }).widget(),
    }).widget();
}

fn keepOpen(_: *anyopaque) void {}

test "modal focus wraps both ways and restores the opener after unmount" {
    const Probe = struct {
        fn dismiss(ctx: *anyopaque) void {
            const dismissed: *bool = @ptrCast(ctx);
            dismissed.* = true;
        }
    };
    var dismissed = false;
    var leaf = phantom.ColoredBox{ .color = .{} };
    var opener = phantom.Focus{ .id = "opener", .child = leaf.widget() };
    var first = phantom.Focus{ .id = "first", .child = leaf.widget() };
    var last = phantom.Focus{ .id = "last", .child = leaf.widget() };
    var panel = phantom.Column(.{ .children = &.{ first.widget(), last.widget() } });
    var modal = phantom.Focus{ .modal = true, .on_escape = Probe.dismiss, .ctx = &dismissed, .child = panel.widget() };
    var root = phantom.Column(.{ .children = &.{opener.widget()} });
    var harness = try phantom.testing.mount(std.testing.allocator, root.widget());
    defer harness.deinit();
    try harness.collectFocus();
    try std.testing.expect(harness.focus.focusById("opener"));

    var context = phantom.BuildContext{ .arena = harness.arena.allocator(), .owner = harness.owner };
    root.children = &.{ opener.widget(), modal.widget() };
    try root.widget().update(harness.root, &context);
    try harness.collectFocus();
    try std.testing.expectEqualStrings("first", harness.focus.focusedId().?);
    try std.testing.expect(!harness.focus.focusById("opener"));
    try std.testing.expect(harness.focus.dispatch(.{ .keysym = .tab, .mods = .{ .shift = true } }));
    try std.testing.expectEqualStrings("last", harness.focus.focusedId().?);
    try std.testing.expect(harness.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqualStrings("first", harness.focus.focusedId().?);
    try std.testing.expect(harness.focus.dispatch(.{ .keysym = .escape }));
    try std.testing.expect(dismissed);

    root.children = &.{opener.widget()};
    try root.widget().update(harness.root, &context);
    try harness.collectFocus();
    try std.testing.expectEqualStrings("opener", harness.focus.focusedId().?);
}

test "dialog exit releases focus and pointer input while its backdrop reverses on reopen" {
    const Fixture = struct {
        pub const State = struct {
            base: phantom.StateBase = .{},
            open: bool = false,
            reduced: bool = false,
            taps: usize = 0,
            theme: phantom.ThemeData = undefined,

            fn close(ctx: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                s.open = false;
                s.base.element.owner.scheduleBuildFor(s.base.element);
            }

            fn tap(ctx: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                s.taps += 1;
            }

            pub fn build(s: *@This(), b: *phantom.BuildContext) anyerror!phantom.Widget {
                s.theme = phantom.theme.defaultTheme(b.owner).*;
                s.theme.motion.reduce_motion = s.reduced;
                s.theme.motion.panel_duration = 100;
                const background = b.new(phantom.Focus{
                    .id = "opener",
                    .child = b.new(phantom.GestureDetector{
                        .on_tap = tap,
                        .ctx = s,
                        .child = b.new(phantom.ColoredBox{ .color = .rgb(1, 1, 1) }).widget(),
                    }).widget(),
                }).widget();
                const panel = if (s.open) b.new(phantom.Focus{
                    .id = "inside",
                    .semantics = .{ .role = .button, .name = "Inside", .activate = tap, .context = s },
                    .child = b.new(phantom.SizedBox{
                        .width = 40,
                        .height = 40,
                        .child = b.new(phantom.ColoredBox{ .color = .rgb(0, 1, 0) }).widget(),
                    }).widget(),
                }).widget() else null;
                return b.new(phantom.Theme{ .data = &s.theme, .child = Dialog(b, .{
                    .background = background,
                    .panel = panel,
                    .title = "Example",
                    .on_dismiss = close,
                    .ctx = s,
                }) }).widget();
            }
        };

        fn backdrop(h: *const phantom.testing.Harness) ?f32 {
            for (h.canvas.list.primitives.items) |primitive| {
                if (primitive != .rrect) continue;
                const color = primitive.rrect.color;
                if (color.r == 0 and color.g == 0 and color.b == 0) return color.a;
            }
            return null;
        }
    };

    const config: Fixture = .{};
    var h = try phantom.testing.mount(std.testing.allocator, phantom.StatefulWidget(Fixture, &config));
    defer h.deinit();
    const state: *Fixture.State = @ptrCast(@alignCast(h.root.state.?));
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("opener"));
    state.open = true;
    state.base.element.owner.scheduleBuildFor(state.base.element);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("inside", h.focus.focusedId().?);
    try std.testing.expectEqual(@as(f32, 0), Fixture.backdrop(&h).?);
    h.owner.scheduler.tick(0);
    h.owner.scheduler.tick(50);
    try h.pump();
    const opening_alpha = Fixture.backdrop(&h).?;
    try std.testing.expect(opening_alpha > 0 and opening_alpha < 0.56);
    const open_nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(open_nodes);
    const inside_id = for (open_nodes) |node| {
        if (std.mem.eql(u8, node.properties.name, "Inside")) break node.id;
    } else return error.MissingDialogButton;

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .escape }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("opener", h.focus.focusedId().?);
    try std.testing.expectEqual(opening_alpha, Fixture.backdrop(&h).?);
    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    for (nodes) |node| try std.testing.expect(node.properties.role != .dialog);
    try std.testing.expect(!phantom.semantics.perform(h.root, null, inside_id, .activate));
    h.tapAt(.{ .x = 5, .y = 5 });
    try std.testing.expectEqual(@as(usize, 1), state.taps);

    h.owner.scheduler.tick(60);
    h.owner.scheduler.tick(110);
    try h.pump();
    const closing_alpha = Fixture.backdrop(&h).?;
    try std.testing.expect(closing_alpha > 0 and closing_alpha < opening_alpha);
    state.open = true;
    state.base.element.owner.scheduleBuildFor(state.base.element);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("inside", h.focus.focusedId().?);
    try std.testing.expectEqual(closing_alpha, Fixture.backdrop(&h).?);
    h.owner.scheduler.tick(120);
    h.owner.scheduler.tick(220);
    try h.pump();
    try std.testing.expectEqual(@as(f32, 0.56), Fixture.backdrop(&h).?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .escape }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("opener", h.focus.focusedId() orelse return error.OpenerDidNotRegainFocus);
    h.owner.scheduler.tick(230);
    h.owner.scheduler.tick(330);
    try h.pump();
    try std.testing.expectEqual(null, Fixture.backdrop(&h));

    state.reduced = true;
    state.open = true;
    state.base.element.owner.scheduleBuildFor(state.base.element);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(f32, 0.56), Fixture.backdrop(&h).?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .escape }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("opener", h.focus.focusedId().?);
    try std.testing.expectEqual(null, Fixture.backdrop(&h));
    try std.testing.expectEqual(@as(usize, 0), h.owner.scheduler.entries.items.len);
}
