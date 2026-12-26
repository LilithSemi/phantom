const std = @import("std");
const phantom = @import("phantom");

pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
pub const std_options_debug_io: std.Io = std.Io.failing;

pub fn main() std.os.uefi.Status {
    // The host must compile, but this check does not run it: it needs a GOP.
    _ = &phantom.Uefi.run;
    const gpa = std.os.uefi.pool_allocator;
    const text = phantom.Text{ .text = "Phantom", .size = 32, .color = phantom.Color.rgb(1, 1, 1) };
    var harness = phantom.testing.mount(gpa, text.widget()) catch return .aborted;
    defer harness.deinit();
    harness.pump() catch return .aborted;
    var surface = phantom.backend.tui_pixels.PixelSurface.init(gpa, std.Io.failing, 64, 64) catch return .aborted;
    defer surface.deinit();
    _ = surface.renderFrame(harness.canvas.list, phantom.Color.rgb(0, 0, 0)) catch return .aborted;
    return .success;
}
