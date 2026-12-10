const std = @import("std");
const phantom = @import("../../phantom.zig");

/// An inline, searchable listbox with removable tags. The caller owns the
/// selected flags. Option IDs must be unique and stable through config updates.
pub const MultiSelect = struct {
    pub const Option = struct {
        id: []const u8,
        label: []const u8,
        selected: bool = false,
    };

    id: []const u8,
    label: []const u8,
    options: []const Option,
    on_change: *const fn (*anyopaque, usize, bool) void,
    ctx: *anyopaque,

    pub fn widget(self: *const MultiSelect) phantom.Widget {
        return phantom.StatefulWidget(MultiSelect, self);
    }

    fn matches(label: []const u8, raw_query: []const u8) bool {
        const query = std.mem.trim(u8, raw_query, " \t\r\n");
        if (query.len > label.len) return false;
        for (0..label.len - query.len + 1) |start| {
            if (std.ascii.eqlIgnoreCase(label[start..][0..query.len], query)) return true;
        }
        return false;
    }

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: phantom.focus.OwnedId = .{},
        search_id: []const u8 = "",
        entries: []Entry = &.{},
        search: phantom.TextFieldController = .{},
        announcement: ?phantom.Scheduler.Handle = null,
        on_change: @FieldType(MultiSelect, "on_change") = undefined,
        ctx: *anyopaque = undefined,

        const Entry = struct {
            picker: *State,
            index: usize,
            label: []const u8,
            option_id: []const u8,
            tag_id: []const u8,
            selected: bool,

            fn toggle(ctx: *anyopaque) void {
                const self: *Entry = @ptrCast(@alignCast(ctx));
                self.picker.change(self.index, false);
            }

            fn remove(ctx: *anyopaque) void {
                const self: *Entry = @ptrCast(@alignCast(ctx));
                self.picker.change(self.index, true);
            }

            fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
                if (event.action == .release or !event.mods.none()) return false;
                const self: *Entry = @ptrCast(@alignCast(ctx));
                const s = self.picker;
                const entries = s.entries;
                switch (event.keysym) {
                    .up => {
                        for (0..self.index) |offset| {
                            const entry = entries[self.index - offset - 1];
                            if (s.visible(entry)) {
                                s.focusNow(entry.option_id);
                                return true;
                            }
                        }
                        s.focusNow(s.search_id);
                    },
                    .down => {
                        for (entries[self.index + 1 ..]) |entry| {
                            if (!s.visible(entry)) continue;
                            s.focusNow(entry.option_id);
                            break;
                        }
                    },
                    .home, .end => {
                        if (s.edge(event.keysym == .end)) |entry| s.focusNow(entry.option_id);
                    },
                    .escape => s.focusNow(s.search_id),
                    else => return false,
                }
                return true;
            }
        };

        pub fn initState(s: *State, config: *const MultiSelect) !void {
            s.search_id = try std.fmt.allocPrint(s.base.gpa(), "{s}-search", .{config.id});
            errdefer s.base.gpa().free(s.search_id);
            try s.didUpdateWidget(config);
        }

        pub fn didUpdateWidget(s: *State, config: *const MultiSelect) !void {
            const gpa = s.base.gpa();
            const entries = try gpa.alloc(Entry, config.options.len);
            var copied: usize = 0;
            errdefer s.freeEntries(entries, copied);
            for (entries, config.options, 0..) |*entry, option, i| {
                const label = try gpa.dupe(u8, option.label);
                errdefer gpa.free(label);
                const option_id = try std.fmt.allocPrint(gpa, "{s}-option-{s}", .{ config.id, option.id });
                errdefer gpa.free(option_id);
                entry.* = .{
                    .picker = s,
                    .index = i,
                    .label = label,
                    .option_id = option_id,
                    .tag_id = try std.fmt.allocPrint(gpa, "{s}-tag-{s}", .{ config.id, option.id }),
                    .selected = option.selected,
                };
                copied += 1;
            }
            try s.label.set(gpa, config.label);
            s.restoreMovedFocus(entries);
            s.freeEntries(s.entries, s.entries.len);
            s.entries = entries;
            s.on_change = config.on_change;
            s.ctx = config.ctx;
        }

        fn restoreMovedFocus(s: *State, replacement: []const Entry) void {
            const manager = s.base.element.owner.focus orelse return;
            if (manager.requested_focus.text != null) return;
            const focused = manager.focusedId() orelse return;
            var result_slot: usize = 0;
            var tag_slot: usize = 0;
            for (s.entries) |entry| {
                const was_result = s.visible(entry) and std.mem.eql(u8, focused, entry.option_id);
                const was_tag = entry.selected and std.mem.eql(u8, focused, entry.tag_id);
                if (was_result or was_tag) {
                    const old_slot = if (was_result) result_slot else tag_slot;
                    var new_slot: usize = 0;
                    for (replacement) |next| {
                        if (if (was_result) !s.visible(next) else !next.selected) continue;
                        if (std.mem.eql(u8, focused, if (was_result) next.option_id else next.tag_id)) {
                            if (new_slot != old_slot) s.requestFocus(focused);
                            return;
                        }
                        new_slot += 1;
                    }
                    s.requestFocus(s.search_id);
                    return;
                }
                result_slot += @intFromBool(s.visible(entry));
                tag_slot += @intFromBool(entry.selected);
            }
        }

        fn freeEntries(s: *State, entries: []Entry, initialized: usize) void {
            const gpa = s.base.gpa();
            for (entries[0..initialized]) |entry| {
                gpa.free(entry.label);
                gpa.free(entry.option_id);
                gpa.free(entry.tag_id);
            }
            gpa.free(entries);
        }

        pub fn dispose(s: *State) void {
            s.stopAnnouncement();
            s.freeEntries(s.entries, s.entries.len);
            s.base.gpa().free(s.search_id);
            s.label.deinit(s.base.gpa());
        }

        fn visible(s: *State, entry: Entry) bool {
            return matches(entry.label, s.search.text());
        }

        fn edge(s: *State, last: bool) ?Entry {
            for (0..s.entries.len) |offset| {
                const entry = s.entries[if (last) s.entries.len - 1 - offset else offset];
                if (s.visible(entry)) return entry;
            }
            return null;
        }

        fn entryId(ctx: *anyopaque) ?[]const u8 {
            const s: *State = @ptrCast(@alignCast(ctx));
            return if (s.edge(false)) |entry| entry.option_id else null;
        }

        fn focusNow(s: *State, id: []const u8) void {
            if (s.base.element.owner.focus) |manager| _ = manager.focusById(id);
        }

        fn requestFocus(s: *State, id: []const u8) void {
            const manager = s.base.element.owner.focus orelse return;
            manager.requestFocusById(s.base.gpa(), id) catch
                s.base.sink().report(.oom, "could not restore tag picker focus");
        }

        fn searchKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            if (event.action == .release or !event.mods.none()) return false;
            const s: *State = @ptrCast(@alignCast(ctx));
            switch (event.keysym) {
                .up, .down => if (s.edge(event.keysym == .up)) |entry| s.focusNow(entry.option_id),
                .enter => if (event.action == .press) {
                    if (s.edge(false)) |entry| s.change(entry.index, false);
                },
                else => return false,
            }
            return true;
        }

        fn edited(ctx: *anyopaque, _: []const u8) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            phantom.markNeedsBuild(s);
            s.stopAnnouncement();
            s.announcement = s.base.scheduler().every(s.base.gpa(), 250 * std.time.ns_per_ms, s, announceResults) catch blk: {
                announceResults(ctx);
                break :blk null;
            };
        }

        fn stopAnnouncement(s: *State) void {
            if (s.announcement) |handle| s.base.scheduler().cancel(handle);
            s.announcement = null;
        }

        fn resultCount(s: *State) usize {
            var count: usize = 0;
            for (s.entries) |entry| count += @intFromBool(s.visible(entry));
            return count;
        }

        fn countText(count: usize, buffer: []u8) []const u8 {
            return switch (count) {
                0 => "No matching tags",
                1 => "1 matching tag",
                else => std.fmt.bufPrint(buffer, "{d} matching tags", .{count}) catch unreachable,
            };
        }

        fn announce(s: *State, message: []const u8) void {
            phantom.semantics.announce(s.base.element.owner, message) catch
                s.base.sink().report(.oom, "could not announce tag picker status");
        }

        fn announceResults(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.stopAnnouncement();
            var buffer: [48]u8 = undefined;
            s.announce(countText(s.resultCount(), &buffer));
        }

        fn change(s: *State, index: usize, removing_tag: bool) void {
            const entry = s.entries[index];
            const selected = !entry.selected;
            if (removing_tag and selected) return;
            var count: usize = 0;
            for (s.entries) |item| count += @intFromBool(if (item.index == index) selected else item.selected);
            if (removing_tag) {
                var focus_id = s.search_id;
                for (s.entries[0..index]) |item| {
                    if (item.selected) focus_id = item.tag_id;
                }
                for (s.entries[index + 1 ..]) |item| {
                    if (!item.selected) continue;
                    focus_id = item.tag_id;
                    break;
                }
                s.requestFocus(focus_id);
            }
            var buffer: [48]u8 = undefined;
            const results = if (s.announcement != null) countText(s.resultCount(), &buffer) else "";
            s.stopAnnouncement();
            const message = std.fmt.allocPrint(s.base.gpa(), "{s} {s}. {d} selected.{s}{s}", .{
                if (selected) "Added" else "Removed", entry.label, count, if (results.len != 0) " " else "", results,
            }) catch null;
            if (message) |text| {
                defer s.base.gpa().free(text);
                s.announce(text);
            } else s.base.sink().report(.oom, "could not format tag selection status");
            s.on_change(s.ctx, index, selected);
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const tags = try b.arena.alloc(phantom.Widget, s.entries.len);
            const options = try b.arena.alloc(phantom.Widget, s.entries.len);
            var tag_count: usize = 0;
            var count: usize = 0;
            for (s.entries) |*entry| {
                if (entry.selected) {
                    tags[tag_count] = b.new(phantom.Button{
                        .id = entry.tag_id,
                        .label = try b.arena.print("Remove {s}", .{entry.label}),
                        .variant = .tonal,
                        .radius = theme.shape.s,
                        .padding = .symmetric(10, 7),
                        .on_tap = Entry.remove,
                        .ctx = entry,
                        .child = b.new(phantom.Text{ .text = try b.arena.print("{s} ×", .{entry.label}), .size = theme.typography.label, .wrap = true }).widget(),
                    }).widget();
                    tag_count += 1;
                }
                if (!s.visible(entry.*)) continue;
                const mark = if (entry.selected) b.new(phantom.Icon{ .id = .check, .size = 16 }).widget() else b.new(phantom.SizedBox{ .width = 16, .height = 16, .child = b.new(phantom.ColoredBox{ .color = .{} }).widget() }).widget();
                options[count] = b.new(phantom.Button{
                    .id = entry.option_id,
                    .label = entry.label,
                    .option_selected = entry.selected,
                    .variant = if (entry.selected) .tonal else .text,
                    .radius = theme.shape.m,
                    .padding = .symmetric(10, 8),
                    .on_key = Entry.key,
                    .on_tap = Entry.toggle,
                    .ctx = entry,
                    .child = b.new(phantom.Row(.{ .gap = 8, .cross = .center, .children = b.newSlice(phantom.Widget, &.{
                        mark,
                        b.new(phantom.Expanded(.{ .child = b.new(phantom.Text{ .text = entry.label, .size = theme.typography.label, .wrap = true }).widget() })).widget(),
                    }) })).widget(),
                }).widget();
                count += 1;
            }
            var count_buffer: [48]u8 = undefined;
            const status = b.new(phantom.Text{
                .text = try b.arena.dupe(u8, countText(count, &count_buffer)),
                .size = theme.typography.caption,
                .color = theme.color(.on_surface_variant),
            }).widget();
            const list = b.new(phantom.Focus{
                .enabled = count != 0,
                .tab_group = true,
                .tab_entry_id = entryId,
                .ctx = s,
                .semantics = .{ .role = .listbox, .name = s.label.text orelse "", .multiselectable = true },
                .child = b.new(phantom.SizedBox{
                    .max_height = 200,
                    .child = b.new(phantom.ScrollView{
                        .shrink_wrap = true,
                        .keyboard_navigation = false,
                        .child = b.new(phantom.Column(.{ .main_size = .min, .cross = .stretch, .gap = 4, .children = options[0..count] })).widget(),
                    }).widget(),
                }).widget(),
            }).widget();
            const field = b.new(phantom.TextField{
                .id = s.search_id,
                .label = "Filter tags",
                .outlined = true,
                .controller = &s.search,
                .on_change = edited,
                .on_key = searchKey,
                .ctx = s,
            }).widget();
            // Keep these slots stable so the search field stays mounted as tags
            // and rows are inserted or removed.
            const tag_row = b.new(phantom.Wrap(.{
                .gap = 6,
                .run_gap = 6,
                .children = tags[0..tag_count],
            })).widget();
            return b.new(phantom.Column(.{
                .main_size = .min,
                .cross = .stretch,
                .gap = 8,
                .children = b.newSlice(phantom.Widget, &.{ tag_row, field, status, list }),
            })).widget();
        }
    };
};

test "tag filtering is trimmed, ASCII case insensitive, and matches substrings" {
    try std.testing.expect(MultiSelect.matches("Design review", "  SIGN  "));
    try std.testing.expect(MultiSelect.matches("Café", "fé"));
    try std.testing.expect(MultiSelect.matches("Research", ""));
    try std.testing.expect(!MultiSelect.matches("Research", "design"));
}

test "MultiSelect debounces filtered counts and combines a pending count with selection" {
    const Fixture = struct {
        selected: ?usize = null,

        fn change(ctx: *anyopaque, index: usize, value: bool) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.selected = if (value) index else null;
        }
    };
    var fixture: Fixture = .{};
    const options = [_]MultiSelect.Option{
        .{ .id = "design", .label = "Design" },
        .{ .id = "review", .label = "Design review" },
        .{ .id = "research", .label = "Research" },
    };
    const config: MultiSelect = .{
        .id = "tags",
        .label = "Available tags",
        .options = &options,
        .on_change = Fixture.change,
        .ctx = &fixture,
    };
    var h = try phantom.testing.mount(std.testing.allocator, config.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("tags-search"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .no_symbol, .text = "d" }));
    const ms = std.time.ns_per_ms;
    h.owner.scheduler.tick(0);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .no_symbol, .text = "e" }));
    h.owner.scheduler.tick(100 * ms);
    h.owner.scheduler.tick(300 * ms);
    try std.testing.expectEqual(@as(usize, 0), h.owner.announcement.sequence);
    h.owner.scheduler.tick(350 * ms);
    try std.testing.expectEqual(@as(usize, 1), h.owner.announcement.sequence);
    try std.testing.expectEqualStrings("2 matching tags", h.owner.announcement.message);

    try std.testing.expect(h.focus.dispatch(.{ .keysym = .no_symbol, .text = "sign review" }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expectEqualStrings("tags-option-review", h.focus.focusedId().?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try std.testing.expectEqual(@as(?usize, 1), fixture.selected);
    try std.testing.expectEqualStrings("Added Design review. 1 selected. 1 matching tag", h.owner.announcement.message);
    h.owner.scheduler.tick(700 * ms);
    try std.testing.expectEqual(@as(usize, 2), h.owner.announcement.sequence);
    try h.expectNoFaults();
}

test "MultiSelect shows chosen options as tonal chips and the rest without a fill" {
    const Noop = struct {
        fn change(_: *anyopaque, _: usize, _: bool) void {}
    };
    var ctx: u8 = 0;
    const options = [_]MultiSelect.Option{
        .{ .id = "a", .label = "Alpha", .selected = true },
        .{ .id = "b", .label = "Beta" },
    };
    const config: MultiSelect = .{ .id = "tags", .label = "Tags", .options = &options, .on_change = Noop.change, .ctx = &ctx };
    var h = try phantom.testing.mount(std.testing.allocator, config.widget());
    defer h.deinit();
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var tonal: usize = 0;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .rrect => |r| if (std.meta.eql(r.color, theme.color(.secondary_container))) {
            tonal += 1;
        },
        else => {},
    };
    // One removable chip and one selected option row.
    try std.testing.expectEqual(@as(usize, 2), tonal);
}
