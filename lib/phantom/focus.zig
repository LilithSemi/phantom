const std = @import("std");

test "collect finds the focusable render objects in tree order" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);

    var tree = try testTree(gpa, &.{ &h1, &h2 });
    defer tree.deinit(gpa);

    try m.collect(gpa, tree.root);
    try std.testing.expectEqual(@as(usize, 2), m.order.items.len);
    try std.testing.expect(m.order.items[0] == &h1);
    try std.testing.expect(m.order.items[1] == &h2);
}

test "focusNext moves forward and wraps at the end" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);

    try std.testing.expect(m.current == null);
    m.focusNext();
    try std.testing.expect(m.current == &h1);
    m.focusNext();
    try std.testing.expect(m.current == &h2);
    m.focusNext();
    try std.testing.expect(m.current == &h1); // wrapped
}

test "focusPrev moves backward and wraps at the start" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);

    m.focusPrev();
    try std.testing.expect(m.current == &h2); // wrapped from nothing to the last
    m.focusPrev();
    try std.testing.expect(m.current == &h1);
}

test "a focus change calls the leaving node and then the arriving node" {
    const gpa = std.testing.allocator;
    const Log = struct {
        var events: [4]bool = .{ false, false, false, false };
        fn a(_: *anyopaque, focused: bool) void {
            events[if (focused) 0 else 1] = true;
        }
        fn b(_: *anyopaque, focused: bool) void {
            events[if (focused) 2 else 3] = true;
        }
    };
    var dummy: u8 = 0;
    var h1 = FocusHandlers{ .ctx = &dummy, .on_focus_change = Log.a };
    var h2 = FocusHandlers{ .ctx = &dummy, .on_focus_change = Log.b };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);

    m.focusNext(); // h1 gains focus
    try std.testing.expect(Log.events[0]);
    m.focusNext(); // h1 loses it and h2 gains it
    try std.testing.expect(Log.events[1]);
    try std.testing.expect(Log.events[2]);
}

test "the focused node sees every key, including Tab" {
    // The focused node gets first refusal, so a text field can insert a tab and a
    // dialog can take Escape. Only what it refuses reaches the traversal rules.
    const gpa = std.testing.allocator;
    const Greedy = struct {
        var saw: ?input.Keysym = null;
        fn onKey(_: *anyopaque, ev: input.KeyEvent) bool {
            saw = ev.keysym;
            return true; // consumes everything
        }
    };
    var dummy: u8 = 0;
    var h1 = FocusHandlers{ .ctx = &dummy, .on_key = Greedy.onKey };
    var h2 = FocusHandlers{ .ctx = &dummy };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext(); // current is h1

    Greedy.saw = null;
    try std.testing.expect(m.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqual(@as(?input.Keysym, .tab), Greedy.saw);
    // It consumed Tab, so the focus did not move.
    try std.testing.expect(m.current == &h1);
}

test "arrows respect the scroll axis, child key handling, and scope boundaries" {
    const Child = struct {
        fn onKey(_: *anyopaque, ev: input.KeyEvent) bool {
            return ev.keysym == .right;
        }
    };
    const gpa = std.testing.allocator;
    var dummy: u8 = 0;
    var scope = FocusHandlers{ .ctx = &dummy, .arrow_navigation = .horizontal };
    var first = FocusHandlers{ .ctx = &dummy, .parent = &scope, .on_key = Child.onKey };
    var skipped = FocusHandlers{ .ctx = &dummy, .parent = &scope, .sequential = false };
    var last = FocusHandlers{ .ctx = &dummy, .parent = &scope };
    var outside = FocusHandlers{ .ctx = &dummy };
    var manager: FocusManager = .{};
    defer manager.deinit(gpa);
    try manager.order.appendSlice(gpa, &.{ &scope, &first, &skipped, &last, &outside });

    try std.testing.expect(manager.focusNode(&scope));
    try std.testing.expect(manager.dispatch(.{ .keysym = .right }));
    try std.testing.expect(manager.current == &first);
    try std.testing.expect(manager.dispatch(.{ .keysym = .right }));
    try std.testing.expect(manager.current == &first);
    try std.testing.expect(!manager.dispatch(.{ .keysym = .down }));
    first.on_key = null;
    try std.testing.expect(manager.dispatch(.{ .keysym = .right }));
    try std.testing.expect(manager.current == &last);
    try std.testing.expect(manager.dispatch(.{ .keysym = .right }));
    try std.testing.expect(manager.current == &last);
    try std.testing.expect(manager.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(manager.current == &outside);
}

test "a key the focused node refuses falls through to the traversal rules" {
    const gpa = std.testing.allocator;
    const Picky = struct {
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            return false; // consumes nothing
        }
    };
    var dummy: u8 = 0;
    var h1 = FocusHandlers{ .ctx = &dummy, .on_key = Picky.onKey };
    var h2 = FocusHandlers{ .ctx = &dummy };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext(); // current is h1

    try std.testing.expect(m.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(m.current == &h2);
}

test "a node with no key handler still lets Tab move the focus" {
    const gpa = std.testing.allocator;
    var dummy: u8 = 0;
    var h1 = FocusHandlers{ .ctx = &dummy };
    var h2 = FocusHandlers{ .ctx = &dummy };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext();

    try std.testing.expect(m.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(m.current == &h2);
}

test "an ordinary key with no focused node is not consumed" {
    const gpa = std.testing.allocator;
    var m = FocusManager{};
    defer m.deinit(gpa);
    try std.testing.expect(!m.dispatch(.{ .keysym = input.Keysym.fromCodepoint('x') }));
}

test "forget removes a node and clears it from the current slot" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext(); // current is h1

    m.forget(&h1);
    try std.testing.expect(m.current == null);
    try std.testing.expectEqual(@as(usize, 1), m.order.items.len);
    // A dispatch after the removal must not reach the freed handlers.
    try std.testing.expect(!m.dispatch(.{ .keysym = input.Keysym.fromCodepoint('x') }));
}

test "a release does not move the focus" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext();

    _ = m.dispatch(.{ .keysym = .tab, .action = .release });
    try std.testing.expect(m.current == &h1); // a release must not advance twice
}

test "a repeat does move the focus, so holding Tab keeps moving" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext();

    _ = m.dispatch(.{ .keysym = .tab, .action = .repeat });
    try std.testing.expect(m.current == &h2);
}

test "escape reaches a listener when no node is focused" {
    // A `KeyboardListener` closing a window on Escape must work even when nothing
    // holds the focus, which is the common case for a global shortcut.
    const gpa = std.testing.allocator;
    const Listener = struct {
        fn onKey(_: *anyopaque, ev: input.KeyEvent) bool {
            return ev.keysym == .escape;
        }
    };
    var dummy: u8 = 0;
    var l = FocusHandlers{ .ctx = &dummy, .on_key = Listener.onKey };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.listeners.append(gpa, &l);

    try std.testing.expect(m.dispatch(.{ .keysym = .escape }));
}

test "the shortcut listeners are consulted last, after the tab traversal rule" {
    const gpa = std.testing.allocator;
    const Listener = struct {
        var fired = false;
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            fired = true;
            return true;
        }
    };
    Listener.fired = false;
    var dummy: u8 = 0;
    var h1 = FocusHandlers{ .ctx = &dummy };
    var l = FocusHandlers{ .ctx = &dummy, .on_key = Listener.onKey };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.listeners.append(gpa, &l);
    m.focusNext(); // current is h1, which has no on_key of its own

    // Tab is a traversal rule and must claim the key before a listener ever sees it.
    try std.testing.expect(m.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(!Listener.fired);
}

test "a key release reaches every listener release callback and no on_key" {
    const gpa = std.testing.allocator;
    const Listener = struct {
        var released: u32 = 0;
        var pressed: u32 = 0;
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            pressed += 1;
            return true;
        }
        fn onRelease(_: *anyopaque, ev: input.KeyEvent) void {
            if (ev.action == .release) released += 1;
        }
    };
    Listener.released = 0;
    Listener.pressed = 0;
    var dummy: u8 = 0;
    var a = FocusHandlers{ .ctx = &dummy, .on_key = Listener.onKey, .on_key_release = Listener.onRelease };
    var b = FocusHandlers{ .ctx = &dummy, .on_key_release = Listener.onRelease };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.listeners.append(gpa, &a);
    try m.listeners.append(gpa, &b);

    const w = input.Keysym.fromCodepoint('w');
    try std.testing.expect(!m.dispatch(.{ .keysym = w, .action = .release }));
    try std.testing.expectEqual(@as(u32, 2), Listener.released);
    try std.testing.expectEqual(@as(u32, 0), Listener.pressed);
}

test "forget drops a listener so a later key does not reach freed memory" {
    const gpa = std.testing.allocator;
    var dummy: u8 = 0;
    var l = FocusHandlers{ .ctx = &dummy, .on_key = struct {
        fn f(_: *anyopaque, _: input.KeyEvent) bool {
            return true;
        }
    }.f };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.listeners.append(gpa, &l);
    try std.testing.expect(m.dispatch(.{ .keysym = input.Keysym.fromCodepoint('q') }));

    m.forget(&l);
    try std.testing.expectEqual(@as(usize, 0), m.listeners.items.len);
    try std.testing.expect(!m.dispatch(.{ .keysym = input.Keysym.fromCodepoint('q') }));
}

test "focusNode jumps to a chosen node rather than the next one in the order" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var h2 = FocusHandlers{ .ctx = undefined };
    var h3 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    try m.order.append(gpa, &h3);
    m.focusNext(); // current is h1

    try std.testing.expect(m.focusNode(&h3));
    try std.testing.expect(m.current == &h3);
    // The jump must leave the traversal consistent: Tab from h3 wraps to h1.
    m.focusNext();
    try std.testing.expect(m.current == &h1);
}

test "focusNode tells the caller a node outside the order was not focused" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined };
    var stranger = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    m.focusNext();

    try std.testing.expect(!m.focusNode(&stranger));
    // An unmounted or unavailable target must not take the focus away from h1.
    try std.testing.expect(m.current == &h1);
}

test "focusNode announces the arrival to the node it moved the focus to" {
    const gpa = std.testing.allocator;
    const Watch = struct {
        var gained: bool = false;
        fn onChange(_: *anyopaque, focused: bool) void {
            if (focused) gained = true;
        }
    };
    Watch.gained = false;
    var dummy: u8 = 0;
    var h1 = FocusHandlers{ .ctx = &dummy };
    var h2 = FocusHandlers{ .ctx = &dummy, .on_focus_change = Watch.onChange };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext(); // current is h1

    try std.testing.expect(m.focusNode(&h2));
    // A button that draws a focus ring only learns it is focused from this call.
    try std.testing.expect(Watch.gained);
}

test "focusById reaches a node by name and reports the name back" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined, .id = "prompt" };
    var h2 = FocusHandlers{ .ctx = undefined, .id = "results" };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);

    try std.testing.expect(m.focusById("results"));
    try std.testing.expect(m.current == &h2);
    try std.testing.expectEqualStrings("results", m.focusedId().?);
}

test "focusById matches on the id text and not on the slice address" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined, .id = "prompt" };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);

    // A caller builds the id at runtime, so it is a different slice with the same
    // bytes. Comparing addresses would silently never match.
    var built: [6]u8 = "prompt".*;
    try std.testing.expect(m.focusById(&built));
    try std.testing.expect(m.current == &h1);
}

test "focusById leaves the focus where it is when no node carries the id" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined, .id = "prompt" };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);
    m.focusNext(); // current is h1

    try std.testing.expect(!m.focusById("missing"));
    try std.testing.expect(m.current == &h1);
    // A node with no id must not answer to an empty name either.
    try std.testing.expect(!m.focusById(""));
    try std.testing.expect(m.current == &h1);
}

test "focusById takes the first of two nodes that share an id" {
    const gpa = std.testing.allocator;
    var h1 = FocusHandlers{ .ctx = undefined, .id = "row" };
    var h2 = FocusHandlers{ .ctx = undefined, .id = "row" };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);

    try std.testing.expect(m.focusById("row"));
    try std.testing.expect(m.current == &h1);
}

test "currentNode hands back the render object under the focused node" {
    const gpa = std.testing.allocator;
    var ro = RenderObject{ .layoutFn = noLayout, .paintFn = noPaint };
    var h1 = FocusHandlers{ .ctx = undefined, .node = &ro };
    var h2 = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);
    try m.order.append(gpa, &h1);
    try m.order.append(gpa, &h2);

    try std.testing.expect(m.currentNode() == null); // nothing focused yet
    m.focusNext();
    try std.testing.expect(m.currentNode() == &ro);
    m.focusNext(); // h2 supplied no render object
    try std.testing.expect(m.currentNode() == null);
}

test "collect names the nearest focusable ancestor of every node" {
    const gpa = std.testing.allocator;
    var outer = FocusHandlers{ .ctx = undefined };
    var inner = FocusHandlers{ .ctx = undefined };
    var m = FocusManager{};
    defer m.deinit(gpa);

    // testTree chains the elements, so outer encloses inner.
    var tree = try testTree(gpa, &.{ &outer, &inner });
    defer tree.deinit(gpa);
    try m.collect(gpa, tree.root);

    try std.testing.expect(outer.parent == null);
    try std.testing.expect(inner.parent == &outer);
}

test "collect skips an unavailable node when it names an ancestor" {
    const gpa = std.testing.allocator;
    const Gone = struct {
        fn no(_: *anyopaque) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    var outer = FocusHandlers{ .ctx = &dummy };
    var middle = FocusHandlers{ .ctx = &dummy, .available = Gone.no };
    var inner = FocusHandlers{ .ctx = &dummy };
    var m = FocusManager{};
    defer m.deinit(gpa);

    var tree = try testTree(gpa, &.{ &outer, &middle, &inner });
    defer tree.deinit(gpa);
    try m.collect(gpa, tree.root);

    // A disabled node is not in the order, so a key must not bubble into it. The
    // link has to skip past it to the nearest node the manager still holds.
    try std.testing.expectEqual(@as(usize, 2), m.order.items.len);
    try std.testing.expect(inner.parent == &outer);
}

test "a key the focused node refuses reaches its focusable ancestor" {
    const gpa = std.testing.allocator;
    const Ancestor = struct {
        var saw: ?input.Keysym = null;
        fn onKey(_: *anyopaque, ev: input.KeyEvent) bool {
            saw = ev.keysym;
            return true;
        }
    };
    const Picky = struct {
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            return false;
        }
    };
    Ancestor.saw = null;
    var dummy: u8 = 0;
    var outer = FocusHandlers{ .ctx = &dummy, .on_key = Ancestor.onKey };
    var inner = FocusHandlers{ .ctx = &dummy, .on_key = Picky.onKey };
    var m = FocusManager{};
    defer m.deinit(gpa);

    var tree = try testTree(gpa, &.{ &outer, &inner });
    defer tree.deinit(gpa);
    try m.collect(gpa, tree.root);
    try std.testing.expect(m.focusNode(&inner));

    // This is a text field inside a scroll view: the field ignores Page Down and
    // the view around it scrolls.
    try std.testing.expect(m.dispatch(.{ .keysym = .page_down }));
    try std.testing.expectEqual(@as(?input.Keysym, .page_down), Ancestor.saw);
    // Bubbling must not move the focus.
    try std.testing.expect(m.current == &inner);
}

test "a key the focused node uses never reaches its ancestor" {
    const gpa = std.testing.allocator;
    const Ancestor = struct {
        var fired = false;
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            fired = true;
            return true;
        }
    };
    const Greedy = struct {
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            return true;
        }
    };
    Ancestor.fired = false;
    var dummy: u8 = 0;
    var outer = FocusHandlers{ .ctx = &dummy, .on_key = Ancestor.onKey };
    var inner = FocusHandlers{ .ctx = &dummy, .on_key = Greedy.onKey };
    var m = FocusManager{};
    defer m.deinit(gpa);

    var tree = try testTree(gpa, &.{ &outer, &inner });
    defer tree.deinit(gpa);
    try m.collect(gpa, tree.root);
    try std.testing.expect(m.focusNode(&inner));

    try std.testing.expect(m.dispatch(.{ .keysym = .page_down }));
    try std.testing.expect(!Ancestor.fired);
}

test "Tab traverses instead of bubbling, so an ancestor cannot trap the user" {
    const gpa = std.testing.allocator;
    const Ancestor = struct {
        var fired = false;
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            fired = true;
            return true; // would swallow every key it is offered
        }
    };
    Ancestor.fired = false;
    var dummy: u8 = 0;
    var outer = FocusHandlers{ .ctx = &dummy, .on_key = Ancestor.onKey };
    var inner = FocusHandlers{ .ctx = &dummy };
    var m = FocusManager{};
    defer m.deinit(gpa);

    var tree = try testTree(gpa, &.{ &outer, &inner });
    defer tree.deinit(gpa);
    try m.collect(gpa, tree.root);
    try std.testing.expect(m.focusNode(&inner));

    try std.testing.expect(m.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(!Ancestor.fired);
    // Tab wrapped from the last node back to the first.
    try std.testing.expect(m.current == &outer);
}

test "bubbling stops at the first ancestor that uses the key" {
    const gpa = std.testing.allocator;
    const Log = struct {
        var order: [3]u8 = .{ 0, 0, 0 };
        var next: usize = 0;
        fn record(tag: u8, use: bool) bool {
            order[next] = tag;
            next += 1;
            return use;
        }
        fn top(_: *anyopaque, _: input.KeyEvent) bool {
            return record('t', true);
        }
        fn middle(_: *anyopaque, _: input.KeyEvent) bool {
            return record('m', true);
        }
        fn leaf(_: *anyopaque, _: input.KeyEvent) bool {
            return record('l', false);
        }
    };
    Log.next = 0;
    Log.order = .{ 0, 0, 0 };
    var dummy: u8 = 0;
    var top = FocusHandlers{ .ctx = &dummy, .on_key = Log.top };
    var middle = FocusHandlers{ .ctx = &dummy, .on_key = Log.middle };
    var leaf = FocusHandlers{ .ctx = &dummy, .on_key = Log.leaf };
    var m = FocusManager{};
    defer m.deinit(gpa);

    var tree = try testTree(gpa, &.{ &top, &middle, &leaf });
    defer tree.deinit(gpa);
    try m.collect(gpa, tree.root);
    try std.testing.expect(m.focusNode(&leaf));

    try std.testing.expect(m.dispatch(.{ .keysym = .page_down }));
    // Innermost first, and the outermost ancestor never runs.
    try std.testing.expectEqual(@as(usize, 2), Log.next);
    try std.testing.expectEqual(@as(u8, 'l'), Log.order[0]);
    try std.testing.expectEqual(@as(u8, 'm'), Log.order[1]);
}

test "forget cuts the parent link so a key cannot bubble into a freed ancestor" {
    const gpa = std.testing.allocator;
    const Ancestor = struct {
        var fired = false;
        fn onKey(_: *anyopaque, _: input.KeyEvent) bool {
            fired = true;
            return true;
        }
    };
    Ancestor.fired = false;
    var dummy: u8 = 0;
    var outer = FocusHandlers{ .ctx = &dummy, .on_key = Ancestor.onKey };
    var inner = FocusHandlers{ .ctx = &dummy };
    var m = FocusManager{};
    defer m.deinit(gpa);

    var tree = try testTree(gpa, &.{ &outer, &inner });
    defer tree.deinit(gpa);
    try m.collect(gpa, tree.root);
    try std.testing.expect(m.focusNode(&inner));

    // Element.deinit calls this just before the ancestor's render object is freed.
    m.forget(&outer);
    try std.testing.expect(inner.parent == null);
    try std.testing.expect(!m.dispatch(.{ .keysym = .page_down }));
    try std.testing.expect(!Ancestor.fired);
}

test "OwnedId keeps its own copy, so the caller's buffer can be reused" {
    const gpa = std.testing.allocator;
    var id = OwnedId{};
    defer id.deinit(gpa);

    var scratch: [6]u8 = "prompt".*;
    try id.set(gpa, &scratch);
    // A frame loop resets the arena a widget config was built in. Overwriting the
    // source stands in for that.
    @memset(&scratch, 'z');
    try std.testing.expectEqualStrings("prompt", id.text.?);
}

test "OwnedId reuses the copy when the id text has not changed" {
    const gpa = std.testing.allocator;
    var id = OwnedId{};
    defer id.deinit(gpa);

    try id.set(gpa, "prompt");
    const first = id.text.?.ptr;
    var same: [6]u8 = "prompt".*;
    try id.set(gpa, &same);
    // A settled tree rebuilds every frame, so an allocation per frame per node is
    // the difference between quiet and churning.
    try std.testing.expect(id.text.?.ptr == first);

    try id.set(gpa, "results");
    try std.testing.expect(id.text.?.ptr != first);
    try std.testing.expectEqualStrings("results", id.text.?);
}

test "OwnedId releases the copy when the id is taken away" {
    const gpa = std.testing.allocator;
    var id = OwnedId{};
    defer id.deinit(gpa);

    try id.set(gpa, "prompt");
    try id.set(gpa, null);
    // The allocator in this test reports a leak if the copy survived.
    try std.testing.expect(id.text == null);
}

// Keyboard focus. The pointer path installs `PointerHandlers` on a render object and
// hit tests the tree to find them. Focus is the same shape with a list instead of a
// hit test: the order is the pre-order walk of the element tree, which is the order
// a reader sees the widgets in, and that is what a Tab key should follow.
const input = @import("input.zig");
const widget = @import("widget.zig");
const render_object = @import("render_object.zig");
const Element = widget.Element;
const Widget = widget.Widget;
const RenderObject = render_object.RenderObject;

/// Installed on a render object that accepts the keyboard. The context is explicit
/// because a Zig function pointer cannot close over state, which is the same reason
/// `PointerHandlers` carries one.
pub const FocusHandlers = struct {
    ctx: *anyopaque,
    /// Keep this handler in the ancestry for bubbling and revealing children
    /// while omitting it from the traversal order's selectable stops.
    sequential: bool = true,
    /// Accept explicit focus requests while remaining outside Tab traversal.
    programmatic: bool = false,
    modal: bool = false,
    modal_return: ?*FocusHandlers = null,
    /// True when this node accepts committed text from an input method. Platform
    /// hosts use this to decide whether focusing it should open a virtual keyboard.
    accepts_text_input: bool = false,
    /// A one-shot request consumed by the next collection pass. Widgets retain
    /// this bit across ordinary rebuilds so autofocus cannot steal focus back.
    autofocus_pending: bool = false,
    /// Returns true when the key was used. A key this handler refuses continues
    /// through the rest of `dispatch`, which ends at the focusable ancestors and the
    /// shortcut listeners.
    on_key: ?*const fn (ctx: *anyopaque, ev: input.KeyEvent) bool = null,
    /// Called for every key release, on listeners only. A release never moves the
    /// focus and is never used, so there is no return value.
    on_key_release: ?*const fn (ctx: *anyopaque, ev: input.KeyEvent) void = null,
    on_text_input: ?*const fn (ctx: *anyopaque, ev: input.TextInputEvent) bool = null,
    on_focus_change: ?*const fn (ctx: *anyopaque, focused: bool) void = null,
    /// Reveal a rectangle in this scrolling node's unscrolled content space.
    reveal_child: ?*const fn (ctx: *anyopaque, rect: @import("geometry.zig").PhysicalRect) bool = null,
    /// Use unmodified arrows to traverse this scope's descendants in tree order.
    arrow_navigation: ?enum { vertical, horizontal, both } = null,
    /// Treat this subtree as one Tab stop, returning to its last focused child.
    tab_group: bool = false,
    tab_last: ?*FocusHandlers = null,
    tab_entry_id: ?*const fn (*anyopaque) ?[]const u8 = null,
    /// Returns false when this handler is temporarily unavailable, for example a
    /// disabled button, and must be skipped by `collect`. Null means always
    /// available. Checked fresh on every `collect`, which runs after every rebuild,
    /// so a widget that flips its own enabled state between rebuilds needs no extra
    /// bookkeeping: the next collect just sees the new answer. Shared by `order` and
    /// `listeners`, so a future disabled `TextField` uses the same field.
    available: ?*const fn (ctx: *anyopaque) bool = null,
    /// The name an application moves the focus to this node by. Null leaves the node
    /// reachable through Tab only. The slice must stay valid for as long as the
    /// handlers do, so a widget that takes an id from its config keeps a copy of it
    /// in `OwnedId`: a config is rebuilt from a scratch arena that the frame loop
    /// resets before the next key arrives.
    id: ?[]const u8 = null,
    /// The render object these handlers sit on. It turns the focused node into a
    /// rectangle, which is what `ScrollController.showChild` needs to bring the node
    /// into view. Null when the installing widget did not supply it.
    node: ?*RenderObject = null,
    /// Filled by collect so spatial navigation can locate a focused widget.
    element: ?*Element = null,
    /// The nearest focusable ancestor. Filled in by `collect` from the element tree,
    /// so a widget must never set it: an install that did would be overwritten by
    /// the next collect anyway. `dispatch` walks this chain to offer a refused key
    /// to what encloses the focused node.
    parent: ?*FocusHandlers = null,
};

/// A focus id that a render object owns. A widget config is rebuilt every frame,
/// usually into a scratch arena that the frame loop resets, so handlers that
/// borrowed the config's slice would read freed memory on the next key. The copy is
/// replaced only when the id text changes, which leaves a settled tree allocating
/// nothing per frame.
pub const OwnedId = struct {
    text: ?[]const u8 = null,

    pub fn set(self: *OwnedId, gpa: std.mem.Allocator, id: ?[]const u8) !void {
        const want = id orelse {
            self.deinit(gpa);
            return;
        };
        if (self.text) |have| {
            if (std.mem.eql(u8, have, want)) return;
        }
        // Copy before releasing the old text, so a failed allocation leaves the
        // node with the id it already answered to instead of no id at all.
        const copy = try gpa.dupe(u8, want);
        self.deinit(gpa);
        self.text = copy;
    }

    pub fn deinit(self: *OwnedId, gpa: std.mem.Allocator) void {
        if (self.text) |t| gpa.free(t);
        self.text = null;
    }
};

pub const FocusManager = struct {
    order: std.ArrayList(*FocusHandlers) = .empty,
    current: ?*FocusHandlers = null,
    reveal_pending: bool = false,
    active_modal: ?*FocusHandlers = null,
    pending_restore: ?*FocusHandlers = null,
    requested_focus: OwnedId = .{},
    requested_reveal: OwnedId = .{},
    reveal_requested: bool = false,
    tooltip: ?*@import("widgets/tooltip.zig").Tooltip = null,
    popup_anchor: ?@import("geometry.zig").PhysicalRect = null,
    /// Widgets that see the keys nothing else used. Collected by the same tree walk
    /// that fills `order`, and consulted last.
    listeners: std.ArrayList(*FocusHandlers) = .empty,

    pub fn deinit(self: *FocusManager, gpa: std.mem.Allocator) void {
        self.order.deinit(gpa);
        self.listeners.deinit(gpa);
        self.requested_focus.deinit(gpa);
        self.requested_reveal.deinit(gpa);
        self.* = undefined;
    }

    /// Rebuild the traversal order from the tree. Called after a build pass, because
    /// a rebuild can add or remove focusable nodes, and because a node can flip its
    /// own `available` answer (e.g. a button's `enabled` field) between rebuilds
    /// with no separate notification.
    pub fn collect(self: *FocusManager, gpa: std.mem.Allocator, root: *Element) !void {
        self.order.clearRetainingCapacity();
        self.listeners.clearRetainingCapacity();
        try walk(gpa, root, &self.order, &self.listeners, null);
        var modal: ?*FocusHandlers = null;
        for (self.order.items) |handler| {
            if (handler.modal) modal = handler;
        }
        if (modal != self.active_modal) {
            if (self.active_modal) |previous| {
                if (!previous.modal or self.indexOf(previous) == null) {
                    self.pending_restore = previous.modal_return;
                    previous.modal_return = null;
                }
            }
            if (modal) |opened| {
                if (opened.modal_return == null and self.pending_restore == null) opened.modal_return = self.current;
            }
            self.active_modal = modal;
        }
        // The focused node may have been removed from the tree, or turned itself
        // unavailable, by the rebuild that preceded this. Either way it is gone from
        // `order` now. The render object is still alive here (an unmount instead goes
        // through `forget`, which is called before the render object is freed), so it
        // is safe to fire `on_focus_change(false)` through `setCurrent`, which lets a
        // widget like `RenderButton` clear its own `focused` flag instead of leaving
        // a stale ring waiting for it if it becomes available again.
        if (self.current) |c| {
            var still_there = false;
            for (self.order.items) |h| {
                if (h == c) still_there = true;
            }
            if (!still_there or (!c.sequential and !c.programmatic) or !self.inActiveModal(c)) self.setCurrent(null);
        }
        if (self.pending_restore) |restore| {
            self.pending_restore = null;
            _ = self.focusNode(restore);
        }
        for (self.order.items) |h| {
            if (!h.autofocus_pending or !h.sequential or !self.inActiveModal(h)) continue;
            h.autofocus_pending = false;
            self.setCurrent(h);
            break;
        }
        if (self.requested_focus.text) |id| {
            _ = self.focusById(id);
            self.requested_focus.deinit(gpa);
        }
        if (modal != null and self.current == null) self.focusNext();
    }

    /// `enclosing` is the nearest focusable ancestor found so far. Only a node that
    /// reaches `out` becomes an ancestor for the subtree below it, so every parent
    /// link points at a node the manager still holds, and `forget` has one list to
    /// clear a freed node out of.
    fn walk(
        gpa: std.mem.Allocator,
        el: *Element,
        out: *std.ArrayList(*FocusHandlers),
        listeners: *std.ArrayList(*FocusHandlers),
        enclosing: ?*FocusHandlers,
    ) !void {
        if (el.inert) return;
        var inner = if (el.detached_focus) null else enclosing;
        if (el.render_object) |ro| {
            if (ro.focus) |h| {
                if (isAvailable(h)) {
                    h.parent = enclosing;
                    h.element = el;
                    try out.append(gpa, h);
                    inner = h;
                }
            }
            if (ro.key_listener) |h| if (isAvailable(h)) try listeners.append(gpa, h);
        }
        if (el.child) |c| try walk(gpa, c, out, listeners, inner);
        for (el.children.items) |c| try walk(gpa, c, out, listeners, inner);
    }

    fn isAvailable(h: *FocusHandlers) bool {
        return if (h.available) |f| f(h.ctx) else true;
    }

    pub fn focusNext(self: *FocusManager) void {
        self.move(1);
    }

    pub fn focusPrev(self: *FocusManager) void {
        self.move(-1);
    }

    fn move(self: *FocusManager, step: i32) void {
        if (self.order.items.len == 0) return;
        const count: i32 = @intCast(self.order.items.len);
        const boundary: i32 = if (step > 0) -1 else 0;
        var index = if (self.current) |c| self.indexOf(c) orelse boundary else boundary;
        const current_group = if (self.current) |c| self.tabGroup(c) else null;
        for (0..@intCast(count)) |_| {
            index = @mod(index + step, count);
            const candidate = self.order.items[@intCast(index)];
            if (!candidate.sequential or candidate == self.active_modal or !self.inActiveModal(candidate)) continue;
            if (self.tabGroup(candidate)) |group| {
                if (group == current_group) continue;
                self.setCurrent(self.tabEntry(group));
            } else self.setCurrent(candidate);
            return;
        }
        if (self.current == null) if (self.active_modal) |modal| self.setCurrent(modal);
    }

    fn tabGroup(self: *const FocusManager, handler: *FocusHandlers) ?*FocusHandlers {
        var group: ?*FocusHandlers = null;
        var cursor: ?*FocusHandlers = handler;
        while (cursor) |ancestor| : (cursor = ancestor.parent) {
            if (ancestor.tab_group) group = ancestor;
            if (ancestor == self.active_modal) break;
        }
        return group;
    }

    fn tabEntry(self: *FocusManager, group: *FocusHandlers) *FocusHandlers {
        const first = @as(usize, @intCast(self.indexOf(group).?)) + 1;
        if (group.tab_entry_id) |preferred| if (preferred(group.ctx)) |id| {
            for (self.order.items[first..]) |candidate| {
                if (!isWithin(candidate, group)) break;
                if (candidate.sequential and self.inActiveModal(candidate) and
                    std.mem.eql(u8, candidate.id orelse continue, id)) return candidate;
            }
        };
        if (group.tab_last) |last| {
            if (self.indexOf(last) != null and last.sequential and isWithin(last, group) and self.inActiveModal(last)) return last;
        }
        for (self.order.items[first..]) |candidate| {
            if (!isWithin(candidate, group)) break;
            if (candidate.sequential and candidate != self.active_modal and self.inActiveModal(candidate)) return candidate;
        }
        return group;
    }

    fn inActiveModal(self: *const FocusManager, handler: *FocusHandlers) bool {
        const modal = self.active_modal orelse return true;
        return isWithin(handler, modal);
    }

    fn isWithin(handler: *FocusHandlers, scope: *FocusHandlers) bool {
        var cursor: ?*FocusHandlers = handler;
        while (cursor) |current| : (cursor = current.parent) {
            if (current == scope) return true;
        }
        return false;
    }

    fn moveWithin(self: *FocusManager, scope: *FocusHandlers, current: *FocusHandlers, ev: input.KeyEvent) bool {
        const axis = scope.arrow_navigation orelse return false;
        if (!ev.mods.none()) return false;
        const step: i32 = switch (ev.keysym) {
            .up => if (axis != .horizontal) -1 else return false,
            .down => if (axis != .horizontal) 1 else return false,
            .left => if (axis != .vertical) -1 else return false,
            .right => if (axis != .vertical) 1 else return false,
            else => return false,
        };
        var index = (self.indexOf(current) orelse return false) + step;
        while (index >= 0 and index < self.order.items.len) : (index += step) {
            const candidate = self.order.items[@intCast(index)];
            if (candidate == scope or !isWithin(candidate, scope)) break;
            if (!candidate.sequential or !self.inActiveModal(candidate)) continue;
            self.setCurrent(candidate);
            return true;
        }
        // At a scope edge, leave its focused descendant visible. A viewport
        // with focus of its own can still scroll when it has no next control.
        return current != scope;
    }

    /// Whether a control can receive interaction under the current modal.
    pub fn allowsInteraction(self: *const FocusManager, handler: ?*FocusHandlers) bool {
        if (self.active_modal == null) return true;
        return self.inActiveModal(handler orelse return false);
    }

    /// Focus the first or last available child in the active traversal scope.
    pub fn focusEdge(self: *FocusManager, last: bool) void {
        var index: usize = 0;
        while (index < self.order.items.len) : (index += 1) {
            const candidate = self.order.items[if (last) self.order.items.len - 1 - index else index];
            if (!candidate.sequential or candidate == self.active_modal or !self.inActiveModal(candidate)) continue;
            self.setCurrent(candidate);
            return;
        }
        if (self.active_modal) |modal| self.setCurrent(modal);
    }

    fn indexOf(self: *FocusManager, h: *FocusHandlers) ?i32 {
        for (self.order.items, 0..) |item, i| {
            if (item == h) return @intCast(i);
        }
        return null;
    }

    fn setCurrent(self: *FocusManager, h: ?*FocusHandlers) void {
        if (self.current == h) return;
        if (self.current) |old| {
            if (old.on_focus_change) |f| f(old.ctx, false);
        }
        self.current = h;
        self.reveal_pending = h != null;
        if (h) |new| {
            var cursor = new.parent;
            while (cursor) |ancestor| : (cursor = ancestor.parent) {
                if (ancestor.tab_group) ancestor.tab_last = new;
            }
            if (new.on_focus_change) |f| f(new.ctx, true);
        }
    }

    /// Paint once to settle absolute widget positions. A focus change can
    /// then scroll its ancestors, in which case the submitted frame is
    /// repainted with the new offsets.
    pub fn paint(self: *FocusManager, root: *RenderObject, canvas: *@import("canvas.zig").Canvas) !void {
        return self.paintWithPopup(root, canvas, null);
    }

    pub fn paintWithPopup(self: *FocusManager, root: *RenderObject, canvas: *@import("canvas.zig").Canvas, popup: ?@import("BuildOwner.zig").Popup) !void {
        canvas.tooltip = null;
        try root.paint(canvas, .zero);
        if (popup) |layer| {
            canvas.tooltip = null;
            if (layer.anchor_id) |id| {
                const placement = @import("widgets/anchored_panel.zig");
                const panel = layer.element.renderObject() orelse return;
                const margin = placement.margins(root.size, layer.scale);
                const size = panel.layout(.{
                    .max_width = root.size.width - 2 * margin.x,
                    .max_height = root.size.height - 2 * margin.y,
                    .scale = layer.scale,
                });
                const anchor = self.boundsById(id);
                const origin = placement.position(.fromOriginSize(.zero, root.size), anchor, size, layer.scale);
                if (!std.meta.eql(self.popup_anchor, anchor)) {
                    self.popup_anchor = anchor;
                    layer.element.owner.repaint = true;
                }
                const start = canvas.list.primitives.items.len;
                try panel.paint(canvas, origin);
                if (self.revealFocused()) {
                    canvas.list.primitives.shrinkRetainingCapacity(start);
                    canvas.tooltip = null;
                    try panel.paint(canvas, origin);
                }
                return self.paintTooltip(canvas, root.size);
            }
            self.reveal_pending = false;
            const panel = layer.element.renderObject() orelse return;
            const size = panel.layout(.{ .max_width = root.size.width, .max_height = root.size.height, .scale = layer.scale });
            const y = if (layer.position.y + size.height <= root.size.height) layer.position.y else layer.position.y - size.height;
            try panel.paint(canvas, .{
                .x = std.math.clamp(layer.position.x, 0, @max(0, root.size.width - size.width)),
                .y = std.math.clamp(y, 0, @max(0, root.size.height - size.height)),
            });
            return self.paintTooltip(canvas, root.size);
        }
        self.popup_anchor = null;
        if (self.revealFocused()) {
            canvas.clear();
            try root.paint(canvas, .zero);
        }
        return self.paintTooltip(canvas, root.size);
    }

    fn paintTooltip(self: *FocusManager, canvas: *@import("canvas.zig").Canvas, size: @import("geometry.zig").PhysicalSize) !void {
        const request = canvas.tooltip;
        if (self.tooltip) |previous| {
            if (request == null or previous != request.?.tooltip) previous.pointerMoved(null);
        }
        self.tooltip = if (request) |value| value.tooltip else null;
        if (request) |value| try value.tooltip.paint(canvas, size, value.anchor);
    }

    fn revealFocused(self: *FocusManager) bool {
        var changed = false;
        if (self.reveal_pending) {
            self.reveal_pending = false;
            if (self.current) |focused| changed = revealNode(focused);
        }
        if (self.reveal_requested) {
            self.reveal_requested = false;
            const id = self.requested_reveal.text.?;
            for (self.order.items) |handler| {
                if (self.inActiveModal(handler) and std.mem.eql(u8, handler.id orelse continue, id)) {
                    changed = revealNode(handler) or changed;
                    break;
                }
            }
        }
        return changed;
    }

    fn revealNode(focused: *FocusHandlers) bool {
        const node = focused.node orelse return false;
        var rect = @import("geometry.zig").PhysicalRect.fromOriginSize(node.origin, node.size);
        var changed = false;
        var ancestor = focused.parent;
        while (ancestor) |handler| : (ancestor = handler.parent) {
            const reveal = handler.reveal_child orelse continue;
            const scroll = handler.node orelse continue;
            const offset = scroll.scroll_offset orelse continue;
            changed = reveal(handler.ctx, .{
                .x = rect.x - scroll.origin.x,
                .y = rect.y - scroll.origin.y,
                .width = rect.width,
                .height = rect.height,
            }) or changed;

            // The next viewport sees the visible part of this child after
            // accounting for the inner scroll. Do not ask the outer view to
            // reveal portions the inner viewport still clips.
            rect.x -= offset.x;
            rect.y -= offset.y;
            const right = @min(rect.x + rect.width, scroll.origin.x + scroll.size.width);
            const bottom = @min(rect.y + rect.height, scroll.origin.y + scroll.size.height);
            rect.x = @max(rect.x, scroll.origin.x);
            rect.y = @max(rect.y, scroll.origin.y);
            rect.width = right - rect.x;
            rect.height = bottom - rect.y;
            if (rect.width <= 0 or rect.height <= 0) break;
        }
        return changed;
    }

    pub fn clear(self: *FocusManager) void {
        self.setCurrent(null);
    }

    /// Move the focus to one chosen node. Returns false when the node is not in the
    /// traversal order, which is how an unmounted or unavailable node looks from
    /// here, and leaves the focus where it was. Tab order position is the wrong way
    /// to name a target, so this is what a click on a text field and a "focus the
    /// search box" command both go through.
    pub fn focusNode(self: *FocusManager, h: *FocusHandlers) bool {
        if ((!h.sequential and !h.programmatic) or self.indexOf(h) == null or !self.inActiveModal(h)) return false;
        self.setCurrent(h);
        return true;
    }

    /// Focus a destination after the next rebuild, including after a route change.
    pub fn requestFocusById(self: *FocusManager, gpa: std.mem.Allocator, id: []const u8) !void {
        try self.requested_focus.set(gpa, id);
    }

    /// Scroll a node into view on the next paint while leaving focus where it is.
    pub fn requestRevealById(self: *FocusManager, gpa: std.mem.Allocator, id: []const u8) !void {
        try self.requested_reveal.set(gpa, id);
        self.reveal_requested = true;
    }

    /// Move the focus to the node that carries `id`. Returns false when no available
    /// node carries it. An id an application repeats is a programmer error the
    /// manager cannot see, so the first match in tree order wins rather than the
    /// call failing: focusing the first of two search boxes is still better than
    /// focusing neither.
    pub fn focusById(self: *FocusManager, id: []const u8) bool {
        for (self.order.items) |h| {
            const have = h.id orelse continue;
            if (std.mem.eql(u8, have, id) and self.focusNode(h)) return true;
        }
        return false;
    }

    /// Bounds in view coordinates, including the displacement of enclosing scroll views.
    pub fn boundsById(self: *const FocusManager, id: []const u8) ?@import("geometry.zig").PhysicalRect {
        for (self.order.items) |handler| {
            if (!std.mem.eql(u8, handler.id orelse continue, id)) continue;
            const node = handler.node orelse continue;
            var origin = node.origin;
            var ancestor = handler.parent;
            while (ancestor) |parent| : (ancestor = parent.parent) {
                const scroll = parent.node orelse continue;
                const offset = scroll.scroll_offset orelse continue;
                origin.x -= offset.x;
                origin.y -= offset.y;
            }
            return .fromOriginSize(origin, node.size);
        }
        return null;
    }

    /// Restore focus to an explicit target when removing the current content.
    /// If the content owns an active modal, restore when that modal detaches.
    pub fn restoreById(self: *FocusManager, id: []const u8) bool {
        for (self.order.items) |handler| {
            const name = handler.id orelse continue;
            if (!std.mem.eql(u8, name, id) or (!handler.sequential and !handler.programmatic)) continue;
            if (self.focusNode(handler)) return true;
            const modal = self.active_modal orelse return false;
            modal.modal_return = handler;
            return true;
        }
        return false;
    }

    /// The id of the focused node. Null when nothing holds the focus or the node
    /// that does was given no id.
    pub fn focusedId(self: *const FocusManager) ?[]const u8 {
        const c = self.current orelse return null;
        return c.id;
    }

    pub fn acceptsTextInput(self: *const FocusManager) bool {
        const c = self.current orelse return false;
        return c.accepts_text_input;
    }

    pub fn dispatchTextInput(self: *FocusManager, ev: input.TextInputEvent) bool {
        const current = self.current orelse return false;
        const handler = current.on_text_input orelse return false;
        return handler(current.ctx, ev);
    }

    /// The render object under the focused node, for a caller that needs its
    /// rectangle. Null when nothing holds the focus or the installing widget
    /// supplied no render object.
    pub fn currentNode(self: *const FocusManager) ?*RenderObject {
        const c = self.current orelse return null;
        return c.node;
    }

    /// Offer `ev` to each focusable ancestor of the focused node, innermost first.
    /// Returns true when one of them used it.
    ///
    /// The chain is bounded by the length of the traversal order, because `collect`
    /// only ever names an ancestor that is in that order and no node is its own
    /// ancestor. The bound costs one comparison and removes any chance that a
    /// corrupted link spins the key loop forever.
    fn bubble(self: *FocusManager, ev: input.KeyEvent) bool {
        const c = self.current orelse return false;
        var next = c.parent;
        var hops: usize = 0;
        while (next) |anc| : (next = anc.parent) {
            if (hops >= self.order.items.len or !self.inActiveModal(anc)) return false;
            hops += 1;
            if (self.moveWithin(anc, c, ev)) return true;
            if (anc.on_key) |f| {
                if (f(anc.ctx, ev)) return true;
            }
        }
        return false;
    }

    /// Route one key, in four stages, and return true when a stage used it.
    ///
    ///   1. The focused node, because an application must be able to take a key the
    ///      manager would otherwise spend: a text field needs Tab to insert a tab,
    ///      and a dialog needs Escape to close itself.
    ///   2. The traversal rules, Tab and Escape.
    ///   3. The focusable ancestors of the focused node, innermost first. A key the
    ///      focused node refused usually belongs to what encloses it: the page keys
    ///      inside a text field belong to the scroll view around it, which is
    ///      otherwise unreachable while the field holds the focus.
    ///   4. The shortcut listeners, in tree order.
    ///
    /// The ancestors come after the traversal rules and not before, so that no
    /// ancestor can take Tab away from a user who is trying to leave. The cost is
    /// that an ancestor cannot define its own meaning for Tab or Escape. Escape is
    /// still swallowed by rule 2 whenever a node holds the focus, so an ancestor and
    /// a listener only see Escape when nothing is focused.
    ///
    /// Returns true when the key was used.
    pub fn dispatch(self: *FocusManager, ev: input.KeyEvent) bool {
        // A repeat moves focus, because holding Tab should keep moving. A release
        // must not, or every Tab would move twice. Only the listeners see it.
        if (ev.action == .release) {
            for (self.listeners.items) |l| {
                if (l.on_key_release) |f| f(l.ctx, ev);
            }
            return false;
        }
        if (ev.keysym == .escape) {
            if (self.tooltip) |tooltip| if (tooltip.dismiss()) return true;
        }

        if (self.active_modal) |modal| switch (ev.keysym) {
            .tab => {
                if (ev.mods.shift) self.focusPrev() else self.focusNext();
                return true;
            },
            .escape => {
                if (modal.on_key) |handle| _ = handle(modal.ctx, ev);
                return true;
            },
            else => {},
        };

        if (self.current) |c| {
            if (self.moveWithin(c, c, ev)) return true;
            if (c.on_key) |f| {
                if (f(c.ctx, ev)) return true;
            }
        }

        switch (ev.keysym) {
            .tab => {
                if (ev.mods.shift) self.focusPrev() else self.focusNext();
                return true;
            },
            .escape => {
                // Nothing to clear: the traversal rule declines and the key falls
                // through, so a listener can still close a window on Escape when no
                // widget holds the focus.
                if (self.current != null) {
                    self.clear();
                    return true;
                }
            },
            else => {},
        }

        if (self.bubble(ev)) return true;
        if (self.active_modal != null) return false;

        // Last: the shortcut listeners, in tree order. The first one that uses the
        // key ends the walk.
        for (self.listeners.items) |l| {
            if (l.on_key) |f| {
                if (f(l.ctx, ev)) return true;
            }
        }
        return false;
    }

    /// Drop `h` without calling any callback. `Element.deinit` calls this when a
    /// render object that carries these handlers is freed, so a later key can never
    /// reach freed memory. This mirrors `Dispatcher.forget`. `h` is only ever present
    /// in one of `order` and `listeners`, but both are checked so the caller does not
    /// need to know which kind of handler it is freeing.
    pub fn forget(self: *FocusManager, h: *FocusHandlers) void {
        if (self.current == h) {
            self.current = null;
            self.reveal_pending = false;
        }
        if (self.pending_restore == h) self.pending_restore = h.modal_return;
        if (self.active_modal == h) {
            self.active_modal = null;
            self.pending_restore = h.modal_return;
        }
        removeAll(&self.order, h);
        removeAll(&self.listeners, h);
        // A child of `h` outlives it whenever a subtree is rebuilt from the middle,
        // so the parent links have to be cut here as well. Without this the next key
        // would bubble from the surviving child into the freed ancestor.
        for (self.order.items) |item| {
            if (item.parent == h) item.parent = null;
            if (item.modal_return == h) item.modal_return = h.modal_return;
            if (item.tab_last == h) item.tab_last = null;
        }
    }

    /// Remove every occurrence of `h` from `list`. In practice `h` lives in only one
    /// of `order` and `listeners`, so calling this on the other is a no-op scan; no
    /// early exit on the caller's side, so the two calls in `forget` stay identical
    /// regardless of which list actually holds `h`.
    fn removeAll(list: *std.ArrayList(*FocusHandlers), h: *FocusHandlers) void {
        var i: usize = 0;
        while (i < list.items.len) {
            if (list.items[i] == h) {
                _ = list.orderedRemove(i);
                continue;
            }
            i += 1;
        }
    }
};

const TestTree = struct {
    root: *Element,
    objects: []RenderObject,

    fn deinit(self: *TestTree, gpa: std.mem.Allocator) void {
        // The elements are gpa owned by testTree, so free them the same way.
        gpa.free(self.objects);
        freeElement(gpa, self.root);
    }
};

fn freeElement(gpa: std.mem.Allocator, el: *Element) void {
    if (el.child) |c| freeElement(gpa, c);
    for (el.children.items) |c| freeElement(gpa, c);
    var e = el;
    e.children.deinit(gpa);
    gpa.destroy(e);
}

// A placeholder vtable for hand-built test elements. Never dispatched: these trees
// are walked directly, not mounted or updated.
const test_vtable = Widget.VTable{ .mount = undefined, .update = undefined };

/// Build a chain of elements, each holding one render object, and give the render
/// object at index i the handlers at index i.
fn testTree(gpa: std.mem.Allocator, handlers: []const *FocusHandlers) !TestTree {
    const objects = try gpa.alloc(RenderObject, handlers.len);
    errdefer gpa.free(objects);
    var root: ?*Element = null;
    var prev: ?*Element = null;
    var i: usize = 0;
    while (i < handlers.len) : (i += 1) {
        objects[i] = .{ .layoutFn = noLayout, .paintFn = noPaint, .focus = handlers[i] };
        const el = try gpa.create(Element);
        el.* = .{ .type_name = "test", .owner = undefined, .vtable = &test_vtable, .render_object = &objects[i] };
        if (root == null) root = el else prev.?.child = el;
        prev = el;
    }
    return .{ .root = root.?, .objects = objects };
}

fn noLayout(_: *RenderObject, c: @import("layout.zig").BoxConstraints) @import("geometry.zig").PhysicalSize {
    return c.constrain(.{ .width = 1, .height = 1 });
}

fn noPaint(_: *RenderObject, _: *@import("canvas.zig").Canvas, _: @import("geometry.zig").PhysicalOffset) anyerror!void {}
