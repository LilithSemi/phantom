//! Experimental Linux AT-SPI bridge. The application speaks D-Bus directly.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const dbus = @import("dbus");
const Connection = dbus.connection.Connection;
const value_interface = "org.a11y.atspi.Value";
const selection_interface = "org.a11y.atspi.Selection";
const collection = "org.a11y.atspi.Collection";
const accessible = "org.a11y.atspi.Accessible";
const application = "org.a11y.atspi.Application";
const action_interface = "org.a11y.atspi.Action";
const component = "org.a11y.atspi.Component";
const text_interface = "org.a11y.atspi.Text";
const editable_text = "org.a11y.atspi.EditableText";
const table_interface = "org.a11y.atspi.Table";
const cell_interface = "org.a11y.atspi.TableCell";
const Node = phantom.semantics.Node;
const registry = "org.a11y.atspi.Registry";
const prefix = "/org/a11y/atspi/accessible/";
const root_path = prefix ++ "root";
const window_path = prefix ++ "window";
const null_path = "/org/a11y/atspi/null";
const eql = struct {
    fn call(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
}.call;

pub const Bridge = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    loop: dbus.event_loop.EventLoop,
    bus: *dbus.client.Bus,
    title: []const u8,
    root: *phantom.Element,
    focus: *phantom.FocusManager,
    application_id: i32 = 0,
    desktop_bus: [128]u8 = undefined,
    desktop_bus_len: usize = 0,
    desktop_path: [256]u8 = undefined,
    desktop_path_len: usize = 0,
    last_focus: u32 = 0,
    last_announcement: usize = 0,
    last_checked: ?bool = null,
    last_value: ?f64 = null,
    radio_revision: u64 = 0,
    checked_radios: std.ArrayList(phantom.semantics.Id) = .empty,
    disclosure_revision: u64 = 0,
    expanded_disclosures: std.ArrayList(phantom.semantics.Id) = .empty,
    validation_revision: u64 = 0,
    invalid_fields: std.ArrayList(phantom.semantics.Id) = .empty,
    last_selected: ?bool = null,
    last_sort: ?phantom.semantics.SortDirection = null,
    last_error_hash: ?u64 = null,
    active: bool = false,
    announced_active: bool = false,
    cell_requests: std.ArrayList(CellRequest) = .empty,
    revealing_cell: bool = false,

    const CellRequest = struct {
        sender: []const u8,
        serial: u32,
        table: phantom.semantics.Id,
        revision: u64,
        row: i32,
        column: i32,
        deadline: i96,
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, address: []const u8, title: []const u8, root: *phantom.Element, focus: *phantom.FocusManager) !*Bridge {
        var addresses = try dbus.address.parse(gpa, address);
        defer addresses.deinit(gpa);
        const self = try gpa.create(Bridge);
        errdefer gpa.destroy(self);
        const loop = try dbus.event_loop.EventLoop.init(gpa);
        self.* = .{ .gpa = gpa, .io = io, .loop = loop, .bus = undefined, .title = title, .root = root, .focus = focus };
        errdefer self.loop.deinit();
        const uid = std.os.linux.getuid();
        for (addresses.items) |entry| {
            if (entry.kind != .unix) continue;
            const path = entry.path orelse entry.abstract orelse continue;
            self.bus = dbus.client.Bus.connectUnix(gpa, &self.loop, io, path, entry.path == null, uid) catch continue;
            break;
        } else return error.AccessibilityBusUnavailable;
        errdefer self.bus.deinit();
        // Dispatch our virtual object paths before the client's static
        // registry rejects unregistered paths.
        try self.bus.conn.addFilter(dispatch, self);
        const filters = self.bus.conn.filters.items;
        std.mem.swap(@TypeOf(filters[0]), &filters[0], &filters[filters.len - 1]);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        var writer = dbus.Writer.init(gpa, &body, self.bus.conn.endian);
        try reference(&writer, self.bus.unique_name.?, root_path);
        _ = try self.bus.call(.{
            .msg_type = .method_call,
            .serial = 0,
            .destination = registry,
            .path = root_path,
            .interface = "org.a11y.atspi.Socket",
            .member = "Embed",
            .body_signature = "(so)",
            .body = body.items,
        }, embedded, self);
        return self;
    }

    pub fn deinit(self: *Bridge) void {
        for (self.cell_requests.items) |request| self.gpa.free(request.sender);
        self.cell_requests.deinit(self.gpa);
        self.checked_radios.deinit(self.gpa);
        self.expanded_disclosures.deinit(self.gpa);
        self.invalid_fields.deinit(self.gpa);
        self.bus.deinit();
        self.loop.deinit();
        self.gpa.destroy(self);
    }

    pub fn poll(self: *Bridge) void {
        _ = self.loop.dispatch(0);
        while (self.cell_requests.items.len != 0 and self.expired(self.cell_requests.items[0])) {
            self.replyCellRequest(null) catch {};
        }
        if (self.desktop_bus_len == 0) return;
        if (self.active != self.announced_active) {
            self.announced_active = self.active;
            self.emitEvent(window_path, "org.a11y.atspi.Event.Window", if (self.active) "Activate" else "Deactivate", "", 0, null) catch {};
        }
        const announcement = self.root.owner.announcement;
        if (announcement.sequence != self.last_announcement) {
            self.last_announcement = announcement.sequence;
            if (self.active) self.emitEvent(window_path, "org.a11y.atspi.Event.Object", "Announcement", "", 1, announcement.message) catch {};
        }
        const node = self.focus.currentNode();
        if (node) |render| {
            if (render.semantics != null and render.semantics_id == 0) {
                const nodes = phantom.semantics.collect(self.gpa, self.root, self.focus) catch return;
                self.gpa.free(nodes);
            }
        }
        const id = if (self.active) if (node) |render| render.semantics_id else 0 else 0;
        if (id != self.last_focus) {
            const previous = self.last_focus;
            self.last_focus = id;
            self.last_checked = null;
            self.last_value = null;
            self.last_selected = null;
            self.last_sort = null;
            self.last_error_hash = null;
            if (previous != 0) self.nodeEvent(previous, "StateChanged", "focused", 0, null) catch {};
            if (id != 0) self.nodeEvent(id, "StateChanged", "focused", 1, null) catch {};
        }
        if (id == 0) return;
        const properties = node.?.semantics orelse return;
        if (properties.range) |range| {
            if (self.last_value) |old| {
                if (old != range.current) {
                    var path_buffer: [80]u8 = undefined;
                    const path = std.fmt.bufPrint(&path_buffer, prefix ++ "{d}", .{id}) catch unreachable;
                    self.emitEventWithPayload(path, "org.a11y.atspi.Event.Object", "PropertyChange", "accessible-value", 0, .{ .number = range.current }) catch {};
                }
            }
            self.last_value = range.current;
        }
        if (properties.selected) |selected| {
            if (self.last_selected) |old| {
                if (old != selected) self.nodeEvent(id, "StateChanged", "selected", @intFromBool(selected), null) catch {};
            }
            self.last_selected = selected;
        }
        if (properties.header) |header| {
            if (self.last_sort != null and self.last_sort != header.sort) {
                self.nodeEvent(id, "AttributesChanged", "sort", 0, null) catch {};
                if (sortDescription(properties)) |description| {
                    self.nodeEvent(id, "Announcement", "", 1, description) catch {};
                }
            }
            self.last_sort = header.sort;
        }
        if (properties.role == .switch_control) {
            if (self.last_checked) |old| {
                if (old != properties.checked) self.nodeEvent(id, "StateChanged", "checked", @intFromBool(properties.checked), null) catch {};
            }
            self.last_checked = properties.checked;
        }
        if (properties.role == .text_field) {
            const hash = std.hash.Wyhash.hash(0, properties.error_message);
            if (self.last_error_hash) |old| {
                if (hash != old) {
                    const description = if (properties.error_message.len > 0) properties.error_message else properties.description;
                    self.nodeEvent(id, "PropertyChange", "accessible-description", 0, description) catch {};
                }
            }
            self.last_error_hash = hash;
        }
    }

    fn sortDescription(properties: phantom.semantics.Properties) ?[]const u8 {
        const header = properties.header orelse return null;
        return switch (header.sort orelse return null) {
            .none => null,
            .ascending => "Sorted ascending",
            .descending => "Sorted descending",
        };
    }

    fn nodeEvent(self: *Bridge, id: u32, member: []const u8, detail: []const u8, detail1: i32, payload: ?[]const u8) !void {
        var path_buf: [80]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, prefix ++ "{d}", .{id});
        try self.emitEvent(path, "org.a11y.atspi.Event.Object", member, detail, detail1, payload);
    }

    fn emitEvent(self: *Bridge, path: []const u8, interface: []const u8, member: []const u8, detail: []const u8, detail1: i32, payload: ?[]const u8) !void {
        try self.emitEventWithPayload(path, interface, member, detail, detail1, if (payload) |value| .{ .text = value } else null);
    }

    const EventPayload = union(enum) { text: []const u8, number: f64 };

    fn emitEventWithPayload(self: *Bridge, path: []const u8, interface: []const u8, member: []const u8, detail: []const u8, detail1: i32, payload: ?EventPayload) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        var writer = dbus.Writer.init(self.gpa, &body, self.bus.conn.endian);
        try writer.string(detail);
        try writer.int32(detail1);
        try writer.int32(0);
        if (payload) |value| switch (value) {
            .text => |text| {
                try writer.signatureStr("s");
                try writer.string(text);
            },
            .number => |number| {
                try writer.signatureStr("d");
                try writer.double(number);
            },
        } else {
            try writer.signatureStr("i");
            try writer.int32(0);
        }
        const arr = try writer.beginArray(8);
        writer.endArray(arr);
        _ = try self.bus.emitSignal(.{
            .msg_type = .signal,
            .serial = 0,
            .path = path,
            .interface = interface,
            .member = member,
            .body_signature = "siiva{sv}",
            .body = body.items,
        });
    }

    fn embedded(ctx: ?*anyopaque, conn: *Connection, reply: ?*const dbus.Message) void {
        const msg = reply orelse return;
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        if (msg.msg_type != .method_return) return;
        var reader = dbus.Reader.init(msg.body, conn.endian);
        const name = reader.string() catch return;
        const path = reader.objectPath() catch return;
        if (name.len > self.desktop_bus.len or path.len > self.desktop_path.len) return;
        @memcpy(self.desktop_bus[0..name.len], name);
        @memcpy(self.desktop_path[0..path.len], path);
        self.desktop_bus_len = name.len;
        self.desktop_path_len = path.len;
    }

    fn reference(writer: *dbus.Writer, bus: []const u8, path: []const u8) !void {
        try writer.pad(8);
        try writer.string(bus);
        try writer.objectPath(path);
    }

    const Object = union(enum) {
        app,
        window,
        node: phantom.semantics.Node,

        fn path(object: Object, buf: []u8) []const u8 {
            return switch (object) {
                .app => root_path,
                .window => window_path,
                .node => |node| std.fmt.bufPrint(buf, prefix ++ "{d}", .{node.id}) catch unreachable,
            };
        }

        fn role(object: Object) u32 {
            return switch (object) {
                .app => 75,
                .window => 23,
                .node => |node| switch (node.properties.role) {
                    .group => 99,
                    .button => if (node.properties.has_listbox or node.properties.has_menu) 11 else 43,
                    .switch_control => 130,
                    .text_field => if (node.properties.protected) 40 else 79,
                    .link => 88,
                    .dialog => 16,
                    .menu => 33,
                    .menu_item => 35,
                    .listbox => 98,
                    .tree => 65,
                    .tree_item => 91,
                    .option => 32,
                    .table => 55,
                    .table_row => 90,
                    .column_header => 57,
                    .table_cell => 56,
                    .heading => 83,
                    .navigation, .main => 110,
                    .tab => 37,
                    .tab_list => 38,
                    .tab_panel => 39,
                    .radio_group => 99,
                    .radio_button => 44,
                    .slider => 51,
                    .separator => 50,
                    .form => 87,
                },
            };
        }
    };

    fn dispatch(ctx: ?*anyopaque, conn: *Connection, msg: *const dbus.Message) dbus.connection.Error!dbus.connection.FilterResult {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        if (msg.msg_type != .method_call) return .pass;
        const path = msg.path orelse return .pass;
        if (!std.mem.startsWith(u8, path, prefix)) return .pass;
        const nodes = try phantom.semantics.collect(self.gpa, self.root, self.focus);
        defer self.gpa.free(nodes);
        const object = find(path, nodes) orelse return self.unknown(conn, msg, "UnknownObject");
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        var writer = dbus.Writer.init(self.gpa, &body, conn.endian);
        var reader = dbus.Reader.init(msg.body, conn.endian);
        if (object == .node and object.node.properties.table != null and
            eql(msg.interface orelse "", table_interface) and eql(msg.member orelse "", "GetAccessibleAt") and
            !msg.flags.no_reply_expected)
        {
            if (try self.deferCellRequest(object.node, nodes, msg, reader)) return .handled;
        }
        const sig = self.answer(object, nodes, msg.interface orelse "", msg.member orelse "", &reader, &writer) catch
            return self.unknown(conn, msg, "InvalidArgs");
        const signature = sig orelse return self.unknown(conn, msg, "UnknownMethod");
        if (!msg.flags.no_reply_expected) _ = try conn.sendMessage(.{
            .msg_type = .method_return,
            .serial = 0,
            .reply_serial = msg.serial,
            .destination = msg.sender,
            .body_signature = if (signature.len > 0) signature else null,
            .body = body.items,
        });
        return .handled;
    }

    fn deferCellRequest(self: *Bridge, table: Node, nodes: []const Node, msg: *const dbus.Message, initial_reader: dbus.Reader) !bool {
        const shape = table.properties.table.?;
        const sender = msg.sender orelse return false;
        const visible = shape.row_visible orelse return false;
        if (shape.reveal_row == null or self.cell_requests.items.len >= 64) return false;
        var reader = initial_reader;
        const row = reader.int32() catch return false;
        const column = reader.int32() catch return false;
        if (row < 0 or row >= count32(shape.rows) or column < 0 or column >= count32(shape.columns)) return false;
        if (visible(table.properties.context, @intCast(row)) and mountedCell(nodes, table, row, column) != null) return false;
        const copied_sender = try self.gpa.dupe(u8, sender);
        errdefer self.gpa.free(copied_sender);
        try self.cell_requests.append(self.gpa, .{
            .sender = copied_sender,
            .serial = msg.serial,
            .table = table.id,
            .revision = shape.revision,
            .row = row,
            .column = column,
            .deadline = std.Io.Clock.now(.awake, self.io).nanoseconds + std.time.ns_per_s,
        });
        return true;
    }

    fn requestTable(nodes: []const Node, request: CellRequest) ?Node {
        for (nodes) |node| {
            if (node.id != request.table) continue;
            const shape = node.properties.table orelse return null;
            if (shape.revision != request.revision or request.column >= count32(shape.columns)) return null;
            return node;
        }
        return null;
    }

    fn expired(self: *const Bridge, request: CellRequest) bool {
        return std.Io.Clock.now(.awake, self.io).nanoseconds >= request.deadline;
    }

    pub fn prepareFrame(self: *Bridge) void {
        while (self.cell_requests.items.len != 0) {
            const request = self.cell_requests.items[0];
            if (self.expired(request)) {
                self.replyCellRequest(null) catch {};
                continue;
            }
            const nodes = phantom.semantics.collect(self.gpa, self.root, self.focus) catch return;
            defer self.gpa.free(nodes);
            if (requestTable(nodes, request)) |table| {
                self.revealing_cell = phantom.semantics.perform(self.root, self.focus, table.id, .{
                    .reveal_table_row = @intCast(request.row),
                });
                if (self.revealing_cell) return;
            }
            self.replyCellRequest(null) catch {};
        }
    }

    const ObservedState = enum {
        checked,
        expanded,
        invalid_entry,

        fn get(state: ObservedState, node: Node) ?bool {
            return switch (state) {
                .checked => if (node.properties.role == .radio_button) node.properties.checked else null,
                .expanded => node.properties.expanded,
                .invalid_entry => if (node.properties.role == .text_field) node.properties.error_message.len != 0 else null,
            };
        }
    };

    /// Send transitions even when focus has already left the control.
    fn syncStates(self: *Bridge, state: ObservedState, previous: *std.ArrayList(phantom.semantics.Id), last_revision: *u64, revision: u64) !void {
        if (revision == last_revision.*) return;
        const nodes = try phantom.semantics.collect(self.gpa, self.root, self.focus);
        defer self.gpa.free(nodes);
        try previous.ensureTotalCapacity(self.gpa, nodes.len);
        for (nodes) |node| {
            const value = state.get(node) orelse continue;
            const had_state = std.mem.indexOfScalar(phantom.semantics.Id, previous.items, node.id) != null;
            if (self.desktop_bus_len != 0 and had_state != value) {
                self.nodeEvent(node.id, "StateChanged", if (state == .invalid_entry) "invalid-entry" else @tagName(state), @intFromBool(value), null) catch {};
            }
        }
        previous.clearRetainingCapacity();
        for (nodes) |node| {
            if (state.get(node) == true) previous.appendAssumeCapacity(node.id);
        }
        last_revision.* = revision;
    }

    /// A reveal changes the virtual window during build. Reply only after its
    /// new rows have been mounted, laid out, and painted.
    pub fn finishFrame(self: *Bridge) void {
        const owner = self.root.owner;
        self.syncStates(.checked, &self.checked_radios, &self.radio_revision, owner.radio_revision) catch {};
        self.syncStates(.expanded, &self.expanded_disclosures, &self.disclosure_revision, owner.disclosure_revision) catch {};
        self.syncStates(.invalid_entry, &self.invalid_fields, &self.validation_revision, owner.validation_revision) catch {};
        if (!self.revealing_cell) return;
        const request = self.cell_requests.items[0];
        const nodes = phantom.semantics.collect(self.gpa, self.root, self.focus) catch {
            self.replyCellRequest(null) catch {};
            return;
        };
        defer self.gpa.free(nodes);
        const cell = if (requestTable(nodes, request)) |table|
            mountedCell(nodes, table, request.row, request.column)
        else
            null;
        self.replyCellRequest(cell) catch {};
    }

    fn replyCellRequest(self: *Bridge, cell: ?Node) !void {
        const request = self.cell_requests.orderedRemove(0);
        defer self.gpa.free(request.sender);
        self.revealing_cell = false;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        var writer = dbus.Writer.init(self.gpa, &body, self.bus.conn.endian);
        try self.writeNodeRef(&writer, cell);
        _ = try self.bus.conn.sendMessage(.{
            .msg_type = .method_return,
            .serial = 0,
            .reply_serial = request.serial,
            .destination = request.sender,
            .body_signature = "(so)",
            .body = body.items,
        });
    }

    fn unknown(_: *Bridge, conn: *Connection, msg: *const dbus.Message, name: []const u8) dbus.connection.Error!dbus.connection.FilterResult {
        var buf: [80]u8 = undefined;
        const error_name = std.fmt.bufPrint(&buf, "org.freedesktop.DBus.Error.{s}", .{name}) catch unreachable;
        if (!msg.flags.no_reply_expected) _ = try conn.sendMessage(.{
            .msg_type = .error_,
            .serial = 0,
            .reply_serial = msg.serial,
            .destination = msg.sender,
            .error_name = error_name,
        });
        return .handled;
    }

    fn find(path: []const u8, nodes: []const phantom.semantics.Node) ?Object {
        if (eql(path, root_path)) return .app;
        if (eql(path, window_path)) return .window;
        const id = std.fmt.parseInt(u32, path[prefix.len..], 10) catch return null;
        for (nodes) |node| if (node.id == id) return .{ .node = node };
        return null;
    }

    fn isChild(parent: Object, node: phantom.semantics.Node) bool {
        return switch (parent) {
            .app => false,
            .window => node.parent == null,
            .node => |p| node.parent == p.id,
        };
    }

    fn childCount(object: Object, nodes: []const phantom.semantics.Node) i32 {
        if (object == .app) return 1;
        var count: i32 = 0;
        for (nodes) |node| {
            if (isChild(object, node)) count += 1;
        }
        return count;
    }

    fn writeRef(self: *Bridge, writer: *dbus.Writer, object: Object) !void {
        var buf: [80]u8 = undefined;
        try reference(writer, self.bus.unique_name.?, object.path(&buf));
    }

    fn enclosingTable(nodes: []const Node, descendant: Node) ?Node {
        var parent = descendant.parent;
        while (parent) |id| {
            for (nodes) |node| {
                if (node.id != id) continue;
                if (node.properties.role == .table) return node;
                parent = node.parent;
                break;
            } else return null;
        }
        return null;
    }

    fn tableHeader(nodes: []const Node, table: Node, column: i32) ?Node {
        if (column < 0) return null;
        for (nodes) |node| {
            const header = node.properties.header orelse continue;
            if (header.index == @as(usize, @intCast(column)) and
                (enclosingTable(nodes, node) orelse continue).id == table.id) return node;
        }
        return null;
    }

    fn mountedCell(nodes: []const Node, table: Node, row: i32, column: i32) ?Node {
        if (row < 0 or column < 0) return null;
        for (nodes) |node| {
            if (node.properties.role != .table_cell) continue;
            if (node.properties.row_index == @as(usize, @intCast(row)) and
                node.properties.column_index == @as(usize, @intCast(column)) and
                (enclosingTable(nodes, node) orelse continue).id == table.id) return node;
        }
        return null;
    }

    fn writeNodeRef(self: *Bridge, writer: *dbus.Writer, node: ?Node) !void {
        if (node) |n| {
            try self.writeRef(writer, .{ .node = n });
        } else try reference(writer, "", null_path);
    }

    fn selectedAt(table: Node, row: i32) bool {
        const shape = table.properties.table.?;
        if (row < 0 or row >= count32(shape.rows)) return false;
        const check = shape.selected_at orelse return false;
        return check(table.properties.context, @intCast(row));
    }

    fn count32(count: usize) i32 {
        return @intCast(@min(count, std.math.maxInt(i32)));
    }

    fn answerTable(self: *Bridge, table: Node, nodes: []const Node, method: []const u8, reader: *dbus.Reader, writer: *dbus.Writer) !?[]const u8 {
        const shape = table.properties.table.?;
        const rows = count32(shape.rows);
        const columns = count32(shape.columns);
        if (eql(method, "GetSelectedRows") or eql(method, "GetSelectedColumns")) {
            const array = try writer.beginArray(4);
            if (eql(method, "GetSelectedRows") and shape.selected_at != null) {
                var row: i32 = 0;
                while (row < rows) : (row += 1) {
                    if (selectedAt(table, row)) try writer.int32(row);
                }
            }
            writer.endArray(array);
            return "ai";
        }
        if (eql(method, "GetAccessibleAt") or eql(method, "GetIndexAt") or eql(method, "GetRowExtentAt") or eql(method, "GetColumnExtentAt") or eql(method, "IsSelected")) {
            const row = try reader.int32();
            const col = try reader.int32();
            const valid = row >= 0 and row < rows and col >= 0 and col < columns;
            if (eql(method, "GetAccessibleAt")) {
                try self.writeNodeRef(writer, mountedCell(nodes, table, row, col));
                return "(so)";
            }
            if (eql(method, "IsSelected")) {
                try writer.boolean(valid and selectedAt(table, row));
                return "b";
            }
            if (eql(method, "GetIndexAt")) {
                const index = @as(i64, row) * columns + col;
                try writer.int32(if (valid and index <= std.math.maxInt(i32)) @intCast(index) else -1);
            } else try writer.int32(@intFromBool(valid));
            return "i";
        }
        if (eql(method, "GetRowAtIndex") or eql(method, "GetColumnAtIndex") or eql(method, "GetRowColumnExtentsAtIndex")) {
            const index = try reader.int32();
            const valid = index >= 0 and @as(i64, index) < @as(i64, rows) * columns;
            const row = if (valid) @divTrunc(index, columns) else -1;
            const col = if (valid) @rem(index, columns) else -1;
            if (eql(method, "GetRowColumnExtentsAtIndex")) {
                try writer.boolean(valid);
                try writer.int32(row);
                try writer.int32(col);
                try writer.int32(@intFromBool(valid));
                try writer.int32(@intFromBool(valid));
                try writer.boolean(valid and selectedAt(table, row));
                return "biiiib";
            }
            try writer.int32(if (eql(method, "GetRowAtIndex")) row else col);
            return "i";
        }
        if (eql(method, "GetColumnHeader") or eql(method, "GetRowHeader")) {
            const index = try reader.int32();
            try self.writeNodeRef(writer, if (eql(method, "GetColumnHeader")) tableHeader(nodes, table, index) else null);
            return "(so)";
        }
        if (eql(method, "GetColumnDescription") or eql(method, "GetRowDescription")) {
            const index = try reader.int32();
            const header = if (eql(method, "GetColumnDescription")) tableHeader(nodes, table, index) else null;
            try writer.string(if (header) |node| node.properties.name else "");
            return "s";
        }
        if (eql(method, "IsRowSelected") or eql(method, "IsColumnSelected") or
            eql(method, "AddRowSelection") or eql(method, "RemoveRowSelection") or
            eql(method, "AddColumnSelection") or eql(method, "RemoveColumnSelection"))
        {
            const index = try reader.int32();
            var result = eql(method, "IsRowSelected") and selectedAt(table, index);
            if (index >= 0 and index < rows and (eql(method, "AddRowSelection") or eql(method, "RemoveRowSelection"))) {
                result = phantom.semantics.perform(self.root, self.focus, table.id, .{ .set_row_selected = .{
                    .row = @intCast(index),
                    .selected = eql(method, "AddRowSelection"),
                } });
            }
            try writer.boolean(result);
            return "b";
        }
        return null;
    }

    fn answerCell(self: *Bridge, cell: Node, nodes: []const Node, method: []const u8, writer: *dbus.Writer) !?[]const u8 {
        if (eql(method, "GetRowColumnSpan")) {
            try writer.boolean(true);
            try writer.int32(count32(cell.properties.row_index.?));
            try writer.int32(count32(cell.properties.column_index.?));
            try writer.int32(1);
            try writer.int32(1);
            return "biiii";
        }
        if (eql(method, "GetColumnHeaderCells") or eql(method, "GetRowHeaderCells")) {
            const array = try writer.beginArray(8);
            if (eql(method, "GetColumnHeaderCells")) {
                if (enclosingTable(nodes, cell)) |table| {
                    if (tableHeader(nodes, table, count32(cell.properties.column_index.?))) |header| {
                        try self.writeRef(writer, .{ .node = header });
                    }
                }
            }
            writer.endArray(array);
            return "a(so)";
        }
        return null;
    }

    fn tableProperty(self: *Bridge, writer: *dbus.Writer, node: Node, property: []const u8) !bool {
        const shape = node.properties.table.?;
        if (eql(property, "Caption") or eql(property, "Summary")) {
            try writer.signatureStr("(so)");
            try self.writeNodeRef(writer, null);
        } else if (eql(property, "NRows") or eql(property, "NColumns") or
            eql(property, "NSelectedRows") or eql(property, "NSelectedColumns"))
        {
            var count: i32 = 0;
            if (eql(property, "NRows")) count = count32(shape.rows);
            if (eql(property, "NColumns")) count = count32(shape.columns);
            if (eql(property, "NSelectedRows") and shape.selected_at != null) {
                var row: i32 = 0;
                while (row < count32(shape.rows)) : (row += 1) {
                    if (selectedAt(node, row)) count += 1;
                }
            }
            try writer.signatureStr("i");
            try writer.int32(count);
        } else return false;
        return true;
    }

    fn cellProperty(self: *Bridge, writer: *dbus.Writer, nodes: []const Node, node: Node, property: []const u8) !bool {
        if (eql(property, "Position")) {
            try writer.signatureStr("(ii)");
            try writer.pad(8);
            try writer.int32(count32(node.properties.row_index.?));
            try writer.int32(count32(node.properties.column_index.?));
        } else if (eql(property, "Table")) {
            try writer.signatureStr("(so)");
            try self.writeNodeRef(writer, enclosingTable(nodes, node));
        } else if (eql(property, "ColumnSpan") or eql(property, "RowSpan")) {
            try writer.signatureStr("i");
            try writer.int32(1);
        } else return false;
        return true;
    }

    const interface_names = [_][]const u8{
        accessible, application, component, action_interface, text_interface, editable_text, table_interface, cell_interface, collection, selection_interface, value_interface,
    };

    fn supports(object: Object, interface: []const u8) bool {
        if (eql(interface, accessible)) return true;
        if (eql(interface, collection)) return object != .node or switch (object.node.properties.role) {
            .dialog, .navigation, .main, .form => true,
            else => false,
        };
        if (object != .node) return object == .app and eql(interface, application);
        const node = object.node;
        if (eql(interface, component)) return node.focusable;
        if (eql(interface, action_interface)) return node.properties.activate != null;
        if (eql(interface, text_interface)) return node.properties.role == .text_field or node.properties.role == .heading;
        if (eql(interface, editable_text)) return node.properties.set_text != null;
        if (eql(interface, table_interface)) return node.properties.role == .table;
        if (eql(interface, cell_interface)) return node.properties.role == .table_cell;
        if (eql(interface, selection_interface)) return node.properties.role == .tab_list;
        if (eql(interface, value_interface)) return node.properties.range != null;
        return false;
    }

    const attribute_names = [_][]const u8{ "sort", "level", "xml-roles" };

    fn attribute(object: Object, name: []const u8, buffer: []u8) ?[]const u8 {
        if (object != .node) return null;
        const properties = object.node.properties;
        if (eql(name, "sort")) {
            const header = properties.header orelse return null;
            return @tagName(header.sort orelse return null);
        }
        if (eql(name, "level")) {
            if (properties.role == .heading) return @tagName(properties.heading_level)[1..];
            if (properties.tree_level) |level| return std.fmt.bufPrint(buffer, "{d}", .{level}) catch unreachable;
        }
        if (eql(name, "xml-roles")) return switch (properties.role) {
            .main, .navigation, .form => @tagName(properties.role),
            .tab_panel => "tabpanel",
            .radio_group => "radiogroup",
            .tree => "tree",
            .tree_item => "treeitem",
            else => null,
        };
        return null;
    }

    fn stateFlags(object: Object, active: bool) [2]u32 {
        // AT-SPI encodes states as two 32-bit flag words.
        var low: u32 = (1 << 25) | (1 << 30); // showing, visible
        var high: u32 = 0;
        if (object == .window and active) low |= 1 << 1;
        if (object == .node) {
            const node = object.node;
            if (node.properties.required) high |= 1 << (33 - 32);
            if (node.properties.error_message.len != 0) high |= 1 << (36 - 32);
            if (node.properties.role == .radio_button) high |= 1 << (41 - 32);
            if (node.properties.checked) low |= 1 << 4;
            if (node.properties.multiselectable) low |= 1 << 18;
            if (node.properties.expanded) |expanded| {
                low |= 1 << 9;
                if (expanded) low |= 1 << 10;
            }
            if (node.properties.set_text != null and !node.properties.disabled) low |= 1 << 7;
            if (!node.properties.disabled) low |= (1 << 8) | (1 << 24);
            if (node.focusable) low |= 1 << 11;
            if (node.focused) low |= 1 << 12;
            if (node.properties.role == .dialog) low |= 1 << 16;
            if (node.properties.role == .slider) low |= 1 << 14;
            if (node.properties.selected) |selected| {
                low |= 1 << 22;
                if (selected) low |= 1 << 23;
            }
            if (node.properties.table) |shape| {
                if (shape.selected_at != null) low |= 1 << 18;
            }
            if (node.properties.multiline) low |= 1 << 17;
        }
        return .{ low, high };
    }

    fn matches(mode: i32, matched: usize, requested: usize, available: usize) bool {
        return switch (mode) {
            1 => matched == requested,
            2 => matched != 0,
            3 => matched == 0,
            4 => if (requested == 0) available == 0 else matched == requested,
            else => false,
        };
    }

    fn matchBits(words: []const dbus.Value, mode: i32, available: []const u32, offset: usize, available_count: usize) bool {
        var matched: usize = 0;
        var requested: usize = 0;
        for (words, 0..) |word, index| {
            const mask: u32 = @bitCast(word.int32);
            requested += @popCount(mask);
            if (index >= offset and index - offset < available.len) matched += @popCount(mask & available[index - offset]);
        }
        return matches(mode, matched, requested, available_count);
    }

    fn matchesRule(self: *const Bridge, object: Object, fields: []const dbus.Value) bool {
        const states = stateFlags(object, self.active);
        const role = object.role();
        var attribute_buffer: [24]u8 = undefined;
        var matched_attrs: usize = 0;
        var available_attrs: usize = 0;
        for (attribute_names) |name| {
            if (attribute(object, name, &attribute_buffer) != null) available_attrs += 1;
        }
        for (fields[2].array) |entry| {
            const pair = entry.dict_entry;
            const value = attribute(object, pair[0].string, &attribute_buffer) orelse continue;
            if (eql(value, pair[1].string)) matched_attrs += 1;
        }

        var matched_interfaces: usize = 0;
        var available_interfaces: usize = 0;
        for (interface_names) |name| {
            if (!supports(object, name)) continue;
            available_interfaces += 1;
            const short = name["org.a11y.atspi.".len..];
            for (fields[6].array) |entry| {
                if (eql(entry.string, name) or eql(entry.string, short)) {
                    matched_interfaces += 1;
                    break;
                }
            }
        }

        const result = matchBits(fields[0].array, fields[1].int32, &states, 0, @as(usize, @popCount(states[0])) + @popCount(states[1])) and
            matches(fields[3].int32, matched_attrs, fields[2].array.len, available_attrs) and
            matchBits(fields[4].array, fields[5].int32, &.{@as(u32, 1) << @as(u5, @truncate(role))}, role / 32, 1) and
            matches(fields[7].int32, matched_interfaces, fields[6].array.len, available_interfaces);
        return result != fields[8].boolean;
    }

    fn collectionContains(root: Object, node: Node, nodes: []const Node) bool {
        if (root != .node) return true;
        var parent = node.parent;
        while (parent) |id| {
            if (id == root.node.id) return true;
            for (nodes) |candidate| {
                if (candidate.id != id) continue;
                parent = candidate.parent;
                break;
            } else return false;
        }
        return false;
    }

    fn collectionMatches(self: *Bridge, root: Object, nodes: []const Node, reader: *dbus.Reader, writer: *dbus.Writer) ![]const u8 {
        const rule = try reader.readValue(self.gpa, "(aiia{ss}iaiiasib)");
        defer dbus.unmarshal.freeValue(self.gpa, rule);
        const order = try reader.uint32();
        const limit = try reader.int32();
        _ = try reader.boolean(); // libatspi always traverses descendants.
        if ((order != 1 and order != 4) or limit < 0) return error.InvalidArgument;
        const reverse = order == 4;
        const array = try writer.beginArray(8);
        var count: i32 = 0;
        const has_window = root == .app;
        const length = nodes.len + @intFromBool(has_window);
        for (0..length) |step| {
            if (limit != 0 and count == limit) break;
            const index = if (reverse) length - 1 - step else step;
            const candidate: Object = if (has_window and index == 0) .window else .{ .node = nodes[index - @intFromBool(has_window)] };
            if (candidate == .node and !collectionContains(root, candidate.node, nodes)) continue;
            if (!self.matchesRule(candidate, rule.@"struct")) continue;
            try self.writeRef(writer, candidate);
            count += 1;
        }
        writer.endArray(array);
        return "a(so)";
    }

    fn relatedTabNode(nodes: []const Node, node: Node, role: phantom.semantics.Role) ?Node {
        const tab = node.properties.tab orelse return null;
        for (nodes) |candidate| {
            if (candidate.properties.role != role) continue;
            const other = candidate.properties.tab orelse continue;
            if (other.group == tab.group and other.index == tab.index) return candidate;
        }
        return null;
    }

    fn selectedTab(list: Node, nodes: []const Node) ?Node {
        for (nodes) |node| {
            if (node.parent == list.id and node.properties.role == .tab and node.properties.selected == true) return node;
        }
        return null;
    }

    fn answerTabSelection(self: *Bridge, list: Node, nodes: []const Node, method: []const u8, reader: *dbus.Reader, writer: *dbus.Writer) !?[]const u8 {
        if (eql(method, "GetSelectedChild")) {
            const index = try reader.int32();
            try self.writeNodeRef(writer, if (index == 0) selectedTab(list, nodes) else null);
            return "(so)";
        }
        if (eql(method, "SelectAll") or eql(method, "ClearSelection")) {
            try writer.boolean(false);
            return "b";
        }
        if (eql(method, "DeselectSelectedChild") or eql(method, "DeselectChild")) {
            _ = try reader.int32();
            try writer.boolean(false);
            return "b";
        }
        if (eql(method, "SelectChild") or eql(method, "IsChildSelected")) {
            const requested = try reader.int32();
            var index: i32 = 0;
            for (nodes) |node| {
                if (node.parent != list.id) continue;
                defer index += 1;
                if (index != requested) continue;
                const result = if (eql(method, "IsChildSelected"))
                    node.properties.selected == true
                else
                    phantom.semantics.perform(self.root, self.focus, node.id, .activate);
                try writer.boolean(result);
                return "b";
            }
            try writer.boolean(false);
            return "b";
        }
        return null;
    }

    fn valueProperty(self: *Bridge, node: Node, method: []const u8, property: []const u8, reader: *dbus.Reader, writer: *dbus.Writer) !?[]const u8 {
        const range = node.properties.range orelse return null;
        if (eql(method, "Set") and eql(property, "CurrentValue")) {
            if (!eql(try reader.signatureStr(), "d")) return error.InvalidArgument;
            const value = try reader.double();
            if (!phantom.semantics.perform(self.root, self.focus, node.id, .{ .set_value = value })) return error.InvalidArgument;
            return "";
        }
        if (!eql(method, "Get")) return null;
        if (eql(property, "Text")) {
            try writer.signatureStr("s");
            try writer.string(range.text);
            return "v";
        }
        if (eql(property, "version")) {
            try writer.signatureStr("u");
            try writer.uint32(1);
            return "v";
        }
        const value = if (eql(property, "MinimumValue"))
            range.minimum
        else if (eql(property, "MaximumValue"))
            range.maximum
        else if (eql(property, "MinimumIncrement"))
            range.step
        else if (eql(property, "CurrentValue"))
            range.current
        else
            return null;
        try writer.signatureStr("d");
        try writer.double(value);
        return "v";
    }

    fn textValue(node: Node) []const u8 {
        return if (node.properties.role == .heading) node.properties.name else node.properties.value;
    }

    fn answer(self: *Bridge, object: Object, nodes: []const phantom.semantics.Node, interface: []const u8, method: []const u8, reader: *dbus.Reader, writer: *dbus.Writer) !?[]const u8 {
        if (object == .node) {
            if (object.node.properties.role == .tab_list and eql(interface, selection_interface))
                return self.answerTabSelection(object.node, nodes, method, reader, writer);
            if (object.node.properties.role == .table and eql(interface, table_interface))
                return self.answerTable(object.node, nodes, method, reader, writer);
            if (object.node.properties.role == .table_cell and eql(interface, cell_interface))
                return self.answerCell(object.node, nodes, method, writer);
        }
        if (eql(interface, collection) and eql(method, "GetMatches") and supports(object, collection)) {
            return try self.collectionMatches(object, nodes, reader, writer);
        }
        if (object == .app and eql(interface, application)) {
            if (eql(method, "GetApplicationBusAddress") or eql(method, "GetLocale")) {
                try writer.string("");
                return "s";
            }
        }
        if (object == .node and eql(interface, text_interface) and eql(method, "GetText") and supports(object, text_interface)) {
            const start = try reader.int32();
            const end = try reader.int32();
            try writer.string(textRange(textValue(object.node), start, end));
            return "s";
        }
        if (object == .node and eql(interface, editable_text) and eql(method, "SetTextContents")) {
            const value = try reader.string();
            try writer.boolean(phantom.semantics.perform(self.root, self.focus, object.node.id, .{ .set_text = value }));
            return "b";
        }
        if (object == .node and eql(interface, component) and eql(method, "GrabFocus")) {
            try writer.boolean(phantom.semantics.perform(self.root, self.focus, object.node.id, .focus));
            return "b";
        }
        if (object == .node and eql(interface, action_interface)) {
            if (eql(method, "DoAction")) {
                const index = try reader.int32();
                try writer.boolean(index == 0 and phantom.semantics.perform(self.root, self.focus, object.node.id, .activate));
                return "b";
            }
            if (eql(method, "GetActions")) {
                const arr = try writer.beginArray(8);
                if (object.node.properties.activate != null) {
                    try writer.pad(8);
                    try writer.string("activate");
                    try writer.string("Activate this control");
                    try writer.string("");
                }
                writer.endArray(arr);
                return "a(sss)";
            }
        }
        if (eql(interface, "org.freedesktop.DBus.Properties")) {
            const requested = try reader.string();
            const property = try reader.string();
            if (object == .node and eql(requested, value_interface)) {
                return self.valueProperty(object.node, method, property, reader, writer);
            }
            if (object == .node and eql(requested, selection_interface) and eql(property, "NSelectedChildren") and
                eql(method, "Get") and object.node.properties.role == .tab_list)
            {
                try writer.signatureStr("i");
                try writer.int32(@intFromBool(selectedTab(object.node, nodes) != null));
                return "v";
            }
            if (object == .node and eql(requested, action_interface) and eql(property, "NActions") and eql(method, "Get")) {
                try writer.signatureStr("i");
                try writer.int32(@intFromBool(object.node.properties.activate != null));
                return "v";
            }
            if (object == .node and eql(requested, text_interface) and eql(property, "CharacterCount") and eql(method, "Get") and supports(object, text_interface)) {
                try writer.signatureStr("i");
                const count = std.unicode.utf8CountCodepoints(textValue(object.node)) catch 0;
                try writer.int32(@intCast(@min(count, std.math.maxInt(i32))));
                return "v";
            }
            if (object == .app and eql(requested, application) and eql(property, "Id")) {
                if (eql(method, "Set")) {
                    if (!eql(try reader.signatureStr(), "i")) return error.InvalidArgument;
                    self.application_id = try reader.int32();
                    return "";
                }
                if (eql(method, "Get")) {
                    try writer.signatureStr("i");
                    try writer.int32(self.application_id);
                    return "v";
                }
            }
            if (object == .app and eql(requested, application) and eql(method, "Get")) {
                if (eql(property, "ToolkitName") or eql(property, "Version") or eql(property, "AtspiVersion")) {
                    try writer.signatureStr("s");
                    try writer.string(if (eql(property, "ToolkitName")) "PhantomUI" else "");
                    return "v";
                }
            }
            if (object == .node and eql(method, "Get")) {
                if (eql(requested, table_interface) and object.node.properties.role == .table)
                    return if (try self.tableProperty(writer, object.node, property)) "v" else null;
                if (eql(requested, cell_interface) and object.node.properties.role == .table_cell)
                    return if (try self.cellProperty(writer, nodes, object.node, property)) "v" else null;
            }
            if (!eql(method, "Get") or !eql(requested, accessible)) return null;
            if (eql(property, "Name") or eql(property, "Description") or eql(property, "HelpText")) {
                try writer.signatureStr("s");
                try writer.string(if (eql(property, "Name"))
                    (if (object == .node) blk: {
                        if (object.node.properties.role == .tab_panel) {
                            if (relatedTabNode(nodes, object.node, .tab)) |tab| break :blk tab.properties.name;
                        }
                        break :blk object.node.properties.name;
                    } else self.title)
                else if (object == .node and eql(property, "Description"))
                    (if (object.node.properties.error_message.len != 0) object.node.properties.error_message else if (object.node.properties.has_listbox) object.node.properties.value else sortDescription(object.node.properties) orelse object.node.properties.description)
                else
                    "");
            } else if (eql(property, "ChildCount")) {
                try writer.signatureStr("i");
                try writer.int32(childCount(object, nodes));
            } else if (eql(property, "Parent")) {
                try writer.signatureStr("(so)");
                switch (object) {
                    .app => if (self.desktop_bus_len != 0) {
                        try reference(writer, self.desktop_bus[0..self.desktop_bus_len], self.desktop_path[0..self.desktop_path_len]);
                    } else try reference(writer, "", null_path),
                    .window => try self.writeRef(writer, .app),
                    .node => |node| if (node.parent) |id| {
                        var buf: [80]u8 = undefined;
                        const path = try std.fmt.bufPrint(&buf, prefix ++ "{d}", .{id});
                        try reference(writer, self.bus.unique_name.?, path);
                    } else try self.writeRef(writer, .window),
                }
            } else return null;
            return "v";
        }
        if (!eql(interface, accessible)) return null;
        if (eql(method, "GetApplication")) {
            try self.writeRef(writer, .app);
            return "(so)";
        }
        if (eql(method, "GetRole")) {
            try writer.uint32(object.role());
            return "u";
        }
        if (eql(method, "GetIndexInParent")) {
            var index: i32 = if (object == .app) -1 else 0;
            if (object == .node) {
                for (nodes) |node| {
                    if (node.id == object.node.id) break;
                    if (node.parent == object.node.parent) index += 1;
                }
            }
            try writer.int32(index);
            return "i";
        }
        if (eql(method, "GetState")) {
            const arr = try writer.beginArray(4);
            for (stateFlags(object, self.active)) |word| try writer.uint32(word);
            writer.endArray(arr);
            return "au";
        }
        if (eql(method, "GetAttributes") or eql(method, "GetRelationSet")) {
            const arr = try writer.beginArray(8);
            if (eql(method, "GetAttributes")) {
                var attribute_buffer: [24]u8 = undefined;
                for (attribute_names) |name| {
                    if (attribute(object, name, &attribute_buffer)) |value| {
                        try writer.pad(8);
                        try writer.string(name);
                        try writer.string(value);
                    }
                }
            }
            if (eql(method, "GetRelationSet") and object == .node) {
                const role = object.node.properties.role;
                if (role == .radio_button and object.node.parent != null) {
                    try writer.pad(8);
                    try writer.uint32(5); // member-of
                    const refs = try writer.beginArray(8);
                    for (nodes) |node| {
                        if (node.parent == object.node.parent and node.properties.role == .radio_button) {
                            try self.writeRef(writer, .{ .node = node });
                        }
                    }
                    writer.endArray(refs);
                }
                if (object.node.properties.disclosure_id) |disclosure_id| {
                    for (nodes) |node| {
                        if (node.id == object.node.id or node.properties.disclosure_id != disclosure_id) continue;
                        try writer.pad(8);
                        // controller-for or controlled-by
                        try writer.uint32(if (object.node.properties.expanded != null) 3 else 4);
                        const refs = try writer.beginArray(8);
                        try self.writeRef(writer, .{ .node = node });
                        writer.endArray(refs);
                        break;
                    }
                }
                if (role == .tab or role == .tab_panel) {
                    if (relatedTabNode(nodes, object.node, if (role == .tab) .tab_panel else .tab)) |related| {
                        try writer.pad(8);
                        try writer.uint32(if (role == .tab) 3 else 2); // controller-for / labelled-by
                        const refs = try writer.beginArray(8);
                        try self.writeRef(writer, .{ .node = related });
                        writer.endArray(refs);
                    }
                }
            }
            writer.endArray(arr);
            return if (eql(method, "GetAttributes")) "a{ss}" else "a(ua(so))";
        }
        if (eql(method, "GetInterfaces")) {
            const arr = try writer.beginArray(4);
            for (interface_names) |name| if (supports(object, name)) try writer.string(name);
            writer.endArray(arr);
            return "as";
        }
        if (eql(method, "GetChildren") or eql(method, "GetChildAtIndex")) {
            const all = eql(method, "GetChildren");
            const requested = if (all) 0 else try reader.int32();
            const arr = if (all) try writer.beginArray(8) else null;
            if (object == .app and (all or requested == 0)) {
                try self.writeRef(writer, .window);
                if (!all) return "(so)";
            }
            var index: i32 = 0;
            for (nodes) |node| {
                if (!isChild(object, node)) continue;
                if (all or requested == index) {
                    try self.writeRef(writer, .{ .node = node });
                    if (!all) return "(so)";
                }
                index += 1;
            }
            if (arr) |array| {
                writer.endArray(array);
                return "a(so)";
            }
            try reference(writer, "", null_path);
            return "(so)";
        }
        return null;
    }
};

fn textRange(value: []const u8, start: i32, end: i32) []const u8 {
    if (start < 0 or (end >= 0 and end < start)) return "";
    const view = std.unicode.Utf8View.init(value) catch return "";
    var iter = view.iterator();
    var index: i32 = 0;
    var cursor: usize = 0;
    var from = value.len;
    while (iter.nextCodepointSlice()) |bytes| {
        if (index == start) from = cursor;
        if (index == end) return value[from..cursor];
        index += 1;
        cursor += bytes.len;
    }
    return value[from..];
}
