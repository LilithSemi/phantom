const std = @import("std");
const webidl = @import("webidl");
const appmeta = @import("build/appmeta.zig");

pub const Category = appmeta.Category;
pub const LocalizedText = appmeta.LocalizedText;
pub const Icon = appmeta.Icon;
pub const AndroidOptions = appmeta.AndroidOptions;
pub const AppOptions = appmeta.AppOptions;

/// Where a web build serves the built-in fonts, relative to the page. Must match
/// `phantom.text.builtin.font_dir`, which is what the `@font-face` rules point
/// at: the runtime writes the url and this installs the file it names, so the two
/// halves of that agreement live one constant apart.
const phantom_font_dir = "fonts/";

/// The plain page shell in every web dist. See `WebDist.shell`.
const shell_file = "shell.html";

const missing_root = "phantom.addApp: set root. Only a UEFI app with uefi_entry.own_main can omit it";

pub const UefiEntry = appmeta.UefiEntry;

pub fn addApp(b: *std.Build, phantom_dep: *std.Build.Dependency, opts: appmeta.AppOptions) *std.Build.Step {
    const t = opts.target.result;
    const phantom_mod = phantom_dep.module("phantom");

    if (t.os.tag == .uefi) {
        return addUefiApp(b, phantom_dep, opts).step;
    }
    if (opts.root == null) {
        return &b.addFail(missing_root).step;
    }
    if (t.abi.isAndroid()) {
        return addAndroidApp(b, phantom_dep, phantom_mod, opts);
    }
    if (t.cpu.arch == .wasm32) {
        return addWebApp(b, phantom_dep, opts); // Task C5
    }
    const desktop_ok = switch (t.os.tag) {
        // Linux gets the window path and the terminal path.
        .linux => !t.abi.isAndroid(),
        // macOS, the BSDs and Windows get the terminal path only.
        .macos, .freebsd, .netbsd, .openbsd, .windows => true,
        else => false,
    };
    if (!desktop_ok) {
        return &b.addFail("phantom.addApp: this target has neither a window backend nor a terminal backend").step;
    }

    // App root module (the consumer's source exposing `root(*BuildContext) Widget`).
    const app_mod = b.createModule(.{ .root_source_file = opts.root.?, .target = opts.target, .optimize = opts.optimize });
    app_mod.addImport("phantom", phantom_mod);
    addAppImports(app_mod, phantom_mod, opts.imports);

    // Generated native entry.
    //
    // `pub const panic` here, not in `phantom.zig`: Zig's language level panic
    // mechanism (a bare `@panic`, `unreachable`, a failed bounds or overflow
    // check) looks for that declaration in the ROOT MODULE OF THE COMPILATION,
    // and an imported module's own declaration does not count (see
    // `lib/phantom/panic.zig`'s doc comment). This file IS that root, so it is
    // the one place that reaches every consumer with no action on their part.
    // Harmless for this windowed entry point specifically (`rootPanic`'s restore
    // is a no-op when no `Term` ever called `installCleanup`), and exactly what a
    // terminal entry point needs, so one declaration covers both without a
    // target-specific branch.
    const entry_src =
        \\const std = @import("std");
        \\const phantom = @import("phantom");
        \\const app = @import("app_root");
        \\const app_options = @import("app_options");
        \\pub const panic = std.debug.FullPanic(phantom.tui.term.rootPanic);
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    try phantom.App.runConfigured(init, phantom.Root.plain(app.root), .{
        \\        .app_id = app_options.id,
        \\        .title = app_options.title,
        \\        .fullscreen = app_options.fullscreen,
        \\        .compositor = app_options.compositor,
        \\        .client_argv = if (args.len > 1) args[1..] else &.{},
        \\    });
        \\}
    ;
    const entry = b.addWriteFiles().add("main.zig", entry_src);
    const exe = b.addExecutable(.{
        .name = execName(b, opts.id, opts.exec_name),
        .root_module = b.createModule(.{ .root_source_file = entry, .target = opts.target, .optimize = opts.optimize }),
    });
    exe.root_module.addImport("phantom", phantom_mod);
    exe.root_module.addImport("app_root", app_mod);
    const native_options = b.addOptions();
    native_options.addOption([]const u8, "id", opts.id);
    native_options.addOption([]const u8, "title", opts.title orelse opts.name.default);
    native_options.addOption(bool, "fullscreen", opts.fullscreen);
    native_options.addOption(bool, "compositor", opts.compositor);
    exe.root_module.addImport("app_options", native_options.createModule());

    const step = b.step(b.fmt("app-{s}", .{opts.id}), b.fmt("Package {s} (native)", .{opts.id}));
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);

    // The desktop entry and AppStream metainfo are read by an XDG compliant menu
    // and software centre: GNOME, KDE, and their BSD equivalents. macOS and
    // Windows have no such reader, so installing these files there would only
    // leave two dead paths in the install tree, not a working integration.
    const xdg_ok = switch (t.os.tag) {
        .linux => !t.abi.isAndroid(),
        .freebsd, .netbsd, .openbsd => true,
        else => false,
    };
    if (xdg_ok) {
        // .desktop
        const desktop_text = appmeta.desktopFile(b.allocator, opts, execName(b, opts.id, opts.exec_name)) catch @panic("oom");
        const desktop_lp = b.addWriteFiles().add(b.fmt("{s}.desktop", .{opts.id}), desktop_text);
        step.dependOn(&b.addInstallFileWithDir(desktop_lp, .prefix, b.fmt("share/applications/{s}.desktop", .{opts.id})).step);

        // AppStream metainfo
        const meta_text = appmeta.metainfoXml(b.allocator, opts) catch @panic("oom");
        const meta_lp = b.addWriteFiles().add(b.fmt("{s}.metainfo.xml", .{opts.id}), meta_text);
        step.dependOn(&b.addInstallFileWithDir(meta_lp, .prefix, b.fmt("share/metainfo/{s}.metainfo.xml", .{opts.id})).step);
    }

    // Icons
    for (opts.icons) |icon| {
        const dest = if (icon.size == 0)
            b.fmt("share/icons/hicolor/scalable/apps/{s}.svg", .{opts.id})
        else
            b.fmt("share/icons/hicolor/{d}x{d}/apps/{s}.png", .{ icon.size, icon.size, opts.id });
        step.dependOn(&b.addInstallFileWithDir(icon.path, .prefix, dest).step);
    }

    return step;
}

/// A UEFI app as build outputs.
pub const UefiApp = struct {
    /// `app-<id>`. It installs `efi` as `bin/<id>.efi`.
    step: *std.Build.Step,
    /// The `<id>.efi` image.
    efi: std.Build.LazyPath,
};

/// Build `<id>.efi` for a UEFI target. Zig cannot link a riscv64 PE, so riscv64
/// links a static PIE ELF and elf2efi from uefi.zig writes the PE.
pub fn addUefiApp(b: *std.Build, phantom_dep: *std.Build.Dependency, opts: appmeta.AppOptions) UefiApp {
    const step = b.step(b.fmt("app-{s}", .{opts.id}), b.fmt("Package {s} (UEFI)", .{opts.id}));
    const efi_name = b.fmt("{s}.efi", .{opts.id});
    if (opts.target.result.os.tag != .uefi) {
        return uefiFail(b, step, efi_name, "phantom.addUefiApp: the target os must be uefi");
    }
    if (opts.uefi_entry == .generated and opts.root == null) {
        return uefiFail(b, step, efi_name, missing_root);
    }
    const riscv = opts.target.result.cpu.arch == .riscv64;
    const target = if (riscv) blk: {
        var query = opts.target.query;
        query.ofmt = .elf;
        break :blk b.resolveTargetQuery(query);
    } else opts.target;
    // Null only on the first configure. The build runner then fetches the
    // package and configures again, so the placeholder is never built.
    const uefi_dep = phantom_dep.builder.lazyDependency("uefi", .{
        .target = target,
        .optimize = opts.optimize,
    }) orelse return .{ .step = step, .efi = b.addWriteFiles().getDirectory().path(b, efi_name) };
    const phantom_mod = phantom_dep.module("phantom");

    const app_mod: ?*std.Build.Module = if (opts.root) |root| blk: {
        const mod = b.createModule(.{
            .root_source_file = root,
            .target = target,
            .optimize = opts.optimize,
            .single_threaded = true,
        });
        mod.addImport("phantom", phantom_mod);
        addAppImports(mod, phantom_mod, opts.imports);
        break :blk mod;
    } else null;

    // The firmware gives no threads and no files, so the debug io must not
    // try to start them.
    const entry_src =
        \\const std = @import("std");
        \\const uefi = @import("uefi");
        \\const phantom = @import("phantom");
        \\const app = @import("app_root");
        \\const app_options = @import("app_options");
        \\pub const std_options = uefi.std_options;
        \\pub const panic = uefi.panic;
        \\pub const std_options_debug_threaded_io: ?*std.Io.Threaded = null;
        \\pub const std_options_debug_io: std.Io = std.Io.failing;
        \\pub fn main() std.os.uefi.Status {
        \\    const out = uefi.init();
        \\    phantom.Uefi.run(std.os.uefi.pool_allocator, phantom.Root.plain(app.root), .{
        \\        .title = app_options.title,
        \\        .app_id = app_options.id,
        \\    }) catch |err| {
        \\        out.print("{s}: {t}\n", .{ app_options.id, err }) catch {};
        \\        return .aborted;
        \\    };
        \\    return .success;
        \\}
    ;
    const entry = switch (opts.uefi_entry) {
        .generated => b.addWriteFiles().add("main.zig", entry_src),
        .own_main => |main| main,
    };
    const uefi_options = b.addOptions();
    uefi_options.addOption([]const u8, "id", opts.id);
    uefi_options.addOption([]const u8, "title", opts.title orelse opts.name.default);
    const exe_mod = b.createModule(.{
        .root_source_file = entry,
        .target = target,
        .optimize = opts.optimize,
        .single_threaded = true,
        .imports = &.{
            .{ .name = "uefi", .module = uefi_dep.module("uefi") },
            .{ .name = "phantom", .module = phantom_mod },
            .{ .name = "app_options", .module = uefi_options.createModule() },
        },
    });
    if (app_mod) |mod| exe_mod.addImport("app_root", mod);
    if (opts.uefi_entry == .own_main) addAppImports(exe_mod, phantom_mod, opts.imports);
    const exe = b.addExecutable(.{
        .name = execName(b, opts.id, opts.exec_name),
        .root_module = exe_mod,
    });

    const efi = if (riscv) blk: {
        exe.pie = true;
        exe.entry = .{ .symbol_name = "EfiMain" };
        const convert = b.addRunArtifact(uefi_dep.artifact("elf2efi"));
        convert.addFileArg(exe.getEmittedBin());
        break :blk convert.addOutputFileArg(efi_name);
    } else exe.getEmittedBin();
    step.dependOn(&b.addInstallFileWithDir(efi, .bin, efi_name).step);
    return .{ .step = step, .efi = efi };
}

/// A step and an image that fail with `msg` when something builds them.
fn uefiFail(b: *std.Build, step: *std.Build.Step, efi_name: []const u8, msg: []const u8) UefiApp {
    const fail = b.addFail(msg);
    step.dependOn(&fail.step);
    const files = b.addWriteFiles();
    files.step.dependOn(&fail.step);
    return .{ .step = step, .efi = files.getDirectory().path(b, efi_name) };
}

/// Compile an application's Zig root into the shared library an Android host
/// packages in its APK. The host owns Activity and Surface lifecycles; later
/// Android runtime work can grow this entry without changing the app module or
/// the artifact Gradle consumes.
fn addAndroidApp(b: *std.Build, phantom_dep: *std.Build.Dependency, phantom_mod: *std.Build.Module, opts: appmeta.AppOptions) *std.Build.Step {
    if (opts.android.version_code == 0 or opts.android.version_code > 2_100_000_000) {
        return &b.addFail("phantom.addApp: Android version_code must be between 1 and 2100000000").step;
    }
    const api_level = opts.target.result.os.version_range.linux.android;
    const abi, const ndk_triple = switch (opts.target.result.cpu.arch) {
        .aarch64 => .{ "arm64-v8a", "aarch64-linux-android" },
        .x86_64 => .{ "x86_64", "x86_64-linux-android" },
        else => return &b.addFail("phantom.addApp: Android currently supports aarch64 and x86_64 targets").step,
    };
    const ndk_path = b.option(std.Build.LazyPath, "android-ndk", "Path to the Android NDK") orelse
        if (b.graph.environ_map.get("ANDROID_NDK_ROOT")) |path|
            b.graph.cwdRelativePath(path)
        else
            return &b.addFail("phantom.addApp: set ANDROID_NDK_ROOT or -Dandroid-ndk=/path/to/ndk").step;
    const app_mod = b.createModule(.{
        .root_source_file = opts.root.?,
        .target = opts.target,
        .optimize = opts.optimize,
    });
    app_mod.addImport("phantom", phantom_mod);
    addAppImports(app_mod, phantom_mod, opts.imports);

    const android_options = b.addOptions();
    android_options.addOption([]const u8, "jni_prefix", jniPrefix(b, opts.id, "MainActivity"));
    android_options.addOption([]const u8, "service_jni_prefix", jniPrefix(b, opts.id, "PhantomBackgroundService"));
    android_options.addOption(bool, "has_background_service", opts.android.background_service != null);
    const root_mod = b.createModule(.{
        .root_source_file = phantom_dep.path("build/android_entry.zig"),
        .target = opts.target,
        .optimize = opts.optimize,
    });
    root_mod.addImport("phantom", phantom_mod);
    root_mod.addImport("app_root", app_mod);
    root_mod.addImport("android_options", android_options.createModule());
    if (opts.android.background_service) |service| {
        if (service.module.import_table.get("phantom") == null) service.module.addImport("phantom", phantom_mod);
        root_mod.addImport("background_service", service.module);
    } else {
        const stub = b.createModule(.{
            .root_source_file = phantom_dep.path("build/android_service_stub.zig"),
            .target = opts.target,
            .optimize = opts.optimize,
        });
        stub.addImport("phantom", phantom_mod);
        root_mod.addImport("background_service", stub);
    }

    const lib = b.addLibrary(.{
        .name = execName(b, opts.id, opts.exec_name),
        .root_module = root_mod,
        .linkage = .dynamic,
    });
    lib.root_module.link_libc = true;
    const sysroot = ndk_path.path(b, b.fmt("toolchains/llvm/prebuilt/{s}/sysroot", .{androidNdkHost(opts.target.result)}));
    const target_lib = sysroot.path(b, b.fmt("usr/lib/{s}", .{ndk_triple}));
    lib.root_module.addLibraryPath(target_lib.path(b, b.fmt("{d}", .{api_level})));
    lib.root_module.linkSystemLibrary("log", .{});
    lib.root_module.linkSystemLibrary("android", .{});
    const libc_config = b.addSystemCommand(&.{"sh"});
    libc_config.addFileArg(phantom_dep.path("build/android/write-libc-config.sh"));
    libc_config.addDirectoryArg(sysroot);
    libc_config.addDirectoryArg(target_lib);
    libc_config.addArg(ndk_triple);
    libc_config.addArg(b.fmt("{d}", .{api_level}));
    const libc = libc_config.addOutputFileArg("android-libc.conf");
    lib.setLibCFile(libc);

    const library_name = execName(b, opts.id, opts.exec_name);
    const android_release = opts.optimize != .debug;
    const activity = configureAndroidFile(b, phantom_dep.path("build/android/MainActivity.java.in"), "MainActivity.java", .{
        .PACKAGE = opts.id,
        .LIBRARY = library_name,
        .CHANNEL_ID = androidStringEscape(b, opts.android.notification_channel_id),
        .CHANNEL_NAME = androidStringEscape(b, opts.android.notification_channel_name),
        .IMMERSIVE = if (opts.android.system_ui == .immersive) "true" else "false",
        .HOME_SCREEN = if (opts.android.home_screen) "true" else "false",
        .START_BACKGROUND_SERVICE = if (opts.android.background_service != null)
            "        try {\n            Intent service = new Intent(this, PhantomBackgroundService.class);\n            if (Build.VERSION.SDK_INT >= 26) startForegroundService(service);\n            else startService(service);\n        } catch (RuntimeException ignored) {}"
        else
            "",
        .START_SYSTEM_SHELL_SERVICE = if (opts.android.system_shell)
            "        startService(new Intent(this, PhantomSystemUiService.class));"
        else
            "",
    });
    const android_build = configureAndroidFile(b, phantom_dep.path("build/android/app.build.gradle.kts.in"), "build.gradle.kts", .{
        .APP_ID = opts.id,
        .API_LEVEL = api_level,
        .APP_NAME = androidStringEscape(b, opts.name.default),
        .VERSION_CODE = opts.android.version_code,
        .VERSION_NAME = androidStringEscape(b, opts.android.version_name),
        .ASSEMBLE_TASK = if (android_release) "assembleRelease" else "assembleDebug",
        .APK_SOURCE = if (android_release) "outputs/apk/release/app-release" else "outputs/apk/debug/app-debug",
    });
    const android_manifest = androidManifest(b, opts.android);

    // Gradle writes its own caches and intermediates, so this generated project
    // must be a mutable temporary directory rather than a cached WriteFiles tree.
    const project = b.addWriteFiles();
    project.mode = .tmp;
    _ = project.addCopyFile(phantom_dep.path("build/android/settings.gradle.kts"), "settings.gradle.kts");
    _ = project.addCopyFile(phantom_dep.path("build/android/build.gradle.kts"), "build.gradle.kts");
    _ = project.addCopyFile(android_build, "app/build.gradle.kts");
    _ = project.addCopyFile(android_manifest, "app/src/main/AndroidManifest.xml");
    _ = project.addCopyFile(activity, "app/src/main/java/MainActivity.java");
    const notification_listener = configureAndroidFile(b, phantom_dep.path("build/android/PhantomNotificationListener.java.in"), "PhantomNotificationListener.java", .{
        .PACKAGE = opts.id,
    });
    _ = project.addCopyFile(notification_listener, "app/src/main/java/PhantomNotificationListener.java");
    if (opts.android.background_service) |service| {
        const java_service = configureAndroidFile(b, phantom_dep.path("build/android/PhantomBackgroundService.java.in"), "PhantomBackgroundService.java", .{
            .PACKAGE = opts.id,
            .LIBRARY = library_name,
            .CHANNEL_ID = androidStringEscape(b, opts.android.notification_channel_id),
            .CHANNEL_NAME = androidStringEscape(b, opts.android.notification_channel_name),
            .FOREGROUND_TITLE = androidStringEscape(b, service.notification_title),
            .FOREGROUND_BODY = androidStringEscape(b, service.notification_body),
        });
        _ = project.addCopyFile(java_service, "app/src/main/java/PhantomBackgroundService.java");
    }
    if (opts.android.system_shell) {
        const system_ui_service = configureAndroidFile(b, phantom_dep.path("build/android/PhantomSystemUiService.java.in"), "PhantomSystemUiService.java", .{
            .PACKAGE = opts.id,
            .ENABLE_STATUS_BAR = if (opts.android.system_shell_status_bar) "true" else "false",
            .ENABLE_NAVIGATION_BAR = if (opts.android.system_shell_navigation_bar) "true" else "false",
        });
        _ = project.addCopyFile(system_ui_service, "app/src/main/java/PhantomSystemUiService.java");
    }
    _ = project.addCopyFile(lib.getEmittedBin(), b.fmt("app/src/main/jniLibs/{s}/lib{s}.so", .{ abi, library_name }));

    const gradle_exe = b.option([]const u8, "android-gradle", "Gradle executable used to package Android APKs") orelse "gradle";
    const gradle = b.addSystemCommand(&.{ gradle_exe, "--no-daemon", "phantomApk" });
    gradle.setCwd(project.getDirectory());
    const apk_name = b.fmt("{s}-{s}.apk", .{ library_name, if (android_release) "release" else "debug" });
    const apk = gradle.addOutputFileArg2(apk_name, .{ .prefix = "-PphantomOutput=", .make_absolute = true });

    const install_apk = b.addInstallFile(apk, b.fmt("bin/{s}", .{apk_name}));
    const step = b.step(b.fmt("app-{s}", .{opts.id}), b.fmt("Package {s} (Android APK)", .{opts.id}));
    step.dependOn(&install_apk.step);
    return step;
}

fn androidNdkHost(target: std.Target) []const u8 {
    _ = target;
    return switch (@import("builtin").os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        else => @panic("Android NDK builds are supported from Linux and macOS hosts"),
    };
}

fn configureAndroidFile(
    b: *std.Build,
    template: std.Build.LazyPath,
    output_name: []const u8,
    values: anytype,
) std.Build.LazyPath {
    return b.addConfigHeader(.{
        .style = .{ .autoconf_at = template },
        .include_path = output_name,
    }, values).getOutputFile();
}

fn androidStringEscape(b: *std.Build, value: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |char| switch (char) {
        '\\' => out.appendSlice(b.allocator, "\\\\") catch @panic("oom"),
        '"' => out.appendSlice(b.allocator, "\\\"") catch @panic("oom"),
        '$' => out.appendSlice(b.allocator, "\\$") catch @panic("oom"),
        '\n' => out.appendSlice(b.allocator, "\\n") catch @panic("oom"),
        '\r' => out.appendSlice(b.allocator, "\\r") catch @panic("oom"),
        '\t' => out.appendSlice(b.allocator, "\\t") catch @panic("oom"),
        else => out.append(b.allocator, char) catch @panic("oom"),
    };
    return out.toOwnedSlice(b.allocator) catch @panic("oom");
}

fn androidPermissionsXml(b: *std.Build, options: appmeta.AndroidOptions) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (options.permissions) |permission| {
        const line = std.fmt.allocPrint(
            b.allocator,
            "    <uses-permission android:name=\"{s}\" />\n",
            .{permission.manifestName()},
        ) catch @panic("oom");
        out.appendSlice(b.allocator, line) catch @panic("oom");
    }
    if (options.background_service) |service| {
        out.appendSlice(b.allocator, "    <uses-permission android:name=\"android.permission.FOREGROUND_SERVICE\" />\n") catch @panic("oom");
        const line = std.fmt.allocPrint(
            b.allocator,
            "    <uses-permission android:name=\"{s}\" />\n",
            .{service.service_type.permissionName()},
        ) catch @panic("oom");
        out.appendSlice(b.allocator, line) catch @panic("oom");
    }
    return out.toOwnedSlice(b.allocator) catch @panic("oom");
}

fn androidManifest(b: *std.Build, options: appmeta.AndroidOptions) std.Build.LazyPath {
    const with_permissions = std.mem.replaceOwned(
        u8,
        b.allocator,
        @embedFile("build/android/AndroidManifest.xml"),
        "@PERMISSIONS@",
        androidPermissionsXml(b, options),
    ) catch @panic("oom");
    const with_transport = std.mem.replaceOwned(
        u8,
        b.allocator,
        with_permissions,
        "@USES_CLEARTEXT_TRAFFIC@",
        if (options.uses_cleartext_traffic) "true" else "false",
    ) catch @panic("oom");
    const with_home = std.mem.replaceOwned(
        u8,
        b.allocator,
        std.mem.replaceOwned(
            u8,
            b.allocator,
            with_transport,
            "@HOME_ACTIVITY_ATTRIBUTES@",
            if (options.home_screen) " android:launchMode=\"singleTask\"" else "",
        ) catch @panic("oom"),
        "@HOME_CATEGORIES@",
        if (options.home_screen)
            "\n                <category android:name=\"android.intent.category.HOME\" />\n                <category android:name=\"android.intent.category.DEFAULT\" />"
        else
            "",
    ) catch @panic("oom");
    const service_xml = androidBackgroundServiceXml(b, options);
    const with_background_service = std.mem.replaceOwned(
        u8,
        b.allocator,
        with_home,
        "@BACKGROUND_SERVICE@",
        service_xml,
    ) catch @panic("oom");
    const with_system_shell = std.mem.replaceOwned(
        u8,
        b.allocator,
        with_background_service,
        "@SYSTEM_SHELL_SERVICE@",
        if (options.system_shell)
            "        <service android:name=\".PhantomSystemUiService\" android:exported=\"true\" android:permission=\"android.permission.STATUS_BAR_SERVICE\" android:stopWithTask=\"false\">\n            <intent-filter>\n                <action android:name=\"org.phantomui.intent.action.SYSTEM_SHELL\" />\n            </intent-filter>\n        </service>"
        else
            "",
    ) catch @panic("oom");
    const text = std.mem.replaceOwned(
        u8,
        b.allocator,
        with_system_shell,
        "@NOTIFICATION_LISTENER@",
        if (options.system_shell)
            "        <service android:name=\".PhantomNotificationListener\" android:exported=\"false\" android:label=\"@string/app_name\" android:permission=\"android.permission.BIND_NOTIFICATION_LISTENER_SERVICE\">\n            <intent-filter><action android:name=\"android.service.notification.NotificationListenerService\" /></intent-filter>\n        </service>"
        else
            "",
    ) catch @panic("oom");
    return b.addWriteFiles().add("AndroidManifest.xml", text);
}

fn androidBackgroundServiceXml(b: *std.Build, options: appmeta.AndroidOptions) []const u8 {
    const service = options.background_service orelse return "";
    const property = if (service.service_type == .special_use)
        std.fmt.allocPrint(
            b.allocator,
            "\n            <property android:name=\"android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE\" android:value=\"{s}\" />\n        ",
            .{appmeta.xmlEscape(b.allocator, service.special_use_subtype) catch @panic("oom")},
        ) catch @panic("oom")
    else
        "";
    return std.fmt.allocPrint(
        b.allocator,
        "        <service android:name=\".PhantomBackgroundService\" android:exported=\"false\" android:foregroundServiceType=\"{s}\">{s}</service>",
        .{ service.service_type.manifestName(), property },
    ) catch @panic("oom");
}

fn jniPrefix(b: *std.Build, app_id: []const u8, class_name: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(b.allocator, "Java_") catch @panic("oom");
    for (app_id) |char| switch (char) {
        '.' => out.append(b.allocator, '_') catch @panic("oom"),
        '_' => out.appendSlice(b.allocator, "_1") catch @panic("oom"),
        else => out.append(b.allocator, char) catch @panic("oom"),
    };
    out.append(b.allocator, '_') catch @panic("oom");
    out.appendSlice(b.allocator, class_name) catch @panic("oom");
    out.append(b.allocator, '_') catch @panic("oom");
    return out.toOwnedSlice(b.allocator) catch @panic("oom");
}

fn addAppImports(app_mod: *std.Build.Module, phantom_mod: *std.Build.Module, imports: []const std.Build.Module.Import) void {
    for (imports) |import| {
        if (import.module.import_table.get("phantom") == null) {
            import.module.addImport("phantom", phantom_mod);
        }
        app_mod.addImport(import.name, import.module);
    }
    // The same copy that phantom uses, so the player types match.
    if (phantom_mod.import_table.get("chorus")) |chorus| app_mod.addImport("chorus", chorus);
}

/// The web page of an app as build outputs, before anything is installed.
pub const WebDist = struct {
    /// The directory that holds the page. Every path in `files` is relative to it.
    dir: std.Build.LazyPath,
    /// Every file of the page, relative to `dir`, as the page refers to it.
    /// This includes the prerendered pages and the shell.
    files: []const []const u8,
    /// The page shell with no prerendered content, "shell.html" in `dir`.
    /// Serve it for a route that has no page of its own, and give its bytes
    /// to `phantom.ssr.Server.Options.shell` or `ssr.Document.writeHtml`.
    /// When "/" is prerendered, index.html is the page of "/" and not the
    /// shell.
    shell: std.Build.LazyPath,
    /// A text file that lists the files the prerender names at run time, in
    /// addition to `files`: the stylesheets and font files of prerendered
    /// pages. One url path a line, relative to `dir`. Null with no
    /// `prerender_routes`. The names are content hashes made when the build
    /// runs, so an embedder must read this file in its own make step, not at
    /// configure time.
    extra_files: ?std.Build.LazyPath = null,
};

fn addWebApp(b: *std.Build, phantom_dep: *std.Build.Dependency, opts: appmeta.AppOptions) *std.Build.Step {
    const dist_dir = b.fmt("dist/{s}", .{opts.id});
    const web = addWebDist(b, phantom_dep, opts);

    const step = b.step(b.fmt("app-{s}", .{opts.id}), b.fmt("Package {s} (web)", .{opts.id}));
    step.dependOn(&b.addInstallDirectory(.{
        .source_dir = web.dir,
        .install_dir = .prefix,
        .install_subdir = dist_dir,
    }).step);

    // Dev-serve: `zig build serve-<name>` serves dist/{id}/ over http via the first
    // available runtime, using an inline zero-dependency static server that sets
    // application/wasm for .wasm (required for WebAssembly.instantiateStreaming).
    addServeStep(b, web.dir, dist_dir, execName(b, opts.id, opts.exec_name), step);
    addServer(b, phantom_dep, opts, web.dir, step);

    return step;
}

/// Add the server of a web app, which serves the dist directory and renders
/// page requests. Nothing builds it unless asked: `zig build <exec>-server`
/// installs it for `opts.server_target`, and `zig build serve-<exec>-ssr`
/// runs a build for the build machine in the dist directory.
fn addServer(
    b: *std.Build,
    phantom_dep: *std.Build.Dependency,
    opts: appmeta.AppOptions,
    dist: std.Build.LazyPath,
    app_step: *std.Build.Step,
) void {
    const name = execName(b, opts.id, opts.exec_name);
    const install = b.step(b.fmt("{s}-server", .{name}), b.fmt("Install the {s} server binary", .{name}));
    const serve = b.step(b.fmt("serve-{s}-ssr", .{name}), b.fmt("Serve {s} with server rendering (dev)", .{name}));
    if (opts.imports.len > 0) {
        const fail = b.addFail("phantom.addApp: the server renders in a host build, but the modules in `imports` are built for the web target and import its phantom module. Remove imports to get a server");
        install.dependOn(&fail.step);
        serve.dependOn(&fail.step);
        return;
    }

    const host_exe = addServerExe(b, phantom_dep, opts, b.graph.host);
    const target_exe = if (opts.server_target) |target| addServerExe(b, phantom_dep, opts, target) else host_exe;
    install.dependOn(&b.addInstallArtifact(target_exe, .{}).step);

    const run = b.addRunArtifact(host_exe);
    run.setCwd(dist);
    run.setEnvironmentVariable("PHANTOM_SERVE_DIR", ".");
    run.step.dependOn(app_step);
    serve.dependOn(&run.step);
}

fn addServerExe(
    b: *std.Build,
    phantom_dep: *std.Build.Dependency,
    opts: appmeta.AppOptions,
    target: std.Build.ResolvedTarget,
) *std.Build.Step.Compile {
    const entry_options = b.addOptions();
    entry_options.addOption([]const u8, "shell", shellHtml(b, opts));
    entry_options.addOption(bool, "strategy_is_hash", opts.url_strategy == .hash);
    return addHostExe(b, phantom_dep, opts, target, "server", entry_options);
}

/// Build the web page of an app without installing it, for a consumer that
/// serves or embeds the files itself. The page is always built for
/// wasm32-freestanding, whatever `opts.target` is.
pub fn addWebDist(b: *std.Build, phantom_dep: *std.Build.Dependency, opts: appmeta.AppOptions) WebDist {
    const wasm_name = execName(b, opts.id, opts.exec_name);
    const dist = b.addWriteFiles();
    var files: std.ArrayList([]const u8) = .empty;

    // A wrong base_path is a caller mistake, not a runtime fault: fail the
    // build now with a message that says what was expected, rather than
    // install a page whose assets resolve to the wrong place.
    appmeta.validateBasePath(opts.base_path) catch {
        dist.step.dependOn(&b.addFail(b.fmt(
            "phantom.addApp: base_path must start and end with '/' and have no '\"', '<', '>', '\\' or control character, got \"{s}\"",
            .{opts.base_path},
        )).step);
        return .{ .dir = dist.getDirectory(), .files = &.{}, .shell = dist.getDirectory().path(b, shell_file) };
    };
    if (opts.root == null) {
        dist.step.dependOn(&b.addFail(missing_root).step);
        return .{ .dir = dist.getDirectory(), .files = &.{}, .shell = dist.getDirectory().path(b, shell_file) };
    }

    // wasm32-freestanding target: no prism/lattice imported so the pure-Zig web
    // decls (web.init / web.WebApp, backend.dom) are analyzed without triggering
    // those native-only deps.
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });

    const phantom_wasm = b.createModule(.{
        .root_source_file = phantom_dep.builder.path("lib/phantom.zig"),
        .target = wasm_target,
        .optimize = opts.optimize,
    });
    phantom_wasm.addImport("chorus", phantom_dep.builder.dependency("chorus", .{
        .target = wasm_target,
        .optimize = opts.optimize,
    }).module("chorus"));

    // webidl lives in phantom's own dependency tree.
    const webidl_dep = phantom_dep.builder.dependency("webidl", .{});

    // Generate the dom .client Zig bindings from phantom's bundled webidl.
    const dom_client = webidl.generateModule(b, webidl_dep, .{
        .name = "dom",
        .idl = phantom_dep.builder.path("web/dom.webidl"),
        .style = .client,
    });

    // App root module: the consumer's root_source_file built for wasm32.
    const app_mod = b.createModule(.{
        .root_source_file = opts.root.?,
        .target = wasm_target,
        .optimize = opts.optimize,
    });
    app_mod.addImport("phantom", phantom_wasm);
    addAppImports(app_mod, phantom_wasm, opts.imports);

    // The web entry point is `build/web_entry.zig`, a real file rather than a
    // string in this one: it imports the consumer's source as `app_root`, calls
    // `phantom.web.init`, and exports everything the host page calls. The
    // per-build values it cannot work out for itself arrive as build options.
    const entry_options = b.addOptions();
    entry_options.addOption(bool, "strategy_is_hash", opts.url_strategy == .hash);
    entry_options.addOption([]const u8, "base_path", opts.base_path);
    entry_options.addOption([]const u8, "app_id", opts.id);

    const wasm = b.addExecutable(.{
        .name = wasm_name,
        .root_module = b.createModule(.{
            .root_source_file = phantom_dep.builder.path("build/web_entry.zig"),
            .target = wasm_target,
            .optimize = opts.optimize,
        }),
    });
    wasm.root_module.addImport("build_options", entry_options.createModule());
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    wasm.root_module.addImport("phantom", phantom_wasm);
    wasm.root_module.addImport("dom", dom_client);
    // The generated entry frees the string `dom`'s getters hand back, so it
    // reaches the runtime the same way the generated module itself does.
    wasm.root_module.addImport("webidl", webidl_dep.module("webidl"));
    wasm.root_module.addImport("app_root", app_mod);

    // JS runtime strategy (detected at build time):
    //
    // prebuilt -> copy npm/webidl-runtime/dist/ (multi-file ESM) to
    //             dist/{id}/webidl-runtime/
    //             HTML imports: "./webidl-runtime/index.js"
    //             The webidl dep's npm/.gitignore ignores dist/, so most
    //             checkouts of the dep do NOT commit this directory. Use this
    //             path only when a dist/index.js is actually present.
    //
    // tsc      -> compile npm/webidl-runtime/src/*.ts (multi-file ESM) to an
    //             output directory the build owns, then install it to
    //             dist/{id}/webidl-runtime/
    //             HTML imports: "./webidl-runtime/index.js"
    //             This is the DEFAULT (.auto) when the dep has no committed
    //             dist/index.js. It needs no network access, only tsc on PATH.
    //
    // bun      -> bun build --format esm --entrypoints dist/index.js (opt-in only)
    //             single-file -> dist/{id}/webidl-runtime.js
    // deno     -> deno bundle --platform browser dist/index.js (opt-in only)
    //             single-file -> dist/{id}/webidl-runtime.js
    //             WARNING: both single-file bundlers currently mangle this dep's
    //             pure-re-export entry (they drop the definitions and emit a
    //             nameless `export {...}`, which the browser rejects). Use only if
    //             your bundler is verified to produce a valid module.
    //
    // When opts.web_runtime is .auto the build prefers a committed prebuilt
    // dist and falls back to compiling with tsc when there is none. Explicit
    // .bun / .deno / .tsc pin that strategy; an unavailable tool injects a
    // build-time failure step that names the tool (the wasm is still compiled).

    const wasm_file = b.fmt("{s}.wasm", .{wasm_name});
    _ = dist.addCopyFile(wasm.getEmittedBin(), wasm_file);
    addDistFile(b, &files, wasm_file);

    // Build the webidl-runtime JS and generate a matching index.html.
    const runtime_import = addRuntime(b, webidl_dep, dist, &files, opts.web_runtime);

    const html = shellHtml(b, opts);
    _ = dist.add(shell_file, html);
    addDistFile(b, &files, shell_file);
    const root_prerendered = for (opts.prerender_routes) |route| {
        if (appmeta.pageDir(route).len == 0) break true;
    } else false;
    if (!root_prerendered) {
        _ = dist.add("index.html", html);
        addDistFile(b, &files, "index.html");
    }

    // The page's logic, as a file beside it. See `buildIndexHtml`: an inline
    // script is refused by any strict Content Security Policy, and a blank page
    // with one console violation is a bad first impression of a framework.
    _ = dist.add("boot.js", buildBootJs(b, runtime_import, wasm_name));
    addDistFile(b, &files, "boot.js");

    // The built-in fonts, as files, for the same reason and a sharper one.
    //
    // The alternative is a `@font-face` whose `src` embeds the bytes as a
    // `data:` URL, and `font-src 'self'` refuses that: `font-src` governs where
    // the RESOURCE is fetched from, so no amount of CSSOM changes the answer.
    // A refused font is not an appearance problem. Layout was measured against
    // this font and the browser substitutes another, so the glyphs a person sees
    // and the rectangles their taps are tested against stop agreeing, and the
    // buttons on the page quietly misaim.
    //
    // All of them are installed, not only the ones an application draws with,
    // because which fonts a tree uses is decided when it builds and this is
    // decided now. An unreferenced file is never fetched: only a `@font-face`
    // that some text actually matches costs a request.
    for ([_][]const u8{
        "Neuropol.otf",
        "Mesmerize Rg.otf",
        "Mesmerize Sb.otf",
        "NK57 Monospace No Rg.otf",
        "NK57 Monospace No Bd.otf",
        "NK57 Monospace No Rg It.otf",
    }) |font_file| {
        const rel = b.fmt("{s}{s}", .{ phantom_font_dir, font_file });
        _ = dist.addCopyFile(phantom_dep.builder.path(b.fmt("lib/phantom/text/fonts/{s}", .{font_file})), rel);
        addDistFile(b, &files, rel);
    }

    const extra_files = if (opts.prerender_routes.len > 0) addPrerender(b, phantom_dep, opts, html, dist, &files) else null;

    return .{
        .dir = dist.getDirectory(),
        .files = files.items,
        .shell = dist.getDirectory().path(b, shell_file),
        .extra_files = extra_files,
    };
}

/// Render `opts.prerender_routes` to static pages in `dist`. A host program
/// built for the build machine runs the app root once and writes each page,
/// its stylesheet and its font files. The pages go into `files`. Returns the
/// list of the other files, see `WebDist.extra_files`.
fn addPrerender(
    b: *std.Build,
    phantom_dep: *std.Build.Dependency,
    opts: appmeta.AppOptions,
    shell: []const u8,
    dist: *std.Build.Step.WriteFile,
    files: *std.ArrayList([]const u8),
) ?std.Build.LazyPath {
    appmeta.checkPrerender(opts.url_strategy, opts.prerender_routes, opts.imports.len > 0) catch |err| {
        const why = switch (err) {
            error.HashRoute => "a .hash route lives after the '#', which a host never receives, so only \"/\" can be prerendered. Use url_strategy .path",
            error.InvalidRoute => "each route must start with '/' and have no query, fragment, '\\' or \".\" or \"..\" segment",
            error.Imports => "the routes render in a host build, but the modules in `imports` are built for the web target and import its phantom module. Remove imports or prerender_routes",
        };
        dist.step.dependOn(&b.addFail(b.fmt("phantom.addApp: prerender_routes: {s}", .{why})).step);
        return null;
    };

    const exe = addHostExe(b, phantom_dep, opts, b.graph.host, "prerender", b.addOptions());
    const run = b.addRunArtifact(exe);
    run.addFileArg(b.addWriteFiles().add("shell.html", shell));
    const pages = run.addOutputDirectoryArg("pages");
    const manifest = run.addOutputFileArg("files.txt");
    run.addArgs(opts.prerender_routes);
    _ = dist.addCopyDirectory(pages, "", .{});

    for (opts.prerender_routes, 0..) |route, i| {
        const dir = appmeta.pageDir(route);
        const seen = for (opts.prerender_routes[0..i]) |prev| {
            if (std.mem.eql(u8, appmeta.pageDir(prev), dir)) break true;
        } else false;
        if (seen) continue;
        addDistFile(b, files, if (dir.len == 0) "index.html" else b.fmt("{s}/index.html", .{dir}));
    }
    return manifest;
}

/// Build `build/<kind>_entry.zig` for `host`, with the app root as
/// `app_root` and `entry_options` plus the base path and default size as
/// `build_options`. The exe is named `<exec>-<kind>`.
fn addHostExe(
    b: *std.Build,
    phantom_dep: *std.Build.Dependency,
    opts: appmeta.AppOptions,
    host: std.Build.ResolvedTarget,
    kind: []const u8,
    entry_options: *std.Build.Step.Options,
) *std.Build.Step.Compile {
    const phantom_host = b.createModule(.{
        .root_source_file = phantom_dep.builder.path("lib/phantom.zig"),
        .target = host,
        .optimize = opts.optimize,
    });
    phantom_host.addImport("chorus", phantom_dep.builder.dependency("chorus", .{
        .target = host,
        .optimize = opts.optimize,
    }).module("chorus"));
    const app_mod = b.createModule(.{
        .root_source_file = opts.root.?,
        .target = host,
        .optimize = opts.optimize,
    });
    app_mod.addImport("phantom", phantom_host);
    addAppImports(app_mod, phantom_host, opts.imports);

    entry_options.addOption([]const u8, "base_path", opts.base_path);
    entry_options.addOption(u32, "width", opts.default_size.width);
    entry_options.addOption(u32, "height", opts.default_size.height);

    const exe = b.addExecutable(.{
        .name = b.fmt("{s}-{s}", .{ execName(b, opts.id, opts.exec_name), kind }),
        .root_module = b.createModule(.{
            .root_source_file = phantom_dep.builder.path(b.fmt("build/{s}_entry.zig", .{kind})),
            .target = host,
            .optimize = opts.optimize,
        }),
    });
    exe.root_module.addImport("build_options", entry_options.createModule());
    exe.root_module.addImport("phantom", phantom_host);
    exe.root_module.addImport("app_root", app_mod);
    return exe;
}

fn addDistFile(b: *std.Build, files: *std.ArrayList([]const u8), rel: []const u8) void {
    files.append(b.allocator, rel) catch @panic("OOM");
}

// Inline static server scripts. Each serves a directory on port 8080. A request
// path is remote input, so each script confines every read to the serve root and
// answers 404 for a path that escapes it. The bind address comes from
// PHANTOM_SERVE_HOST and defaults to every interface, so a developer can open the
// site from a second machine on the same network. Set it to 127.0.0.1 for
// loopback only. All three read the dir from the PHANTOM_SERVE_DIR env var
// (node/bun `-e` eval mode does not expose a positional arg at a stable argv
// index, so an env var is used uniformly).
// Content-Type: .wasm -> application/wasm, .js and .mjs -> text/javascript,
// .html -> text/html, .css -> text/css, .otf -> font/otf, anything else ->
// application/octet-stream.
// Each script tries the file, then the index.html in that path, the page
// addWebApp prerenders for a route. A path with no prerendered page gets
// shell.html, so the app boots there with no content from another route. A
// path whose extension is in the asset list of ssr.Server gets 404 instead.
// Each script resolves the request against the served root and refuses a
// path that escapes it (a "../" walk answers 404), so a client cannot read
// files elsewhere on the developer's disk.
const node_serve_js = @embedFile("build/serve/node.js");
const bun_serve_js = @embedFile("build/serve/bun.js");
const deno_serve_js = @embedFile("build/serve/deno.js");

fn addServeStep(b: *std.Build, dir: std.Build.LazyPath, dist_dir: []const u8, name: []const u8, app_step: *std.Build.Step) void {
    const serve = b.step(b.fmt("serve-{s}", .{name}), b.fmt("Serve {s} over http (dev)", .{dist_dir}));
    // The server runs inside the dist directory and serves ".". The scripts read
    // the directory from PHANTOM_SERVE_DIR, because node and bun `-e` put no
    // positional argument at a stable argv index.
    var run: ?*std.Build.Step.Run = null;
    if (b.findProgram(.{ .names = &.{"node"} })) |node_bin| {
        run = b.addSystemCommand(&.{ node_bin, "-e", node_serve_js });
    } else if (b.findProgram(.{ .names = &.{"bun"} })) |bun_bin| {
        run = b.addSystemCommand(&.{ bun_bin, "-e", bun_serve_js });
    } else if (b.findProgram(.{ .names = &.{"deno"} })) |deno_bin| {
        // --allow-env is required: the deno script reads PHANTOM_SERVE_DIR via
        // Deno.env.get, which throws PermissionDenied without it.
        const r = b.addSystemCommand(&.{ deno_bin, "run", "--allow-net", "--allow-read", "--allow-env=PHANTOM_SERVE_DIR,PHANTOM_SERVE_HOST", "-" });
        r.setStdIn(.{ .bytes = deno_serve_js });
        run = r;
    }
    if (run) |r| {
        r.setCwd(dir);
        r.setEnvironmentVariable("PHANTOM_SERVE_DIR", ".");
    }
    if (run) |r| {
        // Depend on the app step (which carries all the dist install actions) so the
        // bundle is built regardless of how the consumer wires the app into install.
        r.step.dependOn(app_step);
        serve.dependOn(&r.step);
    } else {
        serve.dependOn(&b.addFail("phantom serve: no node/bun/deno found in PATH").step);
    }
}

/// The modules of the multi-file webidl runtime. tsc compiles one `.ts` source
/// for each, and the prebuilt dist holds one `.js` file for each.
const webidl_runtime_modules = [_][]const u8{ "abi", "host", "index", "loader" };

/// Write the webidl-runtime JS into `dist`. Returns the JS import path to embed
/// in the generated index.html (so HTML and runtime agree).
fn addRuntime(
    b: *std.Build,
    webidl_dep: *std.Build.Dependency,
    dist: *std.Build.Step.WriteFile,
    files: *std.ArrayList([]const u8),
    runtime: appmeta.WebRuntime,
) []const u8 {
    // The committed dist is the exception, not the rule: npm/.gitignore ignores
    // dist/, so most checkouts of the dep have none. Check the real filesystem
    // rather than assume, because a later version of the dep may commit it, and
    // then the copy is both faster and offline.
    // A package is addressed by its hash, so its files never change and the
    // configure cache needs no dependency on this one.
    const has_prebuilt = blk: {
        webidl_dep.builder.root.access(b.graph.io, "npm/webidl-runtime/dist/index.js", .{}) catch break :blk false;
        break :blk true;
    };
    const have = appmeta.Avail{
        .bun = b.findProgram(.{ .names = &.{"bun"} }) != null,
        .deno = b.findProgram(.{ .names = &.{"deno"} }) != null,
        .node = b.findProgram(.{ .names = &.{"node"} }) != null,
        .tsc = b.findProgram(.{ .names = &.{"tsc"} }) != null,
        .prebuilt = has_prebuilt,
    };
    const strategy = appmeta.resolveStrategy(runtime, have) catch {
        // .auto tries the committed dist first and falls back to tsc, so an
        // unresolved .auto always means tsc is the missing tool.
        const missing_tool: []const u8 = if (runtime == .auto) "tsc" else @tagName(runtime);
        dist.step.dependOn(&b.addFail(b.fmt(
            "phantom.addApp: the web target needs {s}, but it was not found in PATH",
            .{missing_tool},
        )).step);
        return appmeta.importPathFor(.prebuilt);
    };
    // Bundle the dep's already-transpiled dist/index.js (clean ESM with .js imports,
    // type-exports stripped), NOT the raw src/index.ts: bundling the TS source
    // produced an invalid module ("local binding for export 'createHost' not found",
    // from the .ts-extension re-exports + the mixed value/type export). The dist is
    // the same tsc output the prebuilt strategy copies.
    const bundle_entry = webidl_dep.builder.path("npm/webidl-runtime/dist/index.js");
    switch (strategy) {
        .bun => {
            const run = b.addSystemCommand(&.{ b.findProgram(.{ .names = &.{"bun"} }).?, "build", "--format", "esm", "--entrypoints" });
            run.addFileArg(bundle_entry);
            run.addArg("--outfile");
            _ = dist.addCopyFile(run.addOutputFileArg("webidl-runtime.js"), "webidl-runtime.js");
            addDistFile(b, files, "webidl-runtime.js");
        },
        .deno => {
            // deno bundle (Deno 2.8.3, native/offline). This is the browser single-file form.
            const run = b.addSystemCommand(&.{ b.findProgram(.{ .names = &.{"deno"} }).?, "bundle", "--platform", "browser" });
            run.addFileArg(bundle_entry);
            run.addArg("--output");
            _ = dist.addCopyFile(run.addOutputFileArg("webidl-runtime.js"), "webidl-runtime.js");
            addDistFile(b, files, "webidl-runtime.js");
        },
        .tsc => {
            // Compile the TS source directly (not the missing dist): --outDir
            // goes to a path the build owns, because the package cache is read
            // only. --rewriteRelativeImportExtensions turns the sources' explicit
            // `.ts` imports into `.js`, which is what the browser needs to load
            // the emitted module graph; it needs TypeScript 5.7 or newer.
            // node-fs.d.ts is an ambient declaration for `node:fs/promises`
            // (loader.ts's non-browser file-read path); it emits no JS but is
            // required for the type check to pass.
            const run = b.addSystemCommand(&.{
                b.findProgram(.{ .names = &.{"tsc"} }).?,
                "--target",
                "ES2022",
                "--module",
                "ES2022",
                "--moduleResolution",
                "bundler",
                "--rewriteRelativeImportExtensions",
                "--strict",
                "--declaration",
                "false",
                "--outDir",
            });
            const out_dir = run.addOutputDirectoryArg("webidl-runtime");
            for (webidl_runtime_modules) |name| {
                run.addFileArg(webidl_dep.builder.path(b.fmt("npm/webidl-runtime/src/{s}.ts", .{name})));
            }
            run.addFileArg(webidl_dep.builder.path("npm/webidl-runtime/src/node-fs.d.ts"));
            addRuntimeModules(b, out_dir, dist, files);
        },
        .prebuilt => addRuntimeModules(b, webidl_dep.builder.path("npm/webidl-runtime/dist"), dist, files),
    }
    return appmeta.importPathFor(strategy);
}

fn addRuntimeModules(
    b: *std.Build,
    js_dir: std.Build.LazyPath,
    dist: *std.Build.Step.WriteFile,
    files: *std.ArrayList([]const u8),
) void {
    for (webidl_runtime_modules) |name| {
        const rel = b.fmt("webidl-runtime/{s}.js", .{name});
        _ = dist.addCopyFile(js_dir.path(b, b.fmt("{s}.js", .{name})), rel);
        addDistFile(b, files, rel);
    }
}

/// The page itself: a shell with no logic in it at all.
///
/// The boot script is a FILE rather than an inline `<script>`, because an inline
/// one is refused outright by any Content Security Policy without
/// `'unsafe-inline'` or a nonce, and `script-src 'self'` is the ordinary strict
/// setting. Inline, not one byte of the application runs and the page is blank
/// with a console violation. As a file it is `'self'` and needs no policy change
/// from anyone.
///
/// The boot script is loaded from `base_path` by a root-absolute url, so the
/// same shell boots at "/", at "/docs/intro" and under a sub-path site. A
/// `<base>` tag would do the same for a relative url, but `base-uri 'none'`
/// refuses it. The boot script finds the wasm and runtime from its own url.
fn buildIndexHtml(
    b: *std.Build,
    base_html: []const u8,
    name_html: []const u8,
    summary_html: []const u8,
) []const u8 {
    return b.fmt(
        \\<!DOCTYPE html>
        \\<html>
        \\  <head>
        \\    <meta charset="utf-8" />
        \\    <title>{s}</title>
        \\    <meta name="description" content="{s}" />
        \\  </head>
        \\  <body>
        \\    <script type="module" src="{s}boot.js"></script>
        \\  </body>
        \\</html>
    , .{ name_html, summary_html, base_html });
}

/// The shell page of `opts`. The tab title and description come from the
/// app's own localized text, not the wasm binary's name, so a name with '&'
/// or '"' cannot break the generated document.
fn shellHtml(b: *std.Build, opts: appmeta.AppOptions) []const u8 {
    const name_html = appmeta.xmlEscape(b.allocator, opts.name.default) catch @panic("oom");
    const summary_html = appmeta.xmlEscape(b.allocator, opts.summary.default) catch @panic("oom");
    const base_html = appmeta.xmlEscape(b.allocator, opts.base_path) catch @panic("oom");
    return buildIndexHtml(b, base_html, name_html, summary_html);
}

/// Everything the page does, as a module served beside the wasm. See
/// `buildIndexHtml` for why this is not inline.
fn buildBootJs(b: *std.Build, runtime_import: []const u8, wasm_name: []const u8) []const u8 {
    const with_runtime = std.mem.replaceOwned(u8, b.allocator, @embedFile("build/boot.js"), "@runtime_import@", runtime_import) catch @panic("OOM");
    return std.mem.replaceOwned(u8, b.allocator, with_runtime, "@wasm_name@", wasm_name) catch @panic("OOM");
}

fn execName(b: *std.Build, id: []const u8, exec_name: ?[]const u8) []const u8 {
    return b.dupe(appmeta.resolveExecName(id, exec_name));
}

/// UEFI gets prism and no audio, D-Bus or Wayland.
fn addPhantomImports(b: *std.Build, phantom: *std.Build.Module, gpu_drivers: ?[]const []const u8) void {
    const target = phantom.resolved_target.?;
    const optimize = phantom.optimize.?;
    const lattice_dep = b.dependency("lattice", .{
        .target = target,
        .optimize = optimize,
        .@"gpu-drivers" = gpu_drivers,
    });
    const lattice = lattice_dep.module("lattice");
    phantom.addImport("prism", lattice.import_table.get("prism").?);
    if (target.result.os.tag == .uefi) return;

    phantom.addImport("lattice", lattice);
    phantom.addImport("chorus", b.dependency("chorus", .{ .target = target, .optimize = optimize }).module("chorus"));
    if (target.result.os.tag == .linux and !target.result.abi.isAndroid()) {
        phantom.addImport("wayland", lattice.import_table.get("wayland").?);
        phantom.addImport("dbus", b.dependency("dbus", .{ .target = target, .optimize = optimize }).module("dbus"));
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gpu_drivers: ?[]const []const u8 = b.option([]const []const u8, "gpu-drivers", "GPU driver to enable; repeat to select multiple drivers. Defaults to Prism's choice.") orelse
        if (target.result.abi.isAndroid()) @as([]const []const u8, &.{ "vulkan", "software" }) else null;

    const phantom = b.addModule("phantom", .{
        .root_source_file = b.path("lib/phantom.zig"),
        .target = target,
        .optimize = optimize,
    });
    addPhantomImports(b, phantom, gpu_drivers);

    // A small UEFI exe that imports phantom, to prove that phantom compiles there.
    const uefi_target = b.resolveTargetQuery(.{ .cpu_arch = .riscv64, .os_tag = .uefi, .ofmt = .elf });
    const phantom_uefi = b.createModule(.{
        .root_source_file = b.path("lib/phantom.zig"),
        .target = uefi_target,
        .optimize = optimize,
    });
    addPhantomImports(b, phantom_uefi, &.{"software"});
    const check_uefi = b.addExecutable(.{
        .name = "phantom-check-uefi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/check_uefi.zig"),
            .target = uefi_target,
            .optimize = optimize,
            .single_threaded = true,
            .imports = &.{.{ .name = "phantom", .module = phantom_uefi }},
        }),
    });
    check_uefi.pie = true;
    check_uefi.entry = .{ .symbol_name = "EfiMain" };
    b.step("check-uefi", "Check that phantom compiles for riscv64-uefi").dependOn(&b.addInstallArtifact(check_uefi, .{ .pdb_dir = .disabled }).step);

    // Every task in the terminal plan runs one named test. Without a filter the
    // full suite runs each time, which hides which test the task actually proved.
    const test_filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the tests whose name contains one of these substrings",
    ) orelse &[0][]const u8{};

    const tests = b.addTest(.{ .root_module = phantom, .filters = test_filters });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run Phantom tests");
    test_step.dependOn(&run_tests.step);

    const meta_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("build/appmeta.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = test_filters,
    });
    test_step.dependOn(&b.addRunArtifact(meta_tests).step);

    // These references exercise a native Linux software-rendered frame.
    const has_software = if (gpu_drivers) |drivers| blk: {
        for (drivers) |name| {
            if (std.mem.eql(u8, name, "software")) break :blk true;
        }
        break :blk false;
    } else true;
    if (test_filters.len == 0 and target.query.isNative() and target.result.os.tag == .linux and
        !target.result.abi.isAndroid() and has_software)
    {
        const visual_checks = b.addExecutable(.{
            .name = "gallery-visual-checks",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/app/src/visual_checks.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "phantom", .module = phantom }},
            }),
        });
        const run_visual_checks = b.addRunArtifact(visual_checks);
        run_visual_checks.setCwd(b.path("."));
        run_visual_checks.has_side_effects = true;
        run_visual_checks.addDirectoryArg2(b.path("examples/app/visual-tests/native-baselines"), .{ .make_absolute = true });
        run_visual_checks.addDirectoryArg2(b.graph.path(.install_prefix, "visual-tests/native"), .{ .make_absolute = true });
        test_step.dependOn(&run_visual_checks.step);
    }

    // run-hello: the padded blue box in a real Lattice window (Wayland, else headless).
    const hello = b.addExecutable(.{
        .name = "phantom-hello",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/hello.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    hello.root_module.addImport("phantom", phantom);
    b.installArtifact(hello);
    const run_hello = b.addRunArtifact(hello);
    const run_hello_step = b.step("run-hello", "Run the Phantom hello window (Wayland)");
    run_hello_step.dependOn(&run_hello.step);

    // run-hello:web: the same padded blue box, compiled to wasm and rendered to the DOM
    // via the DomBackend string path + webidl .client bindings. The web path is pure Zig
    // (no prism/lattice), so this phantom module is built for wasm WITHOUT those deps: the
    // native-only decls (App, PrismBackend) are never referenced by the web entry, so they
    // are not analyzed and their prism/lattice imports are never triggered.
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const phantom_wasm = b.createModule(.{
        .root_source_file = b.path("lib/phantom.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    phantom_wasm.addImport("chorus", b.dependency("chorus", .{
        .target = wasm_target,
        .optimize = optimize,
    }).module("chorus"));

    const webidl_dep = b.dependency("webidl", .{});
    const dom_client = webidl.generateModule(b, webidl_dep, .{
        .name = "dom",
        .idl = b.path("web/dom.webidl"),
        .style = .client,
    });

    const hello_web = b.addExecutable(.{
        .name = "phantom-hello-web",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/hello_web.zig"),
            .target = wasm_target,
            .optimize = optimize,
        }),
    });
    hello_web.entry = .disabled;
    hello_web.rdynamic = true;
    hello_web.root_module.addImport("phantom", phantom_wasm);
    hello_web.root_module.addImport("dom", dom_client);

    const install_web = b.addInstallArtifact(hello_web, .{});
    const install_html = b.addInstallFile(b.path("web/index.html"), "index.html");
    const web_step = b.step("run-hello:web", "Build the Phantom web (CSR) demo (wasm + html)");
    web_step.dependOn(&install_web.step);
    web_step.dependOn(&install_html.step);

    // run-hello:tui: the terminal path. It needs a real terminal, so this is a
    // manual check and not part of `zig build test`.
    const hello_tui = b.addExecutable(.{
        .name = "phantom-hello-tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/tui.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    hello_tui.root_module.addImport("phantom", phantom);
    b.installArtifact(hello_tui);
    const run_hello_tui = b.addRunArtifact(hello_tui);
    const run_hello_tui_step = b.step("run-hello:tui", "Run the Phantom terminal demo");
    run_hello_tui_step.dependOn(&run_hello_tui.step);
}
