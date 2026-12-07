const std = @import("std");
const phantom = @import("phantom");
const PopupAnchor = phantom.widgets.popup_anchor.PopupAnchor;
const image_viewport = phantom.widgets.image_viewport;
const gallery = @import("../app.zig");

const logo_png = @embedFile("../logo.png");
// A downscaled copy of a 6512x4341 progressive JPEG. The full image is too
// heavy to embed and upload as a texture.
const wallpaper_png = @embedFile("../wallpaper.png");
const wallpaper_thumbnail = @embedFile("../wallpaper-thumbnail.png");

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    return phantom.StatefulWidget(MediaPage, b.new(MediaPage{ .session = gallery.mediaSession(b) }));
}

fn page(b: *phantom.BuildContext, thumbnails: phantom.Widget) phantom.Widget {
    return gallery.page(b, "Media", &.{
        gallery.section(b, "Image decodes a PNG and scales it to the size it is given", images(b)),
        gallery.section(b, "Image gallery", thumbnails),
        gallery.section(b, "Icon draws every built-in mark in the theme colour", icons(b)),
    });
}

fn images(b: *phantom.BuildContext) phantom.Widget {
    return gallery.wrappedRow(b, 24, .center, &.{
        b.new(phantom.Image{ .bytes = logo_png, .width = 32, .height = 32 }).widget(),
        b.new(phantom.Image{ .bytes = logo_png, .width = 96, .height = 96 }).widget(),
        b.new(phantom.Image{ .bytes = wallpaper_thumbnail, .width = 360, .height = 240 }).widget(),
    });
}

fn icons(b: *phantom.BuildContext) phantom.Widget {
    const theme = phantom.Theme.of(b);
    const ids = std.meta.tags(phantom.icon.Id);
    var tiles: [ids.len]phantom.Widget = undefined;
    for (ids, &tiles) |id, *out| {
        const label = @tagName(id);
        const column = b.new(phantom.Column(.{
            .main_size = .min,
            .cross = .center,
            .gap = 6,
            .children = b.newSlice(phantom.Widget, &.{
                b.new(phantom.Icon{ .id = id, .size = 32 }).widget(),
                gallery.text(b, label, .{ .size = 13, .color = theme.colors.fg_muted, .wrap = true }),
            }),
        }));
        out.* = b.new(phantom.Focus{
            .id = label,
            .semantics = .{ .role = .group, .name = label },
            .outline = .{ .color = theme.color(.focus), .width = theme.controls.focus_width, .radius = 8 },
            .child = b.new(phantom.DecoratedBox{
                .color = theme.colors.bg,
                .border_color = theme.color(.border),
                .border_width = 1,
                .radius = 8,
                .child = b.new(phantom.Padding{
                    .insets = .all(8),
                    .child = b.new(phantom.Center(.{ .child = column.widget() })).widget(),
                }).widget(),
            }).widget(),
        }).widget();
    }
    return b.new(phantom.GridView{
        .min_tile_width = 120,
        .spacing = 8,
        .aspect_ratio = 1.55,
        .shrink_wrap = true,
        .cell_navigation = true,
        .children = b.newSlice(phantom.Widget, &tiles),
    }).widget();
}

pub const Session = struct {
    current: ?usize = null,
    opener: ?usize = null,
    view: image_viewport.View = .{},
};

const MediaPage = struct {
    session: *Session,
    const preview_id = "image-viewer-preview";
    const Photo = struct {
        id: []const u8,
        title: []const u8,
        caption: []const u8,
        thumb: []const u8,
        source: []const u8,
        width: f32,
        height: f32,
    };
    const photos = [_]Photo{
        .{
            .id = "gallery-wallpaper",
            .title = "Wallpaper",
            .caption = "City streets and high-rises at night.",
            .thumb = wallpaper_thumbnail,
            .source = wallpaper_png,
            .width = 814,
            .height = 542,
        },
        .{
            .id = "gallery-pixel-logo",
            .title = "Pixel logo",
            .caption = "Pixel logo. A four-by-four palette sample.",
            .thumb = logo_png,
            .source = logo_png,
            .width = 4,
            .height = 4,
        },
    };

    var preview_caches: [photos.len]phantom.Image.Cache = @splat(.{});

    pub const State = struct {
        base: phantom.StateBase = .{},
        session: *Session = undefined,
        buttons: [photos.len]Trigger = undefined,

        pub fn initState(s: *State, config: *const MediaPage) !void {
            s.session = config.session;
        }

        pub fn dispose(s: *State) void {
            s.session.view.drag = null;
            if (s.base.element.owner.router) |router| {
                if (!std.mem.eql(u8, router.location(), "/media")) s.session.* = .{};
            }
        }

        fn resetView(s: *State, index: usize) void {
            s.session.view = .{ .source = .{ .width = photos[index].width, .height = photos[index].height } };
        }

        const Trigger = struct {
            page_state: *State,
            index: usize,

            fn open(ctx: *anyopaque) void {
                const button: *Trigger = @ptrCast(@alignCast(ctx));
                const s = button.page_state;
                s.session.opener = button.index;
                s.session.current = button.index;
                s.resetView(button.index);
                phantom.markNeedsBuild(s);
            }
        };

        fn close(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.session.current == null) return;
            s.session.current = null;
            s.session.view.drag = null;
            if (s.session.opener) |opener| {
                if (s.base.element.owner.focus) |focus| focus.requestFocusById(s.base.gpa(), photos[opener].id) catch
                    s.base.sink().report(.oom, "could not restore thumbnail focus");
            }
            s.session.opener = null;
            phantom.markNeedsBuild(s);
        }

        fn move(s: *State, forwards: bool) void {
            const index = s.session.current orelse return;
            const next_index = if (forwards) (index + 1) % photos.len else (index + photos.len - 1) % photos.len;
            s.session.current = next_index;
            s.resetView(next_index);
            phantom.semantics.announce(s.base.element.owner, photos[next_index].caption) catch
                s.base.sink().report(.oom, "could not announce gallery image");
            phantom.markNeedsBuild(s);
        }

        fn previous(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.move(false);
        }

        fn next(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.move(true);
        }

        fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            if (!event.mods.none() or event.action == .release) return false;
            switch (event.keysym) {
                .left => previous(ctx),
                .right => next(ctx),
                else => return false,
            }
            return true;
        }

        fn redraw(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            phantom.markNeedsBuild(s);
        }

        fn fit(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.session.view.mode = .fit;
            s.zoomChanged();
        }

        fn actual(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.session.view.mode = .actual;
            s.zoomChanged();
        }

        fn zoomIn(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.session.view.step(true);
            s.zoomChanged();
        }

        fn zoomOut(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.session.view.step(false);
            s.zoomChanged();
        }

        fn zoomChanged(s: *State) void {
            var buffer: [48]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, "Zoom {d:.0} percent", .{s.session.view.magnification() * 100}) catch unreachable;
            phantom.semantics.announce(s.base.element.owner, message) catch
                s.base.sink().report(.oom, "could not announce image zoom");
            phantom.markNeedsBuild(s);
        }

        fn panKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!event.mods.none() or event.action == .release) return false;
            const step = 24 * s.session.view.scale;
            const moved = switch (event.keysym) {
                .left => s.session.view.pan(step, 0),
                .right => s.session.view.pan(-step, 0),
                .up => s.session.view.pan(0, step),
                .down => s.session.view.pan(0, -step),
                else => return false,
            };
            if (moved) s.base.element.owner.repaint = true;
            return moved;
        }

        fn startPan(ctx: *anyopaque, event: phantom.PointerEvent) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.session.view.drag = event.position;
            if (s.base.element.owner.focus) |focus| _ = focus.focusById(preview_id);
        }

        fn dragPan(ctx: *anyopaque, event: phantom.PointerEvent) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const last = s.session.view.drag orelse return;
            s.session.view.drag = event.position;
            if (s.session.view.pan(event.position.x - last.x, event.position.y - last.y)) {
                s.base.element.owner.repaint = true;
            }
        }

        fn endPan(ctx: *anyopaque, event: phantom.PointerEvent) void {
            dragPan(ctx, event);
            cancelPan(ctx);
        }

        fn cancelPan(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.session.view.drag = null;
        }

        fn viewerButton(s: *State, b: *phantom.BuildContext, comptime label: []const u8, glyph: ?[]const u8, callback: *const fn (*anyopaque) void, autofocus: bool) phantom.Widget {
            return b.new(phantom.Button{
                .id = "image-viewer-" ++ label,
                .variant = .secondary,
                .label = label,
                .autofocus = autofocus,
                .on_tap = callback,
                .ctx = s,
                .padding = .symmetric(10, 8),
                .child = gallery.text(b, glyph orelse label, .{ .size = phantom.Theme.of(b).typography.label }),
            }).widget();
        }

        fn viewer(s: *State, b: *phantom.BuildContext, index: usize) phantom.Widget {
            const theme = phantom.Theme.of(b);
            const photo = photos[index];
            const viewport = phantom.MediaQuery.of(b).size;
            const picture = b.new(phantom.Image{
                .bytes = photo.source,
                .width = photo.width,
                .height = photo.height,
                .fit = .contain,
                .cache = &preview_caches[index],
            }).widget();
            const stage = b.new(image_viewport.ImageViewport{
                .view = &s.session.view,
                .background = theme.colors.bg_dark,
                .child = picture,
                .on_scale_changed = redraw,
                .ctx = s,
            }).widget();
            const preview = b.new(phantom.Focus{
                .id = preview_id,
                .ctx = s,
                .on_key = panKey,
                .outline = .{ .color = theme.color(.focus), .width = theme.controls.focus_width, .radius = 0 },
                .semantics = .{ .role = .group, .name = "Image preview", .description = "Use the arrow keys to pan when zoomed in." },
                .child = b.new(phantom.Listener{
                    .captures_drag = true,
                    .ctx = s,
                    .on_pointer_down = startPan,
                    .on_pointer_move = dragPan,
                    .on_pointer_up = endPan,
                    .on_pointer_cancel = cancelPan,
                    .child = stage,
                }).widget(),
            }).widget();
            return b.new(phantom.Focus{
                .modal = true,
                .ctx = s,
                .on_key = key,
                .on_escape = close,
                .semantics = .{ .role = .dialog, .name = "Image viewer", .description = photo.caption },
                .child = b.new(phantom.SizedBox{
                    .width = viewport.width,
                    .height = viewport.height,
                    .child = b.new(phantom.DecoratedBox{
                        .color = theme.colors.bg,
                        .child = b.new(phantom.Padding{
                            .insets = .all(if (viewport.width < 480) 12 else 24),
                            .child = b.new(phantom.Column(.{ .gap = 12, .cross = .stretch, .children = b.newSlice(phantom.Widget, &.{
                                gallery.wrappedRow(b, 8, .center, &.{
                                    s.viewerButton(b, "Close viewer", null, close, true),
                                    s.viewerButton(b, "Previous", null, previous, false),
                                    s.viewerButton(b, "Next", null, next, false),
                                }),
                                gallery.wrappedRow(b, 8, .center, &.{
                                    s.viewerButton(b, "Fit", null, fit, false),
                                    s.viewerButton(b, "Actual size", null, actual, false),
                                    s.viewerButton(b, "Zoom out", "−", zoomOut, false),
                                    s.viewerButton(b, "Zoom in", "+", zoomIn, false),
                                    b.new(phantom.SizedBox{
                                        .width = 80,
                                        .height = 32,
                                        .child = b.new(phantom.Center(.{
                                            .child = gallery.text(b, gallery.format(b, "{d:.0}%", .{s.session.view.magnification() * 100}), .{
                                                .size = theme.typography.caption,
                                                .color = theme.colors.fg_muted,
                                            }),
                                        })).widget(),
                                    }).widget(),
                                }),
                                b.new(phantom.Expanded(.{ .child = preview })).widget(),
                                b.new(phantom.SizedBox{
                                    .height = theme.text_size * 3,
                                    .child = gallery.text(b, photo.caption, .{ .wrap = true }),
                                }).widget(),
                                gallery.text(b, gallery.format(b, "{d} of {d}", .{ index + 1, photos.len }), .{ .color = theme.colors.fg_muted }),
                            }) })).widget(),
                        }).widget(),
                    }).widget(),
                }).widget(),
            }).widget();
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            var cards: [photos.len]phantom.Widget = undefined;
            for (photos, &cards, 0..) |photo, *card, index| {
                s.buttons[index] = .{ .page_state = s, .index = index };
                card.* = b.new(phantom.Button{
                    .id = photo.id,
                    .label = photo.title,
                    .variant = .secondary,
                    .radius = phantom.Theme.of(b).shape.m,
                    .padding = .all(10),
                    .on_tap = Trigger.open,
                    .ctx = &s.buttons[index],
                    .child = b.new(phantom.Column(.{ .main_size = .min, .cross = .center, .gap = 8, .children = b.newSlice(phantom.Widget, &.{
                        b.new(phantom.SizedBox{
                            .width = 104,
                            .height = 72,
                            .child = b.new(phantom.Center(.{
                                .child = b.new(phantom.Image{
                                    .bytes = photo.thumb,
                                    .width = 72 * photo.width / photo.height,
                                    .height = 72,
                                    .fit = .contain,
                                }).widget(),
                            })).widget(),
                        }).widget(),
                        gallery.text(b, photo.title, .{ .wrap = true }),
                    }) })).widget(),
                }).widget();
            }
            return b.new(PopupAnchor{
                .trigger = page(b, gallery.wrappedRow(b, 10, .center, &cards)),
                .panel = if (s.session.current) |index| s.viewer(b, index) else null,
                .dismiss = close,
                .ctx = s,
            }).widget();
        }
    };
};
