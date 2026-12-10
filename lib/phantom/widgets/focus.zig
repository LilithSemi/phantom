// A widget that can hold the keyboard focus. This is the keyboard equivalent of
// `Listener`, which does the same job for the pointer.
//
// Named by the approved compositor design, which also names `KeyboardListener` and
// `TextField`. One key path serves the terminal, the compositor and a future text
// field, so nothing here may be terminal specific.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const testing = @import("../testing.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const RenderObject = phantom.RenderObject;
const Canvas = phantom.Canvas;
const Widget = phantom.Widget;
const Element = phantom.Element;
const BuildContext = phantom.BuildContext;
const FocusHandlers = phantom.FocusHandlers;
const input = phantom.input;

const RenderFocus = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    child: ?*RenderObject = null,
    handlers: FocusHandlers,
    /// The copy of the config's id that `handlers.id` points at.
    id: phantom.focus.OwnedId = .{},
    semantics_text: []u8 = &.{},
    tab_entry_id: ?*const fn (*anyopaque) ?[]const u8 = null,
    // User callbacks + ctx captured from the widget config.
    on_key: ?*const fn (*anyopaque, input.KeyEvent) bool,
    on_escape: ?*const fn (*anyopaque) void = null,
    on_text_input: ?*const fn (*anyopaque, input.TextInputEvent) bool,
    on_focus_change: ?*const fn (*anyopaque, bool) void,
    user_ctx: *anyopaque,
    autofocus: bool = false,
    enabled: bool = true,
    outline: ?Focus.Outline = null,
    focused: bool = false,
    scale: f32 = 1,

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderFocus = @fieldParentPtr("base", base);
        self.scale = c.scale;
        if (self.child) |ch| return ch.layout(c);
        return c.constrain(geom.PhysicalSize.zero);
    }
    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderFocus = @fieldParentPtr("base", base);
        if (self.child) |ch| try ch.paint(cv, offset);
        if (self.enabled and self.focused) {
            if (self.outline) |outline| {
                try cv.strokeRRect(geom.PhysicalRect.fromOriginSize(offset, base.size), outline.radius * self.scale, outline.width * self.scale, outline.color);
            }
        }
    }
    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderFocus = @fieldParentPtr("base", base);
        self.id.deinit(gpa);
        gpa.free(self.semantics_text);
        gpa.destroy(self);
    }
    fn adopt(base: *RenderObject, child: ?*RenderObject) void {
        const self: *RenderFocus = @fieldParentPtr("base", base);
        self.child = child;
    }
    // Thunks routing the installed handlers to the user callbacks.
    fn keyThunk(ctx: *anyopaque, ev: input.KeyEvent) bool {
        const self: *RenderFocus = @ptrCast(@alignCast(ctx));
        if (ev.keysym == .escape and ev.action != .release) {
            if (self.on_escape) |close| {
                close(self.user_ctx);
                return true;
            }
        }
        if (self.on_key) |f| return f(self.user_ctx, ev);
        return false;
    }
    fn textInputThunk(ctx: *anyopaque, ev: input.TextInputEvent) bool {
        const self: *RenderFocus = @ptrCast(@alignCast(ctx));
        if (self.on_text_input) |f| return f(self.user_ctx, ev);
        return false;
    }
    fn focusChangeThunk(ctx: *anyopaque, focused: bool) void {
        const self: *RenderFocus = @ptrCast(@alignCast(ctx));
        self.focused = focused;
        if (self.on_focus_change) |f| f(self.user_ctx, focused);
    }
    fn available(ctx: *anyopaque) bool {
        const self: *RenderFocus = @ptrCast(@alignCast(ctx));
        return self.enabled;
    }

    fn tabEntryId(ctx: *anyopaque) ?[]const u8 {
        const self: *RenderFocus = @ptrCast(@alignCast(ctx));
        return self.tab_entry_id.?(self.user_ctx);
    }
};

pub const Focus = struct {
    pub const Outline = struct { color: geom.Color, radius: f32, width: f32 };

    child: Widget,
    outline: ?Outline = null,
    /// Constrain traversal to this subtree while it is the topmost modal.
    modal: bool = false,
    /// Optional accessibility properties. Referenced strings must live until
    /// the next update or unmount.
    semantics: ?phantom.semantics.Properties = null,
    /// Whether this node can be selected by focus traversal or by id.
    enabled: bool = true,
    /// Accept explicit focus requests without adding a Tab stop.
    programmatic_only: bool = false,
    accepts_text_input: bool = false,
    /// Requests focus when this widget first mounts, or when this property
    /// changes from false to true. It does not reassert focus on every rebuild.
    autofocus: bool = false,
    /// Return true when the key was used. An unused key falls through to the focus
    /// traversal rules, which is how Tab keeps working inside a focusable widget.
    on_key: ?*const fn (ctx: *anyopaque, ev: input.KeyEvent) bool = null,
    on_escape: ?*const fn (*anyopaque) void = null,
    on_text_input: ?*const fn (ctx: *anyopaque, ev: input.TextInputEvent) bool = null,
    on_focus_change: ?*const fn (ctx: *anyopaque, focused: bool) void = null,
    ctx: *anyopaque = undefined,
    /// The name `FocusManager.focusById` moves the focus here by. Null leaves the
    /// node reachable through Tab only. The text is copied on mount, so a caller may
    /// build it in the frame arena. Keep it unique inside one tree: the first node
    /// in tree order answers to a name two nodes share.
    id: ?[]const u8 = null,
    /// Treat all focusable descendants as a single Tab stop.
    tab_group: bool = false,
    /// Prefer this descendant when entering the group by Tab.
    tab_entry_id: ?*const fn (*anyopaque) ?[]const u8 = null,

    const vtable = Widget.VTable{ .mount = mount, .update = update };
    pub fn widget(self: *const Focus) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn installSemantics(ro: *RenderFocus, config: ?phantom.semantics.Properties) !void {
        var properties = config;
        var storage: []u8 = &.{};
        if (properties) |*p| {
            var unused: []const u8 = "";
            const strings = [_]*[]const u8{
                &p.name,                                        &p.description, &p.error_message, &p.value,
                if (p.range) |*range| &range.text else &unused,
            };
            var length: usize = 0;
            for (strings) |string| length = try std.math.add(usize, length, string.len);
            storage = try ro.gpa.alloc(u8, length);
            var remaining = storage;
            for (strings) |string| {
                const text = remaining[0..string.len];
                @memcpy(text, string.*);
                remaining = remaining[string.len..];
                string.* = text;
            }
        }
        ro.gpa.free(ro.semantics_text);
        ro.semantics_text = storage;
        ro.base.semantics = properties;
    }

    fn install(ro: *RenderFocus, self: *const Focus) !void {
        try installSemantics(ro, self.semantics);
        try ro.id.set(ro.gpa, self.id);
        const autofocus = self.autofocus and self.enabled;
        const request_autofocus = autofocus and !ro.autofocus;
        const pending_autofocus = self.enabled and (ro.handlers.autofocus_pending or request_autofocus);
        ro.autofocus = autofocus;
        ro.enabled = self.enabled;
        ro.outline = self.outline;
        ro.on_key = self.on_key;
        ro.on_escape = self.on_escape;
        ro.on_text_input = self.on_text_input;
        ro.on_focus_change = self.on_focus_change;
        ro.user_ctx = self.ctx;
        ro.tab_entry_id = self.tab_entry_id;
        ro.handlers = .{
            .ctx = ro,
            .modal = self.modal,
            .sequential = !self.programmatic_only,
            .programmatic = self.programmatic_only,
            .tab_group = self.tab_group,
            .tab_last = if (self.tab_group) ro.handlers.tab_last else null,
            .tab_entry_id = if (self.tab_entry_id != null) RenderFocus.tabEntryId else null,
            .modal_return = ro.handlers.modal_return,
            .accepts_text_input = self.accepts_text_input and self.enabled,
            .autofocus_pending = pending_autofocus,
            .on_key = if (self.on_key != null or self.on_escape != null) RenderFocus.keyThunk else null,
            .on_text_input = if (self.on_text_input != null) RenderFocus.textInputThunk else null,
            .on_focus_change = RenderFocus.focusChangeThunk,
            .available = RenderFocus.available,
            .id = ro.id.text,
            .node = &ro.base,
        };
        ro.base.focus = &ro.handlers;
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const Focus = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const ro = try gpa.create(RenderFocus);
        ro.* = .{ .base = .{ .layoutFn = RenderFocus.layoutFn, .paintFn = RenderFocus.paintFn, .destroyFn = RenderFocus.destroyFn, .adoptChildFn = RenderFocus.adopt }, .gpa = gpa, .handlers = .{ .ctx = undefined }, .on_key = null, .on_text_input = null, .on_focus_change = null, .user_ctx = undefined };
        install(ro, self) catch |e| {
            ro.base.destroy(gpa);
            return e;
        };
        const el = gpa.create(Element) catch |e| {
            ro.base.destroy(gpa);
            return e;
        };
        el.* = .{ .owner = bctx.owner, .parent = parent, .vtable = &vtable, .type_name = @typeName(Focus), .render_object = &ro.base, .depth = phantom.widget.depthOf(parent) };
        errdefer el.deinit(gpa);
        el.child = try el.updateChild(null, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
        return el;
    }
    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const Focus = @ptrCast(@alignCast(ptr));
        const ro: *RenderFocus = @fieldParentPtr("base", el.render_object.?);
        try install(ro, self);
        el.child = try el.updateChild(el.child, self.child, bctx);
        ro.base.adoptChild(if (el.child) |c| c.renderObject() else null);
    }
};

test "a Focus widget registers one focus node in the tree order" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var f = Focus{ .child = leaf.widget() };
    var h = try testing.mount(gpa, f.widget());
    defer h.deinit();

    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    try mgr.collect(gpa, h.root);
    try std.testing.expectEqual(@as(usize, 1), mgr.order.items.len);
}

test "a Focus widget delivers keys to its callback only while it holds the focus" {
    const gpa = std.testing.allocator;
    const Seen = struct {
        var count: u32 = 0;
        fn onKey(_: *anyopaque, _: phantom.input.KeyEvent) bool {
            count += 1;
            return true;
        }
    };
    Seen.count = 0;

    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var f = Focus{ .child = leaf.widget(), .on_key = Seen.onKey };
    var h = try testing.mount(gpa, f.widget());
    defer h.deinit();

    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    try mgr.collect(gpa, h.root);

    // Nothing is focused yet, so the callback must not fire.
    _ = mgr.dispatch(.{ .keysym = phantom.input.Keysym.fromCodepoint('x') });
    try std.testing.expectEqual(@as(u32, 0), Seen.count);

    mgr.focusNext();
    _ = mgr.dispatch(.{ .keysym = phantom.input.Keysym.fromCodepoint('x') });
    try std.testing.expectEqual(@as(u32, 1), Seen.count);
}

test "two Focus widgets collect in the order they appear in the tree" {
    const gpa = std.testing.allocator;
    var leaf_a = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0) };
    var leaf_b = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 1, 0) };
    var first = Focus{ .child = leaf_a.widget() };
    var second = Focus{ .child = leaf_b.widget() };
    var children = [_]phantom.Widget{ first.widget(), second.widget() };
    var column = phantom.Column(.{ .children = &children });
    var h = try testing.mount(gpa, column.widget());
    defer h.deinit();

    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    try mgr.collect(gpa, h.root);
    try std.testing.expectEqual(@as(usize, 2), mgr.order.items.len);

    // Tab order follows the tree, which is the order a reader sees the widgets in.
    mgr.focusNext();
    const one = mgr.current.?;
    mgr.focusNext();
    try std.testing.expect(mgr.current != one);
}

test "autofocus is consumed once and does not steal focus on later collections" {
    const gpa = std.testing.allocator;
    var leaf_a = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0) };
    var leaf_b = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 1, 0) };
    var first = Focus{ .id = "search", .autofocus = true, .child = leaf_a.widget() };
    var second = Focus{ .id = "result", .child = leaf_b.widget() };
    var children = [_]phantom.Widget{ first.widget(), second.widget() };
    var column = phantom.Column(.{ .children = &children });
    var h = try testing.mount(gpa, column.widget());
    defer h.deinit();

    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    try mgr.collect(gpa, h.root);
    try std.testing.expectEqualStrings("search", mgr.focusedId().?);

    try std.testing.expect(mgr.focusById("result"));
    try mgr.collect(gpa, h.root);
    try std.testing.expectEqualStrings("result", mgr.focusedId().?);
}

test "an id reaches one named Focus widget and its keys, whatever the Tab order says" {
    const gpa = std.testing.allocator;
    const Seen = struct {
        var first: u32 = 0;
        var second: u32 = 0;
        fn onFirst(_: *anyopaque, _: phantom.input.KeyEvent) bool {
            first += 1;
            return true;
        }
        fn onSecond(_: *anyopaque, _: phantom.input.KeyEvent) bool {
            second += 1;
            return true;
        }
    };
    Seen.first = 0;
    Seen.second = 0;

    var leaf_a = phantom.ColoredBox{ .color = phantom.Color.rgb(1, 0, 0) };
    var leaf_b = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 1, 0) };
    var prompt = Focus{ .id = "prompt", .child = leaf_a.widget(), .on_key = Seen.onFirst };
    var results = Focus{ .id = "results", .child = leaf_b.widget(), .on_key = Seen.onSecond };
    var children = [_]phantom.Widget{ prompt.widget(), results.widget() };
    var column = phantom.Column(.{ .children = &children });
    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    var h = try testing.mount(gpa, column.widget());
    defer h.deinit();
    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);

    // "results" is second in the Tab order, so a click on it cannot be expressed as
    // a number of Tab presses without the application counting the tree itself.
    try std.testing.expect(mgr.focusById("results"));
    _ = mgr.dispatch(.{ .keysym = phantom.input.Keysym.fromCodepoint('x') });
    try std.testing.expectEqual(@as(u32, 0), Seen.first);
    try std.testing.expectEqual(@as(u32, 1), Seen.second);

    try std.testing.expect(mgr.focusById("prompt"));
    _ = mgr.dispatch(.{ .keysym = phantom.input.Keysym.fromCodepoint('x') });
    try std.testing.expectEqual(@as(u32, 1), Seen.first);
    try std.testing.expectEqual(@as(u32, 1), Seen.second);
}

test "a Focus widget copies its id, so an id built for one frame still answers later" {
    const gpa = std.testing.allocator;
    var scratch: [16]u8 = undefined;
    const built = try std.fmt.bufPrint(&scratch, "row-{d}", .{3});

    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var f = Focus{ .id = built, .child = leaf.widget() };
    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    var h = try testing.mount(gpa, f.widget());
    defer h.deinit();
    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);

    // The frame loop resets the arena a config was built in before the next key
    // arrives. Overwriting the source stands in for that.
    @memset(&scratch, 'z');
    try std.testing.expect(mgr.focusById("row-3"));
    try std.testing.expectEqualStrings("row-3", mgr.focusedId().?);
}

test "currentNode on a focused Focus widget is that widget's own render object" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var f = Focus{ .id = "only", .child = leaf.widget() };
    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    var h = try testing.mount(gpa, f.widget());
    defer h.deinit();
    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);

    try std.testing.expect(mgr.focusById("only"));
    // This is what `ScrollController.showChild` is handed to bring the focused node
    // into view, so it has to be the node's own render object and not its child's.
    try std.testing.expect(mgr.currentNode() == h.root.render_object.?);
}

test "a rebuilt Focus widget answers to its new id and no longer to the old one" {
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var before = Focus{ .id = "old", .child = leaf.widget() };
    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    var h = try testing.mount(gpa, before.widget());
    defer h.deinit();
    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);
    try std.testing.expect(mgr.focusById("old"));

    var bctx = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    var after = Focus{ .id = "new", .child = leaf.widget() };
    try after.widget().update(h.root, &bctx);
    try mgr.collect(gpa, h.root);

    try std.testing.expect(mgr.focusById("new"));
    try std.testing.expect(!mgr.focusById("old"));
}

test "unmounting a focused Focus widget removes it from the manager" {
    // Element.deinit must call forgetFocus, or the manager keeps a pointer into
    // freed memory and the next key dereferences it.
    const gpa = std.testing.allocator;
    var leaf = phantom.ColoredBox{ .color = phantom.Color.rgb(0, 0, 1) };
    var f = Focus{ .child = leaf.widget() };
    var h = try testing.mount(gpa, f.widget());

    var mgr = phantom.FocusManager{};
    defer mgr.deinit(gpa);
    h.owner.focus = &mgr;
    try mgr.collect(gpa, h.root);
    mgr.focusNext();
    try std.testing.expect(mgr.current != null);

    h.deinit();
    try std.testing.expect(mgr.current == null);
    try std.testing.expectEqual(@as(usize, 0), mgr.order.items.len);
}

test "Focus owns semantic text after the build memory is reused" {
    const box = phantom.ColoredBox{ .color = .{} };
    var label = "A row".*;
    var detail = "Description".*;
    const widget = Focus{
        .semantics = .{ .role = .group, .name = &label, .description = &detail },
        .child = box.widget(),
    };
    var h = try testing.mount(std.testing.allocator, widget.widget());
    defer h.deinit();
    @memset(&label, 'x');
    @memset(&detail, 'x');
    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    try std.testing.expectEqualStrings("A row", nodes[0].properties.name);
    try std.testing.expectEqualStrings("Description", nodes[0].properties.description);
}
