const std = @import("std");
const builtin = @import("builtin");
const phantom = @import("../phantom.zig");

/// How many distinct fonts one page can register. A theme brings three and an
/// application adds a few; a tree with more than this has a mistake in it rather
/// than a need.
pub const max_fonts = 16;

/// How many server-sent event streams one page can hold open. A browser on
/// HTTP/1.1 allows six connections to one origin, so more than this is a leak.
pub const max_event_sources = 16;

/// The page background behind the container.
pub const background = phantom.ColorScheme.tokyoNight().bg;

/// The low byte of an `EventSource` id is its slot, the rest counts how often
/// the slot was used. An event for a closed stream then cannot reach the next
/// stream in the same slot.
const EventSourceSlot = struct {
    sink: ?phantom.ServerEventSink = null,
    generation: u24 = 0,

    fn id(self: EventSourceSlot, index: usize) u32 {
        return (@as(u32, self.generation) << 8) | @as(u32, @intCast(index));
    }
};

/// Heap-allocated, page-lifetime web app. JS holds the pointer returned by init
/// (as a usize) and passes it back to every dispatch entry. No module-level globals.
pub const WebApp = struct {
    gpa: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    sink: *phantom.FaultSink,
    owner: *phantom.BuildOwner,
    root: *phantom.Element,
    view: *phantom.View,
    ops: phantom.backend.dom_calls.DomOps,
    /// The last title that a `WindowTitle` set on the page, owned here.
    shown_title: ?[]u8 = null,
    dispatcher: phantom.input.Dispatcher = .{},
    /// Holds the keyboard. Page-lifetime, next to the pointer dispatcher and for
    /// the same reason: `Element.deinit` reaches back into it to forget the
    /// handlers of an unmounted node, so it must outlive every tree it collected.
    focus: phantom.FocusManager = .{},
    /// Sockets that are really `fetch`. See `web_net.zig`.
    net: phantom.web_net.Net,
    /// The open server-sent event streams. See `Platform.openEventSource`.
    event_sources: [max_event_sources]EventSourceSlot = @splat(.{}),
    file_picker_sink: ?phantom.FilePickerSink = null,
    notification_permission_sink: ?phantom.NotificationPermissionSink = null,
    clipboard_sink: ?phantom.ClipboardReadSink = null,
    lifecycle_state: phantom.LifecycleState = .foreground,
    lifecycle_sink: ?phantom.LifecycleSink = null,
    /// The fonts already registered with the browser, so each is registered
    /// once. Page-lifetime, because a face registered on one frame has to still
    /// count as registered on the next.
    /// Kept by `text.Font.id`, because two loads of one file are one face.
    fonts_seen: [max_fonts]u64 = undefined,
    fonts_seen_len: usize = 0,
    /// True when a server rendered the page. A font with no url then comes
    /// from the file the server serves, never from a `data:` url that
    /// `font-src 'self'` refuses.
    fonts_served: bool = false,
    /// The scroll regions of the last frame. Lives for the whole page.
    /// `scrollChanged` finds the view of a region here.
    scroll_mem: phantom.backend.dom_calls.ScrollMemory = .{},
    /// The last tree, its node handles and the interactive rules that `render`
    /// keeps between frames.
    page: phantom.backend.dom_calls.PageState = .{},
    /// Nanoseconds since the Unix epoch, from the browser's `Date.now`. This is
    /// the settable clock: NTP and a timezone edit both move it, and it can move
    /// backwards. Only a time of day is read from it. Zero until the first tick.
    wall_ns: i96 = 0,
    /// Nanoseconds since the page time origin, from the browser's
    /// `performance.now`. Never moves backwards, so every deadline is armed
    /// against this one. Zero until the first tick.
    mono_ns: i96 = 0,

    /// Called by the browser once per animation frame. Advances both clocks,
    /// fires due callbacks, and repaints only if something asked for it.
    ///
    /// The scheduler runs on the monotonic clock alone. Armed against wall time,
    /// an NTP step backwards would push every periodic deadline into the future,
    /// and because the repaint below is conditional the page would stop drawing
    /// for the whole length of the step.
    pub fn tick(self: *WebApp, wall_ms: f64, mono_ms: f64) void {
        // Widen the wall clock before the multiply. Date.now is about 1.77e12,
        // and 1.77e12 times 1e6 is past f64's 2^53 exact-integer range, so
        // multiplying in f64 would quantise it to roughly 256 ns. Date.now has
        // no fractional part, so truncating to an integer costs nothing. The
        // monotonic value is small enough to stay exact in f64 and it does carry
        // a fraction, so that one is multiplied as a float.
        self.wall_ns = @as(i96, @intFromFloat(wall_ms)) * std.time.ns_per_ms;
        self.mono_ns = @intFromFloat(mono_ms * std.time.ns_per_ms);
        self.owner.scheduler.tick(self.mono_ns);
        self.owner.audio.poll(self.mono_ns);
        // An unconditional render would build, lay out, paint and diff the
        // tree 60 times a second, so repaint only when a callback marked
        // something dirty or moved a scroll offset.
        if (self.owner.dirty.items.len > 0 or self.owner.repaint) self.render();
    }

    /// Called by the page with one event of the stream `id`. An id that names
    /// no open stream is dropped: the stream was closed while the event waited.
    pub fn serverEvent(self: *WebApp, id: u32, event: phantom.ServerEvent) void {
        const index = id & 0xff;
        if (index >= max_event_sources) return;
        const slot = self.event_sources[index];
        const sink = slot.sink orelse return;
        if (slot.id(index) != id) return;
        sink.on_event(sink.ctx, event);
    }

    /// Complete the page's one outstanding picker request. The browser-owned
    /// slices are borrowed for this call and never retained here.
    pub fn filePicked(self: *WebApp, result: phantom.FilePickerResult) void {
        const sink = self.file_picker_sink orelse return;
        self.file_picker_sink = null;
        sink.on_result(sink.ctx, result);
    }

    pub fn notificationPermissionResult(self: *WebApp, result: phantom.NotificationPermission) void {
        const sink = self.notification_permission_sink orelse return;
        self.notification_permission_sink = null;
        sink.on_result(sink.ctx, result);
    }

    pub fn clipboardRead(self: *WebApp, text: ?[]const u8) void {
        const sink = self.clipboard_sink orelse return;
        self.clipboard_sink = null;
        sink.on_text(sink.ctx, text);
    }

    pub fn lifecycleChanged(self: *WebApp, state: phantom.LifecycleState) void {
        if (self.lifecycle_state == state) return;
        self.lifecycle_state = state;
        if (self.lifecycle_sink) |sink| sink.on_state(sink.ctx, state);
    }

    /// Register every font this frame draws with that has not been registered
    /// before, and do it BEFORE the frame reaches the DOM.
    ///
    /// Called on every render rather than once at startup, and that is the fix
    /// for a real bug rather than caution. Registering only what the FIRST frame
    /// used meant a font that appears later never reached the browser at all: a
    /// bold face on a screen the application had not opened yet was simply
    /// absent, and the text drew in a fallback. That is not cosmetic. Layout was
    /// measured against the real font, so the glyphs on screen and the rectangles
    /// taps are tested against would describe two different pages.
    ///
    /// Registering is idempotent from here on, so the cost of a settled tree is
    /// one walk of the display list and no calls at all.
    fn registerFonts(self: *WebApp, list: phantom.display_list.DisplayList) void {
        const fonts = phantom.backend.dom.collectFonts(self.gpa, list) catch {
            // The frame still draws. What is lost is a face for a font this
            // frame introduced, which shows as one run in a fallback until a
            // later frame succeeds.
            self.sink.report(.oom, "the fonts of this frame could not be collected");
            return;
        };
        defer self.gpa.free(fonts);

        for (fonts) |font_ptr| {
            if (self.fontSeen(font_ptr.id)) continue;
            if (self.fonts_seen_len == self.fonts_seen.len) {
                // Bounded on purpose. A tree with more distinct fonts than this
                // is a mistake worth reporting rather than a case worth growing
                // for, and the frame still draws in a fallback face.
                self.sink.report(.region_overflow, "more distinct fonts than this page can register");
                return;
            }

            var fam: [phantom.backend.dom_calls.family_len]u8 = undefined;
            const family = phantom.backend.dom_calls.fontFamily(&fam, font_ptr);
            const no_url: phantom.backend.dom_calls.NoUrl = if (self.fonts_served) .file else .embed;
            const src = phantom.backend.dom_calls.fontSrc(self.gpa, self.ops.base, font_ptr, no_url) catch {
                self.sink.report(.oom, "a font source could not be built");
                return;
            };
            defer self.gpa.free(src);
            // Sized for the fallback rule only. A `data:` source is far longer
            // than this, and a host that needs the fallback AND embeds its fonts
            // gets no face rather than a truncated one, which is the safer of the
            // two: a truncated rule can be a VALID rule for the wrong font.
            var rule_buf: [512]u8 = undefined;
            self.ops.addFont(&rule_buf, family, src);

            self.fonts_seen[self.fonts_seen_len] = font_ptr.id;
            self.fonts_seen_len += 1;
        }
    }

    fn fontSeen(self: *const WebApp, id: u64) bool {
        for (self.fonts_seen[0..self.fonts_seen_len]) |seen| {
            if (seen == id) return true;
        }
        return false;
    }

    /// Adopt the page a server rendered as the last frame. The view must be
    /// at the size the server rendered. See `dom_calls.hydrate`.
    fn hydrate(self: *WebApp) void {
        var canvas = phantom.Canvas.init(self.gpa);
        canvas.sink = self.sink;
        defer canvas.deinit();
        defer _ = self.arena.reset(.retain_capacity);
        if (!self.frame(&canvas)) return;
        const adopted = phantom.backend.dom_calls.hydrate(self.gpa, self.ops, canvas.list, self.viewport(), background, self.sink, &self.page) catch |err| {
            self.sink.report(.render_failed, @errorName(err));
            return;
        };
        if (!adopted) return;

        // The server sheet already declares a face for each font of this
        // frame, so the page does not add a second one.
        const fonts = phantom.backend.dom.collectFonts(self.gpa, canvas.list) catch return;
        defer self.gpa.free(fonts);
        for (fonts) |font_ptr| {
            if (self.fonts_seen_len == self.fonts_seen.len) return;
            if (self.fontSeen(font_ptr.id)) continue;
            self.fonts_seen[self.fonts_seen_len] = font_ptr.id;
            self.fonts_seen_len += 1;
        }
    }

    /// The size of the container, in phantom px.
    pub fn viewport(self: *const WebApp) phantom.PhysicalSize {
        return self.view.metrics.size.toPhysical(self.view.metrics.text_scale);
    }

    /// Build what is dirty, then lay out and paint the tree into `canvas`. The
    /// page and the server draw each frame through this. Returns false when the
    /// tree has no render object to draw.
    pub fn frame(self: *WebApp, canvas: *phantom.Canvas) bool {
        var bctx = phantom.BuildContext{ .arena = self.arena.allocator(), .owner = self.owner };
        self.owner.flushDirty(&bctx);
        self.applyTitle();
        // A rebuild can add or remove focusable nodes, so the traversal order is
        // rebuilt from the tree rather than kept incrementally. The terminal and
        // window backends do this at the same point in their frame.
        self.focus.collect(self.gpa, self.root) catch {
            // What is left is a partial order, so Tab may not reach every node
            // until a later build collects the whole tree. The frame still draws:
            // a page that stops painting because it ran out of memory for one list
            // is worse than a page whose Tab order is short.
            self.sink.report(.oom, "the web focus order was not rebuilt");
        };
        canvas.accessibility_enabled = true;
        defer canvas.accessibility_enabled = false;
        if (!self.paint(canvas)) return false;
        canvas.list.announcement = self.owner.announcement;
        canvas.list.semantics = phantom.semantics.collect(self.arena.allocator(), self.root, &self.focus) catch blk: {
            self.sink.report(.oom, "the web accessibility tree was not rebuilt");
            for (canvas.list.primitives.items) |*primitive| {
                if (primitive.* == .text) primitive.text.accessibility_hidden = false;
            }
            break :blk &.{};
        };
        return true;
    }

    /// Show the title of the innermost mounted `WindowTitle` as the page title.
    /// A tree with none leaves the title the page already has.
    fn applyTitle(self: *WebApp) void {
        const set = self.ops.set_title orelse return;
        const wanted = self.owner.windowTitle() orelse return;
        if (self.shown_title) |shown| if (std.mem.eql(u8, shown, wanted)) return;
        const copy = self.gpa.dupe(u8, wanted) catch return;
        set(self.ops.ctx, copy);
        if (self.shown_title) |old| self.gpa.free(old);
        self.shown_title = copy;
    }

    /// Lay out and paint the tree into `canvas`. Returns false when the tree
    /// has no render object to draw.
    fn paint(self: *WebApp, canvas: *phantom.Canvas) bool {
        const physical = self.viewport();
        const ro = self.root.renderObject() orelse return false;
        _ = ro.layout(phantom.BoxConstraints.tightScaled(physical, self.view.metrics.text_scale));
        // A dropped frame leaves the previous DOM on screen, which is
        // indistinguishable from "nothing changed" unless it is recorded.
        self.focus.paintWithPopup(ro, canvas, self.owner.popup) catch |err| {
            self.sink.report(.render_failed, @errorName(err));
        };
        return true;
    }

    /// Called by the page when the browser scrolled region `index` of the last
    /// frame to `x`, `y`. The view of that region takes the same offset.
    ///
    /// Reports are applied before server events in a frame, so a handler that
    /// reads the offset here sees where the user just scrolled.
    ///
    /// The browser already shows the new offset, so the DOM is not built again
    /// here. A paint runs instead, which lets a `ListView` see the offset and
    /// ask for new rows. The next tick then draws what was asked for, so a
    /// scroll event does not cost a full render.
    pub fn scrollChanged(self: *WebApp, index: u32, x: f32, y: f32) void {
        if (index >= self.scroll_mem.count) return;
        const h = self.scroll_mem.targets[index] orelse return;
        const scroll_to = h.on_scroll_to orelse return;
        if (!scroll_to(h.ctx, x, y)) return;
        self.paintOffsets();
    }

    /// Paint without a DOM rebuild, after a view took a new offset from the
    /// browser. A `ListView` then asks for the rows at that offset.
    fn paintOffsets(self: *WebApp) void {
        var canvas = phantom.Canvas.init(self.gpa);
        canvas.sink = self.sink;
        defer canvas.deinit();
        _ = self.paint(&canvas);
    }

    pub fn render(self: *WebApp) void {
        self.owner.repaint = false;
        var canvas = phantom.Canvas.init(self.gpa);
        canvas.sink = self.sink;
        defer canvas.deinit();
        if (!self.frame(&canvas)) {
            self.dropScrollTargets();
            return;
        }
        // Before the frame reaches the DOM, so a face exists by the time any
        // text asks for it. See `registerFonts`.
        self.registerFonts(canvas.list);

        // Consumed once per navigation: a route change sets this before the
        // render it causes, and this render is the only one that reads it.
        const reset_scroll = self.owner.route_changed;
        self.owner.route_changed = false;
        phantom.backend.dom_calls.render(self.gpa, self.ops, canvas.list, self.viewport(), background, self.sink, &self.scroll_mem, &self.page, reset_scroll) catch |err| {
            self.sink.report(.render_failed, @errorName(err));
            self.dropScrollTargets();
            // The page still shows the old route, so the next render resets it.
            if (reset_scroll) self.owner.route_changed = true;
            // Try again on the next tick, so scroll reports reach a view again.
            self.owner.repaint = true;
        };
        if (self.scroll_mem.synced) self.paintOffsets();
        _ = self.arena.reset(.retain_capacity);
    }

    /// The rebuild in `render` can free the render objects that the scroll
    /// targets of the last frame point at.
    fn dropScrollTargets(self: *WebApp) void {
        for (self.scroll_mem.targets[0..self.scroll_mem.count]) |*t| t.* = null;
        self.scroll_mem.synced = false;
    }

    pub fn dispatchTap(self: *WebApp, x: f32, y: f32) void {
        // The page gives the tap in phantom px, the same space as the layout.
        const p = phantom.PhysicalOffset{ .x = x, .y = y };
        // The focus moves before the tap is delivered, so a handler that moves it
        // somewhere else of its own accord (a button that focuses a search box) has
        // the last word instead of being undone by the tap that ran it.
        self.focusAt(p);
        self.dispatcher.down(self.root, p);
        self.dispatcher.up(self.root, p);
        self.render();
    }

    pub fn dispatchHover(self: *WebApp, point: ?phantom.PhysicalOffset) void {
        if (point) |position| {
            self.dispatcher.move(self.root, position);
        } else {
            if (self.focus.tooltip) |tooltip| tooltip.pointerMoved(null);
            self.dispatcher.clearHover(.zero);
        }
    }

    pub fn dispatchDrag(self: *WebApp, x: f32, y: f32, phase: enum { down, move, up, cancel }) bool {
        const point: phantom.PhysicalOffset = .{ .x = x, .y = y };
        switch (phase) {
            .down => {
                const handler = phantom.input.hitTest(self.root, point) orelse return false;
                if (!handler.captures_drag) return false;
                self.dispatcher.down(self.root, point);
            },
            .move, .up, .cancel => {
                const handler = self.dispatcher.pressed orelse return false;
                if (!handler.captures_drag) return false;
                switch (phase) {
                    .move => self.dispatcher.move(self.root, point),
                    .up => self.dispatcher.up(self.root, point),
                    .cancel => self.dispatcher.cancel(),
                    .down => unreachable,
                }
            },
        }
        self.render();
        return true;
    }

    pub fn hasContextMenu(self: *WebApp, x: f32, y: f32) bool {
        if (self.owner.popup != null) return true;
        const target = phantom.input.hitTest(self.root, .{ .x = x, .y = y }) orelse return false;
        return target.on_context_menu != null;
    }

    pub fn dispatchContextMenu(self: *WebApp, x: f32, y: f32) void {
        if (phantom.input.Dispatcher.contextMenu(self.root, .{ .x = x, .y = y })) self.render();
    }

    /// Move the keyboard focus to whatever takes it under `p`.
    ///
    /// A browser gives a page one focus of its own and no more, so nothing else
    /// tells the tree which field the user aimed at: without this, a tapped field
    /// keeps drawing as unfocused and every key goes to whatever Tab last reached.
    fn focusAt(self: *WebApp, p: phantom.PhysicalOffset) void {
        if (phantom.input.hitTestFocus(self.root, p)) |h| {
            // False when the node is not in the traversal order, which is what an
            // unavailable node (a disabled field) looks like from here.
            if (self.focus.focusNode(h)) return;
        }
        // A tap on the page background, or on a node that cannot take the focus, is
        // how a user says they have finished with the field they were in. A caret
        // left blinking in it would take the keys the user types next.
        self.focus.clear();
    }

    /// Route one key into the focused node. Returns true when the tree used it,
    /// which is what the host page turns into `preventDefault`: a key the tree took
    /// must not also scroll the page or move the browser's own focus ring off it.
    pub fn dispatchKey(self: *WebApp, ev: phantom.input.KeyEvent) bool {
        const used = self.focus.dispatch(ev);
        // A key nothing used changed nothing, so there is nothing new to draw. A
        // used key usually marks something dirty, and the page's animation frame
        // would draw it a frame later; drawing here as well is what keeps a host
        // that runs no frame loop showing what the user typed.
        if (used) self.render();
        return used;
    }

    pub fn dispatchAccessibility(self: *WebApp, id: phantom.semantics.Id, action: phantom.semantics.Action) bool {
        const used = phantom.semantics.perform(self.root, &self.focus, id, action);
        if (used) self.render();
        return used;
    }

    /// Route one printable key. `cp` is the codepoint the browser resolved for the
    /// key, which already has the shift state and the keyboard layout folded into
    /// it, so no keymap is needed on this side.
    ///
    /// Text rides along only when no ctrl, alt or super is held. Ctrl+V is a
    /// shortcut and not the letter v, and a text field inserts `text` without ever
    /// reading the keysym, so text on a modified key would type the letter of every
    /// shortcut the user pressed. The keysym is filled in either way, which leaves
    /// the shortcut itself readable to a `KeyboardListener`.
    pub fn dispatchChar(self: *WebApp, cp: u21, mods: phantom.input.Mods, action: phantom.input.KeyAction) bool {
        var buf: [4]u8 = undefined;
        // A lone surrogate, or a value past the last codepoint: the host sent
        // something no key produces, so there is nothing to type and nothing to
        // name it by either.
        const n = std.unicode.utf8Encode(cp, &buf) catch return false;
        const modified = mods.ctrl or mods.alt or mods.super;
        return self.dispatchKey(.{
            .keysym = phantom.input.Keysym.fromCodepoint(cp),
            .text = if (modified) null else buf[0..n],
            .mods = mods,
            .action = action,
        });
    }

    /// Insert a whole string at the focus, as one edit. This is the paste path and
    /// the IME path.
    ///
    /// A per-key entry carries neither of them. A pasted invite code arrives as one
    /// `paste` event holding 32 characters and fires no keydown at all, and an IME
    /// commits its word on `compositionend`, after the keys that composed it went to
    /// the IME instead of the page. Without this the field looks broken rather than
    /// unfinished, because the characters simply never arrive.
    ///
    /// The whole string rides on one `KeyEvent`, because that is what the focus path
    /// already speaks and what a text field already inserts. No keysym names a run
    /// of characters, so a run carries `no_symbol`; one character keeps its own
    /// keysym, which leaves a one character paste identical to typing it.
    pub fn dispatchText(self: *WebApp, text: []const u8) bool {
        if (text.len == 0) return false;
        return self.dispatchKey(.{ .keysym = soleKeysym(text), .text = text });
    }

    /// Update the active View metrics (window resized or DPR changed) and
    /// re-render. Mutates the existing boxed View in place, so the installed
    /// MediaQuery.data pointer stays valid and reads the new size.
    pub fn resize(self: *WebApp, logical: phantom.LogicalSize, dpr: f32) void {
        self.owner.setActiveViewMetrics(.{ .size = logical, .dpr = dpr, .text_scale = 1.0 });
        self.render();
    }

    /// A host setting changed, for example the system color scheme. Every
    /// stateful widget builds again, so one that reads `Platform.readSetting`
    /// in its build sees the new value.
    pub fn settingsChanged(self: *WebApp) void {
        scheduleStateful(self.owner, self.root);
        self.render();
    }

    /// The browser moved back or forward. The address bar already holds the new
    /// path, so this only tells the tree. It does nothing when the tree has no
    /// router, which is every application that does not use one.
    pub fn navigate(self: *WebApp, path: []const u8) void {
        const h = self.owner.router orelse return;
        applyLocation(h, path);
        // Covers the case `applyLocation` cannot: a matched Back press calls
        // `State.pop`, not `.push`/`.replace`, so nothing else sets this flag
        // for it. Every address-bar-driven change is a navigation, so this
        // render drops the old route's scroll offsets, the same as the two
        // in-app paths.
        self.owner.route_changed = true;
        self.render();
    }

    /// The browser moved back or forward, or a host tells the tree the
    /// address changed some other way. Reads the new path through the same
    /// hook the tree already writes with, then tells the router.
    ///
    /// Does nothing when the address cannot be read: with no read hook, or
    /// when `platform.readLocation` refuses an over-long address. The refusal
    /// itself already reports the fault, at the point where the true length
    /// is still known, so this is not a second silent failure.
    pub fn locationChanged(self: *WebApp) void {
        var buf: [phantom.router.max_path]u8 = undefined;
        const path = self.owner.platform.readLocation(&buf) orelse return;
        self.navigate(path);
    }

    /// Frees everything `mount` allocates. A server or a test calls this. A
    /// page does not, because its process ends with it.
    pub fn deinit(self: *WebApp) void {
        const gpa = self.gpa;
        // The tree comes down before the focus manager: tearing it down walks every
        // render object and calls back into the manager to forget its handlers.
        self.root.deinit(gpa);
        self.focus.deinit(gpa);
        self.net.deinit();
        self.page.deinit(gpa);
        if (self.shown_title) |t| gpa.free(t);
        self.owner.deinit();
        gpa.destroy(self.owner);
        gpa.destroy(self.sink);
        self.arena.deinit();
        gpa.destroy(self.arena);
        gpa.destroy(self);
    }
};

/// The keysym for `text` when it holds exactly one codepoint, and `no_symbol` for
/// anything longer. Malformed bytes are input and not a programmer error, so they
/// answer `no_symbol` as well: the text still reaches the field, it is only unnamed.
fn soleKeysym(text: []const u8) phantom.input.Keysym {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return .no_symbol;
    if (len != text.len) return .no_symbol;
    const cp = std.unicode.utf8Decode(text) catch return .no_symbol;
    return phantom.input.Keysym.fromCodepoint(cp);
}

/// Reconciles the router's stack with a browser-driven address change.
///
/// The rule: pop when `path` is the entry already sitting below the stack's
/// top, replace otherwise.
///
/// Back and forward both arrive here as a bare path; the History API gives no
/// direction. A press of Back always lands on the entry the router's stack
/// already holds one below its top, because that is what "back" means, so
/// that case pops and the stack shrinks. Forward, and any other address
/// change, do not match a below-top entry: a popped entry is gone from the
/// router's stack the instant it pops, so the router has nothing to push
/// back. Rather than guess a forward stack it does not have, it replaces the
/// top so the built route tracks the address bar. Replacing here is what
/// keeps the stack from growing on a busy back-and-forth: only a real push
/// (a tapped `RouteLink`) grows it, and only a matched pop shrinks it.
fn applyLocation(h: phantom.RouterHandle, path: []const u8) void {
    if (h.isBelowTop(path)) {
        _ = h.pop();
    } else {
        h.replace(path);
    }
}

fn scheduleStateful(owner: *phantom.BuildOwner, el: *phantom.Element) void {
    if (el.state_vtable != null) owner.scheduleBuildFor(el);
    if (el.child) |c| scheduleStateful(owner, c);
    for (el.children.items) |c| scheduleStateful(owner, c);
}

fn openUrlThunk(ctx: *anyopaque, url: []const u8, mode: phantom.OpenMode) bool {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    // `init` installs this thunk only when `ops.open_url` is set, so the
    // hook is never null here. Its answer is passed through rather than
    // replaced with `true`: a browser that refused the call said so.
    return app.ops.open_url.?(app.ops.ctx, url, mode);
}

fn readSettingThunk(ctx: *anyopaque, key: []const u8, buf: []u8) phantom.SettingsError!?[]const u8 {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    return app.ops.read_setting.?(app.ops.ctx, key, buf);
}

fn writeSettingThunk(ctx: *anyopaque, key: []const u8, value: []const u8) phantom.SettingsError!void {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    return app.ops.write_setting.?(app.ops.ctx, key, value);
}

fn removeSettingThunk(ctx: *anyopaque, key: []const u8) phantom.SettingsError!void {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    return app.ops.remove_setting.?(app.ops.ctx, key);
}

fn pickFileThunk(ctx: *anyopaque, options: phantom.FilePickerOptions, sink: phantom.FilePickerSink) bool {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    if (app.file_picker_sink != null) return false;
    app.file_picker_sink = sink;
    if (!app.ops.pick_file.?(app.ops.ctx, @intFromPtr(app), options.accept)) {
        app.file_picker_sink = null;
        return false;
    }
    return true;
}

fn notificationPermissionThunk(ctx: *anyopaque) phantom.NotificationPermission {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    return app.ops.notification_permission.?(app.ops.ctx);
}

fn requestNotificationPermissionThunk(ctx: *anyopaque, sink: phantom.NotificationPermissionSink) bool {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    if (app.notification_permission_sink != null) return false;
    app.notification_permission_sink = sink;
    if (!app.ops.request_notification_permission.?(app.ops.ctx, @intFromPtr(app))) {
        app.notification_permission_sink = null;
        return false;
    }
    return true;
}

fn showNotificationThunk(ctx: *anyopaque, notification: phantom.Notification) bool {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    return app.ops.show_notification.?(app.ops.ctx, notification);
}

fn readClipboardThunk(ctx: *anyopaque, sink: phantom.ClipboardReadSink) bool {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    if (app.clipboard_sink != null) return false;
    app.clipboard_sink = sink;
    if (!app.ops.read_clipboard.?(app.ops.ctx, @intFromPtr(app))) {
        app.clipboard_sink = null;
        return false;
    }
    return true;
}

fn writeClipboardThunk(ctx: *anyopaque, text: []const u8) bool {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    return app.ops.write_clipboard.?(app.ops.ctx, text);
}

fn lifecycleStateThunk(ctx: *anyopaque) phantom.LifecycleState {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    return app.lifecycle_state;
}

fn setLifecycleSinkThunk(ctx: *anyopaque, sink: ?phantom.LifecycleSink) void {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    app.lifecycle_sink = sink;
    if (sink) |value| value.on_state(value.ctx, app.lifecycle_state);
}

fn readLocationThunk(ctx: *anyopaque, buf: []u8) ?[]const u8 {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    // `init` installs this thunk only when `ops.read_location` is set, so the
    // hook is never null here.
    const path = app.ops.read_location.?(app.ops.ctx, buf) orelse {
        // The real address does not fit `buf`. Taking the first max_path
        // bytes would land the tree on a different, shorter route than the
        // one the user is actually on, so the read is refused instead.
        app.sink.report(.location_too_long, "the browser address is longer than the buffer that reads it");
        return null;
    };
    if (app.owner.platform.strategy != .path) return path;
    return routePath(path, app.ops.base);
}

/// A static host sends "/about" on to "/about/", the folder of its page. The
/// route is "/about", so one trailing '/' goes, unless the path is the base.
/// The base with no trailing '/' reads as the base.
fn routePath(path: []const u8, base: []const u8) []const u8 {
    if (path.len + 1 == base.len and std.mem.startsWith(u8, base, path)) return base;
    if (path.len <= 1 or path[path.len - 1] != '/') return path;
    if (std.mem.eql(u8, path, base)) return path;
    return path[0 .. path.len - 1];
}

fn readQueryThunk(ctx: *anyopaque, buf: []u8) ?[]const u8 {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    // `init` installs this thunk only when `ops.read_query` is set, so the
    // hook is never null here.
    return app.ops.read_query.?(app.ops.ctx, buf) orelse {
        // The same refusal `readLocationThunk` makes, for the same reason: the
        // first bytes of a query are a different query. A truncated `?state=`
        // would be handed to whatever reads it as if it were the whole value,
        // and a state token that is nearly right is worse than none.
        app.sink.report(.location_too_long, "the browser query string is longer than the buffer that reads it");
        return null;
    };
}

fn readHostThunk(ctx: *anyopaque, buf: []u8) ?[]const u8 {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    // `init` installs this thunk only when `ops.read_host` is set, so the hook
    // is never null here.
    return app.ops.read_host.?(app.ops.ctx, buf) orelse {
        // Refused for the same reason a long path and a long query are: the
        // first bytes of a host name are a DIFFERENT machine, and this one is
        // about to be put in a URL an application will send credentials to.
        app.sink.report(.location_too_long, "the page host is longer than the buffer that reads it");
        return null;
    };
}

fn openEventSourceThunk(ctx: *anyopaque, url: []const u8, types: []const []const u8, sink: phantom.ServerEventSink) ?phantom.EventSource {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    const index = for (app.event_sources, 0..) |slot, i| {
        if (slot.sink == null) break i;
    } else return null;
    const slot = &app.event_sources[index];

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(app.gpa);
    for (types, 0..) |t, i| {
        if (i > 0) joined.append(app.gpa, '\n') catch return null;
        joined.appendSlice(app.gpa, t) catch return null;
    }

    slot.generation +%= 1;
    const id = slot.id(index);
    // `init` installs this thunk only when both event source hooks are set.
    if (!app.ops.open_event_source.?(app.ops.ctx, id, url, joined.items)) return null;
    slot.sink = sink;
    return .{ .id = id };
}

fn closeEventSourceThunk(ctx: *anyopaque, source: phantom.EventSource) void {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    const index = source.id & 0xff;
    if (index >= max_event_sources) return;
    const slot = &app.event_sources[index];
    if (slot.sink == null or slot.id(index) != source.id) return;
    slot.sink = null;
    app.ops.close_event_source.?(app.ops.ctx, source.id);
}

fn writeLocationThunk(ctx: *anyopaque, path: []const u8, mode: phantom.WriteMode) void {
    const app: *WebApp = @ptrCast(@alignCast(ctx));
    // `init` installs this thunk only when `ops.write_location` is set, so
    // the hook is never null here.
    // Skip the browser call when the address bar already shows this path. A
    // browser-driven back or forward already moved it before this runs
    // (through `locationChanged`), and writing again would add a duplicate
    // history entry, turning one back-button press into two.
    if (app.ops.read_location) |read| {
        var buf: [phantom.router.max_path]u8 = undefined;
        if (read(app.ops.ctx, &buf)) |cur| {
            if (std.mem.eql(u8, cur, path)) return;
        }
    }
    app.ops.write_location.?(app.ops.ctx, path, mode);
}

fn webNow(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    // The browser publishes two clocks and they are not interchangeable, so the
    // tag decides which one answers. Exhaustive with no `else`: a new tag must
    // fail to compile rather than land on whichever arm is listed first.
    return switch (clock) {
        // Date.now, the settable one, in Unix epoch nanoseconds.
        .real => .{ .nanoseconds = app.wall_ns },
        // performance.now, monotonic from the page time origin. It usually keeps
        // counting while the machine is suspended, which is exactly `boot`;
        // `awake` accepts that, because its own contract says an implementation
        // may include suspended time when it cannot exclude it.
        .awake, .boot => .{ .nanoseconds = app.mono_ns },
        // No browser exposes per-process or per-thread CPU time: the high
        // resolution timers that would measure it were cut back for Spectre. The
        // zero timestamp is the same answer `std.Io.noNow` gives, and it agrees
        // with `clockResolution`, which still reports these unavailable. Handing
        // back wall time instead would pass elapsed time off as CPU time.
        .cpu_process, .cpu_thread => std.Io.Timestamp.zero,
    };
}

/// Fill `buffer` from the host's secure random source. False when the host has
/// no such source, which is a host that left `DomOps.fill_random` null.
fn fillRandom(app: *WebApp, buffer: []u8) bool {
    const f = app.ops.fill_random orelse return false;
    return f(app.ops.ctx, buffer);
}

/// `std.Io`'s ordinary randomness. Returns void, so it has no way at all to say
/// it failed, which is why the answer to a missing source is to stop.
///
/// `std.Io.failing.noRandom` zeroes the buffer and returns as if it had worked.
/// Code that draws a token, a nonce or a shuffle from it gets a constant and no
/// error, and on the web that reads as working code right up until somebody
/// looks at the bytes. A build that reaches this without a source is a wiring
/// mistake in the host, which is a programmer error and not a runtime fault, so
/// it fails loudly rather than quietly.
fn webRandom(userdata: ?*anyopaque, buffer: []u8) void {
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    if (!fillRandom(app, buffer)) {
        @panic("phantom web: randomness was asked for and this host wired no random source");
    }
}

/// The secure one, which CAN report a failure, so it does instead of stopping.
/// `crypto.getRandomValues` throws on a buffer past 65536 bytes and in a context
/// with no entropy, and both arrive here as false.
fn webRandomSecure(userdata: ?*anyopaque, buffer: []u8) std.Io.RandomSecureError!void {
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    if (!fillRandom(app, buffer)) return error.EntropyUnavailable;
}

// ---------------------------------------------------------------------------
// Sockets over `fetch`. See `web_net.zig` for what a connection actually is.
// ---------------------------------------------------------------------------

const net = std.Io.net;

/// Whether a socket handle carries anything on this target.
///
/// `net.Socket.Handle` is `std.posix.fd_t`, and wasm32-freestanding has no OS to
/// hand out descriptors, so there it is `void`: a socket on the real web target
/// carries NO identity, and a read cannot be told which connection it is for.
///
/// So the connection has to be implicit there, and it is safe to make it so
/// because nothing here runs concurrently. A request is written and then read in
/// one unbroken run on the single thread a page has, and the read is what sends
/// it, so exactly one connection is ever being used at a time even when the
/// client pool holds several open. Natively the handle is a real number, the slot
/// travels in it, and the tests exercise that path properly.
const handled = @typeInfo(net.Socket.Handle) != .void;

fn handleFor(slot: usize) net.Socket.Handle {
    if (comptime handled) return @intCast(slot);
    return {};
}

fn slotFor(app: *WebApp, h: net.Socket.Handle) usize {
    if (comptime handled) return @intCast(h);
    return app.net.current;
}

/// A lookup that resolves nothing, because a browser does its own DNS and will
/// not share it. The name is parked and the address handed back stands for it,
/// which is all `netConnectIp` needs to build the request.
///
/// The address is a loopback one on purpose: nothing here ever reaches a socket,
/// and if any of it ever escaped into code that does dial, dialling `127.0.0.x`
/// fails at once and locally rather than reaching a stranger.
fn webNetLookup(
    userdata: ?*anyopaque,
    host_name: net.HostName,
    resolved: *std.Io.Queue(net.HostName.LookupResult),
    options: net.HostName.LookupOptions,
) net.HostName.LookupError!void {
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    const io = webIo(app);
    // The contract of `lookup` is that this closes the queue before returning,
    // on the error path as well, or the caller waits on it forever.
    defer resolved.close(io);

    const tag = app.net.remember(host_name.bytes, options.port) orelse return error.UnknownHostName;
    const addr: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, tag }, .port = options.port } };
    resolved.putOneUncancelable(io, .{ .address = addr }) catch return error.NoAddressReturned;
    resolved.putOneUncancelable(io, .{ .canonical_name = host_name }) catch return error.NoAddressReturned;
}

fn webNetConnectIp(
    userdata: ?*anyopaque,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    _ = options;
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    // An address that came from `webNetLookup` carries the name in its last
    // byte. One that did not is dialled by its literal text, which is what a
    // caller that skipped the lookup and typed an address meant.
    var literal: [64]u8 = undefined;
    const host: []const u8, const port: u16 = switch (address.*) {
        .ip4 => |v4| if (v4.bytes[0] == 127 and app.net.recall(v4.bytes[3]) != null) blk: {
            const n = app.net.recall(v4.bytes[3]).?;
            break :blk .{ n.host, n.port };
        } else .{
            std.fmt.bufPrint(&literal, "{d}.{d}.{d}.{d}", .{ v4.bytes[0], v4.bytes[1], v4.bytes[2], v4.bytes[3] }) catch
                return error.ConnectionRefused,
            v4.port,
        },
        // No browser request is addressed by a raw IPv6 literal in practice, and
        // refusing is better than inventing a host name that resolves elsewhere.
        .ip6 => return error.NetworkUnreachable,
    };

    const slot = app.net.open(host, port) orelse return error.SystemResources;
    return .{ .handle = handleFor(slot), .address = address.* };
}

fn webNetRead(
    userdata: ?*anyopaque,
    src: net.Socket.Handle,
    data: []const []u8,
) std.Io.Operation.NetRead.Error!usize {
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    // Fill the first buffer with room in it and return. A short read is always
    // allowed, and one `fetch` is one answer, so there is nothing to gain by
    // spreading it further.
    for (data) |buf| {
        if (buf.len == 0) continue;
        // `web_net.ReadError` is already a subset of what a stream reader may
        // report, so this is a widening and not a translation.
        return app.net.read(slotFor(app, src), buf);
    }
    return 0;
}

fn webNetWrite(
    userdata: ?*anyopaque,
    dest: net.Socket.Handle,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
) std.Io.Operation.NetWrite.Error!usize {
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    var written: usize = 0;
    written += webWriteAll(app, dest, header) catch |err| return err;
    if (data.len == 0) return written;
    // Everything but the last slice goes once; the last one repeats `splat`
    // times. That is the vectored-write contract and getting it wrong would send
    // a request body that is short or repeated.
    for (data[0 .. data.len - 1]) |d| {
        written += webWriteAll(app, dest, d) catch |err| return err;
    }
    const last = data[data.len - 1];
    var i: usize = 0;
    while (i < splat) : (i += 1) {
        written += webWriteAll(app, dest, last) catch |err| return err;
    }
    return written;
}

fn webWriteAll(app: *WebApp, dest: net.Socket.Handle, bytes: []const u8) std.Io.Operation.NetWrite.Error!usize {
    return app.net.write(slotFor(app, dest), bytes) catch |err| switch (err) {
        error.SocketUnconnected => error.SocketUnconnected,
        error.OutOfMemory => error.SystemResources,
    };
}

fn webNetClose(userdata: ?*anyopaque, sockets: []const net.Socket) void {
    const app: *WebApp = @ptrCast(@alignCast(userdata.?));
    for (sockets) |s| app.net.close(slotFor(app, s.handle));
}

// Reads and writes reach an Io as operations. Only the two socket ones are real
// here. Every other operation goes to `failing`.
const web_http_vtable: phantom.http.Client.VTable = .{ .fetch = webHttpFetch };

// `phantom.http` on the page: one request straight to the fetch hook, with no
// socket in between. See lib/phantom/http.zig for why the web does not use
// `std.http.Client` yet.
fn webHttpFetch(ptr: *anyopaque, options: phantom.http.FetchOptions) phantom.http.FetchError!phantom.http.FetchResult {
    const app: *WebApp = @ptrCast(@alignCast(ptr));
    const gpa = app.gpa;

    const uri = std.Uri.parse(options.url) catch return error.InvalidUrl;
    const hook = app.net.hook orelse return error.NetworkDown;
    const host_component = uri.host orelse return error.InvalidUrl;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return error.InvalidUrl;
    const default_port: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;

    var target: std.Io.Writer.Allocating = .init(gpa);
    defer target.deinit();
    uri.writeToStream(&target.writer, .{ .path = true, .query = true }) catch return error.OutOfMemory;
    if (target.written().len == 0) target.writer.writeByte('/') catch return error.OutOfMemory;

    var headers: std.Io.Writer.Allocating = .init(gpa);
    defer headers.deinit();
    if (options.content_type) |ct| headers.writer.print("content-type: {s}\r\n", .{ct}) catch return error.OutOfMemory;
    for (options.extra_headers) |h| headers.writer.print("{s}: {s}\r\n", .{ h.name, h.value }) catch return error.OutOfMemory;

    const method = options.method orelse if (options.payload != null) std.http.Method.POST else .GET;
    const raw = hook.send(hook.ctx, gpa, .{
        .method = @tagName(method),
        .host = host,
        .port = uri.port orelse default_port,
        .target = target.written(),
        .headers = headers.written(),
        .body = options.payload orelse "",
    }) orelse return error.NetworkDown;
    defer gpa.free(raw);

    // The hook answers with `web_net.buildResponse`: a status line, headers
    // that frame the body by content-length, a blank line, then the body.
    if (!std.mem.startsWith(u8, raw, "HTTP/1.1 ") or raw.len < 12) return error.InvalidResponse;
    const code = std.fmt.parseInt(u10, raw[9..12], 10) catch return error.InvalidResponse;
    const head_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.InvalidResponse;
    if (options.response_writer) |w| w.writeAll(raw[head_end + 4 ..]) catch return error.WriteFailed;
    return .{ .status = @fromBackingInt(@intCast(code)) };
}

fn webOperate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    return switch (operation) {
        .net_read => |o| .{ .net_read = if (webNetRead(userdata, o.socket_handle, o.data)) |n| .{ .data_len = n } else |err| err },
        .net_write => |o| .{ .net_write = webNetWrite(userdata, o.socket_handle, o.header, o.data, o.splat) },
        else => std.Io.failing.vtable.operate(userdata, operation),
    };
}

/// Nothing to shut down: one connection is one `fetch`, and neither half of it
/// can be closed separately. Reporting success is honest, because the caller's
/// intent (stop using this direction) is already true.
fn webNetShutdown(userdata: ?*anyopaque, handle: net.Socket.Handle, how: net.ShutdownHow) net.ShutdownError!void {
    _ = userdata;
    _ = handle;
    _ = how;
}

const web_vtable: std.Io.VTable = blk: {
    // 109 entries, of which three are implementable in a browser. The other 106
    // are taken from `std.Io.failing` verbatim, so this file adds no behaviour it
    // did not implement.
    //
    // `failing` is NOT uniformly failing, and that is the trap this block exists
    // to step around: 15 of its entries are `no*` stubs that SUCCEED with a fixed
    // answer (`noDirRead` reports an empty directory, `noAsync` runs the closure
    // inline). `noRandom` was the dangerous one. It zeroes the buffer and returns
    // as if it had worked, so a web application drawing a nonce or a token got a
    // run of zeros and no error at all: working code, wrong answer, and nothing
    // to notice it by. `random` and `randomSecure` are now real, and every other
    // entry is inherited on purpose.
    //
    // What stays failing is what a browser genuinely cannot do: files, dirs,
    // processes, sockets and futexes. A sandbox has none of them, and pretending
    // otherwise would repeat exactly the mistake above.
    var vt = std.Io.failing.vtable.*;
    vt.now = webNow;
    vt.random = webRandom;
    vt.randomSecure = webRandomSecure;
    vt.netLookup = webNetLookup;
    vt.netConnectIp = webNetConnectIp;
    vt.operate = webOperate;
    vt.netClose = webNetClose;
    vt.netShutdown = webNetShutdown;
    break :blk vt;
};

/// A std.Io backed by the browser: its two clocks and its secure random source.
/// Every other operation is whatever `std.Io.failing` does with it.
pub fn webIo(app: *WebApp) std.Io {
    return .{ .userdata = app, .vtable = &web_vtable };
}

/// The CSS px in one phantom px. The DOM backend writes lengths in rem, so the
/// browser draws one phantom px as the root font size over 16 CSS px. Each
/// length that crosses between the page and phantom goes through this.
pub const CssScale = struct {
    css_per_px: f32 = 1,

    /// `root_font` is the computed font size of the root element in CSS px.
    /// It comes from the page, so a value that is not a usable size gives the
    /// browser default.
    pub fn fromRootFont(root_font: f64) CssScale {
        const default: f64 = phantom.backend.dom.px_per_rem;
        const ok = std.math.isFinite(root_font) and root_font >= 1 and root_font <= 1000;
        const px = if (ok) root_font else default;
        return .{ .css_per_px = @floatCast(px / default) };
    }

    pub fn fromCss(self: CssScale, v: f64) f32 {
        return @floatCast(v / self.css_per_px);
    }

    pub fn toCss(self: CssScale, v: f32) f32 {
        return v * self.css_per_px;
    }
};

/// Build the widget tree, draw the first frame and keep owner/arena/view alive
/// for the page lifetime. Returns a heap-allocated *WebApp. The caller (JS via
/// wasm) must store the returned pointer and pass it to the dispatch entries.
/// The page never calls `deinit`, because its process ends with it.
///
/// logical_viewport: window inner size in phantom px (see `CssScale`).
/// device_pixel_ratio: device pixels for one phantom px, stored in
/// MediaQueryData for widgets to read. Layout does not use it, because the
/// browser maps CSS px to device pixels itself.
pub fn init(
    gpa: std.mem.Allocator,
    ops: phantom.backend.dom_calls.DomOps,
    root: phantom.Root,
    logical_viewport: phantom.LogicalSize,
    device_pixel_ratio: f32,
    strategy: phantom.UrlStrategy,
) !*WebApp {
    // A page a server rendered is adopted. Its first frame is at the size and
    // dpr the server rendered, so it has the server's shape, and the render
    // with the real metrics below patches what differs.
    const served = servedMetrics(ops);
    const first: Served = switch (served) {
        .metrics => |m| m,
        .none, .unusable => .{ .size = logical_viewport, .dpr = device_pixel_ratio },
    };
    const app = try mount(gpa, ops, root, first.size, first.dpr, strategy);
    errdefer app.deinit();
    if (served == .unusable) app.sink.report(.hydrate_mismatch, "the server page names a size or dpr that is not usable, so it is built again");
    // A server serves the font files of each page it renders.
    app.fonts_served = served != .none;

    // Reset the default body margin and paint the branded background to the
    // window edges, once. Applied to the body element rather than through a
    // stylesheet, and that choice is load bearing twice over.
    //
    // A browser gives `body` an 8px margin of its own, and the container this
    // backend draws into is sized to the whole viewport, so any margin at all
    // pushes the whole page down and right: two strips of unthemed white at the
    // top and left, and the same amount lost off the bottom and right, unseen.
    //
    // It goes through the element's own style because that is the path this
    // backend already proves on every frame, for every node it positions. A rule
    // in a sheet has one more thing that has to be true, a sheet to put it in,
    // and this is the one declaration whose failure is not cosmetic: it takes
    // the whole page off its origin. The rules that do need a sheet are the ones
    // that cannot be written any other way, hover and `@font-face`.
    //
    // Setting it on `body` also reaches `html`, because a browser propagates the
    // body's background to the canvas when the root has none of its own.
    {
        const bg = background;
        const decl = try gpa.print("margin:0;background:rgb({d},{d},{d})", .{ phantom.backend.dom.ch(bg.r), phantom.backend.dom.ch(bg.g), phantom.backend.dom.ch(bg.b) });
        defer gpa.free(decl);
        ops.setStyle(ops.body, decl);
    }

    if (served == .metrics) {
        app.hydrate();
        app.owner.setActiveViewMetrics(.{ .size = logical_viewport, .dpr = device_pixel_ratio, .text_scale = 1.0 });
    }
    app.render();
    return app;
}

const Served = struct { size: phantom.LogicalSize, dpr: f32 };

const ServedMetrics = union(enum) {
    /// No server rendered the page.
    none,
    unusable,
    metrics: Served,
};

/// The largest side a server page can name, in phantom px.
const max_served_side = 1 << 15;
/// The largest dpr a server page can name.
const max_served_dpr = 64;

/// The size and dpr a server rendered the page at, from
/// `data-phantom-size="WxH"` and `data-phantom-dpr` on the body. A page with
/// no dpr was rendered at 1.
fn servedMetrics(ops: phantom.backend.dom_calls.DomOps) ServedMetrics {
    var buf: [32]u8 = undefined;
    const raw = ops.readAttribute(ops.body, "data-phantom-size", &buf) orelse return .none;
    const x = std.mem.indexOfScalar(u8, raw, 'x') orelse return .unusable;
    const w = std.fmt.parseFloat(f32, raw[0..x]) catch return .unusable;
    const h = std.fmt.parseFloat(f32, raw[x + 1 ..]) catch return .unusable;
    if (!usableSide(w) or !usableSide(h)) return .unusable;
    var dpr_buf: [16]u8 = undefined;
    const dpr_raw = ops.readAttribute(ops.body, "data-phantom-dpr", &dpr_buf) orelse "1";
    const dpr = std.fmt.parseFloat(f32, dpr_raw) catch return .unusable;
    if (!std.math.isFinite(dpr) or dpr <= 0 or dpr > max_served_dpr) return .unusable;
    return .{ .metrics = .{ .size = .{ .width = w, .height = h }, .dpr = dpr } };
}

fn usableSide(v: f32) bool {
    return std.math.isFinite(v) and v >= 1 and v <= max_served_side;
}

/// Build the widget tree with the platform hooks `ops` has, and draw nothing.
/// `init` and the server both start an application through this. Free the
/// result with `WebApp.deinit`.
pub fn mount(
    gpa: std.mem.Allocator,
    ops: phantom.backend.dom_calls.DomOps,
    root: phantom.Root,
    logical_viewport: phantom.LogicalSize,
    device_pixel_ratio: f32,
    strategy: phantom.UrlStrategy,
) !*WebApp {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const sink = try gpa.create(phantom.FaultSink);
    errdefer gpa.destroy(sink);
    sink.* = .{};
    const owner = try gpa.create(phantom.BuildOwner);
    errdefer gpa.destroy(owner);
    owner.* = .{ .gpa = gpa, .sink = sink };
    errdefer owner.deinit();
    // A server renders this tree too, and it must not play sound.
    if (builtin.cpu.arch.isWasm()) owner.audio.options = .{ .app_name = "phantom" };
    const view_id = try phantom.View.open(owner, .{
        .title = "web",
        .size = logical_viewport,
        .dpr = device_pixel_ratio,
        .text_scale = 1.0,
    });
    _ = view_id;
    const view = owner.activeView().?;

    // The WebApp is allocated before the tree is mounted, because the Io borrows
    // its pointer and `owner.io` must already be the browser clock when `mount`
    // runs. `mount` runs every `initState` in the tree, and a State that copies
    // `owner.io` there would keep `std.Io.failing` for the life of the page: its
    // clock would read the zero timestamp on every frame. `root` is the one field
    // mount produces, so it is the one field filled in afterwards.
    const app = try gpa.create(WebApp);
    errdefer gpa.destroy(app);
    app.* = .{
        .gpa = gpa,
        .arena = arena,
        .sink = sink,
        .owner = owner,
        .root = undefined,
        .view = view,
        .ops = ops,
        // Wired before the tree mounts, because an `initState` or a first build
        // that asks for its data would otherwise find no network.
        .net = .{ .gpa = gpa, .hook = if (ops.http_send) |send| .{ .ctx = ops.ctx, .send = send } else null },
    };
    errdefer app.net.deinit();
    errdefer app.focus.deinit(gpa);
    // Wire the instance Dispatcher (heap-stable) so Element.deinit forgets the
    // handlers of any unmounted hovered/pressed render object.
    owner.dispatcher = &app.dispatcher;
    // Wired before the tree mounts, for the same reason the terminal and window
    // backends wire theirs first: a mount that fails part way tears the partial
    // tree down, and that walk calls back into the manager to forget each focus
    // handler it finds.
    owner.focus = &app.focus;
    owner.io = webIo(app);
    // Wired before the tree mounts, so a Router's first `sync` (from its
    // initial location) already reaches the address bar, and its first
    // `readLocation` (the deep-link read in `initState`) already reads it.
    //
    // Each hook is installed only when the matching `DomOps` member exists.
    // A host that leaves one null gets a null here too, not a thunk that
    // silently does nothing: `Platform.openUrl` must return false so
    // `Link.tap` reports `link_unsupported`, and `Platform.readLocation` must
    // return null so a missing hook cannot be mistaken for an empty address.
    const has_event_source = ops.open_event_source != null and ops.close_event_source != null;
    owner.platform = .{
        .ctx = app,
        .open_url = if (ops.open_url != null) openUrlThunk else null,
        .read_location = if (ops.read_location != null) readLocationThunk else null,
        .read_query = if (ops.read_query != null) readQueryThunk else null,
        .read_host = if (ops.read_host != null) readHostThunk else null,
        .write_location = if (ops.write_location != null) writeLocationThunk else null,
        .http = .{ .ptr = app, .vtable = &web_http_vtable },
        .open_event_source = if (has_event_source) openEventSourceThunk else null,
        .close_event_source = if (has_event_source) closeEventSourceThunk else null,
        .read_setting = if (ops.read_setting != null) readSettingThunk else null,
        .write_setting = if (ops.write_setting != null) writeSettingThunk else null,
        .remove_setting = if (ops.remove_setting != null) removeSettingThunk else null,
        .pick_file = if (ops.pick_file != null) pickFileThunk else null,
        .notification_permission = if (ops.notification_permission != null) notificationPermissionThunk else null,
        .request_notification_permission = if (ops.request_notification_permission != null) requestNotificationPermissionThunk else null,
        .show_notification = if (ops.show_notification != null) showNotificationThunk else null,
        .read_clipboard = if (ops.read_clipboard != null) readClipboardThunk else null,
        .write_clipboard = if (ops.write_clipboard != null) writeClipboardThunk else null,
        .clipboard_paste_event = true,
        .lifecycle_state = lifecycleStateThunk,
        .set_lifecycle_sink = setLifecycleSinkThunk,
        .strategy = strategy,
        .native_scrollbars = true,
    };

    var bctx = phantom.BuildContext{ .arena = arena.allocator(), .owner = owner };
    const root_widget = root.call(&bctx);
    var mq = phantom.MediaQuery{ .data = &view.metrics, .child = root_widget };
    const root_element = if (sink.ok()) try mq.widget().mount(&bctx, null) else eb: {
        const errbox = phantom.ErrorBox{};
        break :eb try errbox.widget().mount(&bctx, null);
    };
    app.root = root_element;
    return app;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A WebApp with nothing but its clocks set. Every other field is unreachable
/// from `webIo`, which is the whole surface these tests exercise.
fn clockOnlyApp(wall_ns: i96, mono_ns: i96) WebApp {
    return .{
        .gpa = undefined,
        .arena = undefined,
        .sink = undefined,
        .owner = undefined,
        .root = undefined,
        .view = undefined,
        .ops = undefined,
        // Not undefined: `webIo` hands out the net entries too, and a test that
        // reaches one would walk a table of garbage rather than find it empty.
        .net = .{ .gpa = std.testing.allocator },
        .wall_ns = wall_ns,
        .mono_ns = mono_ns,
    };
}

test "a root font of 20 css px makes one phantom px 1.25 css px, both ways" {
    const s = CssScale.fromRootFont(20);
    try std.testing.expectEqual(@as(f32, 1.25), s.css_per_px);
    try std.testing.expectEqual(@as(f32, 1024), s.fromCss(1280));
    try std.testing.expectEqual(@as(f32, 100), s.toCss(80));
    try std.testing.expectEqual(@as(f32, 37.5), s.fromCss(s.toCss(37.5)));
}

test "a root font size that is not usable gives the default scale" {
    for ([_]f64{ 0, -16, 0.5, 5000, std.math.nan(f64), std.math.inf(f64) }) |bad| {
        try std.testing.expectEqual(@as(f32, 1), CssScale.fromRootFont(bad).css_per_px);
    }
    try std.testing.expectEqual(@as(f32, 1), CssScale.fromRootFont(16).css_per_px);
}

test "the web std.Io reports the wall clock the browser last pushed" {
    var app = clockOnlyApp(1_500_000_000, 7);
    const ts = std.Io.Clock.now(.real, webIo(&app));
    try std.testing.expectEqual(@as(i96, 1_500_000_000), ts.nanoseconds);
}

test "the web std.Io answers the monotonic clocks with performance.now, not Date.now" {
    // The two differ by decades in the browser, so reading the wrong one is not
    // a rounding difference. Arming a deadline against the wall clock is what
    // stops the page repainting when NTP steps the clock backwards.
    var app = clockOnlyApp(1_767_225_840_000_000_000, 4_200_000_000);
    const io = webIo(&app);
    try std.testing.expectEqual(@as(i96, 4_200_000_000), std.Io.Clock.now(.awake, io).nanoseconds);
    try std.testing.expectEqual(@as(i96, 4_200_000_000), std.Io.Clock.now(.boot, io).nanoseconds);
}

test "the web std.Io reports no cpu time rather than passing off elapsed time as cpu time" {
    // A browser exposes no CPU accounting at all. Zero is what an unimplemented
    // clock answers, and `clockResolution` still reports these unavailable.
    var app = clockOnlyApp(1_767_225_840_000_000_000, 4_200_000_000);
    const io = webIo(&app);
    try std.testing.expectEqual(@as(i96, 0), std.Io.Clock.now(.cpu_process, io).nanoseconds);
    try std.testing.expectEqual(@as(i96, 0), std.Io.Clock.now(.cpu_thread, io).nanoseconds);
}

test "the web std.Io is identical to std.Io.failing in every entry except the three a browser can answer" {
    // "Identical to failing", not "fails": 15 of failing's entries are `no*`
    // stubs that succeed with a fixed answer. What must hold is that this file
    // implements exactly the operations it claims and inherits the rest
    // unchanged, so the assertion walks the whole vtable rather than sampling.
    //
    // The list is deliberately short and deliberately explicit. Every name added
    // to it is a promise that a browser can really do that thing, and the whole
    // reason `random` had to be taken off `failing` is that `noRandom` made that
    // promise without keeping it.
    // 109 fields times the names below is past the default limit, and the loop
    // is the whole point of the test: it must walk every field.
    @setEvalBranchQuota(8000);
    const implemented = [_][]const u8{
        "now",       "random",       "randomSecure",
        "netLookup", "netConnectIp", "operate",
        "netClose",  "netShutdown",
    };
    var app = clockOnlyApp(0, 0);
    const io = webIo(&app);

    var checked: usize = 0;
    inline for (@typeInfo(std.Io.VTable).@"struct".field_names) |name| {
        comptime var ours = false;
        inline for (implemented) |implemented_name| {
            if (comptime std.mem.eql(u8, name, implemented_name)) ours = true;
        }
        if (ours) {
            try std.testing.expect(@field(io.vtable, name) != @field(std.Io.failing.vtable, name));
        } else {
            try std.testing.expect(@field(io.vtable, name) == @field(std.Io.failing.vtable, name));
            checked += 1;
        }
    }
    // A vtable that shrank to nothing would satisfy the loop above vacuously.
    try std.testing.expectEqual(@typeInfo(std.Io.VTable).@"struct".field_names.len - implemented.len, checked);
}

test "the web std.Io fills randomness from the host instead of handing back zeros" {
    // The bug this replaces: `std.Io.failing`'s `noRandom` zeroes the buffer and
    // reports success, so a token drawn on the web was a run of zeros and no
    // caller could tell.
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var buf: [32]u8 = @splat(0);
    app.owner.io.vtable.random(app.owner.io.userdata, &buf);
    var all_zero = true;
    for (buf) |b| {
        if (b != 0) all_zero = false;
    }
    try std.testing.expect(!all_zero);

    var secure: [16]u8 = @splat(0);
    try app.owner.io.vtable.randomSecure(app.owner.io.userdata, &secure);
    try std.testing.expect(secure[0] != 0 or secure[1] != 0);
}

test "a host with no random source reports entropy unavailable rather than succeeding with zeros" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.fill_random = null;
    const app = try init(gpa, ops, phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // The secure entry can say so. The plain one returns void and cannot, which
    // is why it panics instead; that path is not reachable from a test without
    // taking the process with it.
    var buf: [16]u8 = @splat(0);
    try std.testing.expectError(error.EntropyUnavailable, app.owner.io.vtable.randomSecure(app.owner.io.userdata, &buf));
}

// ---------------------------------------------------------------------------
// write_location guard and read_location refusal (no browser: DomOps comes
// from dom_calls.Recorder)
// ---------------------------------------------------------------------------

fn countOccurrences(log: []const []u8, needle: []const u8) usize {
    var n: usize = 0;
    for (log) |l| {
        if (std.mem.indexOf(u8, l, needle) != null) n += 1;
    }
    return n;
}

test "writing the same location twice reaches the browser once, and a different one reaches it again" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = gpa, .sink = &sink };
    defer owner.deinit();
    var app = clockOnlyApp(0, 0);
    app.ops = rec.ops();
    app.sink = &sink;
    app.owner = &owner;
    owner.platform = .{ .ctx = &app, .read_location = readLocationThunk, .write_location = writeLocationThunk };

    owner.platform.writeLocation("/gallery", .push);
    owner.platform.writeLocation("/gallery", .push);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, "writeLocation("));

    owner.platform.writeLocation("/about", .push);
    try std.testing.expectEqual(@as(usize, 2), countOccurrences(rec.log.items, "writeLocation("));
}

fn locFaultHome(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Text{ .text = "home" }).widget();
}

const loc_fault_routes = [_]phantom.Route{
    .{ .path = "/", .build = locFaultHome },
};

test "an over long browser address is refused: it reports the fault and the router's location does not change" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    // Longer than the router's own buffer, parked as if the page had been
    // opened on an address nobody typed by hand.
    const long = "/" ++ &@as([phantom.router.max_path]u8, @splat('a'));
    rec.setLocation(long);

    const r = phantom.Router{ .routes = &loc_fault_routes, .initial = "/", .not_found = locFaultHome };
    var h = try phantom.testing.mount(gpa, r.widget());
    defer h.deinit();
    const state = try h.stateOf(phantom.testing.find.byType(phantom.Router), phantom.Router.State);
    try std.testing.expectEqualStrings("/", state.location());

    var app = clockOnlyApp(0, 0);
    app.ops = rec.ops();
    app.sink = h.sink;
    app.owner = h.owner;
    h.owner.platform = .{ .ctx = &app, .read_location = readLocationThunk, .write_location = writeLocationThunk };

    app.locationChanged();

    try std.testing.expectEqualStrings("/", state.location());
    try h.expectFault(.location_too_long);
}

test "a browser tick advances the wall clock and the monotonic clock separately" {
    // The two arguments are easy to swap at the call site, and a swap is silent:
    // both are f64 milliseconds. Pinning them apart is what catches it.
    var app = clockOnlyApp(0, 0);
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    app.owner = &owner;

    app.tick(1_767_225_840_000.0, 4200.0);

    try std.testing.expectEqual(@as(i96, 1_767_225_840_000_000_000), app.wall_ns);
    try std.testing.expectEqual(@as(i96, 4_200_000_000), app.mono_ns);
}

// ---------------------------------------------------------------------------
// Bug 2: browser back/forward must never grow the router's stack past
// max_stack, however many times it happens.
// ---------------------------------------------------------------------------

fn ratchetHome(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Text{ .text = "home" }).widget();
}
fn ratchetA(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Text{ .text = "a" }).widget();
}
const ratchet_routes = [_]phantom.Route{
    .{ .path = "/", .build = ratchetHome },
    .{ .path = "/a", .build = ratchetA },
};

test "clicking a link then pressing back, repeated far more times than max_stack, never exhausts the router's stack" {
    const gpa = std.testing.allocator;
    const r = phantom.Router{ .routes = &ratchet_routes, .initial = "/", .not_found = ratchetHome };
    var h = try phantom.testing.mount(gpa, r.widget());
    defer h.deinit();
    const handle = h.owner.router orelse return error.NoRouterClaimed;

    // A RouteLink push always grows the stack by one; a matched browser
    // back must always shrink it back by one, or a nav bar that alternates
    // the two (the ordinary way to use one) fills the stack for good in
    // well under a minute (this is the bug report). max_stack * 4 clears
    // that bar by a wide margin.
    var i: usize = 0;
    while (i < phantom.router.max_stack * 4) : (i += 1) {
        handle.push("/a");
        applyLocation(handle, "/");
    }

    try std.testing.expect(handle.depth() <= 2);
    try h.expectNoFaults();
}

// ---------------------------------------------------------------------------
// Bug 3: web.init must not install a hook the host never gave it. A missing
// hook and an over-long address are different faults and must stay
// distinguishable.
// ---------------------------------------------------------------------------

fn linkRoot(b: *phantom.BuildContext) phantom.Widget {
    const box = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    return b.new(phantom.Link{ .url = "https://example.com", .child = b.new(box).widget() }).widget();
}

fn plainRoot(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) }).widget();
}

fn locFaultRoot(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Router{ .routes = &loc_fault_routes, .initial = "/", .not_found = locFaultHome }).widget();
}

test "web.init leaves the platform's open_url unset when the host has no open_url hook, so a tapped Link reports it is unsupported" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(linkRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    try std.testing.expect(!app.owner.platform.openUrl("https://example.com", .new_tab));

    const ro = app.root.renderObject().?;
    app.dispatchTap(ro.origin.x + ro.size.width * 0.5, ro.origin.y + ro.size.height * 0.5);

    const f = app.sink.first orelse return error.NoFaultRecorded;
    try std.testing.expectEqual(phantom.FaultCode.link_unsupported, f.code);
}

test "web.init leaves the platform's read_location unset when the host has no read_location hook, so a missing hook is not mistaken for an empty address" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.read_location = null;
    const app = try init(gpa, ops, phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var buf: [phantom.router.max_path]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), app.owner.platform.readLocation(&buf));
}

test "locationChanged does nothing when the host has no read_location hook, rather than routing to an empty path" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.read_location = null;
    const app = try init(gpa, ops, phantom.Root.plain(locFaultRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    app.locationChanged();

    try std.testing.expect(app.sink.ok());
}

// ---------------------------------------------------------------------------
// Scroll offsets the browser reports back.
// ---------------------------------------------------------------------------

var scroll_ctl: phantom.ScrollController = .{};

fn tallScrollRoot(b: *phantom.BuildContext) phantom.Widget {
    const box = b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) });
    const tall = b.new(phantom.SizedBox{ .height = 2000, .child = box.widget() });
    return b.new(phantom.ScrollView{ .controller = &scroll_ctl, .child = tall.widget() }).widget();
}

test "a scroll the browser reports moves the ScrollView of that region" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    const app = try init(gpa, rec.ops(), phantom.Root.plain(tallScrollRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // The browser already shows the offset, so the DOM is left alone.
    const lines = rec.log.items.len;
    app.scrollChanged(0, 0, 500);
    try std.testing.expectEqual(@as(f32, 500), scroll_ctl.offset().?.y);
    try std.testing.expectEqual(lines, rec.log.items.len);
    app.tick(0, 16);
    try std.testing.expectEqual(lines, rec.log.items.len);

    // An index past the regions of the last frame is dropped.
    app.scrollChanged(7, 0, 100);
    try std.testing.expectEqual(@as(f32, 500), scroll_ctl.offset().?.y);
    try std.testing.expect(app.sink.ok());
}

test "a render that fails drops the scroll targets and keeps the navigation reset" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    const app = try init(gpa, rec.ops(), phantom.Root.plain(tallScrollRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();
    const div = app.scroll_mem.handles[0];

    var dom_fail: ?usize = null;
    var fail_index: usize = 0;
    while (fail_index < 256) : (fail_index += 1) {
        // An empty arena makes the DOM render allocate again.
        const next = 1 - app.page.live;
        app.page.arenas[next].promote(gpa).deinit();
        app.page.arenas[next] = .init;
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        app.gpa = failing.allocator();
        app.owner.route_changed = true;
        const start = rec.log.items.len;
        app.render();
        app.gpa = gpa;
        if (app.owner.route_changed) {
            // The page did not change, so no region may point at a view.
            dom_fail = fail_index;
            for (app.scroll_mem.targets[0..app.scroll_mem.count]) |t| try std.testing.expectEqual(@as(?*phantom.PointerHandlers, null), t);
            continue;
        }
        try std.testing.expect(writtenOffset(&rec, start, div, 0));
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(fail_index < 256);
    if (dom_fail == null) return error.TestNoDomFailure;

    // The next good render takes the reset that the failed render kept.
    // The failing index is searched again, as the allocation count depends on the state.
    var failed_again = false;
    fail_index = 0;
    while (fail_index < 256) : (fail_index += 1) {
        rec.setScrollOffset(div, .{ .x = 0, .y = 300 });
        app.owner.route_changed = true;
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const next = 1 - app.page.live;
        app.page.arenas[next].promote(gpa).deinit();
        app.page.arenas[next] = .init;
        app.gpa = failing.allocator();
        app.render();
        app.gpa = gpa;
        if (app.owner.route_changed) {
            failed_again = true;
            break;
        }
    }
    try std.testing.expect(failed_again);
    try std.testing.expect(app.owner.route_changed);
    try std.testing.expect(app.owner.repaint);
    app.scrollChanged(0, 0, 300);
    try std.testing.expectEqual(@as(f32, 0), scroll_ctl.offset().?.y);
    const start = rec.log.items.len;
    app.render();
    try std.testing.expect(writtenOffset(&rec, start, div, 0));
    try std.testing.expect(!app.owner.route_changed);
    try std.testing.expectEqual(@as(f32, 0), scroll_ctl.offset().?.y);
}

var list_rows_highest: usize = 0;

fn listRow(_: *anyopaque, b: *phantom.BuildContext, index: usize) phantom.Widget {
    list_rows_highest = @max(list_rows_highest, index);
    const box = b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) });
    return b.new(phantom.SizedBox{ .height = 20, .child = box.widget() }).widget();
}

fn listRoot(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.ListView{ .count = 10_000, .builder = listRow, .item_extent = 20, .controller = &scroll_ctl }).widget();
}

test "a scroll the browser reports far down a ListView builds the rows there" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    list_rows_highest = 0;
    const app = try init(gpa, rec.ops(), phantom.Root.plain(listRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();
    try std.testing.expect(list_rows_highest < 40);

    rec.setScrollOffset(app.scroll_mem.handles[0], .{ .x = 0, .y = 50_000 });
    app.scrollChanged(0, 0, 50_000);
    // The frame after the scroll builds the rows the window asked for.
    app.tick(0, 16);
    try std.testing.expectEqual(@as(f32, 50_000), scroll_ctl.offset().?.y);
    try std.testing.expect(list_rows_highest >= 2510);
    try std.testing.expect(app.sink.ok());
}

fn writtenOffset(rec: *const phantom.backend.dom_calls.Recorder, from: usize, node: u32, y: f32) bool {
    var buf: [64]u8 = undefined;
    const want = std.fmt.bufPrint(&buf, "writeScrollOffset({d},0,{d})", .{ node, y }) catch return false;
    for (rec.log.items[from..]) |line| {
        if (std.mem.eql(u8, line, want)) return true;
    }
    return false;
}

test "a jumpTo alone makes the next frame move the browser's div" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    const app = try init(gpa, rec.ops(), phantom.Root.plain(tallScrollRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // The browser is at 300 and phantom knows it.
    rec.setScrollOffset(app.scroll_mem.handles[0], .{ .x = 0, .y = 300 });
    app.scrollChanged(0, 0, 300);

    try std.testing.expect(scroll_ctl.jumpTo(.{ .x = 0, .y = 1500 }));
    const before = rec.log.items.len;
    app.tick(0, 16);
    try std.testing.expect(writtenOffset(&rec, before, app.scroll_mem.handles[0], 1500));

    // The browser reports the scroll that the write caused. Phantom is
    // already there, so nothing moves and nothing renders.
    const lines = rec.log.items.len;
    app.scrollChanged(0, 0, 1500);
    app.tick(0, 32);
    try std.testing.expectEqual(@as(f32, 1500), scroll_ctl.offset().?.y);
    try std.testing.expectEqual(lines, rec.log.items.len);
    try std.testing.expect(app.sink.ok());
}

test "a rebuild with no phantom move keeps the browser's offset" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    const app = try init(gpa, rec.ops(), phantom.Root.plain(tallScrollRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // The browser scrolled, and its event has not reached phantom yet. The
    // div stays, so it keeps the offset and the view takes it.
    const div = app.scroll_mem.handles[0];
    rec.setScrollOffset(div, .{ .x = 0, .y = 300 });
    var before = rec.log.items.len;
    app.render();
    try std.testing.expect(!writtenOffset(&rec, before, div, 300));
    try std.testing.expectEqual(div, app.scroll_mem.handles[0]);
    try std.testing.expectEqual(@as(f32, 300), scroll_ctl.offset().?.y);

    // A phantom move wins once. After that the browser's offset wins again.
    try std.testing.expect(scroll_ctl.jumpTo(.{ .x = 0, .y = 1500 }));
    before = rec.log.items.len;
    app.render();
    try std.testing.expect(writtenOffset(&rec, before, div, 1500));
    rec.setScrollOffset(div, .{ .x = 0, .y = 400 });
    before = rec.log.items.len;
    app.render();
    try std.testing.expect(!writtenOffset(&rec, before, div, 400));
    try std.testing.expect(!writtenOffset(&rec, before, div, 1500));
    try std.testing.expectEqual(@as(f32, 400), scroll_ctl.offset().?.y);
    try std.testing.expect(app.sink.ok());
}

const ScrollReadSpy = struct {
    seen_y: f32 = -1,

    fn sink(self: *ScrollReadSpy) phantom.ServerEventSink {
        return .{ .ctx = self, .on_event = onEvent };
    }

    fn onEvent(ctx: *anyopaque, event: phantom.ServerEvent) void {
        const self: *ScrollReadSpy = @ptrCast(@alignCast(ctx));
        if (event == .message) self.seen_y = scroll_ctl.offset().?.y;
    }
};

test "a server event handler reads a scroll report applied earlier in the frame" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    const app = try init(gpa, rec.ops(), phantom.Root.plain(tallScrollRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var spy = ScrollReadSpy{};
    const source = app.owner.platform.openEventSource("/api/events", &.{"line"}, spy.sink()).?;

    // The host must call scrollChanged before serverEvent in a frame, so a
    // handler reads the offset the user just scrolled to, not the one the
    // last render drew.
    app.scrollChanged(0, 0, 300);
    app.serverEvent(source.id, .{ .message = .{ .type = "line", .data = "x", .last_event_id = "1" } });
    try std.testing.expectEqual(@as(f32, 300), spy.seen_y);
}

fn focusScrollRoot(b: *phantom.BuildContext) phantom.Widget {
    const box = b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) });
    const tall = b.new(phantom.SizedBox{ .height = 2000, .child = box.widget() });
    return b.new(phantom.ScrollView{ .controller = &scroll_ctl, .id = "page", .child = tall.widget() }).widget();
}

test "a keyboard scroll reaches the browser's div" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    const app = try init(gpa, rec.ops(), phantom.Root.plain(focusScrollRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    try std.testing.expect(app.focus.focusById("page"));
    const before = rec.log.items.len;
    try std.testing.expect(app.dispatchKey(.{ .keysym = .end }));
    try std.testing.expectEqual(@as(f32, 1800), scroll_ctl.offset().?.y);
    try std.testing.expect(writtenOffset(&rec, before, app.scroll_mem.handles[0], 1800));
    try std.testing.expect(app.sink.ok());
}

test "a jumpTo to the end of a ListView builds the end rows and moves the div there" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    list_rows_highest = 0;
    const app = try init(gpa, rec.ops(), phantom.Root.plain(listRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    const end = scroll_ctl.maxOffset().?.y;
    try std.testing.expectEqual(@as(f32, 199_800), end);
    try std.testing.expect(scroll_ctl.jumpTo(.{ .x = 0, .y = end }));
    const before = rec.log.items.len;
    app.tick(0, 16);
    app.tick(0, 32);
    try std.testing.expectEqual(@as(usize, 9999), list_rows_highest);
    try std.testing.expectEqual(end, scroll_ctl.offset().?.y);
    try std.testing.expect(writtenOffset(&rec, before, app.scroll_mem.handles[0], end));
    try std.testing.expect(app.sink.ok());
}

const RowTap = struct { index: usize };
var row_taps: [20]RowTap = undefined;
var row_tapped: ?usize = null;

fn onRowTap(ctx: *anyopaque) void {
    const row: *RowTap = @ptrCast(@alignCast(ctx));
    row_tapped = row.index;
}

fn scrollPage(b: *phantom.BuildContext) phantom.Widget {
    const rows = b.arena.alloc(phantom.Widget, row_taps.len) catch @panic("out of memory");
    for (rows, &row_taps, 0..) |*row, *tap, i| {
        tap.index = i;
        const box = b.new(phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) });
        const sized = b.new(phantom.SizedBox{ .width = 200, .height = 100, .child = box.widget() });
        row.* = b.new(phantom.GestureDetector{ .on_tap = onRowTap, .ctx = tap, .child = sized.widget() }).widget();
    }
    const column = b.new(phantom.Flex{ .children = rows });
    return b.new(phantom.ScrollView{ .controller = &scroll_ctl, .child = column.widget() }).widget();
}

const scroll_routes = [_]phantom.Route{
    .{ .path = "/", .build = scrollPage },
    .{ .path = "/b", .build = scrollPage },
};

fn scrollRouterRoot(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Router{ .routes = &scroll_routes, .initial = "/", .not_found = scrollPage }).widget();
}

test "after a navigation the page offset and the browser's div agree, and a tap hits the row drawn there" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    scroll_ctl = .{};
    row_tapped = null;
    rec.setLocation("/");
    const app = try init(gpa, rec.ops(), phantom.Root.plain(scrollRouterRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    rec.setScrollOffset(app.scroll_mem.handles[0], .{ .x = 0, .y = 500 });
    app.scrollChanged(0, 0, 500);
    try std.testing.expectEqual(@as(f32, 500), scroll_ctl.offset().?.y);

    const router = app.owner.router orelse return error.NoRouterClaimed;
    router.push("/b");
    app.tick(0, 16);

    // The new div starts at the top, so the page offset must be there too.
    const shown = rec.ops().readScrollOffset(app.scroll_mem.handles[0]).?;
    try std.testing.expectEqual(shown.y, scroll_ctl.offset().?.y);

    app.dispatchTap(50, 50);
    try std.testing.expectEqual(@as(?usize, 0), row_tapped);
    try std.testing.expect(app.sink.ok());
}

// ---------------------------------------------------------------------------
// The keyboard: which node the keys go to, what a key carries, and how a whole
// string (a paste, an IME commit) gets in.
// ---------------------------------------------------------------------------

/// Records the keys that reach a shortcut listener and never uses one, so the
/// answer `dispatchKey` gives still reports whether the tree itself did anything
/// with the key. The listener sits last in the dispatch order, so a key it sees is
/// a key the focused field refused.
const KeyLog = struct {
    keysym: phantom.input.Keysym = .no_symbol,
    mods: phantom.input.Mods = .{},
    calls: u32 = 0,

    fn onKey(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
        const self: *KeyLog = @ptrCast(@alignCast(ctx));
        self.keysym = ev.keysym;
        self.mods = ev.mods;
        self.calls += 1;
        return false;
    }
};

/// `Root.plain` takes a build function and no context of its own, so the tree the
/// key tests mount reaches its two recorders through file scope. Every test that
/// reads one resets it first.
var key_log: KeyLog = .{};
var edits: u32 = 0;

fn countEdit(ctx: *anyopaque, _: []const u8) void {
    const n: *u32 = @ptrCast(@alignCast(ctx));
    n.* += 1;
}

/// One field at the top left, under a shortcut listener. `Align` is what keeps the
/// field its own height instead of the whole viewport, so a test has somewhere to
/// tap that is NOT the field.
fn fieldRoot(b: *phantom.BuildContext) phantom.Widget {
    const field = b.new(phantom.TextField{ .id = "invite", .on_change = countEdit, .ctx = &edits });
    const al = b.new(phantom.Align{ .alignment = .top_left, .child = field.widget() });
    return b.new(phantom.KeyboardListener{ .child = al.widget(), .on_key = KeyLog.onKey, .ctx = &key_log }).widget();
}

fn findByType(el: *phantom.Element, name: []const u8) ?*phantom.Element {
    if (std.mem.eql(u8, el.type_name, name)) return el;
    if (el.child) |c| {
        if (findByType(c, name)) |found| return found;
    }
    for (el.children.items) |c| {
        if (findByType(c, name)) |found| return found;
    }
    return null;
}

fn fieldElement(app: *WebApp) !*phantom.Element {
    return findByType(app.root, @typeName(phantom.TextField)) orelse error.NoTextField;
}

fn fieldState(app: *WebApp) !*phantom.widgets.TextField.State {
    const el = try fieldElement(app);
    const s = el.state orelse return error.TextFieldHasNoState;
    return @ptrCast(@alignCast(s));
}

/// A point inside the field, and one below it that is still inside the viewport.
const TapPoints = struct { on_field: phantom.PhysicalOffset, off_field: phantom.PhysicalOffset };

fn tapPoints(app: *WebApp) !TapPoints {
    const el = try fieldElement(app);
    const ro = el.renderObject() orelse return error.TextFieldHasNoRenderObject;
    const below = ro.origin.y + ro.size.height + 20;
    // A field that filled the viewport would leave nowhere to tap that is not the
    // field, and every "tapped away" assertion below would pass for the wrong
    // reason.
    if (below >= 200) return error.FieldFillsTheViewport;
    return .{
        .on_field = .{ .x = ro.origin.x + ro.size.width * 0.5, .y = ro.origin.y + ro.size.height * 0.5 },
        .off_field = .{ .x = ro.origin.x + ro.size.width * 0.5, .y = below },
    };
}

fn mountFieldApp(gpa: std.mem.Allocator, rec: *phantom.backend.dom_calls.Recorder) !*WebApp {
    key_log = .{};
    edits = 0;
    return init(gpa, rec.ops(), phantom.Root.plain(fieldRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
}

test "a tap on a text field gives it the keyboard, and the next key typed lands in it" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try mountFieldApp(gpa, &rec);
    defer app.deinit();
    const p = try tapPoints(app);
    const state = try fieldState(app);

    // Nothing holds the focus on a fresh page, so a key has nowhere to land.
    try std.testing.expect(!app.dispatchChar('a', .{}, .press));
    try std.testing.expectEqualStrings("", state.value());

    app.dispatchTap(p.on_field.x, p.on_field.y);
    try std.testing.expect(state.focused);

    try std.testing.expect(app.dispatchChar('a', .{}, .press));
    try std.testing.expectEqualStrings("a", state.value());
    try std.testing.expect(app.sink.ok());
}

test "a tap away from a text field takes the keyboard off it, so the keys stop landing in it" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try mountFieldApp(gpa, &rec);
    defer app.deinit();
    const p = try tapPoints(app);
    const state = try fieldState(app);

    app.dispatchTap(p.on_field.x, p.on_field.y);
    _ = app.dispatchChar('a', .{}, .press);
    app.dispatchTap(p.off_field.x, p.off_field.y);

    try std.testing.expect(!state.focused);
    try std.testing.expect(!app.dispatchChar('b', .{}, .press));
    try std.testing.expectEqualStrings("a", state.value());
}

test "a pasted invite code lands in the field in one edit, not one edit per character" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try mountFieldApp(gpa, &rec);
    defer app.deinit();
    const p = try tapPoints(app);
    const state = try fieldState(app);
    app.dispatchTap(p.on_field.x, p.on_field.y);

    // 32 characters of Crockford base32. Nobody types one of these, so a key-only
    // path drops every invite code a user ever enters.
    const code = "E55233CZ75HMXM6Y6N4J3MV4AANCAM2F";
    edits = 0;
    try std.testing.expect(app.dispatchText(code));

    try std.testing.expectEqualStrings(code, state.value());
    try std.testing.expectEqual(@as(u32, 1), edits);
}

test "an IME commit lands in the field whole, and one committed character is named by its keysym" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try mountFieldApp(gpa, &rec);
    defer app.deinit();
    const p = try tapPoints(app);
    const state = try fieldState(app);
    app.dispatchTap(p.on_field.x, p.on_field.y);

    // What `compositionend` hands over: the finished word, not the keys that
    // composed it. Those went to the IME and the page never saw them.
    edits = 0;
    try std.testing.expect(app.dispatchText("日本語"));
    try std.testing.expectEqualStrings("日本語", state.value());
    try std.testing.expectEqual(@as(u32, 1), edits);

    // A single character keeps its own keysym, so a one character commit and the
    // same character typed are the same event to everything downstream.
    try std.testing.expectEqual(phantom.input.Keysym.fromCodepoint('あ'), soleKeysym("あ"));
    try std.testing.expectEqual(phantom.input.Keysym.no_symbol, soleKeysym("日本語"));
    // Malformed bytes are input, not a programmer error: they still reach the
    // field, they are only unnamed.
    try std.testing.expectEqual(phantom.input.Keysym.no_symbol, soleKeysym("\xff"));
}

test "a held ctrl types no letter but still names the key it was held on" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try mountFieldApp(gpa, &rec);
    defer app.deinit();
    const p = try tapPoints(app);
    const state = try fieldState(app);
    app.dispatchTap(p.on_field.x, p.on_field.y);

    // Ctrl+V is a shortcut and not the letter v. A field inserts `text` without
    // ever reading the keysym, so text on a modified key would type the letter of
    // every shortcut a user presses.
    try std.testing.expect(!app.dispatchChar('v', .{ .ctrl = true }, .press));
    try std.testing.expectEqualStrings("", state.value());

    // The shortcut is still readable: it reached the listener with its keysym and
    // its modifier both intact.
    try std.testing.expectEqual(phantom.input.Keysym.fromCodepoint('v'), key_log.keysym);
    try std.testing.expect(key_log.mods.ctrl);
}

test "the named editing keys reach the field, and a released key changes nothing" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try mountFieldApp(gpa, &rec);
    defer app.deinit();
    const p = try tapPoints(app);
    const state = try fieldState(app);
    app.dispatchTap(p.on_field.x, p.on_field.y);

    _ = app.dispatchText("ab");
    try std.testing.expect(app.dispatchKey(.{ .keysym = .backspace }));
    try std.testing.expectEqualStrings("a", state.value());

    try std.testing.expect(app.dispatchKey(.{ .keysym = .home }));
    try std.testing.expect(app.dispatchChar('z', .{}, .press));
    try std.testing.expectEqualStrings("za", state.value());

    // A release must not type the character again. Every browser sends keyup for
    // the key it just sent keydown for.
    try std.testing.expect(!app.dispatchChar('z', .{}, .release));
    try std.testing.expectEqualStrings("za", state.value());
}

test "tab moves the keyboard on, so a page with one field can be left by keyboard alone" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try mountFieldApp(gpa, &rec);
    defer app.deinit();
    const state = try fieldState(app);

    // Tab with nothing focused enters the tree at the first focusable node, which
    // is what a user pressing Tab on a fresh page expects.
    try std.testing.expect(app.dispatchKey(.{ .keysym = .tab }));
    try std.testing.expect(state.focused);

    // Escape gives the keyboard back to the page.
    try std.testing.expect(app.dispatchKey(.{ .keysym = .escape }));
    try std.testing.expect(!state.focused);
}

// ---------------------------------------------------------------------------
// The query string. Separate from the route: a redirect hands back a state or
// an error there, and the router never sees it.
// ---------------------------------------------------------------------------

test "an application reads the query string of the address it was opened on" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    rec.setLocation("/dashboard");
    rec.setSearch("state=E55233CZ&error=access_denied");
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("state=E55233CZ&error=access_denied", app.owner.platform.readQuery(&buf).?);
    // The route is what it always was. Reading one must not disturb the other.
    var path_buf: [phantom.router.max_path]u8 = undefined;
    try std.testing.expectEqualStrings("/dashboard", app.owner.platform.readLocation(&path_buf).?);
}

test "an address with no query reads as an empty query, not as a query that could not be read" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var buf: [16]u8 = undefined;
    const q = app.owner.platform.readQuery(&buf) orelse return error.QueryUnreadable;
    try std.testing.expectEqual(@as(usize, 0), q.len);
    try std.testing.expect(app.sink.ok());
}

test "an over long query is refused and reported rather than truncated to a different value" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    rec.setSearch("state=" ++ &@as([64]u8, @splat('a')));
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // Half a state token looks like a whole one to whatever reads it next.
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), app.owner.platform.readQuery(&buf));
    const f = app.sink.first orelse return error.NoFaultRecorded;
    try std.testing.expectEqual(phantom.FaultCode.location_too_long, f.code);
}

test "web.init leaves the platform's read_query unset when the host has no read_query hook" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.read_query = null;
    const app = try init(gpa, ops, phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), app.owner.platform.readQuery(&buf));
}

// ---------------------------------------------------------------------------
// Sockets over `fetch`, driven by the real `std.http.Client`.
//
// The point of the socket shape is that an application writes ordinary Zig, so
// the test that matters is not one that pokes the connection table: it is the
// unmodified client from the standard library getting an answer through it.
// ---------------------------------------------------------------------------

/// Answers every request with one canned reply, and keeps the request it was
/// given so a test can check what actually went out.
const FetchSpy = struct {
    /// The three things a browser can tell us about a reply. Kept apart, and run
    /// through the real `buildResponse`, because the envelope rebuild is the part
    /// most likely to be wrong: a canned envelope here would test the client's
    /// parser against a string this project never actually produces.
    status: u16 = 200,
    headers: []const u8 = "",
    reply: []const u8 = "",
    fail: bool = false,
    calls: u32 = 0,
    method: [8]u8 = undefined,
    method_len: usize = 0,
    target: [64]u8 = undefined,
    target_len: usize = 0,
    host: [64]u8 = undefined,
    host_len: usize = 0,
    body: [64]u8 = undefined,
    body_len: usize = 0,
    port: u16 = 0,

    fn send(ctx: *anyopaque, gpa: std.mem.Allocator, req: phantom.web_net.Request) ?[]u8 {
        const self: *FetchSpy = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.method_len = copyInto(&self.method, req.method);
        self.target_len = copyInto(&self.target, req.target);
        self.host_len = copyInto(&self.host, req.host);
        self.body_len = copyInto(&self.body, req.body);
        self.port = req.port;
        if (self.fail) return null;
        return phantom.web_net.buildResponse(gpa, self.status, self.headers, self.reply) catch null;
    }

    fn copyInto(dst: []u8, src: []const u8) usize {
        const n = @min(dst.len, src.len);
        @memcpy(dst[0..n], src[0..n]);
        return n;
    }

    fn hook(self: *FetchSpy) phantom.web_net.Hook {
        return .{ .ctx = self, .send = FetchSpy.send };
    }
};

test "an unmodified std.http.Client gets its reply through sockets that are really fetch" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var spy = FetchSpy{ .status = 200, .headers = "content-type: application/json\r\n", .reply = "{\"sites\":[\"a\"]}" };
    app.net.hook = spy.hook();

    var client: std.http.Client = .{ .allocator = gpa, .io = app.owner.io };
    defer client.deinit();

    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const res = try client.fetch(.{
        .location = .{ .url = "http://sigil.example/api/sites" },
        .response_writer = &body.writer,
    });

    // The client parsed a real HTTP/1.1 response out of what the browser said.
    try std.testing.expectEqual(std.http.Status.ok, res.status);
    try std.testing.expectEqualStrings("{\"sites\":[\"a\"]}", body.written());

    // And what went out was a real request, with the pieces the browser needs.
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    try std.testing.expectEqualStrings("GET", spy.method[0..spy.method_len]);
    try std.testing.expectEqualStrings("/api/sites", spy.target[0..spy.target_len]);
    try std.testing.expectEqualStrings("sigil.example", spy.host[0..spy.host_len]);
}

test "a POST carries its body and its status all the way back" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // 403 is a REPLY, not a failure. A dashboard shows what it says.
    var spy = FetchSpy{ .status = 403, .reply = "not allowed." };
    app.net.hook = spy.hook();

    var client: std.http.Client = .{ .allocator = gpa, .io = app.owner.io };
    defer client.deinit();

    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const res = try client.fetch(.{
        .location = .{ .url = "http://sigil.example/api/sign-in" },
        .method = .POST,
        .payload = "{\"code\":\"E55233CZ\"}",
        .response_writer = &body.writer,
    });

    try std.testing.expectEqual(std.http.Status.forbidden, res.status);
    try std.testing.expectEqualStrings("not allowed.", body.written());
    try std.testing.expectEqualStrings("POST", spy.method[0..spy.method_len]);
    try std.testing.expectEqualStrings("{\"code\":\"E55233CZ\"}", spy.body[0..spy.body_len]);
}

test "a request that never arrives fails the client, rather than looking like an empty reply" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var spy = FetchSpy{ .fail = true };
    app.net.hook = spy.hook();

    var client: std.http.Client = .{ .allocator = gpa, .io = app.owner.io };
    defer client.deinit();

    // The distinction the consumer asked for: a dead network must not reach the
    // application as a reply it can misread as an answer from the server.
    try std.testing.expectError(error.ReadFailed, client.fetch(.{
        .location = .{ .url = "http://sigil.example/api/sites" },
    }));
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
}

test "two requests on one client both reach the host" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var spy = FetchSpy{ .status = 200, .reply = "hi" };
    app.net.hook = spy.hook();

    var client: std.http.Client = .{ .allocator = gpa, .io = app.owner.io };
    defer client.deinit();

    var first: std.Io.Writer.Allocating = .init(gpa);
    defer first.deinit();
    _ = try client.fetch(.{ .location = .{ .url = "http://sigil.example/a" }, .response_writer = &first.writer });

    var second: std.Io.Writer.Allocating = .init(gpa);
    defer second.deinit();
    _ = try client.fetch(.{ .location = .{ .url = "http://sigil.example/b" }, .response_writer = &second.writer });

    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqualStrings("/b", spy.target[0..spy.target_len]);
    try std.testing.expectEqualStrings("hi", second.written());
}

test "an application can find the host its page is served from" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    rec.setHost("sigil.example");
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // Without this an application has to hard code its own host to build a URL,
    // which works on the machine it was written on and nowhere else.
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("sigil.example", app.owner.platform.readHost(&buf).?);
}

test "a host too long for the buffer is refused and reported, not truncated to another machine" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    rec.setHost("a-very-long-host-name.example");
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // A truncated host is a different machine, and this one is about to be put
    // in a URL that carries the page's credentials.
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), app.owner.platform.readHost(&buf));
    const f = app.sink.first orelse return error.NoFaultRecorded;
    try std.testing.expectEqual(phantom.FaultCode.location_too_long, f.code);
}

test "a host with no hook is null, so a native backend cannot be mistaken for a page" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.read_host = null;
    const app = try init(gpa, ops, phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), app.owner.platform.readHost(&buf));
}

fn textRoot(b: *phantom.BuildContext) phantom.Widget {
    return b.new(phantom.Text{ .text = "sign in" }).widget();
}

test "a page drawn with the default theme embeds no font, so a strict font-src can refuse data urls" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(textRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // The default theme is what almost every page draws with, and it used to
    // reach `Font.load` on the raw bytes, which records no url and so embeds the
    // whole font in the stylesheet. Under `font-src 'self'` the browser refuses
    // it and substitutes another font, and then the glyphs a person sees and the
    // rectangles their taps are tested against stop agreeing.
    var embedded = false;
    var referenced = false;
    for (rec.log.items) |line| {
        if (std.mem.indexOf(u8, line, "data:font/otf") != null) embedded = true;
        if (std.mem.indexOf(u8, line, "url(\"/fonts/") != null) referenced = true;
    }
    try std.testing.expect(!embedded);
    try std.testing.expect(referenced);
}

test "init resets the page margin, or the themed background sits inside the browser's own 8px" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(textRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // The container is sized to the FULL viewport, so any body margin pushes it
    // down and right: the page shows two strips of unthemed white at the top and
    // left, and loses the same amount off the bottom and right, unseen.
    //
    // Asserted on the BODY specifically, and through setStyle rather than a
    // sheet rule, because that is the path this backend proves on every frame.
    // A sheet needs a sheet to exist; this needs nothing that positioning a node
    // does not already need.
    var reset = false;
    for (rec.log.items) |line| {
        if (std.mem.startsWith(u8, line, "setStyle(1,") and
            std.mem.indexOf(u8, line, "margin:0") != null) reset = true;
    }
    try std.testing.expect(reset);
}

/// A display list holding one text run in `font`, which is all `registerFonts`
/// reads. Built by hand because the case under test is a font appearing on a
/// LATER frame, and the whole bug was that only the first frame was ever looked
/// at: a tree that draws the same thing every frame cannot express it.
fn oneTextRun(gpa: std.mem.Allocator, font: *phantom.text.Font, glyphs: []const phantom.display_list.PositionedGlyph) !phantom.display_list.DisplayList {
    var list = phantom.display_list.DisplayList{};
    try list.append(gpa, .{ .text = .{
        .glyphs = glyphs,
        .text = "hi",
        .font = font,
        .size = 16,
        .color = phantom.Color.rgb(1, 1, 1),
        .origin = phantom.PhysicalOffset.zero,
    } });
    return list;
}

test "a font that first appears on a later frame is still registered" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(textRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // The first frame drew with the body font, and that one is registered.
    try std.testing.expectEqual(@as(usize, 1), app.fonts_seen_len);

    // A bold run now appears, on a screen the application had not opened when it
    // started. Registering only what the FIRST frame used, which is what this
    // did, meant the browser never heard about this font at all: the run drew in
    // a fallback, measured against one font and painted with another.
    const glyphs = [_]phantom.display_list.PositionedGlyph{.{ .cp = 'h', .x = 0, .y = 0 }};
    var later = try oneTextRun(gpa, &app.owner.default_body_bold_font.?, &glyphs);
    defer later.deinit(gpa);
    app.registerFonts(later);

    try std.testing.expectEqual(@as(usize, 2), app.fonts_seen_len);
    var registered: usize = 0;
    for (rec.log.items) |line| {
        if (std.mem.startsWith(u8, line, "addFont(")) registered += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), registered);
}

test "a font already registered is not registered again, however many frames draw it" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(textRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    // A settled tree costs one walk of the display list per frame and no calls
    // at all, which is what makes registering on every frame affordable.
    const glyphs = [_]phantom.display_list.PositionedGlyph{.{ .cp = 'h', .x = 0, .y = 0 }};
    var same = try oneTextRun(gpa, app.owner.default_theme.?.body_font, &glyphs);
    defer same.deinit(gpa);
    app.registerFonts(same);
    app.registerFonts(same);
    app.render();

    var registered: usize = 0;
    for (rec.log.items) |line| {
        if (std.mem.startsWith(u8, line, "addFont(")) registered += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), registered);
}

const EventSpy = struct {
    seen: [8]phantom.ServerEvent = undefined,
    data: [8][32]u8 = undefined,
    len: usize = 0,

    fn sink(self: *EventSpy) phantom.ServerEventSink {
        return .{ .ctx = self, .on_event = onEvent };
    }

    fn onEvent(ctx: *anyopaque, event: phantom.ServerEvent) void {
        const self: *EventSpy = @ptrCast(@alignCast(ctx));
        self.seen[self.len] = event;
        if (event == .message) {
            const d = event.message.data;
            @memcpy(self.data[self.len][0..d.len], d);
            self.seen[self.len].message.data = self.data[self.len][0..d.len];
        }
        self.len += 1;
    }
};

test "an event source opens through the host and its events reach the sink until it closes" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var spy = EventSpy{};
    const source = app.owner.platform.openEventSource("/api/events", &.{ "line", "done" }, spy.sink()).?;
    var want_buf: [64]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "openEventSource({d},/api/events,line\ndone)", .{source.id});
    try std.testing.expect(logHas(rec.log.items, want));

    app.serverEvent(source.id, .open);
    app.serverEvent(source.id, .{ .message = .{ .type = "line", .data = "hello", .last_event_id = "7" } });
    try std.testing.expectEqual(@as(usize, 2), spy.len);
    try std.testing.expect(spy.seen[0] == .open);
    try std.testing.expectEqualStrings("hello", spy.seen[1].message.data);

    app.owner.platform.closeEventSource(source);
    const closed = try std.fmt.bufPrint(&want_buf, "closeEventSource({d})", .{source.id});
    try std.testing.expect(logHas(rec.log.items, closed));
    app.serverEvent(source.id, .closed);
    try std.testing.expectEqual(@as(usize, 2), spy.len);
}

test "an event for a closed stream does not reach the stream that took its slot" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var first = EventSpy{};
    var second = EventSpy{};
    const old = app.owner.platform.openEventSource("/a", &.{}, first.sink()).?;
    app.owner.platform.closeEventSource(old);
    const new = app.owner.platform.openEventSource("/b", &.{}, second.sink()).?;
    try std.testing.expect(old.id != new.id);

    app.serverEvent(old.id, .open);
    try std.testing.expectEqual(@as(usize, 0), second.len);
    app.serverEvent(new.id, .open);
    try std.testing.expectEqual(@as(usize, 1), second.len);
}

test "an event source is null when the host has no hook or every slot is in use" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();

    var ops = rec.ops();
    ops.open_event_source = null;
    const bare = try init(gpa, ops, phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer bare.deinit();
    var spy = EventSpy{};
    try std.testing.expectEqual(@as(?phantom.EventSource, null), bare.owner.platform.openEventSource("/a", &.{}, spy.sink()));

    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();
    for (0..max_event_sources) |_| _ = app.owner.platform.openEventSource("/a", &.{}, spy.sink()).?;
    try std.testing.expectEqual(@as(?phantom.EventSource, null), app.owner.platform.openEventSource("/a", &.{}, spy.sink()));
}

fn logHas(log: []const []u8, line: []const u8) bool {
    for (log) |l| if (std.mem.eql(u8, l, line)) return true;
    return false;
}

test "a page reached by an ip address requests its own origin like a page reached by name" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    var spy = FetchSpy{ .status = 200, .reply = "[]" };
    app.net.hook = spy.hook();

    var client: std.http.Client = .{ .allocator = gpa, .io = app.owner.io };
    defer client.deinit();

    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const res = try client.fetch(.{
        .location = .{ .url = "http://100.125.242.55/api/sessions" },
        .response_writer = &body.writer,
    });
    try std.testing.expectEqual(std.http.Status.ok, res.status);
    try std.testing.expectEqualStrings("100.125.242.55", spy.host[0..spy.host_len]);
    try std.testing.expectEqual(@as(u16, 80), spy.port);

    const url = try phantom.web_net.requestUrl(gpa, "100.125.242.55", .{
        .method = "GET",
        .host = spy.host[0..spy.host_len],
        .port = spy.port,
        .target = spy.target[0..spy.target_len],
        .headers = "",
        .body = "",
    });
    defer gpa.free(url);
    try std.testing.expectEqualStrings("/api/sessions", url);
}

const StartupFetch = struct {
    pub fn widget(self: *const StartupFetch) phantom.Widget {
        return phantom.StatefulWidget(StartupFetch, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        status: ?std.http.Status = null,

        pub fn initState(s: *State, _: *const StartupFetch) !void {
            var client: std.http.Client = .{ .allocator = s.base.gpa(), .io = s.base.io() };
            defer client.deinit();
            const res = try client.fetch(.{ .location = .{ .url = "http://sigil.example/api/sites" } });
            s.status = res.status;
        }

        pub fn build(_: *State, b: *phantom.BuildContext) anyerror!phantom.Widget {
            return b.new(phantom.Text{ .text = "x" }).widget();
        }
    };
};

fn startupFetchRoot(b: *phantom.BuildContext) phantom.Widget {
    return b.new(StartupFetch{}).widget();
}

test "a request made while the tree first mounts reaches the host" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(startupFetchRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();

    try std.testing.expect(app.sink.first == null);
    try std.testing.expect(logHas(rec.log.items, "httpSend(GET,sigil.example,80,/api/sites)"));
}

test "phantom.http on a page goes straight to the fetch hook" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();
    var spy = FetchSpy{ .status = 200, .reply = "{\"ok\":true}" };
    app.net.hook = spy.hook();

    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const res = try app.owner.http().fetch(.{ .url = "http://sigil.example/api/sites?page=2", .response_writer = &body.writer });
    try std.testing.expectEqual(std.http.Status.ok, res.status);
    try std.testing.expectEqualStrings("{\"ok\":true}", body.written());
    try std.testing.expectEqualStrings("GET", spy.method[0..spy.method_len]);
    try std.testing.expectEqualStrings("/api/sites?page=2", spy.target[0..spy.target_len]);
    try std.testing.expectEqualStrings("sigil.example", spy.host[0..spy.host_len]);
    try std.testing.expectEqual(@as(u16, 80), spy.port);

    // A payload makes the default method POST and travels as the body.
    spy.status = 404;
    const posted = try app.owner.http().fetch(.{ .url = "http://sigil.example/api", .payload = "{}", .content_type = "application/json" });
    try std.testing.expectEqual(std.http.Status.not_found, posted.status);
    try std.testing.expectEqualStrings("POST", spy.method[0..spy.method_len]);
    try std.testing.expectEqualStrings("{}", spy.body[0..spy.body_len]);
    try std.testing.expectEqualStrings("/api", spy.target[0..spy.target_len]);
}

test "phantom.http on a page reports a missing network and a bad url" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.http_send = null;
    const app = try init(gpa, ops, phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();
    try std.testing.expectError(error.NetworkDown, app.owner.http().fetch(.{ .url = "http://sigil.example/" }));
    try std.testing.expectError(error.InvalidUrl, app.owner.http().fetch(.{ .url = "not a url" }));

    var spy = FetchSpy{ .fail = true };
    app.net.hook = spy.hook();
    try std.testing.expectError(error.NetworkDown, app.owner.http().fetch(.{ .url = "http://sigil.example/" }));
}

test "phantom.http.Std runs the same call on std.http.Client" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
    defer app.deinit();
    var spy = FetchSpy{ .status = 201, .headers = "transfer-encoding: chunked\r\n", .reply = "made" };
    app.net.hook = spy.hook();

    // The page's Io under a real std.http.Client: the path a native backend takes.
    var inner: std.http.Client = .{ .allocator = gpa, .io = app.owner.io };
    defer inner.deinit();
    var wrap: phantom.http.Std = .{ .inner = &inner };
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    const res = try wrap.client().fetch(.{ .url = "http://sigil.example/api/make", .payload = "x", .response_writer = &body.writer });
    try std.testing.expectEqual(std.http.Status.created, res.status);
    try std.testing.expectEqualStrings("made", body.written());
    try std.testing.expectEqualStrings("POST", spy.method[0..spy.method_len]);
    try std.testing.expectError(error.InvalidUrl, wrap.client().fetch(.{ .url = "not a url" }));
}

test "a path route read with a trailing slash is the route without it" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { base: []const u8, at: []const u8, want: []const u8 }{
        .{ .base = "/", .at = "/about/", .want = "/about" },
        .{ .base = "/", .at = "/about", .want = "/about" },
        .{ .base = "/", .at = "/", .want = "/" },
        .{ .base = "/app/", .at = "/app/", .want = "/app/" },
        .{ .base = "/app/", .at = "/app", .want = "/app/" },
        .{ .base = "/app/", .at = "/app/docs/intro/", .want = "/app/docs/intro" },
    };
    for (cases) |case| {
        var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
        defer rec.deinit();
        rec.setLocation(case.at);
        var ops = rec.ops();
        ops.base = case.base;
        const app = try init(gpa, ops, phantom.Root.plain(plainRoot), .{ .width = 200, .height = 200 }, 1.0, .path);
        defer app.deinit();
        var buf: [phantom.router.max_path]u8 = undefined;
        try std.testing.expectEqualStrings(case.want, app.owner.platform.readLocation(&buf).?);
    }
}

/// Writes the first frame of `root` at `size` into the body of `rec`, the way
/// a server page has it. `size_attr` is the size as the page prints it.
fn servePage(gpa: std.mem.Allocator, rec: *phantom.backend.dom_calls.Recorder, root: phantom.Root, size: phantom.LogicalSize, size_attr: []const u8) !void {
    var scratch = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer scratch.deinit();
    const server = try mount(gpa, scratch.ops(), root, size, 1.0, .path);
    defer server.deinit();
    var canvas = phantom.Canvas.init(gpa);
    canvas.sink = server.sink;
    defer canvas.deinit();
    _ = server.frame(&canvas);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const tree = try phantom.backend.vdom.build(arena_state.allocator(), canvas.list, server.viewport(), background, server.sink);
    try rec.serveTree(tree.root);
    try rec.addAttribute(rec.ops().body, "data-phantom-size", size_attr);
}

test "init adopts a server page and makes no element, at the server size or another" {
    const gpa = std.testing.allocator;
    const served: phantom.LogicalSize = .{ .width = 200, .height = 150 };
    for ([_]phantom.LogicalSize{ served, .{ .width = 320, .height = 200 } }) |size| {
        var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
        defer rec.deinit();
        try servePage(gpa, &rec, phantom.Root.plain(textRoot), served, "200x150");
        const app = try init(gpa, rec.ops(), phantom.Root.plain(textRoot), size, 1.0, .path);
        defer app.deinit();

        try std.testing.expectEqual(@as(?phantom.FaultSink.Fault, null), app.sink.first);
        try std.testing.expect(app.page.last != null);
        try std.testing.expect(app.fonts_served);
        try std.testing.expectEqual(@as(usize, 0), countOccurrences(rec.log.items, "createElement"));
        try std.testing.expectEqual(@as(usize, 0), countOccurrences(rec.log.items, "clearChildren("));
        try std.testing.expectEqual(@as(usize, 0), countOccurrences(rec.log.items, "removeChild("));
        try std.testing.expectEqual(@as(usize, 0), rec.misuse);
        // The container is styled once when it is adopted, and once more when
        // the window is not the size the server rendered.
        const container_styles = countOccurrences(rec.log.items, "setStyle(101,");
        try std.testing.expectEqual(@as(usize, if (size.width == served.width) 1 else 2), container_styles);
    }
}

test "init builds a server page of another shape again and reports it" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const size: phantom.LogicalSize = .{ .width = 200, .height = 150 };
    try servePage(gpa, &rec, phantom.Root.plain(textRoot), size, "200x150");
    // The server page has a node more than the first frame.
    _ = try rec.addElement(101, .element, "div");
    const app = try init(gpa, rec.ops(), phantom.Root.plain(textRoot), size, 1.0, .path);
    defer app.deinit();

    try std.testing.expectEqual(phantom.FaultCode.hydrate_mismatch, app.sink.first.?.code);
    try std.testing.expect(logHas(rec.log.items, "clearChildren(1)"));
    try std.testing.expect(countOccurrences(rec.log.items, "createElement") > 0);
    try std.testing.expectEqual(@as(usize, 0), rec.misuse);
}

test "init builds a server page that names an unusable size again and reports it" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "wide", "200x", "0x150", "infx150", "200x99999999" }) |attr| {
        var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
        defer rec.deinit();
        try servePage(gpa, &rec, phantom.Root.plain(textRoot), .{ .width = 200, .height = 150 }, attr);
        const app = try init(gpa, rec.ops(), phantom.Root.plain(textRoot), .{ .width = 200, .height = 150 }, 1.0, .path);
        defer app.deinit();
        try std.testing.expectEqual(phantom.FaultCode.hydrate_mismatch, app.sink.first.?.code);
        try std.testing.expect(logHas(rec.log.items, "clearChildren(1)"));
        try std.testing.expectEqual(@as(usize, 0), countOccurrences(rec.log.items, "firstChild("));
    }
}

test "a server page registers no font its sheet declares, and no data url for a later one" {
    const gpa = std.testing.allocator;
    const Fixture = struct {
        font: phantom.text.Font,

        fn build(b: *phantom.BuildContext, self: *@This()) phantom.Widget {
            return b.new(phantom.Text{ .text = "hi", .font = &self.font }).widget();
        }
    };
    // Fonts loaded from bytes have no url. A client-only page embeds them.
    var fixture: Fixture = .{ .font = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes) };
    defer fixture.font.deinit(gpa);
    const root = phantom.Root.of(Fixture, Fixture.build, &fixture);
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const size: phantom.LogicalSize = .{ .width = 200, .height = 150 };
    try servePage(gpa, &rec, root, size, "200x150");
    const app = try init(gpa, rec.ops(), root, size, 1.0, .path);
    defer app.deinit();
    try std.testing.expect(app.page.last != null);
    try std.testing.expectEqual(@as(usize, 1), app.fonts_seen_len);
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(rec.log.items, "addFont("));

    // A second load of the same file is the same face.
    var again = try phantom.text.Font.load(gpa, phantom.text.builtin.neuropol_bytes);
    defer again.deinit(gpa);
    var later_font = try phantom.text.Font.load(gpa, phantom.text.builtin.mesmerize_rg_bytes);
    defer later_font.deinit(gpa);
    const glyphs = [_]phantom.display_list.PositionedGlyph{.{ .cp = 'h', .x = 0, .y = 0 }};
    var same = try oneTextRun(gpa, &again, &glyphs);
    defer same.deinit(gpa);
    app.registerFonts(same);
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(rec.log.items, "addFont("));

    // A font that first shows on a later frame comes from the file the
    // server serves.
    var later = try oneTextRun(gpa, &later_font, &glyphs);
    defer later.deinit(gpa);
    app.registerFonts(later);
    var fam: [phantom.backend.dom_calls.family_len]u8 = undefined;
    var want: [128]u8 = undefined;
    const family = phantom.backend.dom_calls.fontFamily(&fam, &later_font);
    try std.testing.expect(logHas(rec.log.items, try std.fmt.bufPrint(&want, "addFont({s},url(\"/fonts/{s}.otf\") format(\"opentype\"))", .{ family, family })));
    try std.testing.expectEqual(@as(usize, 0), countOccurrences(rec.log.items, "data:"));
}

/// Shows "wide" or "narrow" by the width it reads in build.
const WidthLabel = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        pub fn build(_: *State, b: *phantom.BuildContext) anyerror!phantom.Widget {
            const narrow = phantom.MediaQuery.of(b).size.width < 500;
            return b.new(phantom.Text{ .text = if (narrow) "narrow" else "wide" }).widget();
        }
    };
    pub fn widget(self: *const WidthLabel) phantom.Widget {
        return phantom.StatefulWidget(WidthLabel, self);
    }
};

const width_label = WidthLabel{};

fn widthLabelRoot(_: *phantom.BuildContext) phantom.Widget {
    return width_label.widget();
}

test "a resize rebuilds a widget that reads the width in its build" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(widthLabelRoot), .{ .width = 800, .height = 300 }, 1.0, .path);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, ",wide)"));

    app.resize(.{ .width = 320, .height = 300 }, 1.0);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, ",narrow)"));
}

/// One label at dpr 1 and two at dpr 2, so a frame at the wrong dpr has
/// another shape than the server page.
const DprLabels = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        pub fn build(_: *State, b: *phantom.BuildContext) anyerror!phantom.Widget {
            const one = b.new(phantom.Text{ .text = "1x" }).widget();
            if (phantom.MediaQuery.of(b).dpr < 2) return one;
            const two = b.new(phantom.Text{ .text = "2x" }).widget();
            return b.new(phantom.Column(.{ .children = b.newSlice(phantom.Widget, &.{ one, two }) })).widget();
        }
    };
    pub fn widget(self: *const DprLabels) phantom.Widget {
        return phantom.StatefulWidget(DprLabels, self);
    }
};

const dpr_labels = DprLabels{};

fn dprLabelsRoot(_: *phantom.BuildContext) phantom.Widget {
    return dpr_labels.widget();
}

test "the hydration frame is at the server dpr, and the real dpr then patches the page" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const size: phantom.LogicalSize = .{ .width = 200, .height = 150 };
    try servePage(gpa, &rec, phantom.Root.plain(dprLabelsRoot), size, "200x150");
    try rec.addAttribute(rec.ops().body, "data-phantom-dpr", "1");
    const app = try init(gpa, rec.ops(), phantom.Root.plain(dprLabelsRoot), size, 2.0, .path);
    defer app.deinit();

    try std.testing.expectEqual(@as(?phantom.FaultSink.Fault, null), app.sink.first);
    try std.testing.expect(app.page.last != null);
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, "createElement"));
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, ",2x)"));
    try std.testing.expect(!logHas(rec.log.items, "clearChildren(1)"));
}

var fake_scheme: []const u8 = "dark";

fn fakeReadSetting(_: *anyopaque, key: []const u8, buf: []u8) phantom.SettingsError!?[]const u8 {
    if (!std.mem.eql(u8, key, "color-scheme")) return null;
    @memcpy(buf[0..fake_scheme.len], fake_scheme);
    return buf[0..fake_scheme.len];
}

/// Shows the color scheme the host reports, or "none" when it reports none.
const SchemeLabel = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        pub fn build(_: *State, b: *phantom.BuildContext) anyerror!phantom.Widget {
            var buf: [16]u8 = undefined;
            const found = b.owner.platform.readSetting("color-scheme", &buf) catch null;
            const name = if (found) |s| b.arena.dupe(u8, s) catch "none" else "none";
            return b.new(phantom.Text{ .text = name }).widget();
        }
    };
    pub fn widget(self: *const SchemeLabel) phantom.Widget {
        return phantom.StatefulWidget(SchemeLabel, self);
    }
};

const scheme_label = SchemeLabel{};

fn schemeLabelRoot(_: *phantom.BuildContext) phantom.Widget {
    return scheme_label.widget();
}

test "the web platform answers a setting read through the host hook" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.read_setting = fakeReadSetting;
    fake_scheme = "light";
    const app = try init(gpa, ops, phantom.Root.plain(schemeLabelRoot), .{ .width = 200, .height = 100 }, 1.0, .path);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, ",light)"));
}

test "settingsChanged rebuilds a widget that reads the color scheme" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    var ops = rec.ops();
    ops.read_setting = fakeReadSetting;
    fake_scheme = "light";
    const app = try init(gpa, ops, phantom.Root.plain(schemeLabelRoot), .{ .width = 200, .height = 100 }, 1.0, .path);
    defer app.deinit();

    fake_scheme = "high-contrast";
    app.settingsChanged();
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, ",high-contrast)"));
}

test "a host with no setting hook keeps the tree as it was when settings change" {
    const gpa = std.testing.allocator;
    var rec = phantom.backend.dom_calls.Recorder{ .gpa = gpa };
    defer rec.deinit();
    const app = try init(gpa, rec.ops(), phantom.Root.plain(schemeLabelRoot), .{ .width = 200, .height = 100 }, 1.0, .path);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, ",none)"));

    app.settingsChanged();
    try std.testing.expectEqual(@as(usize, 1), countOccurrences(rec.log.items, ",none)"));
    try std.testing.expectEqual(@as(?phantom.FaultSink.Fault, null), app.sink.first);
}
