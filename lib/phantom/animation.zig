//! A retargetable animation driven by the view's monotonic frame clock.
const std = @import("std");
const motion = @import("tween.zig");
const Ticker = @import("ticker.zig").Ticker;
const Scheduler = @import("scheduler.zig").Scheduler;

pub fn Animation(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Callback = *const fn (*anyopaque) void;

        value: T,
        tween: motion.Tween(T),
        duration: Ticker.Nanos = 0,
        ticker: Ticker,
        ctx: *anyopaque,
        on_changed: Callback,

        /// Initialize in the owning widget's stable state or render object.
        /// The animation must stay at that address until deinit.
        pub fn init(self: *Self, scheduler: *Scheduler, value: T, ctx: *anyopaque, on_changed: Callback) void {
            self.* = .{
                .value = value,
                .tween = .{ .begin = value, .end = value },
                .ticker = .{ .scheduler = scheduler, .ctx = self, .on_tick = tick },
                .ctx = ctx,
                .on_changed = on_changed,
            };
        }

        pub fn deinit(self: *Self) void {
            self.ticker.deinit();
        }

        pub fn isRunning(self: *const Self) bool {
            return self.ticker.isRunning();
        }

        /// Re-target from the displayed value. A zero duration settles immediately.
        pub fn animateTo(self: *Self, gpa: std.mem.Allocator, value: T, duration: Ticker.Nanos, curve: motion.Curve) !void {
            if (duration <= 0 or std.meta.eql(self.value, value)) {
                self.jumpTo(value);
                return;
            }
            if (self.isRunning() and std.meta.eql(self.tween.end, value)) return;

            try self.ticker.start(gpa);
            self.tween = .{ .begin = self.value, .end = value, .curve = curve };
            self.duration = duration;
            self.ticker.reset();
        }

        pub fn jumpTo(self: *Self, value: T) void {
            self.ticker.stop();
            self.tween = .{ .begin = value, .end = value };
            self.publish(value);
        }

        fn publish(self: *Self, value: T) void {
            if (std.meta.eql(self.value, value)) return;
            self.value = value;
            self.on_changed(self.ctx);
        }

        fn tick(ctx: *anyopaque, elapsed: Ticker.Nanos) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (elapsed >= self.duration) {
                self.jumpTo(self.tween.end);
            } else {
                self.publish(self.tween.atTime(elapsed, self.duration));
            }
        }
    };
}

test "Animation retargets without a jump and settles immediately for zero duration" {
    const Probe = struct {
        fn changed(ctx: *anyopaque) void {
            const calls: *usize = @ptrCast(@alignCast(ctx));
            calls.* += 1;
        }
    };
    const gpa = std.testing.allocator;
    var scheduler: Scheduler = .{};
    defer scheduler.deinit(gpa);
    var calls: usize = 0;
    var animation: Animation(f32) = undefined;
    animation.init(&scheduler, 0, &calls, Probe.changed);
    defer animation.deinit();

    try animation.animateTo(gpa, 1, 100, .linear);
    scheduler.tick(10);
    scheduler.tick(60);
    try std.testing.expectEqual(@as(f32, 0.5), animation.value);
    try animation.animateTo(gpa, 0, 100, .linear);
    scheduler.tick(70);
    try std.testing.expectEqual(@as(f32, 0.5), animation.value);
    scheduler.tick(120);
    try std.testing.expectEqual(@as(f32, 0.25), animation.value);
    scheduler.tick(170);
    try std.testing.expectEqual(@as(f32, 0), animation.value);
    try std.testing.expect(!animation.isRunning());

    try animation.animateTo(gpa, 1, 0, .ease_out);
    try std.testing.expectEqual(@as(f32, 1), animation.value);
    try std.testing.expect(!animation.isRunning());
    try std.testing.expectEqual(@as(usize, 4), calls);
}
