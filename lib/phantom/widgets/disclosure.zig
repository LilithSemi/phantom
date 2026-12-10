//! A button that shows or hides an independently focusable subtree.
const std = @import("std");
const phantom = @import("../../phantom.zig");

pub const Disclosure = struct {
    label: []const u8,
    /// The builder and its context are retained while the disclosure is mounted.
    /// Its subtree is mounted only while expanded.
    content: phantom.NavigationScaffold.Builder,
    initially_expanded: bool = false,
    controller: ?*Controller = null,

    pub const Controller = struct {
        state: ?*State = null,

        pub fn expanded(self: *const Controller) bool {
            return if (self.state) |s| s.expanded else false;
        }

        /// Returns false while detached.
        pub fn setExpanded(self: *Controller, expanded_value: bool) bool {
            const s = self.state orelse return false;
            s.setExpanded(expanded_value);
            return true;
        }
    };

    pub fn widget(self: *const Disclosure) phantom.Widget {
        return phantom.StatefulWidget(Disclosure, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: phantom.focus.OwnedId = .{},
        content: phantom.NavigationScaffold.Builder = undefined,
        expanded: bool = false,
        controller: ?*Controller = null,
        relation_id: phantom.semantics.Id = 0,

        pub fn initState(s: *State, config: *const Disclosure) !void {
            try s.didUpdateWidget(config);
            const owner = s.base.element.owner;
            owner.next_semantics_id += 1;
            s.relation_id = owner.next_semantics_id;
            s.expanded = config.initially_expanded;
            owner.disclosure_revision +%= 1;
        }

        pub fn didUpdateWidget(s: *State, config: *const Disclosure) !void {
            try s.label.set(s.base.gpa(), config.label);
            s.content = config.content;
            s.attach(config.controller);
        }

        pub fn dispose(s: *State) void {
            s.attach(null);
            s.label.deinit(s.base.gpa());
            s.base.element.owner.disclosure_revision +%= 1;
        }

        fn attach(s: *State, controller: ?*Controller) void {
            if (s.controller) |previous| {
                if (previous.state == s) previous.state = null;
            }
            s.controller = controller;
            if (controller) |next| next.state = s;
        }

        fn toggleId(s: *const State, buffer: []u8) []const u8 {
            return std.fmt.bufPrint(buffer, "disclosure-{d}", .{s.relation_id}) catch unreachable;
        }

        fn restoreFocus(s: *State) void {
            const manager = s.base.element.owner.focus orelse return;
            const current = manager.current orelse return;
            var buffer: [32]u8 = undefined;
            const id = s.toggleId(&buffer);
            if (current.id) |current_id| {
                if (std.mem.eql(u8, current_id, id)) return;
            }
            var ancestor = current.element;
            while (ancestor) |element| : (ancestor = element.parent) {
                if (element == s.base.element) {
                    _ = manager.restoreById(id);
                    return;
                }
            }
        }

        fn setExpanded(s: *State, expanded_value: bool) void {
            if (s.expanded == expanded_value) return;
            if (!expanded_value) s.restoreFocus();
            s.expanded = expanded_value;
            s.base.element.owner.disclosure_revision +%= 1;
            phantom.markNeedsBuild(s);
        }

        fn activate(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.setExpanded(!s.expanded);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const label = s.label.text orelse "";
            var buffer: [32]u8 = undefined;
            const toggle = b.new(phantom.Button{
                .id = try b.arena.dupe(u8, s.toggleId(&buffer)),
                .variant = .text,
                .radius = theme.shape.m,
                .padding = .symmetric(14, 10),
                .disclosure = .{ .id = s.relation_id, .expanded = s.expanded },
                .on_tap = activate,
                .ctx = s,
                .child = b.new(phantom.Wrap(.{ .gap = 8, .cross = .center, .children = b.newSlice(phantom.Widget, &.{
                    b.new(phantom.Icon{
                        .id = if (s.expanded) .chevron_down else .chevron_right,
                        .size = 14,
                        .color = theme.color(.primary),
                    }).widget(),
                    b.new(phantom.Text{ .text = label, .wrap = true }).widget(),
                }) })).widget(),
            }).widget();
            const children = if (s.expanded)
                b.newSlice(phantom.Widget, &.{
                    toggle,
                    b.new(phantom.SlideIn{
                        .from = .{ .x = 0, .y = -8 },
                        .child = b.new(phantom.Focus{
                            .enabled = false,
                            .semantics = .{ .role = .group, .disclosure_id = s.relation_id },
                            .child = s.content.build(s.content.ctx, b),
                        }).widget(),
                    }).widget(),
                })
            else
                b.newSlice(phantom.Widget, &.{toggle});
            return b.new(phantom.Column(.{ .gap = 10, .children = children })).widget();
        }
    };
};

test "Disclosure unmounts hidden controls and restores only focus inside it" {
    const Content = struct {
        fn build(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            return b.new(phantom.Button{
                .id = "inside",
                .child = b.new(phantom.Text{ .text = "Inside" }).widget(),
            }).widget();
        }
    };
    var controller: Disclosure.Controller = .{};
    const disclosure: Disclosure = .{
        .label = "Details",
        .content = .{ .build = Content.build },
        .controller = &controller,
    };
    const text: phantom.Text = .{ .text = "Outside" };
    const outside: phantom.Button = .{ .id = "outside", .child = text.widget() };
    const column = phantom.Column(.{ .children = &.{ disclosure.widget(), outside.widget() } });
    var h = try phantom.testing.mount(std.testing.allocator, column.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(!controller.expanded());
    try std.testing.expect(!h.focus.focusById("inside"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.currentNode().?.semantics.?.expanded == true);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqualStrings("inside", h.focus.focusedId().?);
    try std.testing.expect(controller.setExpanded(false));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.currentNode().?.semantics.?.expanded == false);
    try std.testing.expect(!h.focus.focusById("inside"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqualStrings("outside", h.focus.focusedId().?);
    try std.testing.expect(controller.setExpanded(true));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(controller.setExpanded(false));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("outside", h.focus.focusedId().?);
    try h.expectNoFaults();
}

test "Disclosure restores its toggle after removing an active modal in its content" {
    const Content = struct {
        fn build(_: ?*anyopaque, b: *phantom.BuildContext) phantom.Widget {
            return b.new(phantom.Focus{
                .modal = true,
                .child = b.new(phantom.Button{
                    .id = "dialog-action",
                    .child = b.new(phantom.Text{ .text = "Dialog action" }).widget(),
                }).widget(),
            }).widget();
        }
    };
    var controller: Disclosure.Controller = .{};
    const disclosure: Disclosure = .{
        .label = "Details",
        .content = .{ .build = Content.build },
        .initially_expanded = true,
        .controller = &controller,
    };
    var h = try phantom.testing.mount(std.testing.allocator, disclosure.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("dialog-action", h.focus.focusedId().?);
    try std.testing.expect(controller.setExpanded(false));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.currentNode().?.semantics.?.expanded == false);
}
