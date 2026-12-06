const std = @import("std");
const phantom = @import("phantom");

pub const Appearance = struct {
    version: u8 = 1,
    palette: phantom.Palette = .dark,
    accent: ?phantom.ColorPicker.Rgb = null,
    reduce_motion: ?bool = null,
    divider_fraction: f32 = 0.69,

    const key = "gallery-appearance";
    const Defaults: Appearance = .{};

    pub fn load(gpa: std.mem.Allocator, platform: phantom.Platform) Appearance {
        var buffer: [256]u8 = undefined;
        const data = (platform.readSetting(key, &buffer) catch return Defaults) orelse return Defaults;
        const parsed = std.json.parseFromSlice(Appearance, gpa, data, .{ .ignore_unknown_fields = true }) catch return Defaults;
        defer parsed.deinit();
        const appearance = parsed.value;
        if (appearance.version != Defaults.version or
            !std.math.isFinite(appearance.divider_fraction) or
            appearance.divider_fraction < 0 or appearance.divider_fraction > 1) return Defaults;
        return appearance;
    }

    pub fn save(self: Appearance, platform: phantom.Platform) !void {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try std.json.Stringify.value(self, .{}, &writer);
        try platform.writeSetting(key, writer.buffered());
    }

    pub fn clear(platform: phantom.Platform) !void {
        try platform.removeSetting(key);
    }
};
