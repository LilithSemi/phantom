//! The Chorus player behind `BuildContext.audio`. It connects on first use, and
//! the run loop of the backend keeps it going with `poll`.

const std = @import("std");
const chorus = @import("audio_backend.zig").chorus;

const AudioHost = @This();

/// Set by a backend that can play sound. Null means that the tree has no audio.
options: ?chorus.Context.Options = null,
context: ?*chorus.Context = null,
player: ?*chorus.Player = null,
failed: bool = false,
retry_at: i96 = 0,

const retry_ns = std.time.ns_per_s;

pub fn open(self: *AudioHost, gpa: std.mem.Allocator, io: std.Io) ?*chorus.Player {
    if (self.player) |player| return player;
    if (self.failed) return null;
    const options = self.options orelse return null;
    const context = chorus.Context.init(gpa, io, options) catch {
        self.failed = true;
        return null;
    };
    const player = chorus.Player.init(context, .{}) catch {
        context.deinit();
        self.failed = true;
        return null;
    };
    self.context = context;
    self.player = player;
    return player;
}

/// Run the audio work of this thread, and connect again after the audio system
/// goes away. `now` is a monotonic time in nanoseconds.
pub fn poll(self: *AudioHost, now: i96) void {
    const context = self.context orelse return;
    _ = context.dispatch() catch return;
    if (!context.disconnected or now < self.retry_at) return;
    self.retry_at = now + retry_ns;
    context.reconnect() catch {};
}

/// The longest wait before the next `poll`, no longer than `limit`.
pub fn waitMs(self: *const AudioHost, limit: ?u32) ?u32 {
    const context = self.context orelse return limit;
    const wanted = context.timeoutMs() orelse return limit;
    return if (limit) |l| @min(l, wanted) else wanted;
}

pub fn deinit(self: *AudioHost) void {
    if (self.player) |player| player.deinit();
    if (self.context) |context| context.deinit();
    self.* = .{};
}

test "a host with no options has no player" {
    var host: AudioHost = .{};
    defer host.deinit();
    try std.testing.expect(host.open(std.testing.allocator, std.testing.io) == null);
    host.poll(0);
    try std.testing.expectEqual(@as(?u32, 16), host.waitMs(16));
}

test "a host connects once and keeps the player" {
    var host: AudioHost = .{ .options = .{ .app_name = "test", .backend = .null } };
    defer host.deinit();
    const player = host.open(std.testing.allocator, std.testing.io) orelse return error.NoPlayer;
    try std.testing.expectEqual(player, host.open(std.testing.allocator, std.testing.io).?);
    host.poll(0);
}
