const std = @import("std");

pub const Category = enum {
    audio_video,
    audio,
    video,
    development,
    education,
    game,
    graphics,
    network,
    office,
    science,
    settings,
    system,
    utility,

    pub fn desktopName(self: Category) []const u8 {
        return switch (self) {
            .audio_video => "AudioVideo",
            .audio => "Audio",
            .video => "Video",
            .development => "Development",
            .education => "Education",
            .game => "Game",
            .graphics => "Graphics",
            .network => "Network",
            .office => "Office",
            .science => "Science",
            .settings => "Settings",
            .system => "System",
            .utility => "Utility",
        };
    }
    // AppStream uses the same freedesktop category tokens.
    pub fn appstreamName(self: Category) []const u8 {
        return self.desktopName();
    }
};

pub const LocalizedText = struct {
    default: []const u8,
    locales: []const Locale = &.{},
    pub const Locale = struct { lang: []const u8, text: []const u8 };
};

pub const Icon = struct { path: std.Build.LazyPath, size: u32 };

pub const AndroidOptions = struct {
    /// Increment for each Android release; Android uses this to order updates.
    version_code: u32 = 1,
    /// User-visible Android version.
    version_name: []const u8 = "0.1.0",
    permissions: []const Permission = &.{},
    /// How the Activity shares the display with Android's system bars.
    /// `.edge_to_edge` draws behind them and reports their safe insets to the
    /// widget tree. `.immersive` hides them (temporarily revealable by a swipe)
    /// and reports only the display cutout as unsafe.
    system_ui: SystemUi = .edge_to_edge,
    /// Advertise the Activity as a HOME implementation. This is intended for
    /// platform images and dedicated shell experiments, not ordinary apps.
    home_screen: bool = false,
    /// Package persistent Phantom-rendered status and navigation surfaces.
    /// This requires installation as a platform-signed privileged system app.
    system_shell: bool = false,
    /// Create the top system-bar surface when `system_shell` is enabled.
    system_shell_status_bar: bool = true,
    /// Create the bottom navigation surface when `system_shell` is enabled.
    /// Shells that own navigation through gestures, a dock, or other chrome
    /// can disable this instead of reserving a conventional Android nav bar.
    system_shell_navigation_bar: bool = true,
    /// Development servers commonly use HTTP. This remains off unless an app
    /// explicitly opts into Android's cleartext transport policy.
    uses_cleartext_traffic: bool = false,
    notification_channel_id: []const u8 = "general",
    notification_channel_name: []const u8 = "General",
    /// A long-running Zig module hosted by an Android foreground service. The
    /// module exports `run(*phantom.android.BackgroundService) !void`; Phantom
    /// starts it on a worker thread when the Activity first opens and asks it
    /// to stop when Android destroys the service.
    background_service: ?BackgroundService = null,

    pub const SystemUi = enum {
        edge_to_edge,
        immersive,
    };

    pub const BackgroundService = struct {
        module: *std.Build.Module,
        notification_title: []const u8,
        notification_body: []const u8 = "Running in the background",
        service_type: ForegroundServiceType = .special_use,
        /// Required by Android for `.special_use` and ignored by other types.
        special_use_subtype: []const u8 = "persistent application connection",
    };

    pub const ForegroundServiceType = enum {
        data_sync,
        remote_messaging,
        special_use,

        pub fn manifestName(self: ForegroundServiceType) []const u8 {
            return switch (self) {
                .data_sync => "dataSync",
                .remote_messaging => "remoteMessaging",
                .special_use => "specialUse",
            };
        }

        pub fn permissionName(self: ForegroundServiceType) []const u8 {
            return switch (self) {
                .data_sync => "android.permission.FOREGROUND_SERVICE_DATA_SYNC",
                .remote_messaging => "android.permission.FOREGROUND_SERVICE_REMOTE_MESSAGING",
                .special_use => "android.permission.FOREGROUND_SERVICE_SPECIAL_USE",
            };
        }
    };

    pub const Permission = enum {
        internet,
        notifications,
        status_bar_service,
        internal_system_window,
        network_state,
        wifi_state,
        wifi_control,
        wifi_privileged,
        nearby_wifi,
        fine_location,
        cellular_state,
        cellular_control,
        bluetooth,
        bluetooth_scan,
        bluetooth_privileged,
        app_discovery,
        running_tasks,
        manage_activity_tasks,
        read_frame_buffer,
        audio_settings,
        control_display_brightness,
        query_users,

        pub fn manifestName(self: Permission) []const u8 {
            return switch (self) {
                .internet => "android.permission.INTERNET",
                .notifications => "android.permission.POST_NOTIFICATIONS",
                .status_bar_service => "android.permission.STATUS_BAR_SERVICE",
                .internal_system_window => "android.permission.INTERNAL_SYSTEM_WINDOW",
                .network_state => "android.permission.ACCESS_NETWORK_STATE",
                .wifi_state => "android.permission.ACCESS_WIFI_STATE",
                .wifi_control => "android.permission.CHANGE_WIFI_STATE",
                .wifi_privileged => "android.permission.NETWORK_SETTINGS",
                .nearby_wifi => "android.permission.NEARBY_WIFI_DEVICES",
                .fine_location => "android.permission.ACCESS_FINE_LOCATION",
                .cellular_state => "android.permission.READ_PHONE_STATE",
                .cellular_control => "android.permission.MODIFY_PHONE_STATE",
                .bluetooth => "android.permission.BLUETOOTH_CONNECT",
                .bluetooth_scan => "android.permission.BLUETOOTH_SCAN",
                .bluetooth_privileged => "android.permission.BLUETOOTH_PRIVILEGED",
                .app_discovery => "android.permission.QUERY_ALL_PACKAGES",
                .running_tasks => "android.permission.REAL_GET_TASKS",
                .manage_activity_tasks => "android.permission.MANAGE_ACTIVITY_TASKS",
                .read_frame_buffer => "android.permission.READ_FRAME_BUFFER",
                .audio_settings => "android.permission.MODIFY_AUDIO_SETTINGS",
                .control_display_brightness => "android.permission.CONTROL_DISPLAY_BRIGHTNESS",
                .query_users => "android.permission.QUERY_USERS",
            };
        }
    };
};

test "Android capabilities are opt-in" {
    const defaults = AndroidOptions{};
    try std.testing.expectEqual(@as(usize, 0), defaults.permissions.len);
    try std.testing.expect(!defaults.uses_cleartext_traffic);
    try std.testing.expectEqual(AndroidOptions.SystemUi.edge_to_edge, defaults.system_ui);
    try std.testing.expect(!defaults.home_screen);
    try std.testing.expect(!defaults.system_shell);
    try std.testing.expect(defaults.system_shell_status_bar);
    try std.testing.expect(defaults.system_shell_navigation_bar);
    try std.testing.expectEqualStrings(
        "android.permission.INTERNET",
        AndroidOptions.Permission.internet.manifestName(),
    );
    try std.testing.expectEqualStrings(
        "android.permission.POST_NOTIFICATIONS",
        AndroidOptions.Permission.notifications.manifestName(),
    );
    try std.testing.expectEqualStrings(
        "android.permission.INTERNAL_SYSTEM_WINDOW",
        AndroidOptions.Permission.internal_system_window.manifestName(),
    );
}

test "Android foreground service types carry their manifest names and permissions" {
    try std.testing.expectEqualStrings("dataSync", AndroidOptions.ForegroundServiceType.data_sync.manifestName());
    try std.testing.expectEqualStrings(
        "android.permission.FOREGROUND_SERVICE_REMOTE_MESSAGING",
        AndroidOptions.ForegroundServiceType.remote_messaging.permissionName(),
    );
    try std.testing.expectEqualStrings("specialUse", AndroidOptions.ForegroundServiceType.special_use.manifestName());
}

/// How a route appears in the address bar. `.hash` works on any static host
/// with no configuration. `.path` needs a host that serves the application
/// for an unknown path (shell.html in the dist), or the copies that
/// `prerender_routes` writes.
pub const UrlStrategy = enum { hash, path };

pub const UefiEntry = union(enum) {
    /// Phantom writes the entry, which runs `root` with `phantom.Uefi.run`.
    generated,
    /// The root source of the image. It declares `main` and calls
    /// `phantom.Uefi.run` itself. It can import `phantom`, `uefi`,
    /// `app_options` (id and title), `imports`, and `app_root` when `root` is set.
    own_main: std.Build.LazyPath,
};

pub const AppOptions = struct {
    id: []const u8,
    /// The binary name. Defaults to the last dotted segment of `id`. Set this
    /// when the executable a user types differs from the reverse DNS id, for
    /// example id `com.expidusos.genesis` with binary `genesis-shell`.
    exec_name: ?[]const u8 = null,
    name: LocalizedText,
    summary: LocalizedText = .{ .default = "" },
    description: LocalizedText = .{ .default = "" },
    categories: []const Category = &.{},
    keywords: []const LocalizedText = &.{},
    icons: []const Icon = &.{},
    /// Android capabilities are opt-in. The default package remains offline.
    android: AndroidOptions = .{},
    /// Host Wayland clients inside the native window. Other targets ignore
    /// this flag, so one app description can still build for web and Android.
    compositor: bool = false,
    /// The window title before the tree sets one. Defaults to `name`.
    title: ?[]const u8 = null,
    /// Open the native window fullscreen. Other targets ignore this flag.
    fullscreen: bool = false,
    /// The source that exposes `root(*BuildContext) Widget`. Every target needs
    /// it, except a UEFI app with `uefi_entry.own_main`.
    root: ?std.Build.LazyPath = null,
    /// The entry of a UEFI app. Other targets ignore it.
    uefi_entry: UefiEntry = .generated,
    /// More modules for the app root. Build them for `target`, or for
    /// wasm32-freestanding on the web. Each module that has no `phantom` import
    /// gets the phantom module of this build. On the web, `addApp` makes that
    /// module itself, so a caller cannot add it.
    imports: []const std.Build.Module.Import = &.{},
    developer: []const u8 = "",
    license: []const u8 = "",
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    web_runtime: WebRuntime = .auto,
    url_strategy: UrlStrategy = .hash,
    /// Routes that `zig build` renders to static pages, such as "/" or
    /// "/docs/intro". Each page holds the first frame of that route at
    /// `default_size`, so a static host shows it before the wasm boots and
    /// answers a refresh with 200. A route other than "/" needs the `.path`
    /// strategy. The dist also holds the plain shell as shell.html, which a
    /// host serves for a route with no page. A prerender has no query or
    /// host, so a page whose first frame reads them changes when the wasm
    /// boots: the client patches the page or builds it again. Not usable
    /// with `imports` yet.
    prerender_routes: []const []const u8 = &.{},
    /// The size in phantom px that prerendered pages are laid out at, and
    /// that the server lays out a page at when the browser sends no width.
    default_size: Size = .{ .width = 1280, .height = 800 },
    /// The site path that the page is served at. Every url the page holds goes
    /// under it as a root-absolute url, so a nested route boots without a
    /// `<base>` tag. With no `<base>`, a relative url that the app passes to
    /// `openEventSource` or `openUrl` resolves against the page url, so on
    /// "/docs/intro" the url "events" is "/docs/events". Must start and end
    /// with '/'. Validate with `validateBasePath`.
    base_path: []const u8 = "/",
    /// The machine `zig build <exec>-server` builds the server binary for.
    /// Null is the build machine. Set it to deploy the server elsewhere, for
    /// example to a Linux host from a Mac. `serve-<exec>-ssr` always runs a
    /// build for the build machine.
    server_target: ?std.Build.ResolvedTarget = null,
};

pub const Size = struct { width: u32, height: u32 };

pub const PrerenderError = error{ HashRoute, InvalidRoute, Imports };

/// Check the routes to prerender. A `.hash` route lives after the '#', which a
/// host never sees, so only "/" is allowed with `.hash`. A route starts with
/// '/' and has no query, fragment or ".." segment. The host build that
/// renders the routes cannot use `imports` yet: those modules are built for
/// the web target and import its phantom module.
pub fn checkPrerender(strategy: UrlStrategy, routes: []const []const u8, has_imports: bool) PrerenderError!void {
    if (routes.len > 0 and has_imports) return error.Imports;
    for (routes) |route| {
        if (route.len == 0 or route[0] != '/') return error.InvalidRoute;
        if (std.mem.indexOfAny(u8, route, "?#\\") != null) return error.InvalidRoute;
        var it = std.mem.splitScalar(u8, route, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return error.InvalidRoute;
        }
        if (strategy == .hash and pageDir(route).len != 0) return error.HashRoute;
    }
}

/// The directory of the page for `route` under the dist root: "" for "/",
/// "docs/intro" for "/docs/intro/".
pub fn pageDir(route: []const u8) []const u8 {
    return std.mem.trim(u8, route, "/");
}

/// Check a `base_path`: it must start and end with '/', so a relative asset
/// URL always resolves from the site root. It must have no `"`, `<`, `>`, `\`
/// or control character, because the page prints it into html and css. A
/// caller passes a bad value only by mistake, so build.zig turns this into a
/// loud build failure rather than installing a subtly broken site.
pub fn validateBasePath(base_path: []const u8) error{InvalidBasePath}!void {
    if (base_path.len == 0) return error.InvalidBasePath;
    if (base_path[0] != '/' or base_path[base_path.len - 1] != '/') return error.InvalidBasePath;
    for (base_path) |c| {
        if (c == '"' or c == '<' or c == '>' or c == '\\' or c < 0x20) return error.InvalidBasePath;
    }
}

/// The binary name for an app. Borrows both arguments and returns a slice into
/// one of them, so the result lives exactly as long as its input.
pub fn resolveExecName(id: []const u8, exec_name: ?[]const u8) []const u8 {
    if (exec_name) |name| {
        std.debug.assert(name.len > 0); // an empty override is a caller bug
        return name;
    }
    var it = std.mem.splitBackwardsScalar(u8, id, '.');
    const last = it.first();
    // A trailing dot leaves an empty final segment, which would name the
    // artifact "" and break the desktop file's Exec= line.
    return if (last.len > 0) last else "app";
}

pub const WebRuntime = enum { auto, bun, deno, node, tsc, prebuilt };
pub const Strategy = enum { bun, deno, tsc, prebuilt };
pub const Avail = struct {
    bun: bool = false,
    deno: bool = false,
    node: bool = false,
    tsc: bool = false,
    /// True when the dependency ships a committed `dist/index.js`. Most
    /// versions do not: `npm/.gitignore` ignores `dist/`, so the default path
    /// compiles the TypeScript source instead of copying a file that is not
    /// there.
    prebuilt: bool = false,
};

/// Pick the web-runtime build strategy. `.auto` copies the dependency's
/// committed `dist` when there is one (offline, no compile step), and
/// otherwise compiles the TypeScript source with tsc. The bun and deno
/// single-file bundlers mangle this dep's pure-re-export entry (they drop the
/// definitions and emit a nameless `export {...}`, which the browser rejects
/// with "local binding for export 'createHost' not found"), so single-file
/// bundling is opt-in only via an explicit .bun / .deno. An explicit runtime
/// forces that strategy and fails if the runtime is not present.
pub fn resolveStrategy(want: WebRuntime, have: Avail) error{RuntimeNotFound}!Strategy {
    return switch (want) {
        .auto => if (have.prebuilt) .prebuilt else if (have.tsc) .tsc else error.RuntimeNotFound,
        .bun => if (have.bun) .bun else error.RuntimeNotFound,
        .deno => if (have.deno) .deno else error.RuntimeNotFound,
        .node => if (have.node) .prebuilt else error.RuntimeNotFound,
        .tsc => if (have.tsc) .tsc else error.RuntimeNotFound,
        .prebuilt => .prebuilt,
    };
}

/// The HTML module import path for a strategy: single-file for bun/deno, the
/// multi-file dist index for tsc and the prebuilt copy (tsc's `--outDir`
/// mirrors the prebuilt layout, so the page needs no strategy-specific case).
pub fn importPathFor(s: Strategy) []const u8 {
    return switch (s) {
        .bun, .deno => "./webidl-runtime.js",
        .tsc, .prebuilt => "./webidl-runtime/index.js",
    };
}

/// Escape a value for XML content or a double-quoted attribute. HTML uses the
/// same escape set for text content and double-quoted attributes, so the
/// generated web page's title and description reuse this rather than a
/// second copy of the same five substitutions.
pub fn xmlEscape(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    for (s) |ch| switch (ch) {
        '&' => try buf.appendSlice(gpa, "&amp;"),
        '<' => try buf.appendSlice(gpa, "&lt;"),
        '>' => try buf.appendSlice(gpa, "&gt;"),
        '"' => try buf.appendSlice(gpa, "&quot;"),
        '\'' => try buf.appendSlice(gpa, "&apos;"),
        else => try buf.append(gpa, ch),
    };
    return buf.toOwnedSlice(gpa);
}

/// Escape a value for a freedesktop .desktop string: backslash and control chars.
/// (List values use ';' as a separator, but the values we emit here are plain
/// strings, so only the backslash and control-char escapes are needed.)
fn desktopEscape(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    for (s) |ch| switch (ch) {
        '\\' => try buf.appendSlice(gpa, "\\\\"),
        '\n' => try buf.appendSlice(gpa, "\\n"),
        '\r' => try buf.appendSlice(gpa, "\\r"),
        '\t' => try buf.appendSlice(gpa, "\\t"),
        else => try buf.append(gpa, ch),
    };
    return buf.toOwnedSlice(gpa);
}

/// The vendor/developer reverse-DNS domain: the app id minus its last segment
/// (org.example.phantom.demo -> org.example.phantom). AppStream's developer id
/// is the vendor domain, not the full application id.
fn vendorId(id: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, id, '.')) |i| return id[0..i];
    return id;
}

/// Generate the freedesktop .desktop file text. `exec` is the installed binary name.
pub fn desktopFile(gpa: std.mem.Allocator, opts: AppOptions, exec: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "[Desktop Entry]\nType=Application\n");
    try appendLocalized(gpa, &buf, "Name", opts.name);
    if (opts.summary.default.len > 0) try appendLocalized(gpa, &buf, "Comment", opts.summary);
    try appendKV(gpa, &buf, "Exec", exec);
    try appendKV(gpa, &buf, "Icon", opts.id);
    if (opts.categories.len > 0) {
        try buf.appendSlice(gpa, "Categories=");
        for (opts.categories) |c| {
            try buf.appendSlice(gpa, c.desktopName());
            try buf.append(gpa, ';');
        }
        try buf.append(gpa, '\n');
    }
    return buf.toOwnedSlice(gpa);
}

fn appendKV(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), key: []const u8, val: []const u8) !void {
    const esc = try desktopEscape(gpa, val);
    defer gpa.free(esc);
    const line = try gpa.print("{s}={s}\n", .{ key, esc });
    defer gpa.free(line);
    try buf.appendSlice(gpa, line);
}

fn appendLocalized(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), key: []const u8, t: LocalizedText) !void {
    try appendKV(gpa, buf, key, t.default);
    for (t.locales) |loc| {
        const esc = try desktopEscape(gpa, loc.text);
        defer gpa.free(esc);
        const line = try gpa.print("{s}[{s}]={s}\n", .{ key, loc.lang, esc });
        defer gpa.free(line);
        try buf.appendSlice(gpa, line);
    }
}

/// Generate the AppStream metainfo XML.
pub fn metainfoXml(gpa: std.mem.Allocator, opts: AppOptions) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendSlice(gpa, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<component type=\"desktop-application\">\n");
    try xmlTag(gpa, &buf, "id", opts.id);
    try xmlLocalized(gpa, &buf, "name", opts.name);
    // summary is required but must be non-empty; skip it if the consumer left it blank.
    if (opts.summary.default.len > 0) try xmlLocalized(gpa, &buf, "summary", opts.summary);
    // metadata_license is required for every component (licenses the metainfo file itself).
    try xmlTag(gpa, &buf, "metadata_license", "CC0-1.0");
    if (opts.license.len > 0) try xmlTag(gpa, &buf, "project_license", opts.license);
    if (opts.developer.len > 0) {
        const vesc = try xmlEscape(gpa, vendorId(opts.id));
        defer gpa.free(vesc);
        const nesc = try xmlEscape(gpa, opts.developer);
        defer gpa.free(nesc);
        const d = try gpa.print("  <developer id=\"{s}\"><name>{s}</name></developer>\n", .{ vesc, nesc });
        defer gpa.free(d);
        try buf.appendSlice(gpa, d);
    }
    if (opts.description.default.len > 0) {
        const desc = try xmlEscape(gpa, opts.description.default);
        defer gpa.free(desc);
        const d = try gpa.print("  <description><p>{s}</p></description>\n", .{desc});
        defer gpa.free(d);
        try buf.appendSlice(gpa, d);
    }
    if (opts.categories.len > 0) {
        try buf.appendSlice(gpa, "  <categories>\n");
        for (opts.categories) |c| {
            const line = try gpa.print("    <category>{s}</category>\n", .{c.appstreamName()});
            defer gpa.free(line);
            try buf.appendSlice(gpa, line);
        }
        try buf.appendSlice(gpa, "  </categories>\n");
    }
    const idesc = try xmlEscape(gpa, opts.id);
    defer gpa.free(idesc);
    const launch = try gpa.print("  <launchable type=\"desktop-id\">{s}.desktop</launchable>\n", .{idesc});
    defer gpa.free(launch);
    try buf.appendSlice(gpa, launch);
    try buf.appendSlice(gpa, "</component>\n");
    return buf.toOwnedSlice(gpa);
}

fn xmlTag(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), tag: []const u8, val: []const u8) !void {
    const esc = try xmlEscape(gpa, val);
    defer gpa.free(esc);
    const line = try gpa.print("  <{s}>{s}</{s}>\n", .{ tag, esc, tag });
    defer gpa.free(line);
    try buf.appendSlice(gpa, line);
}

fn xmlLocalized(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), tag: []const u8, t: LocalizedText) !void {
    try xmlTag(gpa, buf, tag, t.default);
    for (t.locales) |loc| {
        const esc = try xmlEscape(gpa, loc.text);
        defer gpa.free(esc);
        const line = try gpa.print("  <{s} xml:lang=\"{s}\">{s}</{s}>\n", .{ tag, loc.lang, esc, tag });
        defer gpa.free(line);
        try buf.appendSlice(gpa, line);
    }
}

test "Category maps to freedesktop tokens" {
    try std.testing.expectEqualStrings("AudioVideo", Category.audio_video.desktopName());
    try std.testing.expectEqualStrings("Utility", Category.utility.appstreamName());
}

test "desktopFile emits Name, i18n, Exec, Icon, Categories" {
    const gpa = std.testing.allocator;
    const opts = AppOptions{
        .id = "org.example.app",
        .name = .{ .default = "Example", .locales = &.{.{ .lang = "de", .text = "Beispiel" }} },
        .summary = .{ .default = "A demo" },
        .categories = &.{ .utility, .graphics },
        .root = undefined,
        .target = undefined,
        .optimize = .debug,
    };
    const text = try desktopFile(gpa, opts, "example-app");
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Name=Example\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Name[de]=Beispiel\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Exec=example-app\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Icon=org.example.app\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Categories=Utility;Graphics;\n") != null);
}

test "metainfoXml emits id, name, launchable, categories" {
    const gpa = std.testing.allocator;
    const opts = AppOptions{
        .id = "org.example.app",
        .name = .{ .default = "Example" },
        .summary = .{ .default = "A demo" },
        .description = .{ .default = "Longer." },
        .categories = &.{.utility},
        .license = "MIT",
        .developer = "Example Inc",
        .root = undefined,
        .target = undefined,
        .optimize = .debug,
    };
    const xml = try metainfoXml(gpa, opts);
    defer gpa.free(xml);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<id>org.example.app</id>") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<name>Example</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<launchable type=\"desktop-id\">org.example.app.desktop</launchable>") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<category>Utility</category>") != null);
}

test "metainfoXml always emits metadata_license, escapes XML, skips empty summary" {
    const gpa = std.testing.allocator;
    const opts = AppOptions{
        .id = "org.example.app",
        .name = .{ .default = "A & B <tag>" },
        .summary = .{ .default = "" }, // empty -> skipped
        .root = undefined,
        .target = undefined,
        .optimize = .debug,
    };
    const xml = try metainfoXml(gpa, opts);
    defer gpa.free(xml);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<metadata_license>CC0-1.0</metadata_license>") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<name>A &amp; B &lt;tag&gt;</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<summary>") == null);
}

test "metainfoXml developer id is the vendor domain, not the app id" {
    const gpa = std.testing.allocator;
    const opts = AppOptions{
        .id = "org.example.phantom.demo",
        .name = .{ .default = "Demo" },
        .developer = "Example",
        .root = undefined,
        .target = undefined,
        .optimize = .debug,
    };
    const xml = try metainfoXml(gpa, opts);
    defer gpa.free(xml);
    try std.testing.expect(std.mem.indexOf(u8, xml, "<developer id=\"org.example.phantom\">") != null);
}

test "resolveStrategy: auto prefers the committed dist and falls back to tsc" {
    try std.testing.expectEqual(Strategy.prebuilt, try resolveStrategy(.auto, .{ .bun = true, .deno = true, .node = true, .prebuilt = true }));
    try std.testing.expectEqual(Strategy.prebuilt, try resolveStrategy(.auto, .{ .deno = true, .node = true, .prebuilt = true }));
    // No committed dist: auto falls back to compiling with tsc.
    try std.testing.expectEqual(Strategy.tsc, try resolveStrategy(.auto, .{ .node = true, .tsc = true }));
    try std.testing.expectEqual(Strategy.tsc, try resolveStrategy(.auto, .{ .tsc = true }));
    // Neither the dist nor tsc is available: auto has nothing to build with.
    try std.testing.expectError(error.RuntimeNotFound, resolveStrategy(.auto, .{}));
}

test "resolveStrategy: explicit forces and errors if the runtime is absent" {
    try std.testing.expectEqual(Strategy.bun, try resolveStrategy(.bun, .{ .bun = true }));
    try std.testing.expectError(error.RuntimeNotFound, resolveStrategy(.bun, .{}));
    try std.testing.expectEqual(Strategy.deno, try resolveStrategy(.deno, .{ .deno = true }));
    try std.testing.expectError(error.RuntimeNotFound, resolveStrategy(.deno, .{}));
    // node uses the prebuilt copy for the build, but requires node to be present
    try std.testing.expectEqual(Strategy.prebuilt, try resolveStrategy(.node, .{ .node = true }));
    try std.testing.expectError(error.RuntimeNotFound, resolveStrategy(.node, .{}));
    try std.testing.expectEqual(Strategy.tsc, try resolveStrategy(.tsc, .{ .tsc = true }));
    try std.testing.expectError(error.RuntimeNotFound, resolveStrategy(.tsc, .{}));
    // prebuilt always succeeds
    try std.testing.expectEqual(Strategy.prebuilt, try resolveStrategy(.prebuilt, .{}));
}

test "importPathFor: single-file vs multi-file" {
    try std.testing.expectEqualStrings("./webidl-runtime.js", importPathFor(.bun));
    try std.testing.expectEqualStrings("./webidl-runtime.js", importPathFor(.deno));
    try std.testing.expectEqualStrings("./webidl-runtime/index.js", importPathFor(.tsc));
    try std.testing.expectEqualStrings("./webidl-runtime/index.js", importPathFor(.prebuilt));
}

test "resolveExecName falls back to the last dotted segment of the id" {
    try std.testing.expectEqualStrings("myapp", resolveExecName("org.example.myapp", null));
}

test "resolveExecName prefers an explicit exec_name over the id" {
    try std.testing.expectEqualStrings("genesis-shell", resolveExecName("com.expidusos.genesis", "genesis-shell"));
}

test "validateBasePath accepts a root or subdirectory base" {
    try validateBasePath("/");
    try validateBasePath("/docs/");
}

test "validateBasePath rejects a base missing a leading or trailing slash" {
    try std.testing.expectError(error.InvalidBasePath, validateBasePath(""));
    try std.testing.expectError(error.InvalidBasePath, validateBasePath("docs/"));
    try std.testing.expectError(error.InvalidBasePath, validateBasePath("/docs"));
    try std.testing.expectError(error.InvalidBasePath, validateBasePath("/a\"b/"));
    try std.testing.expectError(error.InvalidBasePath, validateBasePath("/a<b>/"));
    try std.testing.expectError(error.InvalidBasePath, validateBasePath("/a\\b/"));
    try std.testing.expectError(error.InvalidBasePath, validateBasePath("/a\nb/"));
}

test "resolveExecName rejects an id with a trailing dot rather than returning empty" {
    // An empty binary name produces an unrunnable artifact and a broken Exec=
    // line in the desktop file, so the fallback must never yield one.
    try std.testing.expectEqualStrings("app", resolveExecName("org.example.", null));
}

test "checkPrerender allows only the root route with the hash strategy" {
    try checkPrerender(.hash, &.{"/"}, false);
    try checkPrerender(.path, &.{ "/", "/text", "/docs/intro/" }, false);
    try std.testing.expectError(error.HashRoute, checkPrerender(.hash, &.{ "/", "/text" }, false));
}

test "checkPrerender rejects a route that leaves the dist root or is no path" {
    try std.testing.expectError(error.InvalidRoute, checkPrerender(.path, &.{"text"}, false));
    try std.testing.expectError(error.InvalidRoute, checkPrerender(.path, &.{""}, false));
    try std.testing.expectError(error.InvalidRoute, checkPrerender(.path, &.{"/a/../../b"}, false));
    try std.testing.expectError(error.InvalidRoute, checkPrerender(.path, &.{"/a?b"}, false));
    try std.testing.expectError(error.InvalidRoute, checkPrerender(.path, &.{"/a#b"}, false));
}

test "pageDir puts the root page at the dist root" {
    try std.testing.expectEqualStrings("", pageDir("/"));
    try std.testing.expectEqualStrings("text", pageDir("/text"));
    try std.testing.expectEqualStrings("docs/intro", pageDir("/docs/intro/"));
}

test "checkPrerender refuses app imports, which the host build cannot use" {
    try std.testing.expectError(error.Imports, checkPrerender(.path, &.{"/"}, true));
    try checkPrerender(.path, &.{}, true);
}
