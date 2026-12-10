const std = @import("std");
const phantom = @import("../../phantom.zig");

/// A transient notification. Mount it where it should appear and remove it
/// in on_dismiss. A different message replaces the current notification.
pub const Toast = struct {
    pub const Action = struct {
        label: []const u8,
        on_tap: *const fn (*anyopaque) void,
    };

    message: []const u8,
    action: ?Action = null,
    /// Null leaves the notification visible until its action is used or the
    /// caller removes it. Hovering anywhere on the toast or focusing its
    /// action pauses the countdown.
    duration_ms: ?u32 = 8_000,
    on_dismiss: *const fn (*anyopaque) void,
    ctx: *anyopaque,

    pub fn widget(self: *const Toast) phantom.Widget {
        return phantom.StatefulWidget(Toast, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        message: phantom.focus.OwnedId = .{},
        label: phantom.focus.OwnedId = .{},
        on_action: ?*const fn (*anyopaque) void = null,
        on_dismiss: *const fn (*anyopaque) void = undefined,
        ctx: *anyopaque = undefined,
        timer: ?phantom.Scheduler.Handle = null,
        remaining: phantom.Scheduler.Nanos = 0,
        last_tick: ?phantom.Scheduler.Nanos = null,
        paused: bool = false,
        dismissed: bool = false,

        pub fn initState(s: *State, config: *const Toast) !void {
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const Toast) !void {
            const changed = s.message.text == null or !std.mem.eql(u8, s.message.text.?, config.message);
            const gpa = s.base.gpa();
            var replacement: phantom.focus.OwnedId = .{};
            errdefer replacement.deinit(gpa);
            if (changed) try replacement.set(gpa, config.message);
            try s.label.set(gpa, if (config.action) |action| action.label else null);
            s.on_action = if (config.action) |action| action.on_tap else null;
            s.on_dismiss = config.on_dismiss;
            s.ctx = config.ctx;
            if (!changed) return;
            s.message.deinit(gpa);
            s.message = replacement;
            s.stopTimer();
            s.dismissed = false;
            s.paused = false;
            s.last_tick = null;
            if (config.duration_ms) |duration| {
                s.remaining = @as(phantom.Scheduler.Nanos, duration) * std.time.ns_per_ms;
                s.timer = s.base.scheduler().everyFrame(s.base.gpa(), s, tick) catch blk: {
                    s.base.sink().report(.oom, "out of memory scheduling toast dismissal");
                    break :blk null;
                };
            }
            phantom.semantics.announce(s.base.element.owner, config.message) catch
                s.base.sink().report(.oom, "out of memory announcing a toast");
        }

        pub fn dispose(s: *State) void {
            s.stopTimer();
            s.message.deinit(s.base.gpa());
            s.label.deinit(s.base.gpa());
        }

        fn stopTimer(s: *State) void {
            if (s.timer) |handle| s.base.scheduler().cancel(handle);
            s.timer = null;
        }

        fn actionId(s: *State, buffer: []u8) []const u8 {
            return std.fmt.bufPrint(buffer, "toast-{x}-action", .{@intFromPtr(s)}) catch unreachable;
        }

        fn tick(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const owner = s.base.element.owner;
            const now = owner.scheduler.now;
            const elapsed = if (s.last_tick) |last| @max(0, now - last) else 0;
            s.last_tick = now;
            const focused = if (owner.focus) |manager| manager.focusedId() else null;
            var buffer: [64]u8 = undefined;
            const hovered = if (owner.dispatcher) |dispatcher| dispatcher.isHoveredWithin(s.base.element) else false;
            const paused = hovered or (s.on_action != null and std.mem.eql(u8, focused orelse "", s.actionId(&buffer)));
            if (!paused and !s.paused) s.remaining -= elapsed;
            s.paused = paused;
            if (!paused and s.remaining <= 0) s.dismiss(false);
        }

        fn invoke(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.dismiss(true);
        }

        fn dismiss(s: *State, use_action: bool) void {
            if (s.dismissed) return;
            s.dismissed = true;
            s.stopTimer();
            const on_dismiss = s.on_dismiss;
            const ctx = s.ctx;
            phantom.markNeedsBuild(s);
            if (use_action) {
                if (s.on_action) |action| action(ctx);
            }
            on_dismiss(ctx);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            if (s.dismissed) return b.new(phantom.Column(.{ .main_size = .min, .children = &.{} })).widget();
            const theme = phantom.Theme.of(b);
            const text = b.new(phantom.Text{ .text = s.message.text orelse "", .wrap = true }).widget();
            var content = text;
            if (s.label.text) |label| {
                var buffer: [64]u8 = undefined;
                const button = b.new(phantom.Button{
                    .variant = .text,
                    .radius = theme.shape.full,
                    .id = try b.arena.dupe(u8, s.actionId(&buffer)),
                    .on_tap = invoke,
                    .ctx = s,
                    .padding = .symmetric(12, 8),
                    .child = b.new(phantom.Text{ .text = label }).widget(),
                }).widget();
                content = b.new(phantom.Wrap(.{
                    .cross = .center,
                    .gap = 12,
                    .run_gap = 8,
                    .children = b.newSlice(phantom.Widget, &.{ text, button }),
                })).widget();
            }
            return b.new(phantom.Listener{
                .child = b.new(phantom.DecoratedBox{
                    .color = theme.color(.surface_high),
                    .radius = theme.shape.m,
                    .elevation = .e2,
                    .blur = theme.surface_blur,
                    .child = b.new(phantom.Padding{ .insets = .symmetric(12, 8), .child = content }).widget(),
                }).widget(),
            }).widget();
        }
    };
};

test "Toast preserves its remaining time while hovered or focused and announces each message once" {
    const Fixture = struct {
        actions: usize = 0,
        dismissals: usize = 0,

        fn action(ctx: *anyopaque) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.actions += 1;
        }

        fn dismiss(ctx: *anyopaque) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.dismissals += 1;
        }
    };
    var fixture: Fixture = .{};
    var toast: Toast = .{
        .message = "Draft removed",
        .action = .{ .label = "Undo", .on_tap = Fixture.action },
        .duration_ms = 100,
        .on_dismiss = Fixture.dismiss,
        .ctx = &fixture,
    };
    var h = try phantom.testing.mount(std.testing.allocator, toast.widget());
    defer h.deinit();
    h.owner.dispatcher = &h.dispatcher;
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusedId() == null);
    try std.testing.expectEqualStrings("Draft removed", h.owner.announcement.message);
    var b = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    try toast.widget().update(h.root, &b);
    try std.testing.expectEqual(@as(usize, 1), h.owner.announcement.sequence);

    const ms = std.time.ns_per_ms;
    const scheduler = &h.owner.scheduler;
    scheduler.tick(0);
    scheduler.tick(40 * ms);
    h.dispatcher.move(h.root, .{ .x = 1, .y = 1 });
    scheduler.tick(50 * ms);
    scheduler.tick(200 * ms);
    try std.testing.expectEqual(@as(usize, 0), fixture.dismissals);
    h.dispatcher.clearHover(.zero);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    scheduler.tick(210 * ms);
    scheduler.tick(350 * ms);
    try std.testing.expectEqual(@as(usize, 0), fixture.dismissals);

    // An outside focus target can take focus. The remaining 60 ms then elapse.
    h.focus.clear();
    scheduler.tick(360 * ms);
    scheduler.tick(419 * ms);
    try std.testing.expectEqual(@as(usize, 0), fixture.dismissals);
    scheduler.tick(420 * ms);
    try std.testing.expectEqual(@as(usize, 1), fixture.dismissals);
    try std.testing.expectEqual(@as(usize, 0), fixture.actions);

    toast.message = "Notes removed";
    try toast.widget().update(h.root, &b);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(usize, 2), h.owner.announcement.sequence);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try std.testing.expectEqual(@as(usize, 2), fixture.dismissals);
    try std.testing.expectEqual(@as(usize, 1), fixture.actions);
    scheduler.tick(700 * ms);
    try std.testing.expectEqual(@as(usize, 2), fixture.dismissals);
    try h.expectNoFaults();
}

test "Toast sits on surface_high with the e2 shadows" {
    const Noop = struct {
        fn dismiss(_: *anyopaque) void {}
    };
    var ctx: u8 = 0;
    var toast: Toast = .{ .message = "Saved", .on_dismiss = Noop.dismiss, .ctx = &ctx };
    var h = try phantom.testing.mount(std.testing.allocator, toast.widget());
    defer h.deinit();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var shadows: usize = 0;
    var blurs: usize = 0;
    var filled = false;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .shadow => shadows += 1,
        .backdrop_blur => blurs += 1,
        .rrect => |r| if (std.meta.eql(r.color, theme.color(.surface_high))) {
            filled = true;
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 2), shadows);
    // The default theme leaves surface_blur at 0.
    try std.testing.expectEqual(@as(usize, 0), blurs);
    try std.testing.expect(filled);
}
