const std = @import("std");
const phantom = @import("../../phantom.zig");
const PopupAnchor = @import("popup_anchor.zig").PopupAnchor;

pub const DatePicker = struct {
    pub const Date = struct {
        year: u16,
        month: u8,
        day: u8,

        pub fn valid(date: Date) bool {
            return date.year >= 1 and date.year <= 9999 and date.month >= 1 and date.month <= 12 and
                date.day >= 1 and date.day <= daysInMonth(date.year, date.month);
        }

        pub fn parse(text: []const u8) ?Date {
            if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
            for (text, 0..) |char, i| {
                if (i != 4 and i != 7 and !std.ascii.isDigit(char)) return null;
            }
            const date: Date = .{
                .year = std.fmt.parseInt(u16, text[0..4], 10) catch return null,
                .month = std.fmt.parseInt(u8, text[5..7], 10) catch return null,
                .day = std.fmt.parseInt(u8, text[8..10], 10) catch return null,
            };
            return if (date.valid()) date else null;
        }

        fn daysInMonth(year: u16, month: u8) u8 {
            const days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
            return days[month - 1] + @as(u8, @intFromBool(month == 2 and std.time.epoch.isLeapYear(year)));
        }

        fn monthBy(date: Date, delta: i32) ?Date {
            const index = (@as(i32, date.year) - 1) * 12 + date.month - 1 + delta;
            if (index < 0 or index >= 9999 * 12) return null;
            const year: u16 = @intCast(@divTrunc(index, 12) + 1);
            const month: u8 = @intCast(@mod(index, 12) + 1);
            return .{ .year = year, .month = month, .day = @min(date.day, daysInMonth(year, month)) };
        }

        fn dayBy(date: Date, delta: i32) ?Date {
            var result = date;
            var day = @as(i32, date.day) + delta;
            while (day < 1) {
                result = result.monthBy(-1) orelse return null;
                day += daysInMonth(result.year, result.month);
            }
            while (day > daysInMonth(result.year, result.month)) {
                day -= daysInMonth(result.year, result.month);
                result = result.monthBy(1) orelse return null;
            }
            result.day = @intCast(day);
            return result;
        }

        fn firstWeekday(date: Date) usize {
            const prior: usize = date.year - 1;
            // January 1 of year 1 was Monday in the proleptic Gregorian calendar.
            var days = prior * 365 + prior / 4 - prior / 100 + prior / 400 + 1;
            for (1..date.month) |month| days += daysInMonth(date.year, @intCast(month));
            return days % 7;
        }

        fn iso(date: Date, buffer: []u8) []const u8 {
            return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}", .{ date.year, date.month, date.day }) catch unreachable;
        }
    };

    /// Unique in the focus tree and stable for the lifetime of this picker.
    id: []const u8,
    label: []const u8,
    /// Override today's date for the caller's time zone. By default the picker
    /// uses the UTC date at the time the calendar opens.
    today: ?Date = null,
    initial: ?Date = null,
    on_change: ?*const fn (*anyopaque, Date) void = null,
    ctx: *anyopaque = undefined,

    pub fn widget(self: *const DatePicker) phantom.Widget {
        return phantom.StatefulWidget(DatePicker, self);
    }

    const months = [_][]const u8{
        "January", "February", "March",     "April",   "May",      "June",
        "July",    "August",   "September", "October", "November", "December",
    };
    const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    const short_weekdays = [_][]const u8{ "Su", "Mo", "Tu", "We", "Th", "Fr", "Sa" };

    pub const State = struct {
        base: phantom.StateBase = .{},
        label: phantom.focus.OwnedId = .{},
        field_id: []const u8 = "",
        trigger_id: []const u8 = "",
        cells: [31]Cell = undefined,
        control: phantom.TextFieldController = .{},
        today: Date = .{ .year = 1970, .month = 1, .day = 1 },
        today_override: ?Date = null,
        active: Date = undefined,
        selected: ?Date = null,
        open: bool = false,
        invalid: bool = false,
        on_change: @FieldType(DatePicker, "on_change") = null,
        ctx: *anyopaque = undefined,

        pub fn initState(s: *State, config: *const DatePicker) !void {
            const gpa = s.base.gpa();
            s.field_id = try std.fmt.allocPrint(gpa, "{s}-field", .{config.id});
            errdefer gpa.free(s.field_id);
            s.trigger_id = try std.fmt.allocPrint(gpa, "{s}-calendar", .{config.id});
            errdefer gpa.free(s.trigger_id);
            var initialized: usize = 0;
            errdefer for (s.cells[0..initialized]) |cell| gpa.free(cell.id);
            for (&s.cells, 1..) |*cell, i| {
                cell.* = .{ .owner = s, .day = @intCast(i), .id = try std.fmt.allocPrint(gpa, "{s}-day-{d}", .{ config.id, i }) };
                initialized += 1;
            }
            try s.didUpdateWidget(config);
            s.selected = if (config.initial) |date| if (date.valid()) date else null else null;
            s.active = s.selected orelse s.today;
        }

        pub fn didUpdateWidget(s: *State, config: *const DatePicker) !void {
            try s.label.set(s.base.gpa(), config.label);
            s.today_override = if (config.today) |date| if (date.valid()) date else null else null;
            if (s.today_override) |date| s.today = date;
            s.on_change = config.on_change;
            s.ctx = config.ctx;
        }

        pub fn dispose(s: *State) void {
            const gpa = s.base.gpa();
            for (s.cells) |cell| gpa.free(cell.id);
            gpa.free(s.field_id);
            gpa.free(s.trigger_id);
            s.label.deinit(gpa);
        }

        fn request(s: *State, id: []const u8) void {
            const manager = s.base.element.owner.focus orelse return;
            manager.requestFocusById(s.base.gpa(), id) catch
                s.base.sink().report(.oom, "could not restore date picker focus");
        }

        fn edited(ctx: *anyopaque, _: []const u8) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.invalid) return;
            s.invalid = false;
            phantom.markNeedsBuild(s);
        }

        fn fieldKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            if (event.keysym != .enter or !event.mods.none() or event.action == .release) return false;
            const s: *State = @ptrCast(@alignCast(ctx));
            if (event.action == .press) {
                if (Date.parse(s.control.text())) |date| {
                    s.commit(date);
                } else {
                    s.invalid = true;
                    phantom.markNeedsBuild(s);
                }
            }
            return true;
        }

        fn utcToday(s: *State) Date {
            const now = std.Io.Clock.now(.real, s.base.io()).nanoseconds;
            const seconds: u64 = @intCast(std.math.clamp(@divFloor(now, std.time.ns_per_s), 0, 253402300799));
            const epoch = std.time.epoch.EpochSeconds{ .secs = seconds };
            const year_day = epoch.getEpochDay().calculateYearDay();
            const month_day = year_day.calculateMonthDay();
            return .{ .year = year_day.year, .month = @backingInt(month_day.month), .day = month_day.day_index + 1 };
        }

        fn show(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.open) return;
            s.today = s.today_override orelse s.utcToday();
            s.active = Date.parse(s.control.text()) orelse s.selected orelse s.today;
            s.open = true;
            s.base.element.owner.disclosure_revision +%= 1;
            s.request(s.cells[s.active.day - 1].id);
            phantom.markNeedsBuild(s);
        }

        fn close(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.open) return;
            s.open = false;
            s.base.element.owner.disclosure_revision +%= 1;
            s.request(s.trigger_id);
            phantom.markNeedsBuild(s);
        }

        fn commit(s: *State, date: Date) void {
            var buffer: [10]u8 = undefined;
            const formatted = date.iso(&buffer);
            s.control.setText(formatted) catch {
                s.base.sink().report(.oom, "could not set date field");
                return;
            };
            const changed = if (s.selected) |previous| !std.meta.eql(previous, date) else true;
            s.selected = date;
            s.invalid = false;
            close(s);
            phantom.markNeedsBuild(s);
            var announcement: [80]u8 = undefined;
            const message = std.fmt.bufPrint(&announcement, "Selected {s} {d}, {d}", .{ months[date.month - 1], date.day, date.year }) catch unreachable;
            phantom.semantics.announce(s.base.element.owner, message) catch
                s.base.sink().report(.oom, "could not announce selected date");
            if (changed) if (s.on_change) |callback| callback(s.ctx, date);
        }

        fn previousMonth(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.moveMonth(-1);
        }

        fn nextMonth(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.moveMonth(1);
        }

        fn moveMonth(s: *State, delta: i32) void {
            s.active = s.active.monthBy(delta) orelse return;
            var buffer: [40]u8 = undefined;
            const title = std.fmt.bufPrint(&buffer, "{s} {d}", .{ months[s.active.month - 1], s.active.year }) catch unreachable;
            phantom.semantics.announce(s.base.element.owner, title) catch
                s.base.sink().report(.oom, "could not announce calendar month");
            phantom.markNeedsBuild(s);
        }

        fn entryId(ctx: *anyopaque) ?[]const u8 {
            const s: *State = @ptrCast(@alignCast(ctx));
            return s.cells[s.active.day - 1].id;
        }

        const Cell = struct {
            owner: *State,
            day: u8,
            id: []const u8,

            fn select(ctx: *anyopaque) void {
                const self: *Cell = @ptrCast(@alignCast(ctx));
                var date = self.owner.active;
                date.day = self.day;
                self.owner.commit(date);
            }

            fn focused(ctx: *anyopaque, has_focus: bool) void {
                const self: *Cell = @ptrCast(@alignCast(ctx));
                if (has_focus) self.owner.active.day = self.day;
            }

            fn key(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
                const self: *Cell = @ptrCast(@alignCast(ctx));
                if (!event.mods.none() or event.action == .release) return false;
                const s = self.owner;
                var date = s.active;
                date.day = self.day;
                const next = switch (event.keysym) {
                    .left => date.dayBy(-1),
                    .right => date.dayBy(1),
                    .up => date.dayBy(-7),
                    .down => date.dayBy(7),
                    .page_up => date.monthBy(-1),
                    .page_down => date.monthBy(1),
                    .enter, phantom.input.Keysym.fromCodepoint(' ') => {
                        if (event.action == .press) select(ctx);
                        return true;
                    },
                    else => return false,
                };
                if (next) |target| {
                    s.active = target;
                    s.request(s.cells[target.day - 1].id);
                    phantom.markNeedsBuild(s);
                }
                return true;
            }
        };

        fn dayCell(s: *State, b: *phantom.BuildContext, day: u8, row: usize, column: usize) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            var date = s.active;
            date.day = day;
            const selected = if (s.selected) |value| std.meta.eql(date, value) else false;
            const today = std.meta.eql(date, s.today);
            const cell = &s.cells[day - 1];
            const text = b.new(phantom.Text{
                .text = try b.arena.print("{d}", .{day}),
                .size = theme.typography.label,
                .color = if (selected) theme.roles.on_primary_action orelse theme.color(.on_primary) else theme.color(.on_surface),
            }).widget();
            const marked = if (today) b.new(phantom.Column(.{
                .main_size = .min,
                .cross = .center,
                .gap = 2,
                .children = b.newSlice(phantom.Widget, &.{
                    text,
                    b.new(phantom.SizedBox{
                        .width = 4,
                        .height = 4,
                        .child = b.new(phantom.ColoredBox{
                            .color = if (selected) theme.roles.on_primary_action orelse theme.color(.on_primary) else theme.roles.primary_action orelse theme.color(.primary),
                            .radius = 2,
                        }).widget(),
                    }).widget(),
                }),
            })).widget() else text;
            const contents = b.new(phantom.DecoratedBox{
                .color = if (selected) theme.roles.primary_action orelse theme.color(.primary) else null,
                .radius = theme.shape.m,
                .child = b.new(phantom.Center(.{ .child = marked })).widget(),
            }).widget();
            return b.new(phantom.Focus{
                .id = cell.id,
                .ctx = cell,
                .on_key = Cell.key,
                .on_focus_change = Cell.focused,
                .outline = .{ .color = theme.color(.focus), .width = theme.controls.focus_width, .radius = theme.shape.m },
                .semantics = .{
                    .role = .table_cell,
                    .column_index = column,
                    .row_index = row,
                    .current_date = today,
                    .name = try b.arena.print("{s} {d}, {d}", .{ months[date.month - 1], day, date.year }),
                    .description = if (today) "Today" else "",
                    .selected = selected,
                    .activate = Cell.select,
                    .context = cell,
                },
                .child = b.new(phantom.GestureDetector{ .on_tap = Cell.select, .ctx = cell, .child = contents }).widget(),
            }).widget();
        }

        fn grid(s: *State, b: *phantom.BuildContext, title: []const u8) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            var rows: [7]phantom.Widget = undefined;
            const start = s.active.firstWeekday();
            const count = Date.daysInMonth(s.active.year, s.active.month);
            for (&rows, 0..) |*row, r| {
                var children: [7]phantom.Widget = undefined;
                for (&children, 0..) |*child, c| {
                    const slot = (r -| 1) * 7 + c;
                    const cell = if (r == 0)
                        b.new(phantom.Focus{
                            .enabled = false,
                            .semantics = .{ .role = .column_header, .header = .{ .index = c }, .name = weekdays[c] },
                            .child = b.new(phantom.Center(.{ .child = b.new(phantom.Text{
                                .text = short_weekdays[c],
                                .size = theme.typography.caption,
                                .color = theme.color(.on_surface_variant),
                            }).widget() })).widget(),
                        }).widget()
                    else if (slot >= start and slot - start < count)
                        try s.dayCell(b, @intCast(slot - start + 1), r - 1, c)
                    else
                        b.new(phantom.ColoredBox{ .color = .{} }).widget();
                    child.* = b.new(phantom.Expanded(.{ .child = cell })).widget();
                }
                row.* = b.new(phantom.Focus{
                    .enabled = false,
                    .semantics = .{ .role = .table_row, .row_index = if (r == 0) null else r - 1 },
                    .child = b.new(phantom.SizedBox{
                        .height = if (r == 0) 28 else 38,
                        .child = b.new(phantom.Row(.{ .cross = .stretch, .gap = 3, .children = b.newSlice(phantom.Widget, &children) })).widget(),
                    }).widget(),
                }).widget();
            }
            return b.new(phantom.Focus{
                .tab_group = true,
                .tab_entry_id = entryId,
                .ctx = s,
                .semantics = .{ .role = .table, .name = title, .table = .{ .rows = 6, .columns = 7 } },
                .child = b.new(phantom.Column(.{ .main_size = .min, .cross = .stretch, .gap = 3, .children = b.newSlice(phantom.Widget, &rows) })).widget(),
            }).widget();
        }

        fn monthButton(s: *State, b: *phantom.BuildContext, label: []const u8, glyph: []const u8, enabled: bool, callback: *const fn (*anyopaque) void) phantom.Widget {
            return b.new(phantom.Button{
                .variant = .text,
                .radius = phantom.Theme.of(b).shape.full,
                .label = label,
                .enabled = enabled,
                .padding = .symmetric(10, 8),
                .on_tap = callback,
                .ctx = s,
                .child = b.new(phantom.Text{ .text = glyph }).widget(),
            }).widget();
        }

        fn panel(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const title = try b.arena.print("{s} {d}", .{ months[s.active.month - 1], s.active.year });
            const header = b.new(phantom.Row(.{ .cross = .center, .gap = 6, .children = b.newSlice(phantom.Widget, &.{
                s.monthButton(b, "Previous month", "‹", s.active.monthBy(-1) != null, previousMonth),
                b.new(phantom.Expanded(.{ .child = b.new(phantom.Center(.{
                    .child = b.new(phantom.Text{ .text = title, .font = theme.body_bold_font, .size = theme.typography.label, .wrap = true }).widget(),
                })).widget() })).widget(),
                s.monthButton(b, "Next month", "›", s.active.monthBy(1) != null, nextMonth),
            }) })).widget();
            return b.new(phantom.Focus{
                .modal = true,
                .on_escape = close,
                .ctx = s,
                .semantics = .{ .role = .dialog, .name = "Choose date" },
                .child = b.new(phantom.SizedBox{
                    .width = 352,
                    .child = b.new(phantom.DecoratedBox{
                        .color = theme.color(.surface_high),
                        .radius = theme.shape.l,
                        .elevation = .e3,
                        .child = b.new(phantom.ScrollView{
                            .shrink_wrap = true,
                            .keyboard_navigation = false,
                            .child = b.new(phantom.Padding{
                                .insets = .all(8),
                                .child = b.new(phantom.Column(.{ .main_size = .min, .cross = .stretch, .gap = 6, .children = b.newSlice(phantom.Widget, &.{
                                    header, try s.grid(b, title),
                                }) })).widget(),
                            }).widget(),
                        }).widget(),
                    }).widget(),
                }).widget(),
            }).widget();
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            var buffer: [10]u8 = undefined;
            const field = b.new(phantom.TextField{
                .id = s.field_id,
                .label = s.label.text orelse "",
                .outlined = true,
                .text = if (s.selected) |date| try b.arena.dupe(u8, date.iso(&buffer)) else "",
                .placeholder = "YYYY-MM-DD",
                .helper_text = "Enter a date as YYYY-MM-DD.",
                .error_text = if (s.invalid) "Enter a valid date as YYYY-MM-DD." else "",
                .on_key = fieldKey,
                .on_change = edited,
                .controller = &s.control,
                .ctx = s,
            }).widget();
            const button = b.new(phantom.Button{
                .id = s.trigger_id,
                .variant = .tonal,
                .dialog_expanded = s.open,
                .on_tap = show,
                .ctx = s,
                .child = b.new(phantom.Text{ .text = "Open calendar" }).widget(),
            }).widget();
            return b.new(PopupAnchor{
                .trigger = b.new(phantom.Column(.{ .main_size = .min, .gap = 8, .children = b.newSlice(phantom.Widget, &.{ field, button }) })).widget(),
                .panel = if (s.open) try s.panel(b) else null,
                .anchor_id = s.trigger_id,
                .dismiss = close,
                .ctx = s,
            }).widget();
        }
    };
};

test "Gregorian date validation, weekday, and calendar movement handle boundary dates" {
    const Date = DatePicker.Date;
    try std.testing.expect(Date.parse("1900-02-29") == null);
    try std.testing.expect(Date.parse("2000-02-29") != null);
    try std.testing.expect(Date.parse("2024-04-31") == null);
    try std.testing.expect(Date.parse("2024-+4-30") == null);
    const leap = Date.parse("2024-02-29").?;
    try std.testing.expectEqual(Date.parse("2024-03-01").?, leap.dayBy(1).?);
    try std.testing.expectEqual(Date.parse("2024-02-29").?, Date.parse("2024-03-31").?.monthBy(-1).?);
    try std.testing.expectEqual(@as(usize, 4), leap.firstWeekday());
    try std.testing.expect(Date.parse("0001-01-01").?.dayBy(-1) == null);
    try std.testing.expect(Date.parse("9999-12-31").?.dayBy(1) == null);
}

test "DatePicker opens a surface_high panel with e3 shadows and a selected day in primary" {
    const config: DatePicker = .{ .id = "when", .label = "When", .initial = DatePicker.Date.parse("2024-03-15") };
    var h = try phantom.testing.mount(std.testing.allocator, config.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("when-calendar"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try h.pump();
    const theme = phantom.theme.defaultTheme(h.owner);
    var panel = false;
    var day = false;
    var shadows: usize = 0;
    for (h.canvas.list.primitives.items) |p| switch (p) {
        .shadow => shadows += 1,
        .rrect => |r| {
            if (std.meta.eql(r.color, theme.color(.surface_high))) panel = true;
            if (std.meta.eql(r.color, theme.color(.primary)) and r.stroke_width == 0) day = true;
        },
        else => {},
    };
    try std.testing.expect(panel);
    try std.testing.expect(day);
    try std.testing.expectEqual(@as(usize, 2), shadows);
}
