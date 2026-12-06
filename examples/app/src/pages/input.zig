const std = @import("std");
const phantom = @import("phantom");
const gallery = @import("../app.zig");

pub fn build(b: *phantom.BuildContext) phantom.Widget {
    return gallery.page(b, "Input", &.{b.new(InputDemo{}).widget()});
}

fn fieldBox(b: *phantom.BuildContext, field: phantom.Widget) phantom.Widget {
    return b.new(phantom.SizedBox{
        .max_width = 420,
        .child = field,
    }).widget();
}

const InputDemo = struct {
    pub const State = struct {
        base: phantom.StateBase = .{},
        echo_buf: [96]u8 = undefined,
        echo: []const u8 = "Type in the field above.",
        lines: u16 = 2,
        editing_enabled: bool = true,
        name_valid: bool = true,
        message: phantom.TextFieldController = .{},
        editing: phantom.TextFieldController = .{},
        /// The last text sent with Enter. Owned by the gpa, because it must
        /// outlive the frame that sent it.
        sent: std.ArrayList(u8) = .empty,

        pub fn dispose(s: *State) void {
            s.sent.deinit(s.base.gpa());
        }

        fn onChange(ctx: *anyopaque, value: []const u8) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const name = std.mem.trim(u8, value, " \t");
            s.name_valid = (std.unicode.utf8CountCodepoints(name) catch 0) >= 2;
            s.echo = std.fmt.bufPrint(&s.echo_buf, "You typed: {s}", .{value}) catch "You typed a lot.";
            phantom.markNeedsBuild(s);
        }

        fn onLines(ctx: *anyopaque, lines: u16) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.lines = lines;
            phantom.markNeedsBuild(s);
        }

        fn onEditingChanged(ctx: *anyopaque, enabled: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.editing_enabled = enabled;
            phantom.markNeedsBuild(s);
        }

        /// The field leaves a plain Enter to its owner. Here it sends the text
        /// and clears the field. Shift and Enter still adds a line.
        fn onKey(ctx: *anyopaque, ev: phantom.input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (ev.keysym != .enter or ev.mods.shift or ev.mods.alt) return false;
            s.sent.clearRetainingCapacity();
            s.sent.appendSlice(s.base.gpa(), s.message.text()) catch {
                s.base.sink().report(.oom, "out of memory keeping the sent message");
                return true;
            };
            s.message.setText("") catch s.base.sink().report(.oom, "out of memory clearing the message field");
            phantom.markNeedsBuild(s);
            return true;
        }

        fn showEditingMenu(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.base.element.owner.focus) |focus| _ = focus.focusById("gallery-selection");
            s.editing.openEditingMenu();
        }

        pub fn build(s: *State, b: *phantom.BuildContext) anyerror!phantom.Widget {
            const theme = phantom.Theme.of(b);
            const muted = gallery.TextStyle{ .size = theme.typography.caption, .color = theme.colors.fg_muted };

            const single = b.new(phantom.TextField{
                .outlined = true,
                .enabled = s.editing_enabled,
                .id = "gallery-name",
                .label = "Your name",
                .placeholder = "e.g. Ada",
                .helper_text = "Enter at least two characters.",
                .error_text = if (s.name_valid) "" else "Name must contain at least two characters.",
                .on_change = onChange,
                .ctx = s,
            });
            const multi = b.new(phantom.TextField{
                .outlined = true,
                .id = "gallery-message",
                .label = "Message",
                .placeholder = "Write a message",
                .helper_text = "Enter sends the message. Shift and Enter adds a line.",
                .min_lines = 2,
                .max_lines = 5,
                .controller = &s.message,
                .on_lines_change = onLines,
                .on_key = onKey,
                .ctx = s,
            });
            const long = b.new(phantom.TextField{
                .outlined = true,
                .id = "gallery-selection",
                .controller = &s.editing,
                .label = "Editing practice",
                .text = "Select a word, drag across the line, or use the keyboard to select and edit this sentence.",
            });
            const sent = if (s.sent.items.len == 0)
                "Nothing sent yet."
            else
                gallery.format(b, "Sent: {s}", .{s.sent.items});

            const sections = b.newSlice(phantom.Widget, &.{
                gallery.section(b, "Switch", gallery.wrappedRow(b, 12, .center, &.{
                    b.new(phantom.Switch{
                        .value = s.editing_enabled,
                        .label = "Enable name field",
                        .on_changed = onEditingChanged,
                        .ctx = s,
                    }).widget(),
                    gallery.text(b, "Enable name field", .{ .size = theme.typography.label }),
                })),
                gallery.section(b, "A single-line TextField with a placeholder", gallery.spacedColumn(b, 8, &.{
                    fieldBox(b, single.widget()),
                    gallery.text(b, s.echo, muted),
                })),
                gallery.section(b, "A multi-line TextField that grows from two lines to five", gallery.spacedColumn(b, 8, &.{
                    fieldBox(b, multi.widget()),
                    gallery.text(b, gallery.format(b, "lines: {d}", .{s.lines}), muted),
                    b.new(phantom.SizedBox{
                        .max_width = 420,
                        .child = gallery.text(b, sent, .{ .size = 18, .wrap = true }),
                    }).widget(),
                })),
                gallery.section(b, "Selection and editing", gallery.wrappedRow(b, 8, .center, &.{
                    fieldBox(b, long.widget()),
                    b.new(phantom.Button{
                        .variant = .secondary,
                        .padding = .all(12),
                        .tooltip = "Text editing options",
                        .on_tap = showEditingMenu,
                        .ctx = s,
                        .child = b.new(phantom.Icon{ .id = .ellipsis, .size = 20, .label = "Text editing options" }).widget(),
                    }).widget(),
                })),
                gallery.section(b, "Feedback form", phantom.StatefulWidget(FeedbackForm, b.new(FeedbackForm{}))),
                gallery.section(b, "Date picker", datePicker(b)),
                gallery.section(b, "Tags", fieldBox(b, gallery.tagPicker(b))),
            });
            return b.new(phantom.Column(.{ .cross = .stretch, .gap = 16, .children = sections })).widget();
        }
    };

    pub fn widget(self: *const InputDemo) phantom.Widget {
        return phantom.StatefulWidget(InputDemo, self);
    }
};

fn datePicker(b: *phantom.BuildContext) phantom.Widget {
    return fieldBox(b, b.new(phantom.DatePicker{
        .id = "gallery-date",
        .label = "Appointment date",
    }).widget());
}

const FeedbackForm = struct {
    const name_id = "feedback-name";
    const message_id = "feedback-message";
    const name_error = "Enter a name with at least two characters.";
    const message_error = "Enter feedback before submitting.";
    const success = "Feedback accepted.";

    pub const State = struct {
        base: phantom.StateBase = .{},
        name: phantom.TextFieldController = .{},
        message: phantom.TextFieldController = .{},
        editing: phantom.TextFieldController = .{},
        show_errors: bool = false,
        succeeded: bool = false,

        fn invalidName(s: *const State) bool {
            const trimmed = std.mem.trim(u8, s.name.text(), " \t\r\n");
            return (std.unicode.utf8CountCodepoints(trimmed) catch 0) < 2;
        }

        fn invalidMessage(s: *const State) bool {
            return std.mem.trim(u8, s.message.text(), " \t\r\n").len == 0;
        }

        fn edited(ctx: *anyopaque, _: []const u8) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.show_errors and !s.succeeded) return;
            s.succeeded = false;
            phantom.markNeedsBuild(s);
        }

        fn submit(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            const invalid_field: ?[]const u8 = if (s.invalidName()) name_id else if (s.invalidMessage()) message_id else null;
            s.show_errors = invalid_field != null;
            s.succeeded = invalid_field == null;
            phantom.markNeedsBuild(s);
            const owner = s.base.element.owner;
            if (invalid_field) |id| {
                if (owner.focus) |focus| _ = focus.focusById(id);
            } else {
                phantom.semantics.announce(owner, success) catch s.base.sink().report(.oom, "out of memory announcing feedback status");
            }
        }

        fn nameKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            if (event.keysym != .enter or !event.mods.none()) return false;
            if (event.action == .press) submit(ctx);
            return true;
        }

        fn messageKey(ctx: *anyopaque, event: phantom.input.KeyEvent) bool {
            if (event.keysym != .enter or !event.mods.none() or event.action == .release) return false;
            const s: *State = @ptrCast(@alignCast(ctx));
            s.message.insert("\n") catch s.base.sink().report(.oom, "out of memory editing feedback");
            return true;
        }

        pub fn build(s: *State, b: *phantom.BuildContext) !phantom.Widget {
            const theme = phantom.Theme.of(b);
            const children = [_]phantom.Widget{
                fieldBox(b, b.new(phantom.TextField{
                    .id = name_id,
                    .label = "Contact name",
                    .required = true,
                    .outlined = true,
                    .error_text = if (s.show_errors and s.invalidName()) name_error else "",
                    .controller = &s.name,
                    .on_change = edited,
                    .on_key = nameKey,
                    .ctx = s,
                }).widget()),
                fieldBox(b, b.new(phantom.TextField{
                    .id = message_id,
                    .label = "Feedback",
                    .required = true,
                    .outlined = true,
                    .min_lines = 2,
                    .max_lines = 5,
                    .error_text = if (s.show_errors and s.invalidMessage()) message_error else "",
                    .controller = &s.message,
                    .on_change = edited,
                    .on_key = messageKey,
                    .ctx = s,
                }).widget()),
                b.new(phantom.Button{
                    .on_tap = submit,
                    .ctx = s,
                    .child = gallery.text(b, "Submit feedback", .{ .color = theme.color(.on_primary_action) }),
                }).widget(),
                if (s.succeeded) gallery.text(b, success, .{ .color = theme.colors.green }) else undefined,
            };
            return b.new(phantom.Focus{
                .enabled = false,
                .semantics = .{ .role = .form, .name = "Feedback form" },
                .child = b.new(phantom.Column(.{
                    .gap = 12,
                    .children = b.newSlice(phantom.Widget, children[0..if (s.succeeded) 4 else 3]),
                })).widget(),
            }).widget();
        }
    };
};
