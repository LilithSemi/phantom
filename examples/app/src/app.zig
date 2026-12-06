//! Phantom Demo: a gallery of every widget phantom has. Each category is one
//! route, so on the web every page has its own address and Back works. A new
//! widget gets a section on the page it belongs to, or a page of its own here.

const std = @import("std");
const phantom = @import("phantom");
const compact_breakpoint = 720;
const palette = @import("command_palette.zig");
const Appearance = @import("appearance.zig").Appearance;
const MediaSession = @import("pages/media.zig").Session;

const Page = struct {
    path: []const u8,
    title: []const u8,
    build: *const fn (*phantom.BuildContext) phantom.Widget,
};

const pages = [_]Page{
    .{ .path = "/text", .title = "Text", .build = @import("pages/text.zig").build },
    .{ .path = "/input", .title = "Input", .build = @import("pages/input.zig").build },
    .{ .path = "/actions", .title = "Actions", .build = @import("pages/actions.zig").build },
    .{ .path = "/layout", .title = "Layout", .build = @import("pages/layout.zig").build },
    .{ .path = "/decoration", .title = "Decoration", .build = @import("pages/decoration.zig").build },
    .{ .path = "/media", .title = "Media", .build = @import("pages/media.zig").build },
    .{ .path = "/scrolling", .title = "Scrolling", .build = @import("pages/scrolling.zig").build },
    .{ .path = "/themes", .title = "Themes", .build = @import("pages/themes.zig").build },
    .{ .path = "/settings", .title = "Settings", .build = @import("pages/settings.zig").build },
};

const commands = blk: {
    const settings = [_]palette.Command{
        .{ .label = "Text size", .keywords = "settings font typography zoom", .destination = .{ .route = .{ .path = "/settings", .focus_id = "settings-text-size" } } },
        .{ .label = "Notification frequency", .keywords = "settings change alerts interval", .destination = .{ .route = .{ .path = "/settings", .focus_id = "settings-interval" } } },
        .{ .label = "Toggle Reduce Motion", .keywords = "settings animation accessibility", .destination = .toggle_motion },
    };
    var list: [pages.len + settings.len]palette.Command = undefined;
    for (pages, 0..) |entry, i| list[i] = .{ .label = "Go to " ++ entry.title, .destination = .{ .route = .{ .path = entry.path } } };
    @memcpy(list[pages.len..], &settings);
    break :blk list;
};

/// One route per page, and "/" shows the first page. The sidebar sits inside
/// each route, because a `RouteLink` finds its router by looking up the tree.
const routes = blk: {
    var list: [pages.len + 1]phantom.Route = undefined;
    list[0] = .{ .path = "/", .build = shellFor(0) };
    for (pages, 1..) |p, i| list[i] = .{ .path = p.path, .build = shellFor(i - 1) };
    const done = list;
    break :blk done;
};

pub fn root(b: *phantom.BuildContext) phantom.Widget {
    return phantom.StatefulWidget(Gallery, b.new(Gallery{}));
}

const gallery_tags = [_]phantom.MultiSelect.Option{
    .{ .id = "design", .label = "Design" },
    .{ .id = "design-review", .label = "Design review" },
    .{ .id = "accessibility", .label = "Accessibility" },
    .{ .id = "documentation", .label = "Documentation" },
    .{ .id = "research", .label = "Research" },
    .{ .id = "quality", .label = "Quality assurance" },
    .{ .id = "release", .label = "Release notes" },
    .{ .id = "usability", .label = "Usability testing" },
};

const Gallery = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        appearance: Appearance = .{},
        tags: [gallery_tags.len]phantom.MultiSelect.Option = gallery_tags,
        media_session: MediaSession = .{},
        theme: phantom.ThemeData = undefined,

        pub fn initState(s: *State, _: *const Gallery) !void {
            s.appearance = Appearance.load(s.base.gpa(), s.base.element.owner.platform);
        }

        fn announce(s: *State, message: []const u8) void {
            phantom.semantics.announce(s.base.element.owner, message) catch
                s.base.sink().report(.oom, "could not announce appearance settings");
        }

        fn persist(s: *State) bool {
            s.appearance.save(s.base.element.owner.platform) catch {
                s.announce("Appearance changed for this session. It could not be saved.");
                return false;
            };
            return true;
        }

        fn changeTag(ctx: *anyopaque, index: usize, selected: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.tags[index].selected = selected;
            phantom.markNeedsBuild(s);
        }

        fn changePalette(ctx: *anyopaque, index: usize) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.appearance.palette = @fromBackingInt(@intCast(index));
            _ = s.persist();
            phantom.markNeedsBuild(s);
        }

        fn changeAccent(ctx: *anyopaque, value: phantom.ColorPicker.Rgb) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.appearance.accent = value;
            phantom.markNeedsBuild(s);
            if (s.persist()) s.announce("Accent color applied.");
        }

        fn resetAccent(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.appearance.accent = null;
            phantom.markNeedsBuild(s);
            if (s.persist()) s.announce("Default accent restored.");
        }

        fn changeMotion(ctx: *anyopaque, reduced: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            _ = s.setMotion(reduced);
        }

        fn setMotion(s: *State, reduced: bool) bool {
            s.appearance.reduce_motion = reduced;
            phantom.markNeedsBuild(s);
            return s.persist();
        }

        fn toggleMotion(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const reduced = !s.theme.motion.reduce_motion;
            if (s.setMotion(reduced)) s.announce(if (reduced) "Reduce motion on." else "Reduce motion off.");
        }

        fn saveDivider(ctx: *anyopaque, fraction: f32) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.appearance.divider_fraction = fraction;
            _ = s.persist();
        }

        fn resetAppearance(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.appearance = .{};
            phantom.markNeedsBuild(s);
            Appearance.clear(s.base.element.owner.platform) catch {
                s.announce("Appearance reset for this session. Saved settings could not be cleared.");
                return;
            };
            s.announce("Appearance reset.");
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const initial = if (b.owner.environ) |env| env.get("PHANTOM_DEMO_ROUTE") orelse "/" else "/";
            s.theme = phantom.Theme.of(b).*.withPalette(s.appearance.palette);
            if (s.appearance.accent) |value| s.theme = s.theme.withAccent(phantom.ColorPicker.color(value));
            if (s.appearance.reduce_motion) |reduced| s.theme.motion.reduce_motion = reduced;
            return b.new(phantom.Theme{
                .data = &s.theme,
                .child = b.new(phantom.Router{ .routes = &routes, .initial = initial, .not_found = notFound }).widget(),
            }).widget();
        }
    };
};

fn galleryState(b: *phantom.BuildContext) *Gallery.State {
    const gallery_type = phantom.StatefulWidget(Gallery, &Gallery{}).vtable;
    var parent = b.element;
    while (parent) |element| : (parent = element.parent) {
        if (element.vtable == gallery_type) return @ptrCast(@alignCast(element.state.?));
    }
    unreachable; // Gallery routes are built beneath the Gallery root.
}

pub fn mediaSession(b: *phantom.BuildContext) *MediaSession {
    return &galleryState(b).media_session;
}

pub fn tagPicker(b: *phantom.BuildContext) phantom.Widget {
    const state = galleryState(b);
    return b.new(phantom.MultiSelect{
        .id = "gallery-tags",
        .label = "Available tags",
        .options = &state.tags,
        .on_change = Gallery.State.changeTag,
        .ctx = state,
    }).widget();
}

pub fn themePicker(b: *phantom.BuildContext) phantom.Widget {
    const state = galleryState(b);
    return b.new(phantom.RadioGroup{
        .label = "Gallery theme",
        .items = &.{
            .{ .label = "Dark" },
            .{ .label = "Light" },
            .{ .label = "High contrast" },
        },
        .selected = @backingInt(state.appearance.palette),
        .on_changed = Gallery.State.changePalette,
        .ctx = state,
    }).widget();
}

pub fn accentPicker(b: *phantom.BuildContext) phantom.Widget {
    const state = galleryState(b);
    const theme = phantom.Theme.of(b);
    return wrappedRow(b, 8, .center, &.{
        b.new(phantom.ColorPicker{
            .id = "gallery-accent-picker",
            .label = "Edit accent",
            .value = state.appearance.accent orelse phantom.ColorPicker.fromColor(theme.accent),
            .on_apply = Gallery.State.changeAccent,
            .ctx = state,
        }).widget(),
        b.new(phantom.Button{
            .variant = .secondary,
            .enabled = state.appearance.accent != null,
            .on_tap = Gallery.State.resetAccent,
            .ctx = state,
            .child = text(b, "Reset accent", .{}),
        }).widget(),
    });
}

pub fn motionToggle(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Switch{
        .label = "Reduce motion",
        .value = phantom.Theme.of(b).motion.reduce_motion,
        .on_changed = Gallery.State.changeMotion,
        .ctx = galleryState(b),
    }).widget();
}

pub fn resetAppearanceButton(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Button{
        .variant = .secondary,
        .on_tap = Gallery.State.resetAppearance,
        .ctx = galleryState(b),
        .child = text(b, "Reset appearance", .{}),
    }).widget();
}

pub fn recordsSplitView(b: *phantom.BuildContext, primary: phantom.Widget, secondary: phantom.Widget, compact: bool) phantom.Widget {
    const state = galleryState(b);
    return b.new(phantom.SplitView{
        .primary = primary,
        .secondary = secondary,
        .primary_min_width = 340,
        .secondary_min_width = 180,
        .fraction = state.appearance.divider_fraction,
        .on_fraction_changed = Gallery.State.saveDivider,
        .ctx = state,
        .show_secondary = !compact,
        .label = "Resize records and details",
        .id = "record-details-divider",
    }).widget();
}

fn shellFor(comptime index: usize) *const fn (*phantom.BuildContext) phantom.Widget {
    return struct {
        fn build(b: *phantom.BuildContext) phantom.Widget {
            return shell(b, index);
        }
    }.build;
}

fn notFound(b: *phantom.BuildContext) phantom.Widget {
    return shell(b, null);
}

fn shell(b: *phantom.BuildContext, comptime selected: ?usize) phantom.Widget {
    const background = struct {
        fn build(context: *phantom.BuildContext) phantom.Widget {
            return shellBackground(context, selected);
        }
    }.build;
    return phantom.StatefulWidget(palette.Palette, b.new(palette.Palette{
        .background = background,
        .commands = &commands,
        .toggle_motion = Gallery.State.toggleMotion,
        .ctx = galleryState(b),
    }));
}

fn shellBackground(b: *phantom.BuildContext, comptime selected: ?usize) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const scaffold = b.new(phantom.NavigationScaffold{
        .body = .{ .build = bodyBuilder(selected) },
        .navigation = .{ .build = navigationBuilder(selected) },
        .title = .{ .build = titleBuilder(selected) },
        .breakpoint = compact_breakpoint,
    });
    return b.new(phantom.DecoratedBox{ .color = theme.colors.bg_dark, .child = scaffold.widget() }).widget();
}

fn bodyBuilder(comptime selected: ?usize) *const fn (?*anyopaque, *phantom.BuildContext) phantom.Widget {
    return struct {
        fn build(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            if (selected) |index| return pages[index].build(b);
            return page(b, "Not found", &.{
                text(b, "No page has this address. Pick one from the list.", .{ .wrap = true }),
            });
        }
    }.build;
}

fn navigationBuilder(comptime selected: ?usize) *const fn (?*anyopaque, *phantom.BuildContext) phantom.Widget {
    return struct {
        fn build(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            return sidebar(b, selected);
        }
    }.build;
}

fn titleBuilder(comptime selected: ?usize) *const fn (?*anyopaque, *phantom.BuildContext) phantom.Widget {
    return struct {
        fn build(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            const theme = phantom.Theme.of(b);
            const title = if (selected) |index| pages[index].title else "Not found";
            return text(b, title, .{ .font = theme.body_bold_font, .size = theme.typography.heading, .heading_level = .h1 });
        }
    }.build;
}

fn sidebar(b: *phantom.BuildContext, selected: ?usize) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const compact = phantom.MediaQuery.of(b).size.width < compact_breakpoint;
    var items: [pages.len + 1]phantom.Widget = undefined;
    items[0] = b.new(phantom.Padding{
        .insets = .{ .left = 12, .top = 8, .bottom = 16 },
        .child = b.new(phantom.Row(.{
            .cross = .center,
            .gap = 10,
            .children = b.newSlice(phantom.Widget, &.{
                b.new(phantom.Icon{ .id = .torii, .size = 24, .color = theme.accent }).widget(),
                text(b, "Phantom", .{ .font = theme.heading_font, .size = 22 }),
            }),
        })).widget(),
    }).widget();
    for (pages, 1..) |p, i| {
        const current = selected == i - 1;
        const label = text(b, p.title, .{
            .font = if (current) theme.body_bold_font else theme.body_font,
            .size = theme.typography.label,
            .color = if (current) theme.accent else theme.colors.fg_primary,
        });
        const entry = b.new(phantom.DecoratedBox{
            .color = if (current) theme.color(.surface) else null,
            .radius = 8,
            .border_color = if (current) phantom.Color.mix(theme.color(.surface), theme.color(.focus), 0.4) else null,
            .border_width = 1,
            .child = b.new(phantom.Padding{
                .insets = .symmetric(12, 10),
                .child = label,
            }).widget(),
        });
        items[i] = b.new(phantom.RouteLink{
            .to = p.path,
            .child = entry.widget(),
            .keyboard = compact,
            .current = current,
        }).widget();
    }
    const list = b.new(phantom.Column(.{ .cross = .stretch, .gap = 4, .children = b.newSlice(phantom.Widget, &items) }));
    const scroll = b.new(phantom.ScrollView{
        .keyboard_navigation = !compact,
        .child = b.new(phantom.Padding{ .insets = .all(12), .child = list.widget() }).widget(),
    });
    return b.new(phantom.DecoratedBox{ .color = theme.colors.bg_dark, .child = scroll.widget() }).widget();
}

// Helpers the pages share.

pub const TextStyle = struct {
    font: ?*phantom.text.Font = null,
    size: ?f32 = null,
    color: ?phantom.Color = null,
    wrap: bool = false,
    heading_level: ?phantom.semantics.HeadingLevel = null,
};

pub fn text(b: *phantom.BuildContext, value: []const u8, style: TextStyle) phantom.Widget {
    return b.new(phantom.Text{
        .text = value,
        .font = style.font,
        .size = style.size,
        .color = style.color,
        .wrap = style.wrap,
        .heading_level = style.heading_level,
    }).widget();
}

/// Formats into the build arena, which lives until the frame is painted.
pub fn format(b: *phantom.BuildContext, comptime fmt: []const u8, args: anytype) []const u8 {
    return b.arena.print(fmt, args) catch {
        b.sink().report(.oom, "out of memory formatting gallery text");
        return "";
    };
}

/// A page: its title, then its sections in a padded column that scrolls.
pub fn page(b: *phantom.BuildContext, title: []const u8, sections: []const phantom.Widget) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const compact = phantom.MediaQuery.of(b).size.width < compact_breakpoint;
    var children: std.ArrayList(phantom.Widget) = .empty;
    children.ensureTotalCapacity(b.arena, sections.len + @intFromBool(!compact)) catch {
        b.sink().report(.oom, "out of memory building a gallery page");
        return text(b, title, .{});
    };
    if (!compact) {
        children.appendAssumeCapacity(text(b, title, .{ .font = theme.heading_font, .size = theme.typography.page_title, .heading_level = .h1 }));
    }
    children.appendSliceAssumeCapacity(sections);
    const column = b.new(phantom.Column(.{ .cross = .stretch, .gap = 16, .children = children.items }));
    return b.new(phantom.DecoratedBox{
        .color = theme.colors.bg,
        .child = b.new(phantom.ScrollView{
            .child = b.new(phantom.Padding{
                .insets = .all(if (compact) 12 else 32),
                .child = b.new(phantom.Align{
                    .alignment = .top_left,
                    .child = b.new(phantom.SizedBox{ .max_width = 880, .child = column.widget() }).widget(),
                }).widget(),
            }).widget(),
        }).widget(),
    }).widget();
}

/// A caption and its live example on a shared surface.
pub fn section(b: *phantom.BuildContext, caption: []const u8, example: phantom.Widget) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const compact = phantom.MediaQuery.of(b).size.width < compact_breakpoint;
    return b.new(phantom.DecoratedBox{
        .color = theme.color(.surface),
        .radius = theme.radius,
        .border_color = phantom.Color.mix(theme.color(.surface), theme.color(.border), 0.45),
        .border_width = 1,
        .child = b.new(phantom.Padding{
            .insets = .all(if (compact) 12 else 20),
            .child = b.new(phantom.Column(.{ .gap = 14, .children = b.newSlice(phantom.Widget, &.{
                text(b, caption, .{ .font = theme.body_bold_font, .size = theme.typography.section_title, .wrap = true, .heading_level = .h2 }),
                example,
            }) })).widget(),
        }).widget(),
    }).widget();
}

/// A fixed-size block of colour, for layout examples.
pub fn swatch(b: *phantom.BuildContext, color: phantom.Color, width: f32, height: f32) phantom.Widget {
    return b.new(phantom.SizedBox{
        .width = width,
        .height = height,
        .child = b.new(phantom.ColoredBox{ .color = color, .radius = 6 }).widget(),
    }).widget();
}

pub fn wrappedRow(b: *phantom.BuildContext, gap: f32, cross: phantom.CrossAxisAlignment, items: []const phantom.Widget) phantom.Widget {
    return b.new(phantom.Wrap(.{
        .gap = gap,
        .run_gap = 12,
        .cross = cross,
        .children = b.newSlice(phantom.Widget, items),
    })).widget();
}

/// Children laid out in a column with a gap between them.
pub fn spacedColumn(b: *phantom.BuildContext, gap: f32, items: []const phantom.Widget) phantom.Widget {
    const spaced = b.arena.alloc(phantom.Widget, items.len) catch {
        b.sink().report(.oom, "out of memory building a gallery column");
        return b.new(phantom.Column(.{ .children = items })).widget();
    };
    for (items, spaced, 0..) |item, *out, i| {
        out.* = if (i + 1 == items.len) item else b.new(phantom.Padding{ .insets = .{ .bottom = gap }, .child = item }).widget();
    }
    return b.new(phantom.Column(.{ .children = spaced })).widget();
}
