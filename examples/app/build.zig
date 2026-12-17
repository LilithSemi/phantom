const std = @import("std");
const phantom = @import("phantom");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gpu_drivers = b.option([]const []const u8, "gpu-drivers", "GPU driver to enable; repeat to select multiple drivers. Defaults to Phantom's choice.");

    const phantom_dep = b.dependency("phantom", .{
        .target = target,
        .optimize = optimize,
        .@"gpu-drivers" = gpu_drivers,
    });

    const background_service = b.option(bool, "background-service", "Package the Android background-service example") orelse false;
    const service_mod = b.createModule(.{
        .root_source_file = b.path("src/background.zig"),
        .target = target,
        .optimize = optimize,
    });
    const android: phantom.AndroidOptions = .{
        .permissions = if (background_service) &.{.notifications} else &.{},
        .background_service = if (background_service) .{
            .module = service_mod,
            .notification_title = "Phantom Demo",
        } else null,
    };

    const app = phantom.addApp(b, phantom_dep, .{
        .id = "org.example.phantom.demo",
        .name = .{ .default = "Phantom Demo" },
        .summary = .{ .default = "A gallery of every PhantomUI widget" },
        .description = .{ .default = "Every widget PhantomUI has, one page per category, with live examples." },
        .categories = &.{.utility},
        .root = b.path("src/app.zig"),
        .developer = "Example Developer",
        .license = "Apache-2.0",
        .icons = &.{},
        .android = android,
        .target = target,
        .optimize = optimize,
        .url_strategy = .path,
        .prerender_routes = &.{ "/", "/text", "/input", "/actions", "/layout", "/decoration", "/media", "/scrolling", "/themes", "/settings" },
    });

    b.getInstallStep().dependOn(app);

    const capture = b.addExecutable(.{
        .name = "native-visual-capture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/visual_checks.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "phantom", .module = phantom_dep.module("phantom") }},
        }),
    });
    const run_capture = b.addRunArtifact(capture);
    run_capture.setCwd(b.path("."));
    const baseline_dir = b.path("visual-tests/native-baselines");
    const output_dir = b.graph.path(.install_prefix, "visual-tests/native");
    run_capture.has_side_effects = true;
    run_capture.addDirectoryArg2(baseline_dir, .{ .make_absolute = true });
    run_capture.addDirectoryArg2(output_dir, .{ .make_absolute = true });
    b.step("native-visual-capture", "Check native gallery captures against the references").dependOn(&run_capture.step);

    const update_capture = b.addRunArtifact(capture);
    update_capture.setCwd(b.path("."));
    update_capture.has_side_effects = true;
    update_capture.addDirectoryArg2(baseline_dir, .{ .make_absolute = true });
    update_capture.addDirectoryArg2(output_dir, .{ .make_absolute = true });
    update_capture.addArg("--update");
    b.step("native-visual-update", "Refresh the native gallery reference PNGs").dependOn(&update_capture.step);
}
