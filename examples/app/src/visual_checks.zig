const std = @import("std");
const phantom = @import("phantom");
const app = @import("app.zig");

const desktop: phantom.LogicalSize = .{ .width = 960, .height = 800 };
const compact: phantom.LogicalSize = .{ .width = 390, .height = 330 };
const Options = struct {
    baseline_dir: []const u8,
    output_dir: []const u8,
    update: bool,
};

const scenes = .{
    .{ "/scrolling", desktop, "nested-scrolling", captureScrolling },
    .{ "/settings", desktop, "settings-dialog-focus", captureSettings },
    .{ "/input", compact, "compact-drawer-focus", captureDrawer },
    .{ "/themes", desktop, "desktop-tonal-roles", captureTonalRoles },
    .{ "/themes", desktop, "desktop-elevation", captureElevation },
    .{ "/decoration", desktop, "desktop-blur", captureBlur },
};

const Gallery = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},

        pub fn build(_: *@This(), context: *phantom.BuildContext) anyerror!phantom.Widget {
            return app.root(context);
        }
    };
};

const Route = struct {
    path: []const u8,

    fn readLocation(ctx: *anyopaque, buffer: []u8) ?[]const u8 {
        const route: *const Route = @ptrCast(@alignCast(ctx));
        if (buffer.len < route.path.len) return null;
        @memcpy(buffer[0..route.path.len], route.path);
        return buffer[0..route.path.len];
    }
};

fn captureScrolling(harness: *phantom.testing.Harness) !void {
    try harness.scrollAt(.{ .x = 700, .y = 240 }, 0, 25);
    try harness.scrollAt(.{ .x = 310, .y = 240 }, 0, 370);
    try harness.scrollAt(.{ .x = 310, .y = 600 }, 0, 120);

    var outer_scrolled = false;
    var inner_scrolled = false;
    var list_scrolled = false;
    for (harness.canvas.list.primitives.items) |primitive| {
        if (primitive != .push_scroll) continue;
        const region = primitive.push_scroll;
        if (region.viewport.width > 320 and region.offset.y == 25) outer_scrolled = true;
        if (region.viewport.width == 320 and region.viewport.height == 240) {
            if (region.offset.y == 370) inner_scrolled = true;
            if (region.offset.y == 120) list_scrolled = true;
        }
    }
    if (!outer_scrolled or !inner_scrolled or !list_scrolled) return error.NestedScrollingFixtureNotScrolled;
}

fn captureSettings(harness: *phantom.testing.Harness) !void {
    try harness.collectFocus();
    if (!harness.focus.focusById("settings-reset")) return error.SettingsResetButtonMissing;
    if (!harness.focus.dispatch(.{ .keysym = .enter })) return error.SettingsResetButtonNotActivated;
    try harness.pump();
    try harness.collectFocus();
    const focused = harness.focus.focusedId() orelse return error.SettingsDialogMissingFocus;
    if (!std.mem.eql(u8, focused, "settings-cancel")) return error.SettingsDialogUnexpectedFocus;
    harness.owner.scheduler.tick(0);
    harness.owner.scheduler.tick(std.time.ns_per_s);
    try harness.pump();
}

fn captureDrawer(harness: *phantom.testing.Harness) !void {
    try harness.collectFocus();
    _ = harness.focus.dispatch(.{ .keysym = .tab });
    const opener = harness.focus.focusedId() orelse return error.DrawerOpenerMissingFocus;
    if (!std.mem.eql(u8, opener, "navigation-menu")) return error.DrawerOpenerMissingFocus;
    if (!harness.focus.dispatch(.{ .keysym = .enter })) return error.DrawerOpenerNotActivated;
    try harness.pump();
    try harness.collectFocus();
    if (!harness.focus.dispatch(.{ .keysym = .end })) return error.DrawerEndKeyNotHandled;
    harness.owner.scheduler.tick(0);
    harness.owner.scheduler.tick(std.time.ns_per_s);
    try harness.pump();

    const nodes = try phantom.semantics.collect(harness.gpa, harness.root, harness.focus);
    defer harness.gpa.free(nodes);
    var drawer: ?phantom.semantics.Node = null;
    var destination: ?phantom.semantics.Node = null;
    for (nodes) |node| {
        if (node.properties.role == .dialog and std.mem.eql(u8, node.properties.name, "Navigation")) drawer = node;
        if (node.focused and node.properties.role == .link and std.mem.eql(u8, node.properties.name, "Settings")) destination = node;
    }
    const dialog = drawer orelse return error.DrawerMissing;
    const focused = destination orelse return error.DrawerDestinationMissingFocus;
    for (nodes) |node| {
        if (node.id == focused.parent and node.parent == dialog.id and node.properties.role == .navigation) break;
    } else return error.DrawerNavigationLandmarkMissing;
    if (focused.bounds.y < dialog.bounds.y or
        focused.bounds.y + focused.bounds.height > dialog.bounds.y + dialog.bounds.height)
        return error.DrawerDestinationNotVisible;

    for (harness.canvas.list.primitives.items) |primitive| {
        if (primitive != .push_scroll) continue;
        const region = primitive.push_scroll;
        if (region.viewport.width == dialog.bounds.width and region.offset.y > 0) return;
    }
    return error.DrawerDidNotScroll;
}

fn captureTonalRoles(harness: *phantom.testing.Harness) !void {
    try harness.scrollAt(.{ .x = 600, .y = 400 }, 0, 700);
}

fn captureElevation(harness: *phantom.testing.Harness) !void {
    try harness.scrollAt(.{ .x = 600, .y = 400 }, 0, 1300);
}

fn captureBlur(harness: *phantom.testing.Harness) !void {
    try harness.scrollAt(.{ .x = 600, .y = 400 }, 0, 1300);
}

fn capture(
    init: std.process.Init,
    path: []const u8,
    viewport: phantom.LogicalSize,
    comptime name: []const u8,
    prepare: *const fn (*phantom.testing.Harness) anyerror!void,
    options: Options,
) !bool {
    var route: Route = .{ .path = path };
    const gallery: Gallery = .{};
    const metrics: phantom.MediaQueryData = .{ .size = viewport, .dpr = 1 };
    const media: phantom.MediaQuery = .{
        .data = &metrics,
        .child = phantom.StatefulWidget(Gallery, &gallery),
    };
    var harness = try phantom.testing.mountWithPlatform(init.gpa, media.widget(), .{
        .ctx = &route,
        .read_location = Route.readLocation,
    });
    defer harness.deinit();
    harness.viewport = viewport;
    try harness.pump();
    try prepare(&harness);
    try harness.expectNoFaults();

    var raster = try harness.rasterizeWithDriver(init.io, "software", true);
    defer raster.deinit();

    const allocator = init.arena.allocator();
    const baseline = try std.fs.path.join(allocator, &.{ options.baseline_dir, name ++ ".png" });
    if (options.update) {
        try writePng(init, &raster, options.baseline_dir, baseline);
        std.debug.print("Updated {s}\n", .{baseline});
        return true;
    }

    compare(init, &raster, baseline) catch |err| {
        const actual = try std.fs.path.join(allocator, &.{ options.output_dir, name ++ ".png" });
        std.log.err("{s}: {s}\n  Expected: {s}\n  Actual:   {s}", .{ name, @errorName(err), baseline, actual });
        try writePng(init, &raster, options.output_dir, actual);
        return false;
    };
    std.debug.print("PASS {s}\n", .{name});
    return true;
}

fn compare(init: std.process.Init, raster: *const phantom.testing.Raster, path: []const u8) !void {
    const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(16 * 1024 * 1024));
    defer init.gpa.free(source);
    const expected = try phantom.png.decode(init.gpa, source);
    defer init.gpa.free(expected.rgba);
    if (expected.width != raster.width or expected.height != raster.height) return error.BaselineSizeMismatch;
    if (!std.mem.eql(u8, expected.rgba, raster.pixels)) return error.BaselinePixelsDiffer;
}

fn writePng(init: std.process.Init, raster: *const phantom.testing.Raster, dir: []const u8, path: []const u8) !void {
    const bytes = try phantom.png.encodeRgba(init.gpa, raster.pixels, raster.width, raster.height);
    defer init.gpa.free(bytes);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, dir);
    try cwd.writeFile(init.io, .{ .sub_path = path, .data = bytes });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const update = args.len == 4 and std.mem.eql(u8, args[3], "--update");
    if (args.len != 3 and !update) {
        std.log.err("Usage: {s} <baseline-dir> <output-dir> [--update]", .{args[0]});
        return error.InvalidArgument;
    }
    const options: Options = .{ .baseline_dir = args[1], .output_dir = args[2], .update = update };
    var failed = false;
    inline for (scenes) |scene| {
        const passed = capture(init, scene[0], scene[1], scene[2], scene[3], options) catch |err| blk: {
            std.log.err("{s}: {s}", .{ scene[2], @errorName(err) });
            break :blk false;
        };
        failed = failed or !passed;
    }
    if (failed) return error.VisualCheckFailed;
}
