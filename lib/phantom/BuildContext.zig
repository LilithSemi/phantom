//! The lifetime-safe home for transient widget configs during one build pass. A `Widget`
//! borrows the memory its config lives in and is only valid through mount/update. A
//! `root()` builder that returned a Widget borrowing its own stack locals would dangle;
//! `new` copies into a scratch arena (reset each build pass) and hands out stable
//! pointers. The persistent element tree is allocated from `owner.gpa`, not the arena. On
//! OOM `new` does not panic: it records a fault and returns an inert sentinel.

const std = @import("std");
const chorus = @import("audio_backend.zig").chorus;
const FaultSink = @import("FaultSink.zig");
const BuildOwner = @import("BuildOwner.zig");
const panic_mod = @import("panic.zig");
const Element = @import("widget.zig").Element;
const BuildContext = @This();

/// Scratch allocator for transient widget configs, reset after each build pass.
arena: std.mem.Allocator,
/// Owns the persistent element tree (gpa), the fault sink, and the dirty queue.
owner: *BuildOwner,
/// The element whose State.build is currently running (set by Element.rebuild).
/// Anchors Theme.of / inheritedOf calls made inside a build. Null during the
/// initial top-down mount, where RenderObjectWidgets walk from their mount parent.
element: ?*Element = null,

pub fn sink(self: *const BuildContext) *FaultSink {
    return self.owner.sink;
}
pub fn gpa(self: *const BuildContext) std.mem.Allocator {
    return self.owner.gpa;
}

/// The Prism device and context that paint this tree, or null when the backend
/// has none.
/// A texture given to `Canvas.drawTexture` stays owned by the caller.
/// The display list only borrows it for the frame.
/// The caller can free it after the `render()` call that drew it returns.
/// The backend assumes `submit` is synchronous and uses no fence.
/// Work submitted on the device before the widget paints is finished before
/// the backend samples the texture.
pub fn renderDevice(self: *const BuildContext) ?BuildOwner.RenderDevice {
    return self.owner.render_device;
}

/// Ask the window to enter or leave fullscreen. The window applies it after the
/// next build. A backend with no window ignores it.
pub fn setFullscreen(self: *BuildContext, on: bool) void {
    self.owner.fullscreen_request = on;
}

/// The audio player of the app, which connects on the first call. Null when the
/// backend has no audio or the setup failed. The pointer lasts as long as the app.
pub fn audio(self: *BuildContext) ?*chorus.Player {
    return self.owner.audio.open(self.owner.gpa, self.owner.io);
}

/// Copy a slice into the scratch arena and return a stable slice. On OOM:
/// record a fault and return an empty slice (the tree is discarded on fault).
pub fn newSlice(self: *BuildContext, comptime T: type, items: []const T) []T {
    if (self.arena.alloc(T, items.len)) |buf| {
        @memcpy(buf, items);
        return buf;
    } else |_| {
        self.owner.sink.report(.oom, "out of memory building widget child list");
        return &[_]T{};
    }
}

/// Copy `value` into the scratch arena and return a stable pointer. On OOM: record an
/// `oom` fault and return an inert zeroed sentinel (the fluent chain keeps going; the
/// tree is discarded by the framework on fault, so the sentinel is never dereferenced).
pub fn new(self: *BuildContext, value: anytype) *@TypeOf(value) {
    const T = @TypeOf(value);
    if (self.arena.create(T)) |p| {
        p.* = value;
        return p;
    } else |_| {
        self.owner.sink.report(.oom, "out of memory building widget tree");
        return sentinel(T, self.owner);
    }
}

/// The sentinel lives in the owner, so two trees that build on two threads
/// never write to the same memory.
fn sentinel(comptime T: type, owner: *BuildOwner) *T {
    if (@sizeOf(T) > BuildOwner.sentinel_size or @alignOf(T) > BuildOwner.sentinel_align) {
        panic_mod.panic("widget config {s} ({d} bytes) exceeds the fault sentinel", .{ @typeName(T), @sizeOf(T) });
    }
    @memset(&owner.fault_sentinel, 0);
    return @ptrCast(@alignCast(&owner.fault_sentinel));
}

fn testOwner(gpa_alloc: std.mem.Allocator, s: *FaultSink) BuildOwner {
    return .{ .gpa = gpa_alloc, .sink = s };
}

test "new copies into the arena and returns stable distinct pointers" {
    var fault_sink = FaultSink{};
    var owner = testOwner(std.testing.allocator, &fault_sink);
    defer owner.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var b = BuildContext{ .arena = arena.allocator(), .owner = &owner };
    const a = b.new(@as(u32, 7));
    const c = b.new(@as(u32, 9));
    try std.testing.expectEqual(@as(u32, 7), a.*);
    try std.testing.expectEqual(@as(u32, 9), c.*);
    try std.testing.expect(a != c);
    try std.testing.expect(fault_sink.ok());
}

test "new under OOM records a fault and returns an inert sentinel (no crash)" {
    var fault_sink = FaultSink{};
    var owner = testOwner(std.testing.allocator, &fault_sink);
    defer owner.deinit();
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var b = BuildContext{ .arena = fa.allocator(), .owner = &owner };
    const p = b.new(@as(u32, 42));
    try std.testing.expect(!fault_sink.ok());
    try std.testing.expectEqual(FaultSink.FaultCode.oom, fault_sink.first.?.code);
    try std.testing.expectEqual(@as(u32, 0), p.*);
}

test "two owners under OOM get two sentinels, each zeroed again" {
    var sink_a = FaultSink{};
    var sink_b = FaultSink{};
    var owner_a = testOwner(std.testing.allocator, &sink_a);
    defer owner_a.deinit();
    var owner_b = testOwner(std.testing.allocator, &sink_b);
    defer owner_b.deinit();
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var a = BuildContext{ .arena = fa.allocator(), .owner = &owner_a };
    var b = BuildContext{ .arena = fa.allocator(), .owner = &owner_b };
    const pa = a.new(@as(u32, 1));
    const pb = b.new(@as(u32, 2));
    try std.testing.expect(@intFromPtr(pa) != @intFromPtr(pb));
    pa.* = 7;
    try std.testing.expectEqual(@as(u32, 0), a.new(@as(u32, 3)).*);
}

test "a default owner has no render device" {
    var fault_sink = FaultSink{};
    var owner = testOwner(std.testing.allocator, &fault_sink);
    defer owner.deinit();
    const b = BuildContext{ .arena = std.testing.allocator, .owner = &owner };
    try std.testing.expect(owner.render_device == null);
    try std.testing.expect(b.renderDevice() == null);
}

test "renderDevice returns the handle set on the owner and a texture can be made on it" {
    const prism = @import("prism");
    const sel = prism.drivers.createBestDevice(std.testing.allocator, std.testing.io) orelse return error.SkipZigTest;
    defer sel.device.deinit();
    const ctx = try sel.device.createContext();
    defer ctx.deinit();

    var fault_sink = FaultSink{};
    var owner = testOwner(std.testing.allocator, &fault_sink);
    defer owner.deinit();
    owner.render_device = .{ .device_ptr = &sel.device, .context_ptr = &ctx };
    const b = BuildContext{ .arena = std.testing.allocator, .owner = &owner };

    const got = b.renderDevice().?;
    const device = got.device(prism);
    try std.testing.expectEqual(sel.device.ptr, device.ptr);
    try std.testing.expectEqual(ctx.ptr, got.context(prism).ptr);

    const tex = try device.createResource(.{ .image = .{
        .width = 4,
        .height = 4,
        .format = .rgba8_unorm,
        .usage = .{ .sampled = true },
    } });
    device.destroyResource(tex);
}
