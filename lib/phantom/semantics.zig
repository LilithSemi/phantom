//! The accessibility view of a mounted widget tree. A bridge consumes a
//! snapshot after layout and paint, and routes actions back by node ID.
const std = @import("std");
const geom = @import("geometry.zig");
const Element = @import("widget.zig").Element;
const FocusManager = @import("focus.zig").FocusManager;

pub const Id = u32;

pub const Announcement = struct {
    sequence: usize = 0,
    message: []const u8 = "",
};

/// Publish a polite status message without moving focus. The owner copies the
/// message. Multiple announcements before a backend update use the latest one.
pub fn announce(owner: *@import("BuildOwner.zig"), message: []const u8) !void {
    if (message.len == 0) return;
    const copy = try owner.gpa.dupe(u8, message);
    owner.gpa.free(owner.announcement.message);
    const next = owner.announcement.sequence +% 1;
    owner.announcement = .{ .sequence = if (next == 0) 1 else next, .message = copy };
    owner.repaint = true;
}
pub const Role = enum { group, button, switch_control, text_field, link, dialog, menu, menu_item, listbox, option, table, table_row, column_header, table_cell, heading, navigation, main, tab_list, tab, tab_panel, radio_group, radio_button, slider, separator, form, tree, tree_item };

pub const HeadingLevel = enum(u8) { h1 = 1, h2, h3, h4, h5, h6 };

pub const SortDirection = enum { none, ascending, descending };

pub const ColumnHeader = struct {
    index: usize,
    sort: ?SortDirection = null,
};

pub const Table = struct {
    rows: usize,
    /// Changes when row coordinates are remapped.
    revision: u64 = 0,
    row_visible: ?*const fn (*anyopaque, usize) bool = null,
    reveal_row: ?*const fn (*anyopaque, usize) bool = null,
    columns: usize,
    selected_at: ?*const fn (*anyopaque, usize) bool = null,
    set_row_selected: ?*const fn (*anyopaque, usize, bool) bool = null,
};

pub const Tab = struct {
    group: Id,
    index: usize,
    selected: bool = false,
};

pub const Radio = struct {
    index: usize,
    checked: bool,
};

pub const Range = struct {
    minimum: f64,
    maximum: f64,
    step: f64,
    current: f64,
    text: []const u8 = "",
};

pub const Properties = struct {
    role: Role,
    heading_level: HeadingLevel = .h1,
    tree_level: ?usize = null,
    name: []const u8 = "",
    description: []const u8 = "",
    error_message: []const u8 = "",
    /// Password fields leave value empty and advertise protected instead.
    value: []const u8 = "",
    disabled: bool = false,
    required: bool = false,
    checked: bool = false,
    radio_index: ?usize = null,
    expanded: ?bool = null,
    has_dialog: bool = false,
    current_date: bool = false,
    has_menu: bool = false,
    has_listbox: bool = false,
    multiselectable: bool = false,
    disclosure_id: ?Id = null,
    current_page: bool = false,
    multiline: bool = false,
    protected: bool = false,
    table: ?Table = null,
    row_index: ?usize = null,
    column_index: ?usize = null,
    header: ?ColumnHeader = null,
    selected: ?bool = null,
    tab: ?Tab = null,
    activate: ?*const fn (*anyopaque) void = null,
    set_text: ?*const fn (*anyopaque, []const u8) bool = null,
    range: ?Range = null,
    set_value: ?*const fn (*anyopaque, f64) bool = null,
    context: *anyopaque = undefined,
};

pub const Node = struct {
    id: Id,
    parent: ?Id,
    /// Physical bounds in view coordinates, including ancestor scroll offsets.
    bounds: geom.PhysicalRect,
    focused: bool,
    focusable: bool,
    properties: Properties,
};

pub const Action = union(enum) {
    focus,
    activate,
    set_text: []const u8,
    set_value: f64,
    reveal_table_row: usize,
    set_row_selected: struct { row: usize, selected: bool },
};

/// Collect in tree order. The caller owns the slice. Strings and action
/// contexts are borrowed from the mounted tree until its next update.
pub fn collect(allocator: std.mem.Allocator, root: *Element, focus: ?*const FocusManager) ![]Node {
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(allocator);
    try walk(allocator, root, focus, &nodes, null, .zero);
    return nodes.toOwnedSlice(allocator);
}

fn walk(allocator: std.mem.Allocator, element: *Element, focus: ?*const FocusManager, nodes: *std.ArrayList(Node), parent: ?Id, inherited_offset: geom.PhysicalOffset) !void {
    if (element.inert) return;
    const detached = if (element.owner.popup) |popup| popup.element == element else false;
    const offset = if (detached) geom.PhysicalOffset.zero else inherited_offset;
    var child_parent = parent;
    var child_offset = offset;
    if (element.render_object) |render| {
        if (render.semantics) |initial| {
            var properties = initial;
            if (properties.protected) properties.value = "";
            if (properties.name.len == 0 and (properties.role == .button or properties.role == .link or properties.role == .menu_item or properties.role == .option or properties.role == .column_header or properties.role == .tab or properties.role == .radio_button)) {
                properties.name = descendantLabel(element);
            }
            if (render.semantics_id == 0) {
                element.owner.next_semantics_id += 1;
                render.semantics_id = element.owner.next_semantics_id;
            }
            const id = render.semantics_id;
            const focusable = if (render.focus) |handler|
                (handler.sequential or handler.programmatic) and !properties.disabled and (if (handler.available) |available| available(handler.ctx) else true)
            else
                false;
            try nodes.append(allocator, .{
                .id = id,
                .parent = parent,
                .bounds = geom.PhysicalRect.fromOriginSize(.{
                    .x = render.origin.x - offset.x,
                    .y = render.origin.y - offset.y,
                }, render.size),
                .focused = if (focus) |manager| render.focus != null and manager.current == render.focus else false,
                .focusable = focusable,
                .properties = properties,
            });
            child_parent = id;
        }
        if (render.scroll_offset) |scroll| child_offset = offset.add(scroll.*);
    }
    if (element.child) |child| try walk(allocator, child, focus, nodes, child_parent, child_offset);
    for (element.children.items) |child| try walk(allocator, child, focus, nodes, child_parent, child_offset);
}

fn descendantLabel(element: *Element) []const u8 {
    if (element.inert) return "";
    if (element.render_object) |render| {
        if (render.semantics_label.len != 0) return render.semantics_label;
    }
    if (element.child) |child| {
        const name = descendantLabel(child);
        if (name.len != 0) return name;
    }
    for (element.children.items) |child| {
        const name = descendantLabel(child);
        if (name.len != 0) return name;
    }
    return "";
}

/// Resolve against the live tree so actions on nodes removed since the last
/// snapshot cannot call stale handlers.
pub fn perform(root: *Element, focus: ?*FocusManager, id: Id, action: Action) bool {
    if (id == 0 or root.inert) return false;
    if (root.render_object) |render| {
        if (render.semantics_id == id) {
            const properties = render.semantics orelse return false;
            if (properties.disabled) return false;
            if (focus) |manager| {
                if (action == .set_row_selected or action == .reveal_table_row) {
                    if (manager.active_modal) |modal| {
                        var element: ?*Element = root;
                        while (element) |ancestor| : (element = ancestor.parent) {
                            if (ancestor == modal.element) break;
                        } else return false;
                    }
                } else if (!manager.allowsInteraction(render.focus)) return false;
            }
            switch (action) {
                .focus => {
                    const manager = focus orelse return false;
                    return manager.focusNode(render.focus orelse return false);
                },
                .activate => {
                    const activate = properties.activate orelse return false;
                    activate(properties.context);
                    return true;
                },
                .reveal_table_row => |row| {
                    const table = properties.table orelse return false;
                    const reveal = table.reveal_row orelse return false;
                    return reveal(properties.context, row);
                },
                .set_row_selected => |selection| {
                    const table = properties.table orelse return false;
                    const set = table.set_row_selected orelse return false;
                    return set(properties.context, selection.row, selection.selected);
                },
                .set_value => |value| {
                    const set_value = properties.set_value orelse return false;
                    return set_value(properties.context, value);
                },
                .set_text => |value| {
                    const set_text = properties.set_text orelse return false;
                    return set_text(properties.context, value);
                },
            }
        }
    }
    if (root.child) |child| if (perform(child, focus, id, action)) return true;
    for (root.children.items) |child| if (perform(child, focus, id, action)) return true;
    return false;
}

test "collect preserves group relationships, state and control IDs across edits" {
    const phantom = @import("../phantom.zig");
    const gpa = std.testing.allocator;
    const Probe = struct {
        checked: ?bool = null,
        fn changed(ctx: *anyopaque, value: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.checked = value;
        }
    };
    var probe = Probe{};
    var field = phantom.TextField{
        .label = "Account",
        .helper_text = "Required",
        .error_text = "Choose a longer name",
    };
    var toggle = phantom.Switch{ .value = true, .label = "Enable account", .on_changed = Probe.changed, .ctx = &probe };
    var password = phantom.TextField{ .label = "Password", .text = "secret", .obscure = true, .enabled = false };
    var column = phantom.Column(.{ .children = &.{ field.widget(), toggle.widget(), password.widget() } });
    var group = phantom.Focus{ .child = column.widget(), .semantics = .{ .role = .group, .name = "Settings" } };
    var harness = try phantom.testing.mount(gpa, group.widget());
    defer harness.deinit();
    try harness.pump();
    try harness.collectFocus();
    const before = try collect(gpa, harness.root, harness.focus);
    defer gpa.free(before);
    try std.testing.expectEqual(@as(usize, 4), before.len);
    try std.testing.expectEqual(Role.group, before[0].properties.role);
    try std.testing.expectEqual(@as(?Id, before[0].id), before[1].parent);
    try std.testing.expectEqualStrings("Account", before[1].properties.name);
    try std.testing.expectEqualStrings("Choose a longer name", before[1].properties.error_message);
    try std.testing.expect(before[2].properties.checked);
    try std.testing.expect(before[3].properties.protected);
    try std.testing.expectEqualStrings("", before[3].properties.value);
    try std.testing.expect(!before[3].focusable);
    try std.testing.expect(!perform(harness.root, harness.focus, before[3].id, .{ .set_text = "changed" }));
    try std.testing.expect(!perform(harness.root, harness.focus, before[3].id, .focus));
    try std.testing.expect(perform(harness.root, harness.focus, before[2].id, .activate));
    try std.testing.expectEqual(@as(?bool, false), probe.checked);
    try std.testing.expect(perform(harness.root, harness.focus, before[1].id, .focus));
    try std.testing.expect(perform(harness.root, harness.focus, before[1].id, .{ .set_text = "Ada" }));
    try std.testing.expect(!perform(harness.root, harness.focus, 900, .activate));
    try harness.pump();
    const after = try collect(gpa, harness.root, harness.focus);
    defer gpa.free(after);
    try std.testing.expectEqual(before[1].id, after[1].id);
    try std.testing.expect(after[1].focused);
    try std.testing.expectEqualStrings("Account", after[1].properties.name);
    try std.testing.expectEqualStrings("Ada", after[1].properties.value);

    var replacement = phantom.ColoredBox{ .color = .{} };
    var context = phantom.BuildContext{ .arena = harness.arena.allocator(), .owner = harness.owner };
    group.child = replacement.widget();
    try group.widget().update(harness.root, &context);
    try std.testing.expect(!perform(harness.root, harness.focus, after[1].id, .{ .set_text = "stale" }));
    group.child = column.widget();
    try group.widget().update(harness.root, &context);
    try harness.pump();
    const remounted = try collect(gpa, harness.root, harness.focus);
    defer gpa.free(remounted);
    try std.testing.expect(remounted[1].id != after[1].id);
}
