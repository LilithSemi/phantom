//! A fixed-height, virtualized table with a header outside the row viewport.
const std = @import("std");
const phantom = @import("../../phantom.zig");

pub const DataTable = struct {
    pub const Column = struct {
        label: []const u8,
        weight: u16 = 1,
        /// Compare two source records in ascending order. Null makes a static header.
        compare: ?*const fn (ctx: *anyopaque, a: usize, b: usize) std.math.Order = null,
    };

    pub const LoadState = enum { ready, loading, failed };

    columns: []const Column,
    count: usize,
    /// Returns the text for the given source record and column.
    cell: *const fn (ctx: *anyopaque, b: *phantom.BuildContext, record: usize, column: usize) []const u8,
    ctx: *anyopaque = undefined,
    height: f32 = 320,
    row_height: f32 = 40,
    row_selection: bool = false,
    /// Called when a keyboard or accessibility action changes selection. The selection is borrowed.
    on_selection_change: ?*const fn (ctx: *anyopaque, selection: Selection) void = null,
    /// Open a record by clicking a cell, pressing Enter, or activating the cell through accessibility.
    on_row_activate: ?*const fn (ctx: *anyopaque, record: usize) void = null,
    /// Highlight the record currently displayed by an accompanying details view.
    active_record: ?usize = null,
    /// Match a source record against a nonempty, trimmed query. Null disables filtering.
    filter: ?*const fn (ctx: *anyopaque, record: usize, query: []const u8) bool = null,
    filter_controller: ?*FilterController = null,
    /// Change when a record's sort or filter values change. Source indices identify
    /// records and should stay stable while the table is mounted.
    data_version: u64 = 0,
    /// Keep the existing records available during refresh to retain selection and position.
    load_state: LoadState = .ready,
    on_retry: ?*const fn (ctx: *anyopaque) void = null,

    pub fn widget(self: *const DataTable) phantom.Widget {
        return phantom.StatefulWidget(DataTable, self);
    }

    pub const FilterController = struct {
        state: ?*State = null,

        /// The current query, borrowed until the next change or detach.
        pub fn query(self: *const FilterController) []const u8 {
            return if (self.state) |s| s.query else "";
        }

        /// Changes the mounted table's query and updates the search field.
        /// Returns false while detached.
        pub fn setQuery(self: *FilterController, text: []const u8) !bool {
            const s = self.state orelse return false;
            try s.setQuery(text, true);
            return true;
        }
    };

    const Sort = struct { column: usize, descending: bool };
    const cell_id_format = "table-{x}-record-{d}-column-{d}";

    pub const Selection = struct {
        table: *const State,
        /// Source record targeted by the action, if this is a change notification.
        changed_record: ?usize = null,

        pub fn contains(self: Selection, record: usize) bool {
            if (record >= self.table.selected.bit_length) return false;
            if (self.table.selected.isSet(record)) return true;
            const range = self.table.range orelse return false;
            const indices = range.indices();
            return std.mem.indexOfScalar(usize, self.table.order.items[indices.start..indices.end], record) != null;
        }

        pub fn count(self: Selection) usize {
            var result = self.table.selected.count();
            if (self.table.range) |range| {
                const indices = range.indices();
                for (self.table.order.items[indices.start..indices.end]) |record| {
                    if (!self.table.selected.isSet(record)) result += 1;
                }
            }
            return result;
        }

        pub fn hiddenCount(self: Selection) usize {
            if (self.table.order.items.len == self.table.records.items.len) return 0;
            var visible: usize = 0;
            for (self.table.order.items, 0..) |record, index| {
                if (self.table.rowSelected(record, index)) visible += 1;
            }
            return self.count() - visible;
        }
    };

    const Range = struct {
        anchor: usize,
        end: usize,

        fn indices(self: Range) struct { start: usize, end: usize } {
            return .{ .start = @min(self.anchor, self.end), .end = @max(self.anchor, self.end) + 1 };
        }
    };

    pub const State = struct {
        base: phantom.StateBase = .{},
        columns: []Column = &.{},
        records: std.ArrayList(usize) = .empty,
        order: std.ArrayList(usize) = .empty,
        cell: @FieldType(DataTable, "cell") = undefined,
        ctx: *anyopaque = undefined,
        height: f32 = 320,
        row_height: f32 = 40,
        data_version: u64 = 0,
        sort: ?Sort = null,
        last_record: ?usize = null,
        focused_row: ?*Row.State = null,
        restore_record: ?usize = null,
        reveal_index: ?usize = null,
        row_revision: u64 = 0,
        scroll: phantom.ScrollController = .{},
        scale: f32 = 1,
        last_column: usize = 0,
        entry_buffer: [96]u8 = undefined,
        selected: std.DynamicBitSetUnmanaged = .{},
        range: ?Range = null,
        extending_range: bool = false,
        row_selection: bool = false,
        on_selection_change: @FieldType(DataTable, "on_selection_change") = null,
        on_row_activate: @FieldType(DataTable, "on_row_activate") = null,
        active_record: ?usize = null,
        filter: @FieldType(DataTable, "filter") = null,
        filter_controller: ?*FilterController = null,
        search: phantom.TextFieldController = .{},
        query: []const u8 = "",
        focus_search: bool = false,
        filter_announcement: ?phantom.Scheduler.Handle = null,
        load_state: LoadState = .ready,
        on_retry: @FieldType(DataTable, "on_retry") = null,

        const Control = enum { search, status, retry, clear };

        pub fn initState(s: *State, config: *const DataTable) !void {
            s.load_state = config.load_state;
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const DataTable) !void {
            const gpa = s.base.gpa();
            const columns = try gpa.alloc(Column, config.columns.len);
            var copied: usize = 0;
            errdefer freeColumns(gpa, columns, copied);
            for (config.columns, columns) |source, *column| {
                column.* = source;
                column.label = try gpa.dupe(u8, source.label);
                copied += 1;
            }
            const count_changed = s.records.items.len != config.count;
            try s.records.ensureTotalCapacity(gpa, config.count);
            try s.order.ensureTotalCapacity(gpa, config.count);
            if (count_changed or !config.row_selection) s.commitRange();
            try s.selected.resize(gpa, if (config.row_selection) config.count else 0, false);
            s.records.items.len = config.count;

            const sort_changed = if (s.sort) |active| blk: {
                if (active.column >= columns.len or columns[active.column].compare == null) {
                    s.sort = null;
                    break :blk true;
                }
                break :blk columns[active.column].compare != s.columns[active.column].compare;
            } else false;
            const refresh = count_changed or sort_changed or s.filter != config.filter or s.data_version != config.data_version;
            freeColumns(gpa, s.columns, s.columns.len);
            s.columns = columns;
            s.row_revision +%= 1;
            s.cell = config.cell;
            s.ctx = config.ctx;
            s.height = if (std.math.isFinite(config.height) and config.height > 0) config.height else 320;
            s.row_height = if (std.math.isFinite(config.row_height) and config.row_height > 0) config.row_height else 40;
            s.data_version = config.data_version;
            s.row_selection = config.row_selection;
            s.on_selection_change = config.on_selection_change;
            s.on_row_activate = config.on_row_activate;
            s.active_record = config.active_record;
            s.filter = config.filter;
            s.attachFilter(if (s.filter != null) config.filter_controller else null);
            if (s.last_record) |record| if (record >= config.count) {
                s.last_record = null;
            };
            if (refresh) s.reorder();
            s.on_retry = config.on_retry;
            if (s.load_state != config.load_state) s.changeLoadState(config.load_state);
        }

        fn controlId(s: *State, buffer: []u8, control: Control) []const u8 {
            return std.fmt.bufPrint(buffer, "table-{x}-{s}", .{ @intFromPtr(s), @tagName(control) }) catch unreachable;
        }

        fn requestFocus(s: *State, id: []const u8) void {
            const focus = s.base.element.owner.focus orelse return;
            focus.requestFocusById(s.base.gpa(), id) catch
                s.base.sink().report(.oom, "out of memory restoring table focus");
        }

        fn changeLoadState(s: *State, next: LoadState) void {
            var buffer: [96]u8 = undefined;
            const focus = s.base.element.owner.focus;
            const focused = if (focus) |manager| manager.focusedId() orelse "" else "";
            const move_focus = s.focused_row != null or
                std.mem.eql(u8, focused, s.controlId(&buffer, .status)) or
                std.mem.eql(u8, focused, s.controlId(&buffer, .retry)) or
                std.mem.eql(u8, focused, s.controlId(&buffer, .clear));
            s.load_state = next;
            s.cancelFilterAnnouncement();
            s.restore_record = null;
            if (move_focus) {
                if (next == .ready and s.order.items.len != 0 and s.columns.len != 0) {
                    const previous = s.last_record orelse s.order.items[0];
                    const index = std.mem.indexOfScalar(usize, s.order.items, previous) orelse 0;
                    s.reveal_index = index;
                    const id = std.fmt.bufPrint(&buffer, cell_id_format, .{
                        @intFromPtr(s), s.order.items[index], @min(s.last_column, s.columns.len - 1),
                    }) catch unreachable;
                    s.requestFocus(id);
                } else {
                    const target: Control = switch (next) {
                        .loading => .status,
                        .failed => if (s.on_retry != null) .retry else .status,
                        .ready => if (s.filter != null) .search else .status,
                    };
                    s.requestFocus(s.controlId(&buffer, target));
                }
            }
            const message = if (next == .ready and s.order.items.len != 0) "Records loaded" else s.noticeTitle();
            phantom.semantics.announce(s.base.element.owner, message) catch
                s.base.sink().report(.oom, "out of memory announcing table status");
        }

        fn noticeTitle(s: *State) []const u8 {
            return switch (s.load_state) {
                .ready => if (s.records.items.len == 0) "No records" else "No matching records",
                .loading => "Loading records",
                .failed => "Could not load records",
            };
        }

        fn retry(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.load_state == .failed) {
                if (s.on_retry) |callback| callback(s.ctx);
            }
        }

        fn clearFilter(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.setQuery("", true) catch {
                s.base.sink().report(.oom, "out of memory clearing the table filter");
                return;
            };
            var buffer: [96]u8 = undefined;
            s.requestFocus(s.controlId(&buffer, .search));
        }

        fn freeColumns(gpa: std.mem.Allocator, columns: []Column, initialized: usize) void {
            for (columns[0..initialized]) |column| gpa.free(column.label);
            gpa.free(columns);
        }

        pub fn dispose(s: *State) void {
            const gpa = s.base.gpa();
            freeColumns(gpa, s.columns, s.columns.len);
            s.records.deinit(gpa);
            s.order.deinit(gpa);
            s.selected.deinit(gpa);
            gpa.free(s.query);
            s.attachFilter(null);
            s.cancelFilterAnnouncement();
        }

        fn attachFilter(s: *State, controller: ?*FilterController) void {
            if (s.filter_controller) |previous| {
                if (previous.state == s) previous.state = null;
            }
            s.filter_controller = controller;
            if (controller) |value| value.state = s;
        }

        fn filterChanged(ctx: *anyopaque, text: []const u8) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.setQuery(text, false) catch s.base.sink().report(.oom, "out of memory updating the table query");
        }

        fn setQuery(s: *State, text: []const u8, sync_field: bool) !void {
            if (std.mem.eql(u8, s.query, text)) return;
            const gpa = s.base.gpa();
            const query = try gpa.dupe(u8, text);
            errdefer gpa.free(query);
            if (sync_field) try s.search.setText(query);
            gpa.free(s.query);
            s.query = query;
            s.updateVisible();
            phantom.markNeedsBuild(s);
            s.scheduleFilterAnnouncement();
        }

        fn cancelFilterAnnouncement(s: *State) void {
            if (s.filter_announcement) |handle| s.base.scheduler().cancel(handle);
            s.filter_announcement = null;
        }

        fn scheduleFilterAnnouncement(s: *State) void {
            s.cancelFilterAnnouncement();
            if (s.load_state != .ready) return;
            s.filter_announcement = s.base.scheduler().every(s.base.gpa(), 300 * std.time.ns_per_ms, s, announceFilter) catch {
                s.announceStatus(true);
                return;
            };
        }

        fn announceFilter(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.cancelFilterAnnouncement();
            if (s.filter != null) s.announceStatus(true);
        }

        fn selectionStatus(s: *const State, buffer: []u8) []const u8 {
            const selection: Selection = .{ .table = s };
            const hidden = selection.hiddenCount();
            return if (hidden == 0)
                std.fmt.bufPrint(buffer, "{d} selected", .{selection.count()}) catch unreachable
            else
                std.fmt.bufPrint(buffer, "{d} selected, {d} hidden", .{ selection.count(), hidden }) catch unreachable;
        }

        fn announceStatus(s: *State, include_results: bool) void {
            if (s.load_state != .ready) return;
            var selection_buffer: [64]u8 = undefined;
            const selected: Selection = .{ .table = s };
            const selection = if (s.row_selection and (!include_results or selected.count() != 0))
                s.selectionStatus(&selection_buffer)
            else
                "";
            var result_buffer: [64]u8 = undefined;
            const results = switch (s.order.items.len) {
                0 => if (s.records.items.len == 0) "No records" else "No matching records",
                1 => "1 matching record",
                else => std.fmt.bufPrint(&result_buffer, "{d} matching records", .{s.order.items.len}) catch unreachable,
            };
            var combined: [132]u8 = undefined;
            const message = if (!include_results) selection else if (selection.len == 0) results else std.fmt.bufPrint(&combined, "{s}. {s}", .{ results, selection }) catch unreachable;
            phantom.semantics.announce(s.base.element.owner, message) catch
                s.base.sink().report(.oom, "out of memory announcing table status");
        }

        fn sortBy(s: *State, column: usize) void {
            const descending = if (s.sort) |current| current.column == column and !current.descending else false;
            s.sort = .{ .column = column, .descending = descending };
            s.reorder();
            phantom.markNeedsBuild(s);
        }

        fn reorder(s: *State) void {
            for (s.records.items, 0..) |*record, index| record.* = index;
            if (s.sort != null) std.mem.sortUnstable(usize, s.records.items, s, lessThan);
            s.updateVisible();
        }

        fn updateVisible(s: *State) void {
            s.row_revision +%= 1;
            s.commitRange();
            const remembered = if (s.focused_row) |row| row.record else s.last_record;
            const rank = if (remembered) |record| std.mem.indexOfScalar(usize, s.records.items, record) else null;
            const query = std.mem.trim(u8, s.query, " \t\r\n");
            const filter = if (query.len != 0) s.filter else null;
            s.order.clearRetainingCapacity();
            var nearest: ?usize = null;
            var best_distance: usize = std.math.maxInt(usize);
            for (s.records.items, 0..) |record, index| {
                if (filter) |matches| {
                    if (!matches(s.ctx, record, query)) continue;
                }
                if (rank) |target| {
                    const distance = @max(target, index) - @min(target, index);
                    // Prefer the following record when both neighbors are equally near.
                    if (distance <= best_distance) {
                        best_distance = distance;
                        nearest = s.order.items.len;
                    }
                }
                s.order.appendAssumeCapacity(record);
            }
            s.restore_record = null;
            s.reveal_index = nearest orelse if (s.order.items.len != 0) 0 else null;
            s.focus_search = s.focused_row != null and s.order.items.len == 0 and s.filter != null;
            if (nearest) |index| {
                s.last_record = s.order.items[index];
                if (s.focused_row != null) s.restore_record = s.last_record;
            }
        }

        fn lessThan(s: *const State, a: usize, b: usize) bool {
            const active = s.sort.?;
            return switch (s.columns[active.column].compare.?(s.ctx, a, b)) {
                .eq => a < b,
                .lt => !active.descending,
                .gt => active.descending,
            };
        }

        fn firstCellId(s: *const State, allocator: std.mem.Allocator, record: usize) ![]const u8 {
            return std.fmt.allocPrint(allocator, cell_id_format, .{ @intFromPtr(s), record, 0 });
        }

        fn tabEntryId(ctx: *anyopaque) ?[]const u8 {
            const s: *State = @ptrCast(@alignCast(ctx));
            const record = s.last_record orelse return null;
            return std.fmt.bufPrint(&s.entry_buffer, cell_id_format, .{ @intFromPtr(s), record, @min(s.last_column, s.columns.len -| 1) }) catch unreachable;
        }

        fn commitRange(s: *State) void {
            const range = s.range orelse return;
            const indices = range.indices();
            for (s.order.items[indices.start..indices.end]) |record| s.selected.set(record);
            s.range = null;
        }

        fn selectionChanged(s: *State, record: usize) void {
            if (s.on_selection_change) |callback| callback(s.ctx, .{ .table = s, .changed_record = record });
            if (s.filter_announcement == null) s.announceStatus(false);
            phantom.markNeedsBuild(s);
        }

        fn toggleRow(s: *State, record: usize) void {
            s.commitRange();
            s.selected.toggle(record);
            s.selectionChanged(record);
        }

        fn extendRange(s: *State, from: usize, to: usize) void {
            if (to >= s.order.items.len) return;

            s.extending_range = true;
            defer s.extending_range = false;
            if (!s.focusCell(to, s.last_column)) return;
            s.range = .{ .anchor = if (s.range) |range| range.anchor else from, .end = to };
            s.selectionChanged(s.order.items[to]);
        }

        fn focusCell(s: *State, row: usize, column: usize) bool {
            if (row >= s.order.items.len or column >= s.columns.len) return false;
            const manager = s.base.element.owner.focus orelse return false;
            var buffer: [96]u8 = undefined;
            const id = std.fmt.bufPrint(&buffer, cell_id_format, .{ @intFromPtr(s), s.order.items[row], column }) catch unreachable;
            return manager.focusById(id);
        }

        fn rowVisible(ctx: *anyopaque, row: usize) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            const view = s.scroll.view orelse return false;
            const extent = s.row_height * s.scale;
            const top = @as(f32, @floatFromInt(row)) * extent;
            const visible_height = @min(extent, view.viewport.height);
            return visible_height > 0 and top >= view.offset.y and top + visible_height <= view.offset.y + view.viewport.height;
        }

        fn revealRow(ctx: *anyopaque, row: usize) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (row >= s.order.items.len or !s.scroll.attached()) return false;
            s.reveal_index = row;
            s.restore_record = null;
            phantom.markNeedsBuild(s);
            return true;
        }

        fn selectedAt(ctx: *anyopaque, row: usize) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            return row < s.order.items.len and s.rowSelected(s.order.items[row], row);
        }

        fn setRowSelected(ctx: *anyopaque, row: usize, selected: bool) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.row_selection or row >= s.order.items.len) return false;
            const record = s.order.items[row];
            if (s.rowSelected(record, row) != selected) s.toggleRow(record);
            return true;
        }

        fn rowSelected(s: *const State, record: usize, index: usize) bool {
            if (!s.row_selection) return false;
            if (s.selected.isSet(record)) return true;
            const range = s.range orelse return false;
            const indices = range.indices();
            return index >= indices.start and index < indices.end;
        }

        fn rowBuilder(ctx: *anyopaque, b: *phantom.BuildContext, index: usize) phantom.Widget {
            const s: *State = @ptrCast(@alignCast(ctx));
            const record = s.order.items[index];
            const autofocus = s.restore_record == record;
            if (autofocus) s.restore_record = null;
            return b.new(Row{ .table = s, .record = record, .index = index, .autofocus = autofocus }).widget();
        }

        fn buildNotice(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const title = s.noticeTitle();
            var items: [4]phantom.Widget = undefined;
            items[0] = b.new(phantom.Text{ .text = title, .color = theme.color(.on_surface_variant), .wrap = true }).widget();
            var len: usize = 1;
            var buffer: [96]u8 = undefined;
            const clear = s.load_state == .ready and s.filter != null and s.query.len != 0;
            if (clear or (s.load_state == .failed and s.on_retry != null)) {
                items[len] = b.new(phantom.Button{
                    .variant = .tonal,
                    .radius = theme.shape.full,
                    .id = try b.arena.dupe(u8, s.controlId(&buffer, if (clear) .clear else .retry)),
                    .on_tap = if (clear) clearFilter else retry,
                    .ctx = s,
                    .child = b.new(phantom.Text{ .text = if (clear) "Clear filter" else "Retry" }).widget(),
                }).widget();
                len += 1;
            }
            if (s.load_state == .loading) {
                const bars = try b.arena.alloc(phantom.Widget, s.columns.len);
                for (s.columns, bars) |column, *bar| {
                    bar.* = weighted(b, column, b.new(phantom.Padding{
                        .insets = .symmetric(10, 0),
                        .child = b.new(phantom.ColoredBox{ .color = theme.color(.outline_variant), .radius = 4 }).widget(),
                    }).widget());
                }
                const line = b.new(phantom.SizedBox{
                    .height = 8,
                    .child = b.new(phantom.Row(.{ .cross = .stretch, .children = bars })).widget(),
                }).widget();
                for (items[1..]) |*item| item.* = line;
                len = items.len;
            }
            return b.new(phantom.Focus{
                .programmatic_only = true,
                .id = try b.arena.dupe(u8, s.controlId(&buffer, .status)),
                .semantics = .{ .role = .group, .name = title },
                .child = b.new(phantom.Center(.{ .child = b.new(phantom.Column(.{
                    .main = .center,
                    .cross = .center,
                    .gap = 8,
                    .children = b.newSlice(phantom.Widget, items[0..len]),
                })).widget() })).widget(),
            }).widget();
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            s.scale = phantom.MediaQuery.of(b).dpr;
            const header = try b.arena.alloc(phantom.Widget, s.columns.len);
            for (s.columns, header, 0..) |column, *child, i| {
                child.* = weighted(b, column, b.new(Header{ .table = s, .column = i }).widget());
            }
            const heading = b.new(phantom.Row(.{ .cross = .stretch, .children = header }));
            const list = b.new(phantom.ListView{
                .count = s.order.items.len,
                .item_extent = s.row_height,
                .builder = rowBuilder,
                .ctx = s,

                .keyboard_navigation = false,
                .reveal_index = s.reveal_index,
                .controller = &s.scroll,
            });
            s.reveal_index = null;
            const body = b.new(phantom.Focus{
                .enabled = s.order.items.len != 0 and s.columns.len != 0,
                .tab_group = true,
                .tab_entry_id = tabEntryId,
                .ctx = s,
                .child = list.widget(),
            });
            const theme = phantom.Theme.of(b);
            var children: [4]phantom.Widget = undefined;
            var len: usize = 0;
            var buffer: [96]u8 = undefined;
            if (s.filter != null) {
                children[len] = b.new(phantom.TextField{
                    .text = s.query,
                    .outlined = true,
                    .label = "Filter records",
                    .id = try b.arena.dupe(u8, s.controlId(&buffer, .search)),
                    .controller = &s.search,
                    .autofocus = s.focus_search,
                    .on_change = filterChanged,
                    .ctx = s,
                }).widget();
                s.focus_search = false;
                len += 1;
            }
            const ready = s.load_state == .ready;
            const show_notice = !ready or s.order.items.len == 0;
            var layers = [_]phantom.Widget{ body.widget(), undefined };
            if (show_notice) layers[1] = try s.buildNotice(b);
            const rows = b.new(phantom.Stack{
                .children = b.newSlice(phantom.Widget, layers[0..if (show_notice) 2 else 1]),
                .hide_first = !ready,
            }).widget();
            const header_row = b.new(phantom.Focus{
                .enabled = false,
                .semantics = .{ .role = .table_row },
                .child = heading.widget(),
            }).widget();
            const sticky_header = b.new(phantom.SizedBox{
                .height = s.row_height,
                .child = b.new(phantom.DecoratedBox{ .color = theme.color(.surface_low), .child = header_row }).widget(),
            }).widget();
            children[len] = b.new(phantom.Expanded(.{ .child = b.new(phantom.Focus{
                .enabled = false,
                .semantics = .{
                    .role = .table,
                    .table = .{
                        .rows = if (ready) s.order.items.len else 0,
                        .columns = s.columns.len,
                        .revision = s.row_revision,
                        .row_visible = if (ready) rowVisible else null,
                        .reveal_row = if (ready) revealRow else null,
                        .selected_at = if (ready and s.row_selection) selectedAt else null,
                        .set_row_selected = if (ready and s.row_selection) setRowSelected else null,
                    },
                    .context = s,
                },
                .child = b.new(phantom.Column(.{ .cross = .stretch, .children = b.newSlice(phantom.Widget, &.{
                    sticky_header,
                    b.new(phantom.Expanded(.{ .child = rows })).widget(),
                }) })).widget(),
            }).widget() })).widget();
            len += 1;
            if (s.row_selection) {
                var status_buffer: [64]u8 = undefined;
                const status = s.selectionStatus(&status_buffer);
                children[len] = b.new(phantom.SizedBox{ .height = 28, .child = cellText(b, try b.arena.dupe(u8, status), null) }).widget();
                len += 1;
            }
            return b.new(phantom.SizedBox{
                .height = s.height,
                .child = b.new(phantom.Column(.{ .cross = .stretch, .children = b.newSlice(phantom.Widget, children[0..len]) })).widget(),
            }).widget();
        }
    };
};

fn weighted(b: *phantom.BuildContext, column: DataTable.Column, child: phantom.Widget) phantom.Widget {
    return b.new(phantom.Expanded(.{ .flex = @max(1, column.weight), .child = child })).widget();
}

fn cellText(b: *phantom.BuildContext, text: []const u8, color: ?phantom.Color) phantom.Widget {
    const theme = phantom.Theme.of(b);
    return b.new(phantom.Padding{
        .insets = .symmetric(10, 0),
        .child = b.new(phantom.Align{
            .alignment = .center_left,
            .child = b.new(phantom.ClipRRect{
                .radius = 0,
                .child = b.new(phantom.Text{ .text = text, .size = theme.typography.label, .color = color }).widget(),
            }).widget(),
        }).widget(),
    }).widget();
}

const Header = struct {
    table: *DataTable.State,
    column: usize,

    fn widget(self: *const Header) phantom.Widget {
        return phantom.StatefulWidget(Header, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        config: Header = undefined,

        pub fn initState(s: *State, config: *const Header) !void {
            s.config = config.*;
        }

        pub fn didUpdateWidget(s: *State, config: *const Header) !void {
            s.config = config.*;
        }

        fn tap(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.config.table.sortBy(s.config.column);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const column = s.config.table.columns[s.config.column];
            if (column.compare == null) return b.new(phantom.Focus{
                .enabled = false,
                .semantics = .{ .role = .column_header, .header = .{ .index = s.config.column } },
                .child = cellText(b, column.label, null),
            }).widget();
            const label = if (s.config.table.sort) |sort|
                (if (sort.column == s.config.column)
                    try b.arena.print("{s} {s}", .{ column.label, if (sort.descending) "↓" else "↑" })
                else
                    column.label)
            else
                column.label;
            return b.new(phantom.Button{
                .variant = .text,
                .radius = phantom.Theme.of(b).shape.xs,
                .column_header = .{
                    .index = s.config.column,
                    .sort = if (s.config.table.sort) |sort|
                        (if (sort.column != s.config.column) .none else if (sort.descending) .descending else .ascending)
                    else
                        .none,
                },
                .padding = .{},
                .on_tap = tap,
                .ctx = s,
                .child = cellText(b, label, null),
            }).widget();
        }
    };
};

const Row = struct {
    table: *DataTable.State,
    record: usize,
    index: usize,
    autofocus: bool,

    fn widget(self: *const Row) phantom.Widget {
        return phantom.StatefulWidget(Row, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        table: *DataTable.State = undefined,
        record: usize = 0,
        index: usize = 0,
        autofocus: bool = false,
        name: phantom.focus.OwnedId = .{},

        pub fn initState(s: *State, config: *const Row) !void {
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const Row) !void {
            s.table = config.table;
            s.record = config.record;
            s.index = config.index;
            s.autofocus = config.autofocus;
        }

        pub fn dispose(s: *State) void {
            if (s.table.focused_row == s) {
                s.table.focused_row = null;
                if (!s.table.extending_range) s.table.commitRange();
            }
            s.name.deinit(s.base.gpa());
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const table = s.table;
            const theme = phantom.Theme.of(b);
            const cells = try b.arena.alloc(phantom.Widget, table.columns.len);
            var name: std.ArrayList(u8) = .empty;
            for (table.columns, cells, 0..) |column, *child, i| {
                const value = table.cell(table.ctx, b, s.record, i);
                if (i != 0) try name.appendSlice(b.arena, ", ");
                try name.appendSlice(b.arena, value);
                child.* = weighted(b, column, b.new(Cell{ .row = s, .column = i, .value = value }).widget());
            }
            try s.name.set(b.owner.gpa, name.items);
            const contents = b.new(phantom.Row(.{ .cross = .stretch, .children = cells }));
            const selected = table.rowSelected(s.record, s.index);
            const active = table.active_record == s.record;
            const stripe = if (s.index % 2 == 0) theme.color(.surface_low) else theme.surfaceFill(.background);
            const chosen = selected or active;
            const base = if (active) phantom.Color.mix(theme.color(.secondary_container), theme.color(.primary), 0.25) else if (selected) theme.color(.secondary_container) else stripe;
            const on = if (chosen) theme.color(.on_secondary_container) else theme.color(.on_surface);
            return b.new(phantom.Focus{
                .enabled = false,
                .semantics = .{
                    .role = .table_row,
                    .row_index = s.index,
                    .name = s.name.text orelse "",
                    .description = if (selected) "Selected" else "",
                    .selected = if (table.row_selection) selected else null,
                },
                .child = b.new(phantom.DecoratedBox{
                    .color = base,
                    .hover_color = phantom.theme.stateFill(base, on, .{ .hovered = true }),
                    .child = contents.widget(),
                }).widget(),
            }).widget();
        }
    };
};

const Cell = struct {
    row: *Row.State,
    column: usize,
    value: []const u8,

    fn widget(self: *const Cell) phantom.Widget {
        return phantom.StatefulWidget(Cell, self);
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        row: *Row.State = undefined,
        column: usize = 0,
        name: phantom.focus.OwnedId = .{},

        pub fn initState(s: *State, config: *const Cell) !void {
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const Cell) !void {
            s.row = config.row;
            s.column = config.column;
            try s.name.set(s.base.gpa(), config.value);
        }

        pub fn dispose(s: *State) void {
            const table = s.row.table;
            if (table.focused_row == s.row and table.last_column == s.column) focusChanged(s, false);
            s.name.deinit(s.base.gpa());
        }

        fn focusChanged(ctx: *anyopaque, focused: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const table = s.row.table;
            if (focused) {
                table.focused_row = s.row;
                table.last_record = s.row.record;
                table.last_column = s.column;
            } else if (table.focused_row == s.row) {
                table.focused_row = null;
                if (!table.extending_range) table.commitRange();
            }
        }

        fn activate(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const row = s.row;
            const table = row.table;
            const callback = table.on_row_activate orelse return;
            _ = table.focusCell(row.index, s.column);
            callback(table.ctx, row.record);
        }

        fn onKey(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            const row = s.row;
            const table = row.table;
            if (ev.mods.none()) {
                if (table.row_selection and ev.keysym == phantom.input.Keysym.fromCodepoint(' ')) {
                    if (ev.action == .press) table.toggleRow(row.record);
                    return true;
                }
                if (ev.action == .release) return false;
                if (table.on_row_activate != null and ev.keysym == .enter) {
                    if (ev.action == .press) activate(s);
                    return true;
                }
                switch (ev.keysym) {
                    .up => if (row.index > 0) {
                        _ = table.focusCell(row.index - 1, s.column);
                    },
                    .down => {
                        _ = table.focusCell(row.index + 1, s.column);
                    },
                    .left => if (s.column > 0) {
                        _ = table.focusCell(row.index, s.column - 1);
                    },
                    .right => {
                        _ = table.focusCell(row.index, s.column + 1);
                    },
                    else => return false,
                }
                return true;
            }
            if (!table.row_selection or ev.action == .release or !ev.mods.shift or ev.mods.ctrl or ev.mods.alt or ev.mods.super) return false;
            switch (ev.keysym) {
                .up => if (row.index > 0) table.extendRange(row.index, row.index - 1),
                .down => table.extendRange(row.index, row.index + 1),
                else => return false,
            }
            return true;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const row = s.row;
            const table = row.table;
            const theme = phantom.Theme.of(b);
            const value = s.name.text orelse "";
            const chosen = table.rowSelected(row.record, row.index) or table.active_record == row.record;
            const content = cellText(b, value, if (chosen) theme.color(.on_secondary_container) else null);
            const child = if (table.on_row_activate != null) b.new(phantom.GestureDetector{
                .on_tap = activate,
                .ctx = s,
                .child = content,
            }).widget() else content;
            return b.new(phantom.Focus{
                .id = try b.arena.print(DataTable.cell_id_format, .{ @intFromPtr(table), row.record, s.column }),
                .autofocus = row.autofocus and s.column == @min(table.last_column, table.columns.len -| 1),
                .on_focus_change = focusChanged,
                .on_key = onKey,
                .ctx = s,
                .outline = .{ .color = theme.color(.focus), .width = theme.controls.focus_width, .radius = 4 },
                .semantics = .{
                    .role = .table_cell,
                    .name = value,
                    .row_index = row.index,
                    .column_index = s.column,
                    .selected = if (table.row_selection) table.rowSelected(row.record, row.index) else null,
                    .activate = if (table.on_row_activate != null) activate else null,
                    .context = s,
                },
                .child = child,
            }).widget();
        }
    };
};

test "DataTable keeps the header fixed and restores the focused record after sorting" {
    const Fixture = struct {
        calls: usize = 0,

        fn cell(ctx: *anyopaque, b: *phantom.BuildContext, record: usize, _: usize) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return b.arena.print("Record {d}", .{record}) catch unreachable;
        }

        fn compare(_: *anyopaque, a: usize, b: usize) std.math.Order {
            return std.math.order(a, b);
        }

        fn headerY(h: *phantom.testing.Harness) !f32 {
            const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
            defer h.gpa.free(nodes);
            for (nodes) |node| {
                if (node.properties.role == .column_header and std.mem.startsWith(u8, node.properties.name, "Record")) return node.bounds.y;
            }
            return error.HeaderMissing;
        }
    };
    var fixture: Fixture = .{};
    const table = DataTable{
        .columns = &.{.{ .label = "Record", .compare = Fixture.compare }},
        .count = 3_000,
        .height = 220,
        .cell = Fixture.cell,
        .ctx = &fixture,
    };
    var h = try phantom.testing.mount(std.testing.allocator, table.widget());
    defer h.deinit();
    h.viewport = .{ .width = 340, .height = 220 };
    try h.pump();
    try h.pump();
    try h.collectFocus();
    const state = try h.stateOf(phantom.testing.find.byType(DataTable), DataTable.State);
    const list = try h.stateOf(phantom.testing.find.byType(phantom.ListView), phantom.ListView.State);
    try std.testing.expect(fixture.calls < 40);
    const header_y = try Fixture.headerY(&h);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(state.focused_row == null);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqual(@as(?usize, 0), state.last_record);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expectEqual(@as(?usize, 1), state.last_record);
    state.sortBy(0);
    state.sortBy(0);
    fixture.calls = 0;
    try h.pump();
    try h.collectFocus();
    try h.pump();
    const id = try state.firstCellId(h.arena.allocator(), 1);
    try std.testing.expectEqualStrings(id, h.focus.focusedId().?);
    try std.testing.expectEqual(@as(usize, 1), state.order.items[2_998]);
    try std.testing.expect(list.scrollController().offset().?.y > 110_000);
    try std.testing.expectEqual(header_y, try Fixture.headerY(&h));
    try std.testing.expect(fixture.calls < 40);

    // AT-SPI requests a display index. Reveal it without changing the sort or
    // building the intervening rows.
    const before = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(before);
    var table_id: phantom.semantics.Id = 0;
    for (before) |node| {
        if (node.properties.role == .table) table_id = node.id;
        try std.testing.expect(node.properties.row_index != 1_500);
    }
    try std.testing.expect(!phantom.semantics.perform(h.root, h.focus, table_id, .{ .reveal_table_row = 3_000 }));
    try std.testing.expect(phantom.semantics.perform(h.root, h.focus, table_id, .{ .reveal_table_row = 1_500 }));
    fixture.calls = 0;
    try h.pump();
    try h.pump();
    const after = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(after);
    for (after) |node| {
        if (node.properties.role == .table_cell and node.properties.row_index == 1_500) {
            try std.testing.expectEqualStrings("Record 1499", node.properties.name);
            break;
        }
    } else return error.RevealedCellMissing;
    try std.testing.expect(fixture.calls < 40);
    try std.testing.expectEqual(header_y, try Fixture.headerY(&h));
    try h.expectNoFaults();
}

test "DataTable selection extends and shrinks across recycled rows and follows records through sorting" {
    const Fixture = struct {
        reported_count: usize = 0,

        fn cell(_: *anyopaque, b: *phantom.BuildContext, record: usize, _: usize) []const u8 {
            return b.arena.print("Record {d}", .{record}) catch unreachable;
        }

        fn compare(_: *anyopaque, a: usize, b: usize) std.math.Order {
            return std.math.order(a, b);
        }

        fn changed(ctx: *anyopaque, selection: DataTable.Selection) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reported_count = selection.count();
        }

        fn frame(h: *phantom.testing.Harness) !void {
            var context: phantom.BuildContext = .{ .arena = h.arena.allocator(), .owner = h.owner };
            h.owner.flushDirty(&context);
            try h.collectFocus();
            try h.pump();
        }
    };
    var fixture: Fixture = .{};
    const table = DataTable{
        .columns = &.{.{ .label = "Record", .compare = Fixture.compare }},
        .count = 2_000,
        .height = 220,
        .cell = Fixture.cell,
        .ctx = &fixture,
        .row_selection = true,
        .on_selection_change = Fixture.changed,
    };
    var h = try phantom.testing.mount(std.testing.allocator, table.widget());
    defer h.deinit();
    h.viewport = .{ .width = 340, .height = 220 };
    try h.pump();
    try h.pump();
    try h.collectFocus();
    const state = try h.stateOf(phantom.testing.find.byType(DataTable), DataTable.State);
    const list = try h.stateOf(phantom.testing.find.byType(phantom.ListView), phantom.ListView.State);
    const selection: DataTable.Selection = .{ .table = state };
    const space = phantom.input.Keysym.fromCodepoint(' ');
    const shift: phantom.input.Mods = .{ .shift = true };

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = space }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = space, .action = .repeat }));
    try std.testing.expectEqual(@as(usize, 1), fixture.reported_count);
    try Fixture.frame(&h);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    for (2..16) |record| {
        try std.testing.expect(h.focus.dispatch(.{ .keysym = .down, .mods = shift }));
        try std.testing.expectEqual(@as(?usize, record), state.last_record);
        try Fixture.frame(&h);
    }
    try std.testing.expect(list.scrollController().offset().?.y > 0);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .up, .mods = shift }));
    try Fixture.frame(&h);
    try std.testing.expectEqual(@as(usize, 15), selection.count());
    try std.testing.expect(selection.contains(0) and selection.contains(14) and !selection.contains(15));

    try std.testing.expect(list.scrollController().jumpTo(.{ .x = 0, .y = 40_000 }));
    try h.pump();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(state.focused_row == null);
    try std.testing.expectEqual(@as(usize, 15), selection.count());

    state.sortBy(0);
    state.sortBy(0);
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(@as(usize, 14), state.order.items[1_985]);
    try std.testing.expectEqual(@as(usize, 15), selection.count());
    try std.testing.expect(selection.contains(0) and selection.contains(14) and !selection.contains(15));
    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    for (nodes) |node| {
        if (!std.mem.eql(u8, node.properties.name, "Record 14")) continue;
        try std.testing.expectEqualStrings("Selected", node.properties.description);
        break;
    } else return error.SelectedRecordNotMounted;
    try h.expectNoFaults();
}

test "DataTable filtering preserves sorted selection and moves focus to the nearest remaining record" {
    const Fixture = struct {
        fn cell(_: *anyopaque, b: *phantom.BuildContext, record: usize, _: usize) []const u8 {
            return b.arena.print("Record {d}", .{record}) catch unreachable;
        }

        fn compare(_: *anyopaque, a: usize, b: usize) std.math.Order {
            return std.math.order(a, b);
        }

        fn matches(_: *anyopaque, record: usize, query: []const u8) bool {
            return std.mem.eql(u8, query, "even") and record % 2 == 0;
        }

        fn frame(h: *phantom.testing.Harness) !void {
            var context: phantom.BuildContext = .{ .arena = h.arena.allocator(), .owner = h.owner };
            h.owner.flushDirty(&context);
            try h.collectFocus();
            try h.pump();
        }
    };

    var filter: DataTable.FilterController = .{};
    const table = DataTable{
        .columns = &.{.{ .label = "Record", .compare = Fixture.compare }},
        .count = 160,
        .height = 260,
        .cell = Fixture.cell,
        .row_selection = true,
        .filter = Fixture.matches,
        .filter_controller = &filter,
    };
    var h = try phantom.testing.mount(std.testing.allocator, table.widget());
    defer h.deinit();
    h.viewport = .{ .width = 340, .height = 260 };
    try Fixture.frame(&h);
    try Fixture.frame(&h);
    const state = try h.stateOf(phantom.testing.find.byType(DataTable), DataTable.State);
    const list = try h.stateOf(phantom.testing.find.byType(phantom.ListView), phantom.ListView.State);
    const scroll = list.scrollController();
    const selection: DataTable.Selection = .{ .table = state };
    const space = phantom.input.Keysym.fromCodepoint(' ');
    state.sortBy(0);
    state.sortBy(0);
    try Fixture.frame(&h);
    try std.testing.expect(scroll.jumpTo(scroll.maxOffset().?));
    try Fixture.frame(&h);
    try Fixture.frame(&h);

    try std.testing.expect(h.focus.focusById(try state.firstCellId(h.arena.allocator(), 2)));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = space }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expectEqual(@as(?usize, 1), state.last_record);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = space }));
    try Fixture.frame(&h);

    try std.testing.expect(try filter.setQuery(" even "));
    try Fixture.frame(&h);
    try std.testing.expectEqual(@as(usize, 80), state.order.items.len);
    try std.testing.expectEqual(@as(usize, 158), state.order.items[0]);
    try std.testing.expectEqual(@as(?usize, 0), state.last_record);
    try std.testing.expectEqualStrings(try state.firstCellId(h.arena.allocator(), 0), h.focus.focusedId().?);
    try std.testing.expectEqual(@as(usize, 2), selection.count());
    try std.testing.expectEqual(@as(usize, 1), selection.hiddenCount());

    try std.testing.expect(try filter.setQuery("none"));
    try Fixture.frame(&h);
    try std.testing.expectEqual(@as(usize, 0), state.order.items.len);
    try std.testing.expect(h.focus.acceptsTextInput());
    try std.testing.expectEqual(@as(usize, 2), selection.hiddenCount());

    try std.testing.expect(try filter.setQuery(""));
    try Fixture.frame(&h);
    try std.testing.expect(h.focus.acceptsTextInput());
    try std.testing.expectEqual(@as(usize, 160), state.order.items.len);
    try std.testing.expectEqual(@as(usize, 0), selection.hiddenCount());
    try std.testing.expect(selection.contains(1) and selection.contains(2));
    try std.testing.expect(scroll.offset().?.y > 5_000);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .tab }));
    try std.testing.expectEqualStrings(try state.firstCellId(h.arena.allocator(), 0), h.focus.focusedId().?);
    try h.expectNoFaults();
}

test "DataTable replaces unavailable rows and announces each load transition once" {
    const Fixture = struct {
        fn cell(_: *anyopaque, b: *phantom.BuildContext, record: usize, _: usize) []const u8 {
            return b.arena.print("Record {d}", .{record}) catch unreachable;
        }

        fn retry(_: *anyopaque) void {}
    };
    var table = DataTable{
        .columns = &.{.{ .label = "Record" }},
        .count = 10,
        .cell = Fixture.cell,
        .on_retry = Fixture.retry,
    };
    var h = try phantom.testing.mount(std.testing.allocator, table.widget());
    defer h.deinit();
    try h.pump();
    try h.pump();
    try h.collectFocus();
    const state = try h.stateOf(phantom.testing.find.byType(DataTable), DataTable.State);
    const cell_id = try state.firstCellId(h.arena.allocator(), 1);
    try std.testing.expect(h.focus.focusById(cell_id));

    var b = phantom.BuildContext{ .arena = h.arena.allocator(), .owner = h.owner };
    const phases = [_]DataTable.LoadState{ .loading, .failed, .loading, .ready };
    const messages = [_][]const u8{ "Loading records", "Could not load records", "Loading records", "Records loaded" };
    for (phases, messages, 1..) |phase, message, sequence| {
        table.load_state = phase;
        try table.widget().update(h.root, &b);
        try h.pump();
        try h.pump();
        try h.collectFocus();
        try h.pump();
        const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
        defer h.gpa.free(nodes);
        var cells: usize = 0;
        for (nodes) |node| {
            if (node.properties.role == .table_cell) cells += 1;
        }
        try std.testing.expectEqual(phase == .ready, cells != 0);
        var buffer: [96]u8 = undefined;
        const id = switch (phase) {
            .loading => state.controlId(&buffer, .status),
            .failed => state.controlId(&buffer, .retry),
            .ready => cell_id,
        };
        try std.testing.expectEqualStrings(id, h.focus.focusedId().?);
        try std.testing.expectEqualStrings(message, h.owner.announcement.message);
        try std.testing.expectEqual(sequence, h.owner.announcement.sequence);
        try table.widget().update(h.root, &b);
        try h.pump();
        try std.testing.expectEqual(sequence, h.owner.announcement.sequence);
    }
    try h.expectNoFaults();
}

test "DataTable rows use the tonal selection and hover state layers and the header is surface_low" {
    const Fixture = struct {
        fn cell(_: *anyopaque, b: *phantom.BuildContext, record: usize, _: usize) []const u8 {
            return b.arena.print("Record {d}", .{record}) catch unreachable;
        }
    };
    var ctx: u8 = 0;
    const table = DataTable{
        .columns = &.{.{ .label = "Record" }},
        .count = 3,
        .height = 200,
        .cell = Fixture.cell,
        .ctx = &ctx,
        .row_selection = true,
        .active_record = 1,
    };
    var h = try phantom.testing.mount(std.testing.allocator, table.widget());
    defer h.deinit();
    h.viewport = .{ .width = 300, .height = 200 };
    try h.pump();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var header = false;
    var hover: usize = 0;
    var active_text: ?phantom.Color = null;
    var plain_text: ?phantom.Color = null;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .rrect => |r| {
            if (std.meta.eql(r.color, theme.color(.surface_low))) header = true;
            if (r.hover_color != null) hover += 1;
        },
        .text => |t| {
            if (std.mem.eql(u8, t.text, "Record 1")) active_text = t.color;
            if (std.mem.eql(u8, t.text, "Record 0")) plain_text = t.color;
        },
        else => {},
    };
    try std.testing.expect(header);
    try std.testing.expect(hover >= 3);
    try std.testing.expectEqual(theme.color(.on_secondary_container), active_text.?);
    try std.testing.expectEqual(theme.text_color, plain_text.?);
}
