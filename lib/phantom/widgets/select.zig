//! A controlled single-selection dropdown that anchors to its trigger.
const std = @import("std");
const PopupAnchor = @import("popup_anchor.zig").PopupAnchor;
const phantom = @import("../../phantom.zig");

pub const Select = struct {
    pub const Option = phantom.Menu.Item;

    id: ?[]const u8 = null,
    label: []const u8,
    options: []const Option,
    selected: ?usize = null,
    placeholder: []const u8 = "Choose an option",
    width: f32 = 200,
    enabled: bool = true,
    on_changed: *const fn (*anyopaque, usize) void,
    ctx: *anyopaque,

    pub fn widget(self: *const Select) phantom.Widget {
        return phantom.StatefulWidget(Select, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        config: Select = undefined,
        ready: bool = false,
        open: bool = false,
        can_open: bool = false,
        pending_selection: ?usize = null,
        automatic_id: [48]u8 = undefined,
        automatic_id_len: usize = 0,

        pub fn didUpdateWidget(self: *State, config: *const Select) !void {
            const gpa = self.base.gpa();
            const label = try gpa.dupe(u8, config.label);
            errdefer gpa.free(label);
            const placeholder = try gpa.dupe(u8, config.placeholder);
            errdefer gpa.free(placeholder);
            const id = if (config.id) |name| try gpa.dupe(u8, name) else null;
            errdefer if (id) |name| gpa.free(name);
            const options = try gpa.alloc(Option, config.options.len);
            var count: usize = 0;
            errdefer {
                freeOptions(gpa, options[0..count]);
                gpa.free(options);
            }
            var has_enabled_option = false;
            for (config.options, options) |option, *dest| {
                const option_label = try gpa.dupe(u8, option.label);
                errdefer gpa.free(option_label);
                dest.* = .{
                    .label = option_label,
                    .enabled = option.enabled,
                    .id = if (option.id) |name| try gpa.dupe(u8, name) else null,
                };
                count += 1;
                has_enabled_option = has_enabled_option or option.enabled;
            }
            self.dispose();
            self.config = config.*;
            self.config.label = label;
            self.config.placeholder = placeholder;
            self.config.id = id;
            self.config.options = options;
            self.ready = true;
            self.can_open = config.enabled and has_enabled_option;
            if (!self.can_open) self.open = false;
            if (self.pending_selection) |index| {
                self.pending_selection = null;
                if (config.selected == index and index < options.len) {
                    phantom.semantics.announce(self.base.element.owner, options[index].label) catch {
                        self.base.sink().report(.oom, "could not announce selected option");
                    };
                }
            }
        }

        pub fn initState(self: *State, config: *const Select) !void {
            self.automatic_id_len = (try std.fmt.bufPrint(&self.automatic_id, "phantom-select-{x}", .{@intFromPtr(self.base.element)})).len;
            try self.didUpdateWidget(config);
        }

        pub fn dispose(self: *State) void {
            if (!self.ready) return;
            const gpa = self.base.gpa();
            gpa.free(self.config.label);
            gpa.free(self.config.placeholder);
            if (self.config.id) |id| gpa.free(id);
            freeOptions(gpa, self.config.options);
            gpa.free(self.config.options);
        }

        fn freeOptions(gpa: std.mem.Allocator, options: []const Option) void {
            for (options) |option| {
                gpa.free(option.label);
                if (option.id) |id| gpa.free(id);
            }
        }

        fn triggerId(self: *const State) []const u8 {
            return self.config.id orelse self.automatic_id[0..self.automatic_id_len];
        }

        fn show(ctx: *anyopaque) void {
            const self: *State = @ptrCast(@alignCast(ctx));
            if (!self.can_open or self.open) return;
            const owner = self.base.element.owner;
            if (owner.focus) |focus| _ = focus.focusById(self.triggerId());
            self.pending_selection = null;
            self.open = true;
            phantom.markNeedsBuild(self);
        }

        fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            if (event.keysym != .down and event.keysym != .up) return false;
            show(ctx);
            return true;
        }

        fn dismiss(ctx: *anyopaque) void {
            const self: *State = @ptrCast(@alignCast(ctx));
            self.open = false;
            phantom.markNeedsBuild(self);
        }

        fn choose(ctx: *anyopaque, index: usize) void {
            const self: *State = @ptrCast(@alignCast(ctx));
            if (!self.open or index >= self.config.options.len or !self.config.options[index].enabled) return;
            dismiss(self);
            if (self.config.selected == index) return;
            self.pending_selection = index;
            self.config.on_changed(self.config.ctx, index);
        }

        pub fn build(self: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const selected = if (self.config.selected) |index|
                if (index < self.config.options.len) index else null
            else
                null;
            const value = if (selected) |index| self.config.options[index].label else self.config.placeholder;
            const button = b.new(phantom.Button{
                .id = self.triggerId(),
                .variant = .secondary,
                .radius = theme.shape.s,
                .enabled = self.can_open,
                .on_tap = show,
                .on_key = key,
                .ctx = self,
                .select_trigger = .{ .label = self.config.label, .value = value, .expanded = self.open },
                .child = b.new(phantom.Row(.{
                    .gap = 12,
                    .cross = .center,
                    .children = b.newSlice(phantom.Widget, &.{
                        b.new(phantom.Flexible{
                            .fit = .tight,
                            .child = b.new(phantom.Text{ .text = value, .size = theme.typography.label, .wrap = true }).widget(),
                        }).widget(),
                        b.new(phantom.Icon{ .id = .chevron_down, .size = 14 }).widget(),
                    }),
                })).widget(),
            }).widget();
            const trigger = b.new(phantom.SizedBox{ .width = self.config.width, .child = button }).widget();
            const list = if (self.open) b.new(phantom.SizedBox{
                .width = @max(248, self.config.width),
                .child = b.new(phantom.DecoratedBox{
                    .color = theme.color(.surface_high),
                    .elevation = .e3,
                    .radius = theme.shape.l,
                    .blur = theme.surface_blur,
                    .child = b.new(phantom.Padding{
                        .insets = .all(16),
                        .child = b.new(phantom.ScrollView{
                            .keyboard_navigation = false,
                            .shrink_wrap = true,
                            .child = b.new(phantom.Menu{
                                .label = self.config.label,
                                .items = self.config.options,
                                .selection = .{ .index = selected },
                                .on_select = choose,
                                .on_dismiss = dismiss,
                                .ctx = self,
                            }).widget(),
                        }).widget(),
                    }).widget(),
                }).widget(),
            }).widget() else null;
            return b.new(PopupAnchor{ .trigger = trigger, .panel = list, .anchor_id = self.triggerId(), .dismiss = dismiss, .ctx = self }).widget();
        }
    };
};

test "Select separates focused options from the committed value and restores the trigger" {
    const Fixture = struct {
        pub const State = struct {
            base: phantom.StateBase = .{},
            selected: ?usize = 1,
            changes: usize = 0,

            fn changed(ctx: *anyopaque, index: usize) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.selected = index;
                self.changes += 1;
                phantom.markNeedsBuild(self);
            }

            pub fn build(self: *@This(), b: *phantom.BuildContext) !phantom.Widget {
                return b.new(Select{
                    .id = "frequency",
                    .label = "Frequency",
                    .options = &.{
                        .{ .label = "Hourly", .enabled = false },
                        .{ .label = "Daily" },
                        .{ .label = "Weekly" },
                    },
                    .selected = self.selected,
                    .on_changed = changed,
                    .ctx = self,
                }).widget();
            }
        };
    };
    const config: Fixture = .{};
    var h = try phantom.testing.mount(std.testing.allocator, phantom.StatefulWidget(Fixture, &config));
    defer h.deinit();
    const state: *Fixture.State = @ptrCast(@alignCast(h.root.state.?));
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("frequency"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try h.pump();
    try h.collectFocus();
    try h.pump();
    const open_nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(open_nodes);
    for (open_nodes) |node| {
        if (node.focused) {
            try std.testing.expectEqualStrings("Daily", node.properties.name);
            try std.testing.expectEqual(phantom.semantics.Role.option, node.properties.role);
            try std.testing.expectEqual(true, node.properties.selected.?);
            break;
        }
    } else return error.NoFocusedOption;

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .escape }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("frequency", h.focus.focusedId() orelse return error.FocusWasNotRestored);
    try std.testing.expectEqual(@as(?usize, 1), state.selected);
    try std.testing.expectEqual(@as(usize, 0), state.changes);

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .end }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(?usize, 2), state.selected);
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    try std.testing.expectEqualStrings("Weekly", h.owner.announcement.message);
    try std.testing.expectEqualStrings("frequency", h.focus.focusedId() orelse return error.FocusWasNotRestored);
}

/// Opens a Select under `data`, or the default theme when null, and counts
/// the backdrop blurs of the frame.
fn openMenuBlurs(data: ?*const phantom.theme.ThemeData) !usize {
    const Fixture = struct {
        pub const State = struct {
            base: phantom.StateBase = .{},

            fn changed(_: *anyopaque, _: usize) void {}

            pub fn build(self: *@This(), b: *phantom.BuildContext) !phantom.Widget {
                return b.new(Select{
                    .id = "frequency",
                    .label = "Frequency",
                    .options = &.{ .{ .label = "Daily" }, .{ .label = "Weekly" } },
                    .selected = 0,
                    .on_changed = changed,
                    .ctx = self,
                }).widget();
            }
        };
    };
    const config: Fixture = .{};
    const select = phantom.StatefulWidget(Fixture, &config);
    var themed: phantom.Theme = undefined;
    const root = if (data) |d| blk: {
        themed = .{ .data = d, .child = select };
        break :blk themed.widget();
    } else select;
    var h = try phantom.testing.mount(std.testing.allocator, root);
    defer h.deinit();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("frequency"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try h.pump();
    var blurs: usize = 0;
    var menu = false;
    const surface = (data orelse phantom.theme.defaultTheme(h.owner)).color(.surface_high);
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .backdrop_blur => blurs += 1,
        .rrect => |r| if (std.meta.eql(r.color, surface)) {
            menu = true;
        },
        else => {},
    };
    try std.testing.expect(menu);
    return blurs;
}

test "the default theme draws no backdrop blur behind an open Select menu" {
    try std.testing.expectEqual(@as(usize, 0), try openMenuBlurs(null));
}

test "a theme with surface_blur draws one backdrop blur behind an open Select menu" {
    var sink = phantom.FaultSink{};
    var owner = phantom.BuildOwner{ .gpa = std.testing.allocator, .sink = &sink };
    defer owner.deinit();
    var custom = phantom.theme.defaultTheme(&owner).*;
    custom.surface_blur = 12;
    try std.testing.expectEqual(@as(usize, 1), try openMenuBlurs(&custom));
}
