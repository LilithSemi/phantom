//! Responsive application navigation. Wide views keep navigation beside the
//! body; compact views put it in a modal drawer opened from a top app bar.

const std = @import("std");
const phantom = @import("../../phantom.zig");
const Widget = phantom.Widget;
const BuildContext = phantom.BuildContext;

pub const NavigationScaffold = struct {
    /// Builders are retained by the scaffold state, so their context must
    /// outlive the scaffold. Rebuilding the children on every state change
    /// keeps frame-arena widget configs from escaping their frame.
    pub const Builder = struct {
        ctx: ?*anyopaque = null,
        build: *const fn (?*anyopaque, *BuildContext) Widget,

        fn call(self: Builder, b: *BuildContext) Widget {
            return self.build(self.ctx, b);
        }
    };

    body: Builder,
    navigation: Builder,
    title: Builder,
    breakpoint: f32 = 720,
    navigation_width: f32 = 224,
    app_bar_height: f32 = 56,

    pub fn widget(self: *const NavigationScaffold) Widget {
        return phantom.StatefulWidget(NavigationScaffold, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        body: Builder = undefined,
        navigation: Builder = undefined,
        title: Builder = undefined,
        breakpoint: f32 = 720,
        navigation_width: f32 = 224,
        app_bar_height: f32 = 56,
        drawer_open: bool = false,
        was_compact: ?bool = null,

        pub fn initState(s: *State, config: *const NavigationScaffold) !void {
            s.configure(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const NavigationScaffold) !void {
            if (s.body.build != config.body.build or s.body.ctx != config.body.ctx) s.was_compact = null;
            s.configure(config);
            // Route changes normally update the shell. Do not carry an open
            // modal drawer onto the destination page.
            s.drawer_open = false;
        }

        fn configure(s: *State, config: *const NavigationScaffold) void {
            s.body = config.body;
            s.navigation = config.navigation;
            s.title = config.title;
            s.breakpoint = positiveOr(config.breakpoint, 720);
            s.navigation_width = positiveOr(config.navigation_width, 224);
            s.app_bar_height = @max(48, positiveOr(config.app_bar_height, 56));
        }

        fn positiveOr(value: f32, fallback: f32) f32 {
            return if (std.math.isFinite(value) and value > 0) value else fallback;
        }

        fn open(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.base.element.owner.focus) |focus| _ = focus.focusById("navigation-menu");
            phantom.setState(s, struct {
                fn mutate(state: *State) void {
                    state.drawer_open = true;
                }
            }.mutate);
        }

        fn close(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            phantom.setState(s, struct {
                fn mutate(state: *State) void {
                    state.drawer_open = false;
                }
            }.mutate);
        }

        fn navigationKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            const focus = s.base.element.owner.focus orelse return false;
            if (!event.mods.none()) return false;
            switch (event.keysym) {
                .up => focus.focusPrev(),
                .down => focus.focusNext(),
                .home => focus.focusEdge(false),
                .end => focus.focusEdge(true),
                else => return false,
            }
            return true;
        }

        pub fn build(s: *State, b: *BuildContext) anyerror!Widget {
            const media = phantom.MediaQuery.of(b);
            const width = media.size.width;
            const compact = width < s.breakpoint;
            if (s.was_compact) |previous| {
                if (previous != compact) s.restoreBodyFocusOnResize();
            }
            s.was_compact = compact;
            const body = b.new(phantom.Focus{
                .programmatic_only = true,
                .semantics = .{ .role = .main, .name = "Main content" },
                .child = s.body.call(b),
            }).widget();
            const navigation = b.new(phantom.Focus{
                .programmatic_only = true,
                .semantics = .{ .role = .navigation, .name = "Primary navigation" },
                .child = s.navigation.call(b),
            }).widget();
            const title = s.title.call(b);
            if (!compact) {
                s.drawer_open = false;
                return s.buildWide(b, body, navigation, media.view_padding);
            }
            return s.buildCompact(b, width, body, navigation, title, media.view_padding);
        }

        fn restoreBodyFocusOnResize(s: *State) void {
            const focus = s.base.element.owner.focus orelse return;
            if (focus.requested_focus.text != null) return;
            const current = focus.current orelse return;
            const id = current.id orelse return;
            var ancestor = current.element;
            var in_body = false;
            while (ancestor) |element| : (ancestor = element.parent) {
                if (element == s.base.element) {
                    if (in_body) focus.requestFocusById(s.base.gpa(), id) catch
                        s.base.sink().report(.oom, "could not preserve body focus on resize");
                    return;
                }
                const render = element.render_object orelse continue;
                const semantics = render.semantics orelse continue;
                if (semantics.role == .main) in_body = true;
            }
        }

        fn buildWide(s: *State, b: *BuildContext, body: Widget, navigation: Widget, safe: phantom.LogicalEdgeInsets) Widget {
            const navigation_box = b.new(phantom.SizedBox{
                .width = s.navigation_width,
                .child = b.new(phantom.DecoratedBox{
                    .color = phantom.Theme.of(b).color(.surface_low),
                    .child = b.new(phantom.Padding{
                        .insets = .{ .left = safe.left, .top = safe.top, .bottom = safe.bottom },
                        .child = navigation,
                    }).widget(),
                }).widget(),
            });
            return b.new(phantom.Row(.{ .children = b.newSlice(Widget, &.{
                navigation_box.widget(),
                b.new(phantom.Expanded(.{
                    .child = b.new(phantom.Padding{
                        .insets = .{ .top = safe.top, .right = safe.right, .bottom = safe.bottom },
                        .child = body,
                    }).widget(),
                })).widget(),
            }) })).widget();
        }

        fn buildCompact(s: *State, b: *BuildContext, viewport_width: f32, body: Widget, navigation: Widget, title: Widget, safe: phantom.LogicalEdgeInsets) Widget {
            const theme = phantom.Theme.of(b);
            const menu_icon = b.new(phantom.Icon{
                .id = .menu,
                .size = 22,
                .label = "Open navigation",
            });
            const menu_button = b.new(phantom.Button{
                .variant = .text,
                .radius = theme.shape.full,
                .on_tap = open,
                .ctx = s,
                .id = "navigation-menu",
                .tooltip = "Open navigation",
                .child = menu_icon.widget(),
            });
            const bar = b.new(phantom.SizedBox{
                .height = s.app_bar_height + safe.top,
                .child = b.new(phantom.DecoratedBox{
                    .color = theme.color(.surface_low),
                    .child = b.new(phantom.Padding{
                        .insets = .{ .left = safe.left, .top = safe.top, .right = safe.right },
                        .child = b.new(phantom.Row(.{
                            .cross = .center,
                            .children = b.newSlice(Widget, &.{
                                menu_button.widget(),
                                b.new(phantom.Expanded(.{
                                    .child = b.new(phantom.Padding{
                                        .insets = .{ .left = 4, .right = 16 },
                                        .child = title,
                                    }).widget(),
                                })).widget(),
                            }),
                        })).widget(),
                    }).widget(),
                }).widget(),
            });
            const base = b.new(phantom.Column(.{ .children = b.newSlice(Widget, &.{
                bar.widget(),
                b.new(phantom.Expanded(.{
                    .child = b.new(phantom.Padding{
                        .insets = .{ .left = safe.left, .right = safe.right, .bottom = safe.bottom },
                        .child = body,
                    }).widget(),
                })).widget(),
            }) }));
            const drawer_width = @max(0, @min(s.navigation_width, viewport_width - 48));
            const drawer = b.new(phantom.SizedBox{
                .width = drawer_width,
                .child = b.new(phantom.DecoratedBox{
                    .color = theme.color(.surface_low),
                    .corners = .{ .tl = 0, .tr = theme.shape.l, .br = theme.shape.l, .bl = 0 },
                    .elevation = .e3,
                    .blur = theme.surface_blur,
                    .child = b.new(phantom.Padding{
                        .insets = .{ .left = safe.left, .top = safe.top, .bottom = safe.bottom },
                        .child = navigation,
                    }).widget(),
                }).widget(),
            });
            return b.new(phantom.Stack{ .children = b.newSlice(Widget, &.{
                base.widget(),
                @import("dialog.zig").animatedScrim(b, s.drawer_open, 0.58, close, s),
                b.new(phantom.Positioned{
                    .top = 0,
                    .bottom = 0,
                    .left = 0,
                    .child = b.new(@import("overlay_transition.zig").OverlayTransition{
                        .from = .{ .x = -24, .y = 0 },
                        .child = if (s.drawer_open) b.new(phantom.Focus{
                            .modal = true,
                            .on_key = navigationKey,
                            .on_escape = close,
                            .ctx = s,
                            .semantics = .{ .role = .dialog, .name = "Navigation" },
                            .child = drawer.widget(),
                        }).widget() else null,
                    }).widget(),
                }).widget(),
            }) }).widget();
        }
    };
};

test "NavigationScaffold validates dimensions and drawer transitions" {
    var state = NavigationScaffold.State{};
    const buildBox = struct {
        fn build(_: ?*anyopaque, b: *BuildContext) Widget {
            return b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 0) }).widget();
        }
    }.build;
    const config = NavigationScaffold{
        .body = .{ .build = buildBox },
        .navigation = .{ .build = buildBox },
        .title = .{ .build = buildBox },
        .breakpoint = -1,
        .navigation_width = std.math.nan(f32),
        .app_bar_height = 20,
    };
    state.configure(&config);
    try std.testing.expectEqual(@as(f32, 720), state.breakpoint);
    try std.testing.expectEqual(@as(f32, 224), state.navigation_width);
    try std.testing.expectEqual(@as(f32, 48), state.app_bar_height);
}

test "compact NavigationScaffold opens from the app bar and closes from the scrim" {
    const buildBox = struct {
        fn build(_: ?*anyopaque, b: *BuildContext) Widget {
            return b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0.1, 0.1, 0.1) }).widget();
        }
    }.build;
    var scaffold = NavigationScaffold{
        .body = .{ .build = buildBox },
        .navigation = .{ .build = buildBox },
        .title = .{ .build = buildBox },
    };
    var media = phantom.MediaQueryData{
        .size = .{ .width = 360, .height = 640 },
        .dpr = 1,
    };
    var query = phantom.MediaQuery{ .data = &media, .child = scaffold.widget() };
    var h = try phantom.testing.mount(std.testing.allocator, query.widget());
    defer h.deinit();
    h.viewport = media.size;
    try h.pump();
    try h.collectFocus();

    const state = try h.stateOf(phantom.testing.find.byType(NavigationScaffold), NavigationScaffold.State);
    try std.testing.expect(!state.drawer_open);
    h.tapAt(.{ .x = 24, .y = 24 });
    try std.testing.expect(state.drawer_open);
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.active_modal != null);

    h.tapAt(.{ .x = 320, .y = 100 });
    try std.testing.expect(!state.drawer_open);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("navigation-menu", h.focus.focusedId().?);
    try h.expectNoFaults();
}

test "wide NavigationScaffold fills the rail with surface_low" {
    const buildBox = struct {
        fn build(_: ?*anyopaque, b: *BuildContext) Widget {
            return b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0.1, 0.1, 0.1) }).widget();
        }
    }.build;
    var scaffold = NavigationScaffold{
        .body = .{ .build = buildBox },
        .navigation = .{ .build = buildBox },
        .title = .{ .build = buildBox },
    };
    var media = phantom.MediaQueryData{ .size = .{ .width = 900, .height = 600 }, .dpr = 1 };
    var query = phantom.MediaQuery{ .data = &media, .child = scaffold.widget() };
    var h = try phantom.testing.mount(std.testing.allocator, query.widget());
    defer h.deinit();
    h.viewport = media.size;
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    const rail = h.canvas.list.primitives.items[0].rrect;
    try std.testing.expectEqual(theme.color(.surface_low), rail.color);
    try std.testing.expectEqual(@as(f32, 224), rail.rect.width);
}

test "the compact drawer is surface_low with round right corners and e3 shadows" {
    const buildBox = struct {
        fn build(_: ?*anyopaque, b: *BuildContext) Widget {
            return b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0.1, 0.1, 0.1) }).widget();
        }
    }.build;
    var scaffold = NavigationScaffold{
        .body = .{ .build = buildBox },
        .navigation = .{ .build = buildBox },
        .title = .{ .build = buildBox },
    };
    var media = phantom.MediaQueryData{ .size = .{ .width = 360, .height = 640 }, .dpr = 1 };
    var query = phantom.MediaQuery{ .data = &media, .child = scaffold.widget() };
    var h = try phantom.testing.mount(std.testing.allocator, query.widget());
    defer h.deinit();
    h.viewport = media.size;
    try h.pump();
    h.tapAt(.{ .x = 24, .y = 24 });
    try h.pump();
    h.owner.scheduler.tick(0);
    h.owner.scheduler.tick(std.time.ns_per_s);
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var found = false;
    var shadows: usize = 0;
    var blurs: usize = 0;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .shadow => shadows += 1,
        .backdrop_blur => blurs += 1,
        .rrect => |r| if (r.corners) |c| {
            found = true;
            try std.testing.expectEqual(theme.color(.surface_low), r.color);
            try std.testing.expectEqual(@as(f32, 0), c.tl);
            try std.testing.expectEqual(theme.shape.l, c.tr);
        },
        else => {},
    };
    try std.testing.expect(found);
    try std.testing.expectEqual(@as(usize, 2), shadows);
    try std.testing.expectEqual(@as(usize, 0), blurs);
}

test "with surface_blur the compact drawer blurs behind it with its own corners" {
    const buildBox = struct {
        fn build(_: ?*anyopaque, b: *BuildContext) Widget {
            return b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0.1, 0.1, 0.1) }).widget();
        }
    }.build;
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    var custom = phantom.theme.defaultTheme(&owner).*;
    custom.surface_blur = 12;
    var scaffold = NavigationScaffold{
        .body = .{ .build = buildBox },
        .navigation = .{ .build = buildBox },
        .title = .{ .build = buildBox },
    };
    var media = phantom.MediaQueryData{ .size = .{ .width = 360, .height = 640 }, .dpr = 1 };
    var query = phantom.MediaQuery{ .data = &media, .child = scaffold.widget() };
    var themed = phantom.Theme{ .data = &custom, .child = query.widget() };
    var h = try phantom.testing.mount(std.testing.allocator, themed.widget());
    defer h.deinit();
    h.viewport = media.size;
    try h.pump();
    h.tapAt(.{ .x = 24, .y = 24 });
    try h.pump();
    h.owner.scheduler.tick(0);
    h.owner.scheduler.tick(std.time.ns_per_s);
    try h.pump();
    var blurs: usize = 0;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .backdrop_blur => |blur| {
            blurs += 1;
            const want: phantom.display_list.CornerRadii = .{ .tl = 0, .tr = custom.shape.l, .br = custom.shape.l, .bl = 0 };
            try std.testing.expectEqual(@as(?phantom.display_list.CornerRadii, want), blur.corners);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), blurs);
}
