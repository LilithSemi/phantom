//! Editable text, on one line or on many. This is the prompt input of a shell
//! and the search box of a launcher, so it must work the same on the GPU backend
//! and on the terminal backend.
//!
//! What it composes rather than rebuilds:
//!   * `Focus` supplies the keys. The focus manager only dispatches to the focused
//!     node, so an unfocused field never sees a key and needs no guard of its own.
//!     A `KeyboardListener` is deliberately NOT used: a listener sees keys while
//!     the field is not focused, which is the opposite of what a text field wants.
//!   * `Ticker` blinks the caret. It measures real time, so the blink rate is the
//!     same however fast the backend draws frames.
//!   * `text/layout.zig` measures and wraps the text, so the caret lands on a
//!     cell boundary under the terminal's monospace metrics and on a glyph
//!     advance under the GPU's proportional ones.
//!
//! Enter is left unhandled on purpose. The field does not own the meaning of the
//! text, so a caller handles Enter in `on_key` to submit. In a field of many
//! lines, Shift and Enter or Alt and Enter puts in a line break.
const std = @import("std");
const phantom = @import("../../phantom.zig");
const geom = phantom.geometry;
const layout = phantom.layout;
const Canvas = phantom.Canvas;
const Widget = phantom.Widget;
const Element = phantom.Element;
const RenderObject = phantom.RenderObject;
const BuildContext = phantom.BuildContext;
const Ticker = phantom.Ticker;
const input = phantom.input;
const text_layout = @import("../text/layout.zig");
const Font = @import("../text/Font.zig");
const mono = @import("../text/mono.zig");
const grapheme = @import("../text/grapheme.zig");
const theme_mod = @import("../theme.zig");
const testing = @import("../testing.zig");
const pointer = @import("../pointer.zig");

/// Half of one blink cycle, in nanoseconds. The caret shows for this long and
/// hides for the same again.
pub const default_blink_period: Ticker.Nanos = 500_000_000;
const drag_scroll_interval: Ticker.Nanos = 75_000_000;

// ---------------------------------------------------------------------------
// Character counting
// ---------------------------------------------------------------------------

/// How many characters `s` holds. Every byte that is not a continuation byte
/// starts one, which also counts malformed input without rejecting it.
fn characterCount(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    return n;
}

fn boundaryAt(text: []const u8, byte: usize) usize {
    if (byte >= text.len) return text.len;
    const before = grapheme.previousBoundary(text, byte);
    return if (grapheme.nextBoundary(text, before) == byte) byte else before;
}

fn wordClass(text: []const u8, at: usize) enum { space, word, punctuation } {
    const cp = grapheme.decodeAt(text, at).cp;
    if (cp <= 127 and std.ascii.isWhitespace(@intCast(cp))) return .space;
    if (cp >= 128 or cp == '_' or std.ascii.isAlphanumeric(@intCast(cp))) return .word;
    return .punctuation;
}

// ---------------------------------------------------------------------------
// The render object: a paragraph, a scroll position and a caret
// ---------------------------------------------------------------------------

const RenderCaretText = struct {
    base: RenderObject,
    gpa: std.mem.Allocator,
    /// Owned copy of the text. The State's buffer moves when it grows, so the
    /// render object must not borrow it across a frame.
    text: []const u8,
    /// Caret position in BYTES, always on a character boundary.
    caret: usize,
    caret_visible: bool,
    font: *Font,
    /// Logical font size. layoutFn multiplies it by the constraint scale.
    size: f32,
    physical_size: f32 = 0,
    color: geom.Color,
    caret_color: geom.Color,
    /// Logical caret width, used only where text is proportional. A character
    /// grid gives the caret a whole cell instead, so it reads as a block.
    caret_width: f32,
    text_metrics: *const mono.TextMetrics,
    para: ?text_layout.Paragraph = null,
    min_lines: u16 = 1,
    max_lines: u16 = 1,
    /// Owned copy. Drawn in `placeholder_color` while `text` is empty.
    placeholder: []const u8 = "",
    placeholder_color: geom.Color = undefined,
    placeholder_line: ?text_layout.Line = null,
    /// The placeholder glyphs and bytes that fit inside the box.
    placeholder_glyphs: usize = 0,
    placeholder_end: usize = 0,
    /// How far the view has scrolled right, in physical units. Kept across
    /// layouts so a caret that is already visible does not jump. Only a one
    /// line field scrolls sideways.
    scroll: f32 = 0,
    /// The first line in view, so scrolling moves by whole lines.
    first_line: usize = 0,
    /// Physical caret geometry resolved by the last layout. `caret_x` is inside
    /// the caret's own line.
    caret_line: usize = 0,
    caret_x: f32 = 0,
    physical_caret_width: f32 = 0,
    line_height: f32 = 0,
    shown_lines: u16 = 0,
    /// The lines that fit in the box the parent gave. A tight parent can give
    /// fewer than `shown_lines`.
    visible_lines: u16 = 1,
    lines_cb: ?*const fn (ctx: *anyopaque, lines: u16) void = null,
    lines_ctx: *anyopaque = undefined,
    /// The constraints of the last layout, so `refresh` can lay out again
    /// between frames.
    last_constraints: ?layout.BoxConstraints = null,
    selection: ?input.TextRange = null,
    selection_color: geom.Color = undefined,
    pointer_handlers: pointer.PointerHandlers = undefined,
    element: *Element = undefined,
    state: *TextField.State = undefined,

    fn xAt(self: *const RenderCaretText, line: text_layout.Line, byte: usize) f32 {
        const index = characterCount(self.text[line.start..std.math.clamp(byte, line.start, line.end)]);
        return if (index < line.glyphs.len) line.glyphs[index].x else line.width;
    }

    fn positionAt(self: *const RenderCaretText, point: geom.PhysicalOffset, word_hit: bool) usize {
        const paragraph = self.para orelse return 0;
        const row = @floor((point.y - self.base.origin.y) / @max(1, self.line_height));
        const row_index: usize = @intFromFloat(@max(0, @as(f32, @floatFromInt(self.first_line)) + row));
        const index = std.math.clamp(row_index, self.first_line, @min(paragraph.lines.len, self.first_line + self.visible_lines) - 1);
        const x = point.x - self.base.origin.x + self.scroll;
        const at = self.byteAt(index, x);
        const line = paragraph.lines[index];
        // A click in the right half of a glyph puts the caret after it, but a
        // double-click should select the word under the glyph itself.
        const hit = if (word_hit and at > line.start and x < self.xAt(line, at))
            grapheme.previousBoundary(self.text, at)
        else
            at;
        return boundaryAt(self.state.buf.items, hit);
    }

    fn focusField(self: *RenderCaretText) bool {
        if (!self.state.enabled) return false;
        const manager = self.element.owner.focus orelse return false;
        var parent = self.element.parent;
        while (parent) |el| : (parent = el.parent) {
            const handler = (el.render_object orelse continue).focus orelse continue;
            return manager.focusNode(handler);
        }
        return false;
    }

    fn viewPoint(self: *const RenderCaretText, point: geom.PhysicalOffset) geom.PhysicalOffset {
        var visible = point;
        var parent = self.element.parent;
        while (parent) |el| : (parent = el.parent) {
            const ro = el.render_object orelse continue;
            if (ro.scroll_offset) |scroll| {
                visible.x -= scroll.x;
                visible.y -= scroll.y;
            }
        }
        return visible;
    }

    fn contextMenu(ctx: *anyopaque, point: geom.PhysicalOffset) bool {
        const self: *RenderCaretText = @ptrCast(@alignCast(ctx));
        if (!self.focusField()) return false;
        const s = self.state;
        s.finishComposition();
        const at = self.positionAt(point, false);
        const range = s.selection();
        if (range == null or at < range.?.start or at > range.?.end) s.moveTo(at, false);
        s.openMenu(self.viewPoint(point));
        return true;
    }

    fn pointerDown(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const self: *RenderCaretText = @ptrCast(@alignCast(ctx));
        const s = self.state;
        if (!self.focusField()) return;

        s.finishComposition();
        const now = s.base.scheduler().now;
        const double = if (s.last_click) |click|
            now - click.time <= 400_000_000 and @abs(click.position.x - ev.position.x) <= 5 and @abs(click.position.y - ev.position.y) <= 5
        else
            false;
        s.last_click = if (double) null else .{ .position = ev.position, .time = now };
        s.drag = .{ .start = ev.position, .point = ev.position };
        const at = self.positionAt(ev.position, double and !s.obscure);
        s.anchor = at;
        s.caret = at;
        if (double and !s.obscure and s.buf.items.len != 0) s.selectWord(at);
        s.afterMove();
    }

    fn pointerMove(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const self: *RenderCaretText = @ptrCast(@alignCast(ctx));
        const s = self.state;
        const drag = if (s.drag) |*active| active else return;
        if (!s.enabled) return;
        if (!drag.moved and @abs(drag.start.x - ev.position.x) < 2 and @abs(drag.start.y - ev.position.y) < 2) return;
        drag.moved = true;
        drag.point = ev.position;
        if (self.dragDirection(ev.position) == 0) drag.next_scroll = null;
        s.last_click = null;
        const at = self.positionAt(ev.position, false);
        if (s.caret == at) return;
        s.caret = at;
        s.afterMove();
    }

    fn pointerUp(ctx: *anyopaque, ev: pointer.PointerEvent) void {
        const self: *RenderCaretText = @ptrCast(@alignCast(ctx));
        if (self.dragDirection(ev.position) == 0 or !(self.state.drag orelse return).moved) pointerMove(ctx, ev);
        pointerCancel(ctx);
    }

    fn pointerCancel(ctx: *anyopaque) void {
        const self: *RenderCaretText = @ptrCast(@alignCast(ctx));
        self.state.drag = null;
    }

    fn dragDirection(self: *const RenderCaretText, point: geom.PhysicalOffset) i8 {
        if (self.max_lines <= 1) return 0;
        if (point.y < self.base.origin.y) return -1;
        if (point.y >= self.base.origin.y + self.base.size.height) return 1;
        return 0;
    }

    fn scrollDrag(self: *const RenderCaretText, point: geom.PhysicalOffset, direction: i8) usize {
        const paragraph = self.para orelse return self.state.caret;
        const last = self.first_line + self.visible_lines;
        const line = if (direction < 0)
            (if (self.first_line > 0) self.first_line - 1 else return 0)
        else
            (if (last < paragraph.lines.len) last else return self.state.buf.items.len);
        return boundaryAt(self.state.buf.items, self.byteAt(line, point.x - self.base.origin.x + self.scroll));
    }

    fn dropLayout(self: *RenderCaretText) void {
        if (self.para) |*p| {
            p.deinit(self.gpa);
            self.para = null;
        }
        if (self.placeholder_line) |*l| {
            l.deinit(self.gpa);
            self.placeholder_line = null;
        }
    }

    /// `layoutParagraph` gives no line after a final line feed. The caret needs
    /// one to stand on, so this adds an empty line there. A one line field
    /// keeps all its text on one line, line feeds too.
    fn layoutText(self: *RenderCaretText, wrap_width: f32) !text_layout.Paragraph {
        if (self.max_lines == 1) {
            var line = try text_layout.layoutLine(
                self.gpa,
                self.font,
                self.text,
                self.physical_size,
                self.text_metrics.*,
            );
            errdefer line.deinit(self.gpa);
            const lines = try self.gpa.alloc(text_layout.Line, 1);
            lines[0] = line;
            return .{ .lines = lines, .width = line.width, .height = line.height };
        }
        var p = try text_layout.layoutParagraph(
            self.gpa,
            self.font,
            self.text,
            self.physical_size,
            self.text_metrics.*,
            wrap_width,
        );
        if (self.text.len == 0 or self.text[self.text.len - 1] != '\n') return p;
        errdefer p.deinit(self.gpa);
        const last = p.lines[p.lines.len - 1];
        p.lines = try self.gpa.realloc(p.lines, p.lines.len + 1);
        p.lines[p.lines.len - 1] = .{
            .glyphs = &.{},
            .width = 0,
            .height = last.height,
            .ascent = last.ascent,
            .start = self.text.len,
            .end = self.text.len,
        };
        p.height += last.height;
        return p;
    }

    /// The line that holds `byte`. A caret at a wrap that broke inside a word
    /// belongs to the next line. A caret before a break space or a newline
    /// belongs to the line that ends there.
    fn lineOf(self: *const RenderCaretText, byte: usize) usize {
        const p = self.para orelse return 0;
        for (p.lines, 0..) |l, i| {
            if (byte < l.end) return i;
            const last = i + 1 == p.lines.len;
            if (byte == l.end and (last or p.lines[i + 1].start > l.end)) return i;
        }
        return p.lines.len - 1;
    }

    /// The byte nearest to `x` on `line`, on a cluster boundary. One glyph is
    /// laid out per character, so the glyphs and the code points go in step.
    fn byteAt(self: *const RenderCaretText, line: usize, x: f32) usize {
        const p = self.para orelse return 0;
        const n = @min(line, p.lines.len - 1);
        const l = p.lines[n];
        var b = self.lineEnd(n);
        var at = l.start;
        for (l.glyphs, 0..) |g, i| {
            if (at >= l.end) break;
            const right = if (i + 1 < l.glyphs.len) l.glyphs[i + 1].x else l.width;
            if ((g.x + right) / 2 > x) {
                b = at;
                break;
            }
            at += std.unicode.utf8ByteSequenceLength(self.text[at]) catch 1;
        }
        const before = grapheme.previousBoundary(self.text, b);
        return if (grapheme.nextBoundary(self.text, before) == b) b else before;
    }

    /// The last caret position that `lineOf` gives to `line`. Where a word
    /// broke, the end of the line is the start of the next one, so this is one
    /// cluster before it.
    fn lineEnd(self: *const RenderCaretText, line: usize) usize {
        const p = self.para orelse return 0;
        const l = p.lines[line];
        if (line + 1 == p.lines.len or p.lines[line + 1].start > l.end) return l.end;
        return @max(l.start, grapheme.previousBoundary(self.text, l.end));
    }

    /// Takes a new text and caret and lays out again with the last constraints.
    /// The State calls this before a line move when its buffer changed since
    /// the last frame. On a failed copy the old text stays.
    fn refresh(self: *RenderCaretText, text: []const u8, caret: usize) void {
        if (!std.mem.eql(u8, self.text, text)) {
            const owned = self.gpa.dupe(u8, text) catch return;
            self.gpa.free(self.text);
            self.text = owned;
        }
        self.caret = @min(caret, self.text.len);
        if (self.last_constraints) |c| self.base.size = layoutFn(&self.base, c);
    }

    fn layoutFn(base: *RenderObject, c: layout.BoxConstraints) geom.PhysicalSize {
        const self: *RenderCaretText = @fieldParentPtr("base", base);
        self.last_constraints = c;
        self.dropLayout();
        self.physical_size = self.size * c.scale;
        self.physical_caret_width = switch (self.text_metrics.*) {
            // A character grid has no sub cell position, so a thin bar would
            // either vanish or tint a whole cell anyway. A full cell block is
            // what a terminal cursor looks like.
            .mono => |m| m.advance,
            .proportional => self.caret_width * c.scale,
        };

        const wrap_width: f32 = if (self.max_lines > 1 and std.math.isFinite(c.max_width))
            @max(1, c.max_width - self.physical_caret_width)
        else
            0;
        const p = self.layoutText(wrap_width) catch {
            // Measuring failed, so there is nothing to place a caret against.
            // The field keeps its box and paints nothing this frame.
            return c.constrain(.zero);
        };
        self.para = p;
        self.line_height = p.lines[0].height;

        const caret = @min(self.caret, self.text.len);
        self.caret_line = self.lineOf(caret);
        const cl = p.lines[self.caret_line];
        self.caret_x = self.xAt(cl, caret);

        const count: u16 = @intCast(@min(p.lines.len, std.math.maxInt(u16)));
        const shown = std.math.clamp(count, self.min_lines, self.max_lines);
        const height = @as(f32, @floatFromInt(shown)) * self.line_height;

        // An unbounded width has no view to scroll inside, so the field reports
        // its natural width. Everywhere else it fills what it was offered.
        const width = if (std.math.isInf(c.max_width)) p.width + self.physical_caret_width else c.max_width;
        const size = c.constrain(.{ .width = width, .height = height });
        const fit: f32 = if (self.line_height > 0) @floor(size.height / self.line_height) else 1;
        const visible: u16 = @intFromFloat(std.math.clamp(fit, 1, @as(f32, @floatFromInt(shown))));
        self.visible_lines = visible;

        if (self.caret_line < self.first_line) self.first_line = self.caret_line;
        if (self.caret_line >= self.first_line + visible) self.first_line = self.caret_line + 1 - visible;
        self.first_line = @min(self.first_line, p.lines.len -| visible);

        if (self.max_lines == 1) {
            // Keep the caret inside the view. A long prompt in a narrow field
            // then stays usable, because what the user is typing is always on
            // screen.
            if (self.caret_x < self.scroll) self.scroll = self.caret_x;
            const right_edge = self.scroll + size.width - self.physical_caret_width;
            if (self.caret_x > right_edge) self.scroll = self.caret_x - size.width + self.physical_caret_width;
            const max_scroll = @max(@as(f32, 0), p.width + self.physical_caret_width - size.width);
            self.scroll = std.math.clamp(self.scroll, 0, max_scroll);
        } else {
            self.scroll = 0;
        }

        if (self.text.len == 0 and self.placeholder.len > 0) {
            // A missing placeholder costs nothing the user typed, so a failure
            // only hides it.
            self.placeholder_line = text_layout.layoutLine(
                self.gpa,
                self.font,
                self.placeholder,
                self.physical_size,
                self.text_metrics.*,
            ) catch null;
            if (self.placeholder_line) |l| self.clipPlaceholder(l, size.width);
        }

        if (shown != self.shown_lines) {
            self.shown_lines = shown;
            if (self.lines_cb) |f| f(self.lines_ctx, shown);
        }
        return size;
    }

    /// A field of many lines draws only the placeholder glyphs that fit in
    /// `width`. A one line field draws all of it, as it does its text.
    fn clipPlaceholder(self: *RenderCaretText, l: text_layout.Line, width: f32) void {
        self.placeholder_glyphs = l.glyphs.len;
        self.placeholder_end = self.placeholder.len;
        if (self.max_lines == 1) return;
        var at: usize = 0;
        for (l.glyphs, 0..) |_, i| {
            const right = if (i + 1 < l.glyphs.len) l.glyphs[i + 1].x else l.width;
            if (right > width or at >= self.placeholder.len) {
                self.placeholder_glyphs = i;
                self.placeholder_end = at;
                return;
            }
            at += std.unicode.utf8ByteSequenceLength(self.placeholder[at]) catch 1;
        }
    }

    fn paintFn(base: *RenderObject, cv: *Canvas, offset: geom.PhysicalOffset) anyerror!void {
        const self: *RenderCaretText = @fieldParentPtr("base", base);
        const p = self.para orelse return;
        const last = @min(self.first_line + self.visible_lines, p.lines.len);
        if (self.selection) |range| {
            for (p.lines[self.first_line..last], 0..) |line, row| {
                const newline_selected = line.end < self.text.len and self.text[line.end] == '\n' and
                    range.start <= line.end and range.end > line.end;
                if (!newline_selected and (range.start >= line.end or range.end <= line.start)) continue;
                const left = @max(0, self.xAt(line, range.start) - self.scroll);
                const trailing = if (newline_selected) @max(self.physical_caret_width, self.line_height / 4) else 0;
                const right = @min(base.size.width, self.xAt(line, range.end) - self.scroll + trailing);
                if (right <= left) continue;
                const y = @as(f32, @floatFromInt(row)) * self.line_height;
                try cv.fillRRect(.{
                    .x = offset.x + left,
                    .y = offset.y + y,
                    .width = right - left,
                    .height = @min(self.line_height, @max(0, base.size.height - y)),
                }, 0, self.selection_color);
            }
        }
        // The caret goes down first so a glyph under a block caret still reads.
        if (self.caret_visible and self.caret_line >= self.first_line and self.caret_line < last) {
            const row: f32 = @floatFromInt(self.caret_line - self.first_line);
            try cv.fillRRect(.{
                .x = offset.x + self.caret_x - self.scroll,
                .y = offset.y + row * self.line_height,
                .width = self.physical_caret_width,
                .height = self.line_height,
            }, 0, self.caret_color);
        }
        const clipped = self.scroll > 0 or p.width > base.size.width;
        if (clipped) try cv.pushClip(.{ .rect = geom.PhysicalRect.fromOriginSize(offset, base.size), .radius = 0 });
        for (p.lines[self.first_line..last], 0..) |l, k| {
            if (l.start == l.end) continue;
            try cv.drawText(.{
                .glyphs = l.glyphs,
                .text = self.text[l.start..l.end],
                .font = @ptrCast(self.font),
                .size = self.physical_size,
                .color = self.color,
                .origin = .{
                    .x = offset.x - self.scroll,
                    .y = offset.y + @as(f32, @floatFromInt(k)) * self.line_height,
                },
                .ascent = l.ascent,
            });
        }
        if (clipped) try cv.popClip();
        if (self.placeholder_line) |l| {
            if (self.placeholder_glyphs == 0) return;
            try cv.drawText(.{
                .glyphs = l.glyphs[0..self.placeholder_glyphs],
                .text = self.placeholder[0..self.placeholder_end],
                .font = @ptrCast(self.font),
                .size = self.physical_size,
                .color = self.placeholder_color,
                .origin = offset,
                .ascent = l.ascent,
            });
        }
    }

    /// The State may already be gone here, so this touches only its own data.
    fn destroyFn(base: *RenderObject, gpa: std.mem.Allocator) void {
        const self: *RenderCaretText = @fieldParentPtr("base", base);
        self.dropLayout();
        gpa.free(self.text);
        gpa.free(self.placeholder);
        gpa.destroy(self);
    }
};

/// The leaf the TextField's State builds. Private: a caller configures the field,
/// not the view inside it.
const CaretText = struct {
    text: []const u8,
    caret: usize,
    caret_visible: bool,
    font: *Font,
    size: f32,
    color: geom.Color,
    caret_color: geom.Color,
    caret_width: f32,
    min_lines: u16,
    max_lines: u16,
    placeholder: []const u8,
    placeholder_color: geom.Color,
    lines_cb: ?*const fn (ctx: *anyopaque, lines: u16) void,
    lines_ctx: *anyopaque,
    /// Where the State keeps a pointer to the render object.
    slot: *?*RenderCaretText,
    state: *TextField.State,
    selection: ?input.TextRange,
    selection_color: geom.Color,
    menu: ?Widget,

    const vtable = Widget.VTable{ .mount = mount, .update = update };

    fn widget(self: *const CaretText) Widget {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mount(ptr: *const anyopaque, bctx: *BuildContext, parent: ?*Element) anyerror!*Element {
        const self: *const CaretText = @ptrCast(@alignCast(ptr));
        const gpa = bctx.owner.gpa;
        const owned = try gpa.dupe(u8, self.text);
        errdefer gpa.free(owned);
        const owned_placeholder = try gpa.dupe(u8, self.placeholder);
        errdefer gpa.free(owned_placeholder);
        const ro = try gpa.create(RenderCaretText);
        errdefer gpa.destroy(ro);
        ro.* = .{
            .base = .{
                .layoutFn = RenderCaretText.layoutFn,
                .paintFn = RenderCaretText.paintFn,
                .destroyFn = RenderCaretText.destroyFn,
            },
            .gpa = gpa,
            .text = owned,
            .caret = @min(self.caret, owned.len),
            .caret_visible = self.caret_visible,
            .font = self.font,
            .size = self.size,
            .color = self.color,
            .caret_color = self.caret_color,
            .caret_width = self.caret_width,
            .text_metrics = &bctx.owner.text_metrics,
            .min_lines = self.min_lines,
            .max_lines = self.max_lines,
            .placeholder = owned_placeholder,
            .placeholder_color = self.placeholder_color,
            .lines_cb = self.lines_cb,
            .lines_ctx = self.lines_ctx,
        };
        const el = try gpa.create(Element);
        errdefer gpa.destroy(el);
        el.* = .{
            .owner = bctx.owner,
            .parent = parent,
            .vtable = &vtable,
            .type_name = @typeName(CaretText),
            .render_object = &ro.base,
            .depth = phantom.widget.depthOf(parent),
        };
        ro.element = el;
        ro.state = self.state;
        ro.selection = self.selection;
        ro.selection_color = self.selection_color;
        ro.pointer_handlers = .{
            .ctx = ro,
            .captures_drag = true,
            .on_down = RenderCaretText.pointerDown,
            .on_move = RenderCaretText.pointerMove,
            .on_up = RenderCaretText.pointerUp,
            .on_cancel = RenderCaretText.pointerCancel,
            .on_context_menu = RenderCaretText.contextMenu,
        };
        ro.base.pointer = &ro.pointer_handlers;
        try self.updateMenu(el, ro, bctx);
        self.slot.* = ro;
        return el;
    }

    fn update(ptr: *const anyopaque, el: *Element, bctx: *BuildContext) anyerror!void {
        const self: *const CaretText = @ptrCast(@alignCast(ptr));
        const ro: *RenderCaretText = @fieldParentPtr("base", el.render_object.?);
        try self.updateMenu(el, ro, bctx);
        // Duplicate before freeing, so a failed allocation leaves the old string
        // in place rather than a dangling one.
        const owned = try ro.gpa.dupe(u8, self.text);
        errdefer ro.gpa.free(owned);
        const owned_placeholder = try ro.gpa.dupe(u8, self.placeholder);
        ro.gpa.free(ro.text);
        ro.text = owned;
        ro.gpa.free(ro.placeholder);
        ro.placeholder = owned_placeholder;
        ro.caret = @min(self.caret, owned.len);
        ro.caret_visible = self.caret_visible;
        ro.selection = self.selection;
        ro.selection_color = self.selection_color;
        ro.font = self.font;
        ro.size = self.size;
        ro.color = self.color;
        ro.caret_color = self.caret_color;
        ro.caret_width = self.caret_width;
        ro.min_lines = self.min_lines;
        ro.max_lines = self.max_lines;
        ro.placeholder_color = self.placeholder_color;
        ro.lines_cb = self.lines_cb;
        ro.lines_ctx = self.lines_ctx;
        self.slot.* = ro;
        ro.dropLayout();
    }

    fn updateMenu(self: *const CaretText, el: *Element, ro: *RenderCaretText, bctx: *BuildContext) !void {
        el.child = try el.updateChild(el.child, self.menu, bctx);
        if (el.child) |menu| {
            el.owner.popup = .{
                .element = menu,
                .position = self.state.menu_position.?,
                .scale = if (ro.last_constraints) |constraints| constraints.scale else 1,
                .dismiss = TextField.State.dismissMenu,
                .ctx = self.state,
            };
        }
    }
};

// ---------------------------------------------------------------------------
// The widget
// ---------------------------------------------------------------------------

/// Reads and sets a mounted field's text and caret, for history, completion and
/// anything else that edits the field from outside. Owned by the application
/// and handed to one field through `TextField.controller`. Before the field
/// mounts and after it unmounts, reads are empty and writes do nothing.
pub const TextFieldController = struct {
    state: ?*TextField.State = null,

    /// The text. Borrowed and valid until the next edit.
    pub fn text(self: *const TextFieldController) []const u8 {
        const s = self.state orelse return "";
        return s.buf.items;
    }

    /// The caret position in bytes, always on a cluster boundary.
    pub fn caret(self: *const TextFieldController) usize {
        const s = self.state orelse return 0;
        return s.caret;
    }

    /// Replaces the text and puts the caret at its end. `on_change` does not
    /// fire, because the caller already knows what it set.
    pub fn setText(self: *TextFieldController, new_text: []const u8) error{OutOfMemory}!void {
        const s = self.state orelse return;
        try s.buf.ensureTotalCapacity(s.base.gpa(), new_text.len);
        s.buf.replaceRangeAssumeCapacity(0, s.buf.items.len, new_text);
        s.caret = s.buf.items.len;
        s.anchor = null;
        s.finishComposition();
        s.undo.clear(s.base.gpa());
        s.redo.clear(s.base.gpa());
        s.afterMove();
    }

    /// Moves the caret to `at`, or to the cluster boundary before it when `at`
    /// is inside a cluster. Past the end is the end.
    pub fn setCaret(self: *TextFieldController, at: usize) void {
        const s = self.state orelse return;
        s.moveTo(boundaryAt(s.buf.items, at), false);
        s.afterMove();
    }

    /// Puts `new_text` in at the caret and moves the caret after it. Line
    /// breaks change as in a paste. `on_change` fires.
    pub fn insert(self: *TextFieldController, new_text: []const u8) error{OutOfMemory}!void {
        const s = self.state orelse return;
        if (new_text.len == 0) return;
        s.finishComposition();
        try s.insertText(new_text, true);
        s.afterEdit();
    }

    /// Open the standard editing menu at the current caret.
    pub fn openEditingMenu(self: *TextFieldController) void {
        const s = self.state orelse return;
        if (s.enabled) _ = s.openMenuAtCaret();
    }

    /// How many lines the field shows, from the last layout. That is the value
    /// a row split needs. 1 before it lays out.
    pub fn lines(self: *const TextFieldController) u16 {
        const s = self.state orelse return 1;
        const ro = s.ro orelse return 1;
        return @max(1, ro.shown_lines);
    }

    /// True when the caret is on the first visual line, or before layout.
    /// A change since the last frame makes this lay the field out again, which
    /// can call `on_lines_change` from inside this read.
    pub fn caretOnFirstLine(self: *const TextFieldController) bool {
        const s = self.state orelse return true;
        const ro = s.syncedView() orelse return true;
        return ro.lineOf(s.caret) == 0;
    }

    /// True when the caret is on the last visual line, or before layout.
    /// It can call `on_lines_change` as `caretOnFirstLine` does.
    pub fn caretOnLastLine(self: *const TextFieldController) bool {
        const s = self.state orelse return true;
        const ro = s.syncedView() orelse return true;
        const p = ro.para orelse return true;
        return ro.lineOf(s.caret) + 1 >= p.lines.len;
    }
};

pub const TextField = struct {
    enabled: bool = true,
    /// Add a themed surface, padding, border, and focus outline.
    outlined: bool = false,
    /// The text the field starts with. It is copied on mount and the field owns
    /// its text from then on, so a later rebuild does not overwrite what the user
    /// typed.
    text: []const u8 = "",
    /// Display entered bytes as bullets while retaining the original value in
    /// the controller. Intended for passwords and other short secrets.
    obscure: bool = false,
    /// Logical font size. Null takes the theme's.
    size: ?f32 = null,
    /// Null takes the theme's text colour.
    color: ?geom.Color = null,
    /// Null takes the theme's accent, which is the colour that marks the active
    /// element everywhere else.
    caret_color: ?geom.Color = null,
    /// Null takes the theme's body font.
    font: ?*Font = null,
    /// Logical caret width where text is proportional.
    caret_width: f32 = 2,
    /// Half of a blink cycle in nanoseconds. Zero or less holds the caret steady.
    blink_period: Ticker.Nanos = default_blink_period,
    /// Called after every edit with the whole text. The slice is borrowed and is
    /// valid for the call only.
    on_change: ?*const fn (ctx: *anyopaque, text: []const u8) void = null,
    ctx: *anyopaque = undefined,
    /// The name `FocusManager.focusById` moves the focus here by. This is what a
    /// click on the field routes through, because a pointer hit gives a render
    /// object and the focus is held by name. Null leaves the field reachable
    /// through Tab only.
    id: ?[]const u8 = null,
    /// Focus this field once when it appears. Later rebuilds preserve whichever
    /// focus the user selected.
    autofocus: bool = false,
    /// Sees every key before the field does, with `ctx`. Return true to use the
    /// key, and the field then ignores it. This is where completion, history and
    /// keys with a meaning of their own go, Tab included.
    on_key: ?*const fn (ctx: *anyopaque, ev: input.KeyEvent) bool = null,
    /// Reads and sets the text and the caret from outside the field.
    controller: ?*TextFieldController = null,
    /// The most lines the field shows. Past this it scrolls by whole lines.
    /// One gives a single line field that scrolls sideways.
    max_lines: u16 = 1,
    /// The fewest lines the field shows, even while the text is shorter.
    min_lines: u16 = 1,
    /// Drawn in the theme's muted colour while the text is empty.
    placeholder: ?[]const u8 = null,
    /// A persistent label above the editable text.
    label: []const u8 = "",
    /// Tell assistive technology a value is required. The caller validates it.
    required: bool = false,
    /// Guidance beneath the editable text, replaced by error_text when set.
    helper_text: []const u8 = "",
    /// A validation message beneath the field. An outlined field also uses the
    /// validation color for its border while this message is present.
    error_text: []const u8 = "",
    /// Called with `ctx` when the number of shown lines changes, so a parent
    /// can give the field more room on the next frame.
    on_lines_change: ?*const fn (ctx: *anyopaque, lines: u16) void = null,

    pub fn widget(self: *const TextField) Widget {
        return phantom.StatefulWidget(TextField, self);
    }

    pub const State = struct {
        const Snapshot = struct {
            text: std.ArrayList(u8),
            caret: usize,
            anchor: ?usize,
        };

        const History = struct {
            entries: [32]Snapshot = undefined,
            len: usize = 0,

            fn push(h: *History, gpa: std.mem.Allocator, entry: Snapshot) void {
                if (h.len == h.entries.len) {
                    h.entries[0].text.deinit(gpa);
                    std.mem.copyForwards(Snapshot, h.entries[0 .. h.len - 1], h.entries[1..h.len]);
                    h.len -= 1;
                }
                h.entries[h.len] = entry;
                h.len += 1;
            }

            fn clear(h: *History, gpa: std.mem.Allocator) void {
                for (h.entries[0..h.len]) |*entry| entry.text.deinit(gpa);
                h.len = 0;
            }
        };

        base: phantom.StateBase = .{},
        /// The field's own text. Owned, so a `KeyEvent.text` slice that borrows
        /// decoder storage is copied in here and never held.
        buf: std.ArrayList(u8) = .empty,
        /// Caret position in bytes, always on a character boundary.
        caret: usize = 0,
        anchor: ?usize = null,
        menu_position: ?geom.PhysicalOffset = null,
        paste_after_menu: bool = false,
        drag: ?struct {
            start: geom.PhysicalOffset,
            point: geom.PhysicalOffset,
            moved: bool = false,
            next_scroll: ?Ticker.Nanos = null,
        } = null,
        last_click: ?struct { position: geom.PhysicalOffset, time: Ticker.Nanos } = null,
        undo: History = .{},
        redo: History = .{},
        /// UTF-8 byte range currently owned by an input method.
        composing: ?input.TextRange = null,
        focused: bool = false,
        enabled: bool = true,
        outlined: bool = false,
        /// The blink phase. The caret only draws when the field is focused AND
        /// this is on.
        caret_on: bool = true,
        ticker: Ticker = undefined,
        blink_period: Ticker.Nanos = default_blink_period,
        on_change: ?*const fn (ctx: *anyopaque, text: []const u8) void = null,
        user_ctx: *anyopaque = undefined,
        font: ?*Font = null,
        size: ?f32 = null,
        color: ?geom.Color = null,
        caret_color: ?geom.Color = null,
        caret_width: f32 = 2,
        /// Borrowed from the config. The `Focus` widget below copies it, so the
        /// slice only has to survive until the next build.
        id: ?[]const u8 = null,
        autofocus: bool = false,
        on_key: ?*const fn (ctx: *anyopaque, ev: input.KeyEvent) bool = null,
        controller: ?*TextFieldController = null,
        max_lines: u16 = 1,
        min_lines: u16 = 1,
        obscure: bool = false,
        /// Borrowed from the config. `CaretText` copies it.
        placeholder: ?[]const u8 = null,
        feedback: []const u8 = "",
        required: bool = false,
        label_end: usize = 0,
        helper_end: usize = 0,
        on_lines_change: ?*const fn (ctx: *anyopaque, lines: u16) void = null,
        /// The mounted render object, so line moves can ask it about lines.
        ro: ?*RenderCaretText = null,
        /// The x that Up and Down aim for, so a short line between two long
        /// ones does not lose the column. An edit or a sideways move clears it.
        goal_x: ?f32 = null,
        // The built configs live here so their addresses stay stable across the
        // build, which is what a Widget borrows.
        view: CaretText = undefined,
        focus_config: phantom.Focus = undefined,

        pub fn initState(s: *State, config: *const TextField) anyerror!void {
            try s.takeFeedback(config);
            errdefer s.base.gpa().free(s.feedback);
            s.takeStyle(config);
            try s.buf.appendSlice(s.base.gpa(), config.text);
            s.caret = s.buf.items.len;
            s.ticker = .{
                .scheduler = s.base.scheduler(),
                .ctx = s,
                .on_tick = State.onFrame,
            };
            s.attach(config.controller);
        }

        pub fn didUpdateWidget(s: *State, config: *const TextField) anyerror!void {
            // The text is deliberately not taken again: the field owns it after
            // mount, and a parent rebuild must not undo what the user typed.
            try s.takeFeedback(config);
            s.takeStyle(config);
            if (config.controller != s.controller) {
                s.detach();
                s.attach(config.controller);
            }
        }

        pub fn dispose(s: *State) void {
            s.ro = null;
            // Without this the scheduler keeps calling a freed State every frame.
            s.ticker.deinit();
            s.detach();
            if (s.feedback.len != s.helper_end) s.base.element.owner.validation_revision +%= 1;
            s.base.gpa().free(s.feedback);
            s.buf.deinit(s.base.gpa());
            s.undo.clear(s.base.gpa());
            s.redo.clear(s.base.gpa());
        }

        fn attach(s: *State, controller: ?*TextFieldController) void {
            s.controller = controller;
            if (controller) |c| c.state = s;
        }

        fn detach(s: *State) void {
            const c = s.controller orelse return;
            if (c.state == s) c.state = null;
            s.controller = null;
        }

        fn takeStyle(s: *State, config: *const TextField) void {
            if (!config.enabled) {
                s.menu_position = null;
                s.paste_after_menu = false;
            }
            if (config.obscure and !s.obscure) {
                s.undo.clear(s.base.gpa());
                s.redo.clear(s.base.gpa());
            }
            s.enabled = config.enabled;
            s.required = config.required;
            s.outlined = config.outlined;
            s.on_change = config.on_change;
            s.user_ctx = config.ctx;
            s.font = config.font;
            s.size = config.size;
            s.color = config.color;
            s.caret_color = config.caret_color;
            s.caret_width = config.caret_width;
            s.blink_period = config.blink_period;
            s.id = config.id;
            s.autofocus = config.autofocus;
            s.on_key = config.on_key;
            s.max_lines = config.max_lines;
            s.min_lines = config.min_lines;
            s.obscure = config.obscure;
            s.placeholder = config.placeholder;
            s.on_lines_change = config.on_lines_change;
        }

        fn takeFeedback(s: *State, config: *const TextField) !void {
            if (std.mem.eql(u8, s.feedback[0..s.label_end], config.label) and
                std.mem.eql(u8, s.feedback[s.label_end..s.helper_end], config.helper_text) and
                std.mem.eql(u8, s.feedback[s.helper_end..], config.error_text)) return;
            const gpa = s.base.gpa();
            const feedback = try std.mem.concat(gpa, u8, &.{ config.label, config.helper_text, config.error_text });
            if ((s.feedback.len != s.helper_end) != (config.error_text.len != 0)) {
                s.base.element.owner.validation_revision +%= 1;
            }
            gpa.free(s.feedback);
            s.feedback = feedback;
            s.label_end = config.label.len;
            s.helper_end = s.label_end + config.helper_text.len;
        }

        /// The text as it stands. Borrowed and valid until the next edit.
        pub fn value(s: *const State) []const u8 {
            return s.buf.items;
        }

        pub fn build(s: *State, b: *BuildContext) anyerror!Widget {
            const td = phantom.Theme.of(b);
            const max_lines = @max(1, s.max_lines);
            const displayed = if (s.obscure) blk: {
                const masked = try b.arena.alloc(u8, s.buf.items.len);
                @memset(masked, '*');
                break :blk masked;
            } else s.buf.items;
            const label = s.feedback[0..s.label_end];
            const validation = s.feedback[s.helper_end..];
            const detail = if (validation.len > 0) validation else s.feedback[s.label_end..s.helper_end];
            s.view = .{
                .text = displayed,
                .caret = s.caret,
                .caret_visible = s.enabled and s.focused and s.caret_on,
                .font = s.font orelse td.body_font,
                .size = s.size orelse td.text_size,
                .color = if (s.enabled) s.color orelse td.text_color else td.colors.fg_muted,
                .caret_color = s.caret_color orelse td.color(.focus),
                .caret_width = s.caret_width,
                .max_lines = max_lines,
                .min_lines = @min(@max(1, s.min_lines), max_lines),
                .placeholder = s.placeholder orelse "",
                .placeholder_color = td.colors.fg_muted,
                .lines_cb = State.onLines,
                .lines_ctx = s,
                .slot = &s.ro,
                .state = s,
                .selection = if (s.enabled and (s.focused or s.menu_position != null)) s.selection() else null,
                .selection_color = phantom.Color.mix(td.color(.surface), td.color(.focus), 0.42),
                .menu = if (s.enabled and s.menu_position != null) s.buildMenu(b) else null,
            };
            const field = if (s.outlined) b.new(phantom.DecoratedBox{
                .color = td.roles.surface orelse td.color(.surface_low),
                .radius = td.controls.radius,
                .border_color = if (!s.enabled) td.roles.disabled orelse theme_mod.stateContent(td.color(.on_surface), .{ .disabled = true }) else if (validation.len > 0) td.roles.validation_error orelse td.color(.error_color) else if (s.focused) td.roles.focus orelse td.color(.primary) else td.roles.border orelse td.color(.outline_variant),
                .border_width = if (s.enabled and s.focused) td.controls.focus_width else 1,
                .child = b.new(phantom.Padding{ .insets = .symmetric(12, 8), .child = s.view.widget() }).widget(),
            }).widget() else s.view.widget();
            var children: [3]Widget = undefined;
            var count: usize = 0;
            if (label.len > 0) {
                children[count] = b.new(phantom.Text{
                    .text = label,
                    .font = td.body_bold_font,
                    .size = td.typography.label,
                    .wrap = true,
                }).widget();
                count += 1;
            }
            children[count] = field;
            count += 1;
            if (detail.len > 0) {
                children[count] = b.new(phantom.Text{
                    .text = detail,
                    .size = td.typography.caption,
                    .color = if (validation.len > 0) td.roles.validation_error orelse td.color(.on_error_container) else td.color(.on_surface_variant),
                    .wrap = true,
                }).widget();
                count += 1;
            }
            s.focus_config = .{
                .child = if (count == 1) field else b.new(phantom.Column(.{
                    .main_size = .min,
                    .gap = 6,
                    .children = b.newSlice(Widget, children[0..count]),
                })).widget(),
                .enabled = s.enabled,
                .semantics = .{
                    .role = .text_field,
                    .name = label,
                    .description = if (validation.len == 0) detail else "",
                    .error_message = validation,
                    .required = s.required,
                    .value = if (s.obscure) "" else s.buf.items,
                    .disabled = !s.enabled,
                    .multiline = max_lines > 1,
                    .protected = s.obscure,
                    .set_text = State.setAccessibleText,
                    .context = s,
                },
                .accepts_text_input = true,
                .autofocus = s.autofocus,
                .on_key = State.onKey,
                .on_text_input = State.onTextInput,
                .on_focus_change = State.onFocusChange,
                .ctx = s,
                .id = s.id,
            };
            return s.focus_config.widget();
        }

        // -- editing -------------------------------------------------------

        fn selection(s: *const State) ?input.TextRange {
            const anchor = s.anchor orelse return null;
            if (anchor == s.caret) return null;
            return .{ .start = @min(anchor, s.caret), .end = @max(anchor, s.caret) };
        }

        fn moveTo(s: *State, at: usize, extend: bool) void {
            s.anchor = if (extend) s.anchor orelse s.caret else null;
            s.caret = at;
        }

        fn wordBoundary(s: *const State, forward: bool) usize {
            const text = s.buf.items;
            var at = s.caret;
            if (forward) {
                if (at == text.len) return at;
                const kind = wordClass(text, at);
                while (at < text.len and wordClass(text, at) == kind) at = grapheme.nextBoundary(text, at);
                while (at < text.len and wordClass(text, at) == .space) at = grapheme.nextBoundary(text, at);
            } else {
                while (at > 0 and wordClass(text, grapheme.previousBoundary(text, at)) == .space) at = grapheme.previousBoundary(text, at);
                if (at == 0) return at;
                const kind = wordClass(text, grapheme.previousBoundary(text, at));
                while (at > 0 and wordClass(text, grapheme.previousBoundary(text, at)) == kind) at = grapheme.previousBoundary(text, at);
            }
            return at;
        }

        fn selectWord(s: *State, at: usize) void {
            const text = s.buf.items;
            const hit = if (at == text.len) grapheme.previousBoundary(text, at) else at;
            const kind = wordClass(text, hit);
            var start = hit;
            var end = grapheme.nextBoundary(text, hit);
            while (start > 0) {
                const previous = grapheme.previousBoundary(text, start);
                if (wordClass(text, previous) != kind) break;
                start = previous;
            }
            while (end < text.len and wordClass(text, end) == kind) end = grapheme.nextBoundary(text, end);
            s.anchor = start;
            s.caret = end;
        }

        fn remember(s: *State) error{OutOfMemory}!void {
            if (s.obscure) return;
            const gpa = s.base.gpa();
            const copy = try s.buf.clone(gpa);
            s.undo.push(gpa, .{ .text = copy, .caret = s.caret, .anchor = s.anchor });
            s.redo.clear(gpa);
        }

        fn restore(s: *State, from: *History, to: *History) void {
            if (from.len == 0) return;
            to.push(s.base.gpa(), .{ .text = s.buf, .caret = s.caret, .anchor = s.anchor });
            from.len -= 1;
            const entry = from.entries[from.len];
            s.buf = entry.text;
            s.caret = entry.caret;
            s.anchor = entry.anchor;
            s.afterEdit();
        }

        fn replace(s: *State, range: input.TextRange, text: []const u8, record: bool) error{OutOfMemory}!void {
            const removed = range.end - range.start;
            if (removed == 0 and text.len == 0) return;
            try s.buf.ensureUnusedCapacity(s.base.gpa(), text.len -| removed);
            if (record) try s.remember();
            s.buf.replaceRangeAssumeCapacity(range.start, removed, text);
            s.caret = range.start + text.len;
            s.anchor = null;
        }

        fn erase(s: *State, range: input.TextRange) void {
            if (range.start == range.end) return;
            s.replace(range, "", true) catch {
                s.base.sink().report(.oom, "text field could not record deletion");
                return;
            };
            s.afterEdit();
        }

        fn finishComposition(s: *State) void {
            s.composing = null;
        }

        const MenuAction = enum { cut, copy, paste, select_all };

        fn buildMenu(s: *State, b: *BuildContext) Widget {
            const theme = phantom.Theme.of(b);
            const can_copy = !s.obscure and s.selection() != null;
            const owner = b.owner;
            const items = b.newSlice(phantom.Menu.Item, &.{
                .{ .label = "Cut", .enabled = can_copy },
                .{ .label = "Copy", .enabled = can_copy },
                .{ .label = "Paste", .enabled = owner.platform.read_clipboard != null or owner.clipboard_text.items.len != 0 },
                .{ .label = "Select All", .enabled = s.buf.items.len != 0 },
            });
            const menu = b.new(phantom.Menu{
                .label = "Text editing",
                .items = items,
                .on_select = selectMenuItem,
                .on_dismiss = dismissMenu,
                .ctx = s,
            });
            return b.new(phantom.SizedBox{
                .width = 184,
                .child = b.new(phantom.DecoratedBox{
                    .color = theme.color(.surface_high),
                    .radius = theme.shape.l,
                    .elevation = .e3,
                    .blur = theme.surface_blur,
                    .child = b.new(phantom.Padding{ .insets = .all(8), .child = menu.widget() }).widget(),
                }).widget(),
            }).widget();
        }

        fn openMenuAtCaret(s: *State) bool {
            const ro = s.syncedView() orelse return false;
            const row: f32 = @floatFromInt(ro.caret_line -| ro.first_line);
            s.openMenu(ro.viewPoint(ro.base.origin.add(.{
                .x = ro.caret_x - ro.scroll,
                .y = (row + 1) * ro.line_height,
            })));
            return true;
        }

        fn openMenu(s: *State, position: geom.PhysicalOffset) void {
            s.drag = null;
            s.last_click = null;
            s.menu_position = position;
            s.afterMove();
        }

        fn dismissMenu(ctx: *anyopaque) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.menu_position = null;
            phantom.markNeedsBuild(s);
        }

        fn selectMenuItem(ctx: *anyopaque, index: usize) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            dismissMenu(s);
            switch (@as(MenuAction, @fromBackingInt(@intCast(index)))) {
                .cut => s.copySelection(true),
                .copy => s.copySelection(false),
                .paste => s.paste_after_menu = true,
                .select_all => s.selectAll(),
            }
        }

        fn selectAll(s: *State) void {
            s.anchor = 0;
            s.caret = s.buf.items.len;
            s.afterMove();
        }

        fn pasteResult(ctx: *anyopaque, text: ?[]const u8) void {
            const owner: *phantom.BuildOwner = @ptrCast(@alignCast(ctx));
            const target = owner.clipboard_target;
            owner.clipboard_target = null;
            owner.clipboard_read_pending = false;
            const focus = owner.focus orelse return;
            if (target == null or focus.current != target) return;
            const bytes = text orelse owner.clipboard_text.items;
            if (bytes.len != 0) _ = focus.dispatchTextInput(.{ .commit = bytes });
        }

        fn shortcut(s: *State, ev: input.KeyEvent) ?bool {
            if (ev.keysym == input.Keysym.fromCodepoint('z') or ev.keysym == input.Keysym.fromCodepoint('Z')) {
                if (ev.mods.shift) s.restore(&s.redo, &s.undo) else s.restore(&s.undo, &s.redo);
                return true;
            }
            if (ev.mods.shift) return null;
            if (ev.keysym == input.Keysym.fromCodepoint('a')) {
                s.selectAll();
                return true;
            }
            if (ev.keysym == input.Keysym.fromCodepoint('y')) {
                s.restore(&s.redo, &s.undo);
                return true;
            }
            const cut = ev.keysym == input.Keysym.fromCodepoint('x');
            if (cut or ev.keysym == input.Keysym.fromCodepoint('c')) {
                s.copySelection(cut);
                return true;
            }
            if (ev.keysym != input.Keysym.fromCodepoint('v')) return null;
            return s.requestPaste(false);
        }

        fn copySelection(s: *State, cut: bool) void {
            if (s.obscure) return;
            const owner = s.base.element.owner;
            const range = s.selection() orelse return;
            const text = s.buf.items[range.start..range.end];
            owner.clipboard_text.ensureTotalCapacity(s.base.gpa(), text.len) catch {
                s.base.sink().report(.oom, "text field could not copy selected text");
                return;
            };
            owner.clipboard_text.clearRetainingCapacity();
            owner.clipboard_text.appendSliceAssumeCapacity(text);
            _ = owner.platform.writeClipboard(text);
            if (cut) s.erase(range);
        }

        fn requestPaste(s: *State, from_menu: bool) bool {
            const owner = s.base.element.owner;
            if (!from_menu and owner.platform.clipboard_paste_event) return false;
            if (owner.clipboard_read_pending) return true;
            const focus = owner.focus orelse return false;
            owner.clipboard_target = focus.current;
            owner.clipboard_read_pending = true;
            if (owner.platform.readClipboard(.{ .ctx = owner, .on_text = pasteResult })) return true;
            pasteResult(owner, null);
            return owner.clipboard_text.items.len != 0;
        }

        /// A caret that just moved must be visible, or the user cannot see where
        /// the next character will land.
        fn showCaret(s: *State) void {
            s.caret_on = true;
            s.ticker.reset();
        }

        fn afterEdit(s: *State) void {
            s.goal_x = null;
            s.showCaret();
            if (s.on_change) |f| f(s.user_ctx, s.buf.items);
            phantom.markNeedsBuild(s);
        }

        fn afterMove(s: *State) void {
            s.goal_x = null;
            s.showCaret();
            phantom.markNeedsBuild(s);
        }

        /// The render object, laid out again first when the text or the caret
        /// changed since the last frame. Null when it cannot take the new text.
        fn syncedView(s: *State) ?*RenderCaretText {
            const ro = s.ro orelse return null;
            if (s.obscure) {
                if (ro.text.len != s.buf.items.len) return null;
                if (ro.caret != s.caret) ro.refresh(ro.text, s.caret);
                return ro;
            }
            if (ro.caret != s.caret or !std.mem.eql(u8, ro.text, s.buf.items)) {
                ro.refresh(s.buf.items, s.caret);
                if (!std.mem.eql(u8, ro.text, s.buf.items)) return null;
            }
            return ro;
        }

        /// The current visual line, when the field has more than one.
        fn visualLine(s: *State) ?struct { start: usize, end: usize } {
            if (s.max_lines <= 1) return null;
            const ro = s.syncedView() orelse return null;
            const p = ro.para orelse return null;
            return .{ .start = p.lines[ro.caret_line].start, .end = ro.lineEnd(ro.caret_line) };
        }

        /// Puts `typed` in at the caret. A one line field turns each line break
        /// into a space. A field of many lines turns "\r\n" and "\r" into "\n".
        fn insertText(s: *State, typed: []const u8, record: bool) error{OutOfMemory}!void {
            const gpa = s.base.gpa();
            const range = s.selection() orelse input.TextRange{ .start = s.caret, .end = s.caret };
            const single = s.max_lines <= 1;
            const has_cr = std.mem.indexOfScalar(u8, typed, '\r') != null;
            const has_lf = std.mem.indexOfScalar(u8, typed, '\n') != null;
            if (!has_cr and !(single and has_lf)) {
                return s.replace(range, typed, record);
            }

            var flat: std.ArrayList(u8) = .empty;
            defer flat.deinit(gpa);
            try flat.ensureTotalCapacity(gpa, typed.len);
            var i: usize = 0;
            while (i < typed.len) : (i += 1) {
                const c = typed[i];
                if (c != '\r' and c != '\n') {
                    flat.appendAssumeCapacity(c);
                    continue;
                }
                if (c == '\r' and i + 1 < typed.len and typed[i + 1] == '\n') i += 1;
                flat.appendAssumeCapacity(if (single) ' ' else '\n');
            }
            try s.replace(range, flat.items, record);
        }

        fn insertTyped(s: *State, typed: []const u8, record: bool) bool {
            s.insertText(typed, record) catch {
                s.base.sink().report(.oom, "text field could not insert typed text");
                return false;
            };
            return true;
        }

        // -- callbacks -----------------------------------------------------

        fn setAccessibleText(ctx: *anyopaque, text: []const u8) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.enabled or !std.unicode.utf8ValidateSlice(text)) return false;
            const previous_caret = s.caret;
            const previous_anchor = s.anchor;
            s.anchor = 0;
            s.caret = s.buf.items.len;
            if (!s.insertTyped(text, true)) {
                s.caret = previous_caret;
                s.anchor = previous_anchor;
                return false;
            }
            s.anchor = null;
            s.finishComposition();
            s.afterEdit();
            return true;
        }

        fn onKey(ctx: *anyopaque, ev: input.KeyEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.enabled) return false;
            if (s.on_key) |f| {
                if (f(s.user_ctx, ev)) return true;
            }
            if (ev.action == .release) return false;
            s.finishComposition();
            if (!ev.mods.ctrl and !ev.mods.alt and !ev.mods.super and
                (ev.keysym == .menu or (ev.keysym == .f10 and ev.mods.shift)))
            {
                return s.openMenuAtCaret();
            }
            if ((ev.mods.ctrl or ev.mods.super) and !ev.mods.alt) {
                if (s.shortcut(ev)) |used| return used;
            }
            // Keysym is not exhaustive, because a printable key carries a unicode
            // keysym, so the default prong is the printable path.
            switch (ev.keysym) {
                .backspace => {
                    s.erase(s.selection() orelse .{ .start = grapheme.previousBoundary(s.buf.items, s.caret), .end = s.caret });
                    return true;
                },
                .delete => {
                    s.erase(s.selection() orelse .{ .start = s.caret, .end = grapheme.nextBoundary(s.buf.items, s.caret) });
                    return true;
                },
                .left, .right => {
                    const forward = ev.keysym == .right;
                    const range = s.selection();
                    const at = if (range != null and !ev.mods.shift)
                        (if (forward) range.?.end else range.?.start)
                    else if (ev.mods.ctrl or ev.mods.alt)
                        s.wordBoundary(forward)
                    else if (forward)
                        grapheme.nextBoundary(s.buf.items, s.caret)
                    else
                        grapheme.previousBoundary(s.buf.items, s.caret);
                    s.moveTo(at, ev.mods.shift);
                    s.afterMove();
                    return true;
                },
                .home => {
                    s.moveTo(if (s.visualLine()) |l| l.start else 0, ev.mods.shift);
                    s.afterMove();
                    return true;
                },
                .end => {
                    s.moveTo(if (s.visualLine()) |l| l.end else s.buf.items.len, ev.mods.shift);
                    s.afterMove();
                    return true;
                },
                .enter => {
                    // Alt and Enter is the second line break key, because a
                    // terminal without the kitty protocol sends Shift and Enter
                    // as a plain Enter.
                    if (!(ev.mods.shift or ev.mods.alt) or s.max_lines <= 1) return false;
                    if (!s.insertTyped("\n", true)) return true;
                    s.afterEdit();
                    return true;
                },
                .up, .down => {
                    if (s.max_lines <= 1) return false;
                    const ro = s.syncedView() orelse return false;
                    const p = ro.para orelse return false;
                    const x = s.goal_x orelse ro.caret_x;
                    const at = if (ev.keysym == .up)
                        (if (ro.caret_line == 0) 0 else ro.byteAt(ro.caret_line - 1, x))
                    else
                        (if (ro.caret_line + 1 >= p.lines.len) s.buf.items.len else ro.byteAt(ro.caret_line + 1, x));
                    s.moveTo(boundaryAt(s.buf.items, at), ev.mods.shift);
                    s.goal_x = x;
                    s.showCaret();
                    phantom.markNeedsBuild(s);
                    return true;
                },
                else => {
                    // The decoder already resolved what the key produces, so the
                    // keysym is never consulted here. `text` borrows decoder
                    // storage, so `insert` copies it before returning.
                    const typed = ev.text orelse return false;
                    if (typed.len == 0) return false;
                    if (!s.insertTyped(typed, true)) return true;
                    s.afterEdit();
                    return true;
                },
            }
        }

        fn onTextInput(ctx: *anyopaque, ev: input.TextInputEvent) bool {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (!s.enabled) return false;
            switch (ev) {
                .commit => |text| {
                    const record = s.composing == null;
                    s.removeComposition();
                    if (!s.insertTyped(text, record)) return true;
                    s.afterEdit();
                },
                .preedit => |preedit| {
                    const record = s.composing == null;
                    s.removeComposition();
                    const start = if (s.selection()) |selected| selected.start else s.caret;
                    if (!s.insertTyped(preedit.text, record)) return true;
                    const end = s.caret;
                    s.composing = .{ .start = start, .end = end };
                    if (preedit.selection) |ime_range| {
                        s.caret = boundaryAt(s.buf.items, start + @min(ime_range.end, end - start));
                    }
                    s.afterEdit();
                },
                .finish_preedit => s.finishComposition(),
                .delete_surrounding => |delete| {
                    s.removeComposition();
                    const start = boundaryAt(s.buf.items, s.caret -| delete.before_bytes);
                    const after = @min(delete.after_bytes, s.buf.items.len - s.caret);
                    const end = boundaryAt(s.buf.items, s.caret + after);
                    s.erase(.{ .start = start, .end = end });
                },
                .action => |action| if (action != .none) {
                    _ = onKey(s, .{ .keysym = .enter });
                },
            }
            return true;
        }

        fn removeComposition(s: *State) void {
            const composing = s.composing orelse return;
            const start = @min(composing.start, s.buf.items.len);
            const end = @min(@max(start, composing.end), s.buf.items.len);
            s.buf.replaceRangeAssumeCapacity(start, end - start, &.{});
            s.caret = start;
            s.composing = null;
        }

        fn onLines(ctx: *anyopaque, lines: u16) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            if (s.on_lines_change) |f| f(s.user_ctx, lines);
        }

        fn onFocusChange(ctx: *anyopaque, focused: bool) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.focused = focused;
            if (focused) {
                s.caret_on = true;
                s.ticker.reset();
                s.ticker.start(s.base.gpa()) catch {
                    // A caret that cannot blink still shows, so the field stays
                    // usable. The fault names why it stopped blinking.
                    s.base.sink().report(.oom, "text field caret blink not scheduled");
                };
                if (s.paste_after_menu) {
                    s.paste_after_menu = false;
                    _ = s.requestPaste(true);
                }
            } else {
                s.drag = null;
                s.last_click = null;
                s.ticker.stop();
            }
            phantom.markNeedsBuild(s);
        }

        fn onFrame(ctx: *anyopaque, elapsed: Ticker.Nanos) void {
            const s: *State = @ptrCast(@alignCast(ctx));
            s.autoscrollDrag();
            if (s.drag != null) return;
            if (s.blink_period <= 0) return;
            const on = @rem(@divTrunc(elapsed, s.blink_period), 2) == 0;
            // Only a phase change costs a rebuild. Otherwise the field would
            // rebuild on every frame and drown the dirty queue.
            if (on == s.caret_on) return;
            s.caret_on = on;
            phantom.markNeedsBuild(s);
        }

        fn autoscrollDrag(s: *State) void {
            const drag = if (s.drag) |*active| active else return;
            if (!drag.moved or !s.enabled) return;
            const ro = s.ro orelse return;
            const direction = ro.dragDirection(drag.point);
            if (direction == 0) return;
            const now = s.base.scheduler().now;
            if (now < (drag.next_scroll orelse now)) return;
            drag.next_scroll = now + drag_scroll_interval;
            const at = ro.scrollDrag(drag.point, direction);
            if (at == s.caret) return;
            s.caret = at;
            s.afterMove();
        }
    };
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const Recorder = struct {
    calls: u32 = 0,
    last: [64]u8 = undefined,
    last_len: usize = 0,

    fn onChange(ctx: *anyopaque, value: []const u8) void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const n = @min(value.len, self.last.len);
        @memcpy(self.last[0..n], value[0..n]);
        self.last_len = n;
    }

    fn text(self: *const Recorder) []const u8 {
        return self.last[0..self.last_len];
    }
};

/// A mounted field with a focus manager wired to it. Every test drives keys the
/// way the terminal and the compositor do, through the manager.
const Fixture = struct {
    harness: testing.Harness,
    manager: phantom.FocusManager = .{},
    gpa: std.mem.Allocator,

    fn init(gpa: std.mem.Allocator, field: *const TextField) !Fixture {
        return .{ .harness = try testing.mount(gpa, field.widget()), .gpa = gpa };
    }

    fn deinit(self: *Fixture) void {
        self.harness.deinit();
        self.manager.deinit(self.gpa);
    }

    fn state(self: *Fixture) !*TextField.State {
        return self.harness.stateOf(testing.find.byType(TextField), TextField.State);
    }

    /// Re-collect the focus order, which a real frame loop does after every build.
    /// The owner is wired here rather than in `init`, because a Fixture returned by
    /// value would carry a pointer to the local it was built in.
    fn refresh(self: *Fixture) !void {
        self.harness.owner.focus = &self.manager;
        try self.manager.collect(self.gpa, self.harness.root);
    }

    fn focus(self: *Fixture) !void {
        try self.refresh();
        self.manager.focusNext();
    }

    fn typeText(self: *Fixture, s: []const u8) void {
        _ = self.manager.dispatch(.{ .keysym = .no_symbol, .text = s });
    }

    fn press(self: *Fixture, key: input.Keysym) void {
        _ = self.manager.dispatch(.{ .keysym = key });
    }
};

test "a named TextField takes the focus by id, which is what a click on it does" {
    const gpa = std.testing.allocator;
    var field = TextField{ .id = "prompt", .text = "" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.refresh();

    // A pointer hit gives the application a place on screen, not a Tab count, so
    // this is the only way a click can reach one field out of several.
    try std.testing.expect(f.manager.focusById("prompt"));
    f.typeText("hi");
    const s = try f.state();
    try std.testing.expectEqualStrings("hi", s.value());
}

test "an outlined TextField paints the theme focus border and a disabled field skips focus" {
    const gpa = std.testing.allocator;
    var field = TextField{ .id = "prompt", .outlined = true };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.refresh();
    try std.testing.expect(f.manager.focusById("prompt"));
    try f.harness.pump();
    const theme = theme_mod.defaultTheme(f.harness.owner);
    const border = f.harness.canvas.list.primitives.items[1].rrect;
    try std.testing.expectEqual(theme.color(.focus), border.color);
    try std.testing.expectEqual(theme.controls.focus_width, border.stroke_width);

    var disabled_field = TextField{ .id = "disabled", .outlined = true, .enabled = false };
    var disabled = try Fixture.init(gpa, &disabled_field);
    defer disabled.deinit();
    try disabled.refresh();
    try std.testing.expect(!disabled.manager.focusById("disabled"));
    try disabled.harness.pump();
    const disabled_border = disabled.harness.canvas.list.primitives.items[1].rrect;
    try std.testing.expectEqual(theme_mod.stateContent(theme.color(.on_surface), .{ .disabled = true }), disabled_border.color);
}

test "IME preedit is replaced by the next preedit and commit" {
    const gpa = std.testing.allocator;
    var field = TextField{};
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    try std.testing.expect(f.manager.acceptsTextInput());
    try std.testing.expect(f.manager.dispatchTextInput(.{ .preedit = .{ .text = "n" } }));
    try std.testing.expectEqualStrings("n", (try f.state()).value());
    try std.testing.expect(f.manager.dispatchTextInput(.{ .preedit = .{ .text = "ni" } }));
    try std.testing.expectEqualStrings("ni", (try f.state()).value());
    try std.testing.expect(f.manager.dispatchTextInput(.{ .commit = "\u{4f60}" }));
    try std.testing.expectEqualStrings("\u{4f60}", (try f.state()).value());
}

test "IME delete-surrounding uses UTF-8 byte ranges" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "a\u{20ac}" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    try std.testing.expect(f.manager.dispatchTextInput(.{ .delete_surrounding = .{
        .before_bytes = 3,
        .after_bytes = 0,
    } }));
    try std.testing.expectEqualStrings("a", (try f.state()).value());
}

test "an unnamed TextField answers to no id, so a stray name cannot focus it" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.refresh();

    try std.testing.expect(!f.manager.focusById("prompt"));
    f.typeText("hi");
    const s = try f.state();
    // Nothing holds the focus, so the key went nowhere.
    try std.testing.expectEqualStrings("", s.value());
}

test "typing inserts at the caret and not at the end of the text" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "ac" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    try std.testing.expectEqualStrings("ac", s.value());
    f.press(.left); // caret now sits between 'a' and 'c'
    f.typeText("b");
    try std.testing.expectEqualStrings("abc", s.value());
    try std.testing.expectEqual(@as(usize, 2), s.caret);
}

test "TextField selects words with keys, edits the selection, and undoes or redoes each edit" {
    var field = TextField{ .text = "one café" };
    var fixture = try Fixture.init(std.testing.allocator, &field);
    defer fixture.deinit();
    try fixture.focus();
    const state = try fixture.state();
    const ctrl: input.Mods = .{ .ctrl = true };
    const select_word: input.Mods = .{ .ctrl = true, .shift = true };
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = .left, .mods = select_word }));
    try std.testing.expectEqual(input.TextRange{ .start = 4, .end = 9 }, state.selection().?);
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = input.Keysym.fromCodepoint('x'), .mods = ctrl }));
    try std.testing.expectEqualStrings("one ", state.value());
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = input.Keysym.fromCodepoint('v'), .mods = ctrl }));
    try std.testing.expectEqualStrings("one café", state.value());
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = input.Keysym.fromCodepoint('z'), .mods = ctrl }));
    try std.testing.expectEqualStrings("one ", state.value());
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = input.Keysym.fromCodepoint('z'), .mods = ctrl }));
    try std.testing.expectEqualStrings("one café", state.value());
    try std.testing.expectEqual(input.TextRange{ .start = 4, .end = 9 }, state.selection().?);
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = input.Keysym.fromCodepoint('z'), .mods = select_word }));
    try std.testing.expectEqualStrings("one ", state.value());
}

test "TextField replaces a grapheme selection with a pasted string as one edit" {
    var field = TextField{ .text = "Ae\u{0301}B" };
    var fixture = try Fixture.init(std.testing.allocator, &field);
    defer fixture.deinit();
    try fixture.focus();
    fixture.press(.left);
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = .left, .mods = .{ .shift = true } }));
    try std.testing.expect(fixture.manager.dispatchTextInput(.{ .commit = "a\r\nb" }));
    const state = try fixture.state();
    try std.testing.expectEqualStrings("Aa bB", state.value());
    try std.testing.expect(fixture.manager.dispatch(.{ .keysym = input.Keysym.fromCodepoint('z'), .mods = .{ .ctrl = true } }));
    try std.testing.expectEqualStrings("Ae\u{0301}B", state.value());
    try std.testing.expectEqual(input.TextRange{ .start = 1, .end = 4 }, state.selection().?);
}

test "a protected TextField never writes a selection to the desktop clipboard" {
    const Spy = struct {
        writes: usize = 0,

        fn write(ctx: *anyopaque, _: []const u8) bool {
            const spy: *@This() = @ptrCast(@alignCast(ctx));
            spy.writes += 1;
            return true;
        }
    };
    var spy: Spy = .{};
    var field = TextField{ .text = "protected selection", .obscure = true };
    var fixture = try Fixture.init(std.testing.allocator, &field);
    defer fixture.deinit();
    fixture.harness.owner.platform = .{ .ctx = &spy, .write_clipboard = Spy.write };
    try fixture.focus();
    for ("acx") |letter| {
        try std.testing.expect(fixture.manager.dispatch(.{
            .keysym = input.Keysym.fromCodepoint(letter),
            .mods = .{ .ctrl = true },
        }));
    }
    try std.testing.expectEqual(@as(usize, 0), spy.writes);
    try std.testing.expectEqualStrings("protected selection", (try fixture.state()).value());
}

test "text field context menu keeps selection, reuses clipboard actions, and restores focus" {
    var field = TextField{ .text = "hello", .id = "field" };
    var h = try testing.mount(std.testing.allocator, field.widget());
    defer h.deinit();
    h.viewport = .{ .width = 300, .height = 300 };
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("field"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = input.Keysym.fromCodepoint('a'), .mods = .{ .ctrl = true } }));
    try h.pump();

    const ro = try fieldRo(&h);
    const point = ro.base.origin.add(.{ .x = 8, .y = 8 });
    try std.testing.expect(input.Dispatcher.contextMenu(h.root, point));
    try h.pump();
    try h.collectFocus();
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqual(input.TextRange{ .start = 0, .end = 5 }, ro.state.selection().?);
    try std.testing.expectEqualStrings("phantom-menu-item-0", h.focus.focusedId().?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("hello", h.owner.clipboard_text.items);
    try std.testing.expectEqualStrings("field", h.focus.focusedId().?);

    h.owner.clipboard_text.clearRetainingCapacity();
    try h.owner.clipboard_text.appendSlice(h.gpa, "replacement");
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .f10, .mods = .{ .shift = true } }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .enter }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("replacement", ro.state.value());
    try std.testing.expectEqualStrings("field", h.focus.focusedId().?);
}

test "protected text field context menu disables cut and copy and closes with Escape" {
    const field = TextField{ .text = "secret", .id = "hidden", .obscure = true };
    var h = try testing.mount(std.testing.allocator, field.widget());
    defer h.deinit();
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.focus.focusById("hidden"));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = input.Keysym.fromCodepoint('a'), .mods = .{ .ctrl = true } }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .menu }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expectEqualStrings("phantom-menu-item-3", h.focus.focusedId().?);
    const nodes = try phantom.semantics.collect(h.gpa, h.root, h.focus);
    defer h.gpa.free(nodes);
    var disabled_count: usize = 0;
    for (nodes) |node| {
        if (node.properties.role != .menu_item) continue;
        if (std.mem.eql(u8, node.properties.name, "Copy") or std.mem.eql(u8, node.properties.name, "Cut")) {
            try std.testing.expect(node.properties.disabled);
            disabled_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), disabled_count);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .escape }));
    try h.pump();
    try h.collectFocus();
    try std.testing.expect(h.owner.popup == null);
    try std.testing.expectEqualStrings("hidden", h.focus.focusedId().?);
}

test "TextField pointer drags and double clicks select text through the dispatcher" {
    var field = TextField{ .text = "one two three" };
    var fixture = try Fixture.init(std.testing.allocator, &field);
    defer fixture.deinit();
    try fixture.harness.pump();
    try fixture.refresh();
    const state = try fixture.state();
    const ro = state.ro.?;
    const line = ro.para.?.lines[0];
    const start = ro.base.origin.add(.{ .x = ro.xAt(line, 5), .y = 2 });
    const finish = ro.base.origin.add(.{ .x = ro.xAt(line, 11), .y = 2 });
    fixture.harness.tapAt(start);
    try fixture.harness.pump();
    fixture.harness.tapAt(start);
    try std.testing.expectEqual(input.TextRange{ .start = 4, .end = 7 }, state.selection().?);

    try fixture.harness.pump();
    fixture.harness.dispatcher.down(fixture.harness.root, start);
    try fixture.harness.moveAt(finish);
    fixture.harness.dispatcher.up(fixture.harness.root, finish);
    try std.testing.expectEqual(input.TextRange{ .start = 5, .end = 11 }, state.selection().?);
    fixture.typeText("!");
    try std.testing.expectEqualStrings("one t!ee", state.value());
}

test "backspace at position zero changes nothing and does not underflow" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "hi" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    f.press(.home);
    try std.testing.expectEqual(@as(usize, 0), s.caret);
    f.press(.backspace);
    f.press(.backspace);
    try std.testing.expectEqualStrings("hi", s.value());
    try std.testing.expectEqual(@as(usize, 0), s.caret);
}

test "backspace removes the character before the caret and leaves the rest" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "abc" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    f.press(.left); // caret between 'b' and 'c'
    f.press(.backspace);
    try std.testing.expectEqualStrings("ac", s.value());
    try std.testing.expectEqual(@as(usize, 1), s.caret);
}

test "delete removes the character after the caret and is a no-op at the end" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "abc" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    f.press(.delete); // caret is at the end, so nothing to remove
    try std.testing.expectEqualStrings("abc", s.value());
    f.press(.home);
    f.press(.delete);
    try std.testing.expectEqualStrings("bc", s.value());
    try std.testing.expectEqual(@as(usize, 0), s.caret);
}

test "the left arrow steps over a whole multi byte character" {
    // The euro sign is three bytes. A caret that steps one byte lands inside the
    // sequence, and the next insert splits the character into rubbish.
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "a\u{20AC}b" }; // 1 + 3 + 1 bytes
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    try std.testing.expectEqual(@as(usize, 5), s.value().len);
    try std.testing.expectEqual(@as(usize, 5), s.caret);

    f.press(.left); // over 'b'
    try std.testing.expectEqual(@as(usize, 4), s.caret);
    f.press(.left); // over the whole euro sign, three bytes at once
    try std.testing.expectEqual(@as(usize, 1), s.caret);
    f.press(.left); // over 'a'
    try std.testing.expectEqual(@as(usize, 0), s.caret);

    // Stepping right lands on the same boundaries in the other direction.
    f.press(.right);
    try std.testing.expectEqual(@as(usize, 1), s.caret);
    f.press(.right);
    try std.testing.expectEqual(@as(usize, 4), s.caret);
}

test "the caret and backspace move over a whole grapheme cluster" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "e\u{301}\u{1F44D}\u{1F3FD}" }; // 3 + 8 bytes
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    f.press(.left); // over the thumb and its skin tone together
    try std.testing.expectEqual(@as(usize, 3), s.caret);
    f.press(.backspace); // the accent goes with its letter
    try std.testing.expectEqualStrings("\u{1F44D}\u{1F3FD}", s.value());
    try std.testing.expectEqual(@as(usize, 0), s.caret);
}

test "on_key sees a key first, and a key it uses never reaches the field" {
    const gpa = std.testing.allocator;
    const Completer = struct {
        tabs: u32 = 0,
        fn onKey(ctx: *anyopaque, ev: input.KeyEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev.keysym != .tab) return false;
            self.tabs += 1;
            return true;
        }
    };
    var completer = Completer{};
    var field = TextField{ .text = "ab", .on_key = Completer.onKey, .ctx = &completer, .id = "a" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    f.press(.tab);
    try std.testing.expectEqual(@as(u32, 1), completer.tabs);
    // Tab did not move the focus away, because the hook used it.
    try std.testing.expect(s.focused);
    f.typeText("c");
    try std.testing.expectEqualStrings("abc", s.value());
}

test "a controller sets the text and the caret, and reads them back" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    try std.testing.expectEqualStrings("", controller.text());

    var field = TextField{ .text = "draft", .controller = &controller };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    try std.testing.expectEqualStrings("draft", controller.text());
    try controller.setText("git status");
    try std.testing.expectEqual(@as(usize, 10), controller.caret());
    controller.setCaret(3);
    f.typeText("!");
    try std.testing.expectEqualStrings("git! status", controller.text());

    try controller.setText("a\u{20AC}");
    controller.setCaret(2); // inside the euro sign
    try std.testing.expectEqual(@as(usize, 1), controller.caret());
    controller.setCaret(99);
    try std.testing.expectEqual(@as(usize, 4), controller.caret());
}

test "a controller forgets its field when the field unmounts" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .text = "x", .controller = &controller };
    {
        var f = try Fixture.init(gpa, &field);
        defer f.deinit();
        try std.testing.expect(controller.state != null);
    }
    try std.testing.expect(controller.state == null);
    try controller.setText("ignored");
    try std.testing.expectEqualStrings("", controller.text());
}

test "backspace over a multi byte character removes the whole character" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "a\u{20AC}" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    f.press(.backspace);
    try std.testing.expectEqualStrings("a", s.value());
    // A one byte removal would leave a broken sequence behind.
    try std.testing.expect(std.unicode.utf8ValidateSlice(s.value()));
}

test "delete over a multi byte character removes the whole character" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "\u{20AC}a" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    f.press(.home);
    f.press(.delete);
    try std.testing.expectEqualStrings("a", s.value());
    try std.testing.expect(std.unicode.utf8ValidateSlice(s.value()));
}

test "the field copies the borrowed key text instead of holding the decoder's slice" {
    // KeyEvent.text borrows decoder storage and is valid for the callback only.
    // A field that keeps the slice reads freed or reused memory on the next key.
    const gpa = std.testing.allocator;
    var field = TextField{};
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    // A mutable buffer standing in for the decoder's scratch storage.
    var decoder_scratch = [_]u8{ 'h', 'i' };
    _ = f.manager.dispatch(.{ .keysym = .no_symbol, .text = decoder_scratch[0..] });

    // The decoder reuses its buffer for the next sequence.
    @memcpy(decoder_scratch[0..], "ZZ");

    const s = try f.state();
    try std.testing.expectEqualStrings("hi", s.value());
}

test "an unfocused field ignores every key" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "start" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.refresh(); // collected, but nothing is focused

    const s = try f.state();
    f.typeText("x");
    f.press(.backspace);
    f.press(.home);
    try std.testing.expectEqualStrings("start", s.value());
    try std.testing.expectEqual(@as(usize, 5), s.caret);

    // Focusing it makes the very same keys land.
    f.focus() catch unreachable;
    f.typeText("x");
    try std.testing.expectEqualStrings("startx", s.value());
}

test "on_change fires once per edit and never once per frame" {
    const gpa = std.testing.allocator;
    var recorder = Recorder{};
    var field = TextField{ .on_change = Recorder.onChange, .ctx = &recorder };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    f.typeText("a");
    f.typeText("b");
    f.typeText("c");
    try std.testing.expectEqual(@as(u32, 3), recorder.calls);
    try std.testing.expectEqualStrings("abc", recorder.text());

    // Caret movement is not an edit.
    f.press(.left);
    f.press(.home);
    f.press(.end);
    try std.testing.expectEqual(@as(u32, 3), recorder.calls);

    // Nor is a frame. Sixty of them blink the caret several times over.
    var frame: u32 = 0;
    while (frame < 60) : (frame += 1) {
        f.harness.owner.scheduler.tick(@as(Ticker.Nanos, frame) * 100_000_000);
    }
    try std.testing.expectEqual(@as(u32, 3), recorder.calls);

    // A backspace that removes nothing is not an edit either.
    f.press(.home);
    f.press(.backspace);
    try std.testing.expectEqual(@as(u32, 3), recorder.calls);

    // A backspace that does remove something is.
    f.press(.end);
    f.press(.backspace);
    try std.testing.expectEqual(@as(u32, 4), recorder.calls);
    try std.testing.expectEqualStrings("ab", recorder.text());
}

test "the caret blinks off and on again as real time passes" {
    const gpa = std.testing.allocator;
    var field = TextField{ .blink_period = 100 };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    const s = try f.state();
    try std.testing.expect(s.caret_on);
    f.harness.owner.scheduler.tick(0); // baselines the ticker
    f.harness.owner.scheduler.tick(150); // one and a half periods in: off
    try std.testing.expect(!s.caret_on);
    f.harness.owner.scheduler.tick(250); // two and a half: on again
    try std.testing.expect(s.caret_on);
}

test "an unfocused field draws no caret and a focused one draws it" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "hi" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    f.harness.viewport = .{ .width = 200, .height = 40 };
    try f.harness.pump();

    // Unfocused: the text run only, no caret rectangle.
    try std.testing.expectEqual(@as(usize, 1), f.harness.canvas.list.primitives.items.len);
    _ = f.harness.canvas.list.primitives.items[0].text;

    try f.focus();
    try f.harness.pump();
    const prims = f.harness.canvas.list.primitives.items;
    try std.testing.expectEqual(@as(usize, 2), prims.len);
    // The caret goes down first so a glyph under a block caret still reads.
    const caret = prims[0].rrect;
    try std.testing.expect(caret.rect.width > 0);
    try std.testing.expect(caret.rect.height > 0);
}

test "the caret is drawn at the theme accent colour" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    f.harness.viewport = .{ .width = 200, .height = 40 };
    try f.focus();
    try f.harness.pump();

    const accent = phantom.theme.defaultTheme(f.harness.owner).accent;
    const caret = f.harness.canvas.list.primitives.items[0].rrect;
    try std.testing.expectEqual(accent, caret.color);
}

test "the caret width scales with the layout scale" {
    // Without the scale multiply the caret is half width on a HiDPI display.
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "", .caret_width = 3 };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    f.harness.viewport = .{ .width = 200, .height = 40 };
    try f.focus();

    try f.harness.pump();
    try std.testing.expectEqual(@as(f32, 3), f.harness.canvas.list.primitives.items[0].rrect.rect.width);

    f.harness.dpr = 2.0;
    try f.harness.pump();
    try std.testing.expectEqual(@as(f32, 6), f.harness.canvas.list.primitives.items[0].rrect.rect.width);
}

test "a long line scrolls so the caret stays inside the field" {
    const gpa = std.testing.allocator;
    var field = TextField{};
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    // A narrow field, so a handful of characters already overflow it.
    f.harness.viewport = .{ .width = 60, .height = 40 };
    try f.focus();

    // Type far more than fits.
    var i: u32 = 0;
    while (i < 40) : (i += 1) f.typeText("W");
    try f.harness.pump();

    const prims = f.harness.canvas.list.primitives.items;
    const caret = prims[0].rrect;
    try std.testing.expect(prims[1] == .push_clip);
    const run = prims[2].text;
    // The run scrolled left, which is what puts the end of the line on screen.
    try std.testing.expect(run.origin.x < 0);
    // The caret is inside the field, not past its right edge.
    try std.testing.expect(caret.rect.x >= 0);
    try std.testing.expect(caret.rect.x + caret.rect.width <= 60.001);

    try std.testing.expect(f.manager.dispatch(.{ .keysym = .left, .mods = .{ .shift = true } }));
    try f.harness.pump();
    const highlight = f.harness.canvas.list.primitives.items[0].rrect.rect;
    try std.testing.expect(highlight.width > 0);
    try std.testing.expect(highlight.x >= 0 and highlight.x + highlight.width <= 60.001);

    // Home brings the view back to the start of the line.
    f.press(.home);
    try f.harness.pump();
    const home_prims = f.harness.canvas.list.primitives.items;
    try std.testing.expectEqual(@as(f32, 0), home_prims[2].text.origin.x);
    try std.testing.expectEqual(@as(f32, 0), home_prims[0].rrect.rect.x);
}

test "in a terminal the caret covers a whole cell and the text lands on cells" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "hi" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    // One row, because a tight parent wins over the size a child asks for: in a
    // three row grid the field fills all three and the caret with it.
    var r = try f.harness.tuiRender(20, 1, 8, 16);
    defer r.deinit();

    try r.expectCell(0, 0, 'h');
    try r.expectCell(1, 0, 'i');

    // The caret sits after the text and fills its cell, so a terminal shows a
    // block cursor rather than a sliver that rounds away to nothing.
    const prims = f.harness.canvas.list.primitives.items;
    const caret = prims[0].rrect;
    try std.testing.expectEqual(@as(f32, 8), caret.rect.width);
    try std.testing.expectEqual(@as(f32, 16), caret.rect.height);
    try std.testing.expectEqual(@as(f32, 16), caret.rect.x); // two cells in
    try r.expectBg(2, 0, phantom.theme.defaultTheme(f.harness.owner).accent);
}

test "unmounting a focused field cancels its blink registration" {
    // A ticker that outlives its State calls a freed pointer on the next frame.
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "x" };
    var f = try Fixture.init(gpa, &field);
    try f.focus();
    try std.testing.expectEqual(@as(usize, 1), f.harness.owner.scheduler.entries.items.len);

    const owner = f.harness.owner;
    f.harness.root.deinit(gpa);
    // The entry is cancelled rather than merely forgotten, so the next sweep
    // drops it instead of calling into the freed State.
    for (owner.scheduler.entries.items) |e| try std.testing.expect(e.cancelled);
    owner.scheduler.tick(1_000);
    try std.testing.expectEqual(@as(usize, 0), owner.scheduler.entries.items.len);

    // Tear down the rest by hand: the harness root was already freed above.
    // This mirrors `Harness.deinit` and has to be kept in step with it.
    f.harness.focus.deinit(gpa);
    owner.deinit();
    f.harness.canvas.deinit();
    f.harness.arena.deinit();
    gpa.destroy(f.harness.arena);
    gpa.destroy(f.harness.owner);
    gpa.destroy(f.harness.sink);
    gpa.destroy(f.harness.focus);
    f.manager.deinit(gpa);
}

test "characterCount counts characters and not bytes" {
    try std.testing.expectEqual(@as(usize, 0), characterCount(""));
    try std.testing.expectEqual(@as(usize, 3), characterCount("abc"));
    try std.testing.expectEqual(@as(usize, 3), characterCount("a\u{20AC}b"));
    try std.testing.expectEqual(@as(usize, 1), characterCount("\u{1F600}"));
}

/// Mounts `field` inside a Column, so its height is loose and it can grow.
const Loose = struct { h: testing.Harness, col: *phantom.widgets.Flex };

fn mountLoose(gpa: std.mem.Allocator, field: *const TextField) !Loose {
    return mountLooseWidget(gpa, field.widget());
}

fn mountLooseWidget(gpa: std.mem.Allocator, child: Widget) !Loose {
    const col = try gpa.create(phantom.widgets.Flex);
    errdefer gpa.destroy(col);
    const children = try gpa.dupe(Widget, &.{child});
    errdefer gpa.free(children);
    col.* = phantom.Column(.{ .children = children });
    var h = try testing.mount(gpa, col.widget());
    h.viewport = .{ .width = 80, .height = 400 };
    h.owner.text_metrics = .{ .mono = mono.Mono.fromCell(8, 16) };
    return .{ .h = h, .col = col };
}

fn freeLoose(gpa: std.mem.Allocator, h: *testing.Harness, col: *phantom.widgets.Flex) void {
    h.deinit();
    gpa.free(col.children);
    gpa.destroy(col);
}

fn fieldRo(h: *testing.Harness) !*RenderCaretText {
    const s = try h.stateOf(testing.find.byType(TextField), TextField.State);
    return s.ro orelse error.NoRenderObject;
}

test "a multi-line field wraps at its width" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "alpha beta gamma", .max_lines = 4 };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();

    var runs: usize = 0;
    for (m.h.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| {
            runs += 1;
            const last = t.glyphs[t.glyphs.len - 1];
            try std.testing.expect(t.origin.x >= 0);
            try std.testing.expect(t.origin.x + last.x + 8 <= 80);
        },
        else => {},
    };
    try std.testing.expect(runs > 1);
}

test "a multi-line field grows from min_lines to max_lines and then scrolls" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .text = "a", .min_lines = 1, .max_lines = 2, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();

    const ro = try fieldRo(&m.h);
    try std.testing.expectEqual(@as(f32, 16), ro.base.size.height);

    try controller.setText("alpha beta");
    try m.h.pump();
    try std.testing.expectEqual(@as(f32, 32), ro.base.size.height);

    try controller.setText("alpha beta gamma delta epsilon");
    try m.h.collectFocus();
    m.h.focus.focusNext();
    try m.h.pump();
    try std.testing.expectEqual(@as(f32, 32), ro.base.size.height);
    try std.testing.expectEqual(@as(usize, 3), ro.first_line);
    const caret = m.h.canvas.list.primitives.items[0].rrect;
    try std.testing.expect(caret.rect.y >= 0);
    try std.testing.expect(caret.rect.y + caret.rect.height <= 32);
}

test "multiline drag scrolls in both directions while held and stops on release or cancel" {
    var controller: TextFieldController = .{};
    var field = TextField{
        .text = "abc\ndef\nghi\njkl\nmno\npqr\nstu\nvwx",
        .min_lines = 2,
        .max_lines = 2,
        .controller = &controller,
    };
    var fixture = try mountLoose(std.testing.allocator, &field);
    const h = &fixture.h;
    defer freeLoose(std.testing.allocator, h, fixture.col);
    controller.setCaret(0);
    try h.pump();
    try h.collectFocus();
    const ro = try fieldRo(h);
    const inside = ro.base.origin.add(.{ .x = 8, .y = 8 });
    const below = ro.base.origin.add(.{ .x = 8, .y = 80 });
    const above = ro.base.origin.add(.{ .x = 8, .y = -8 });
    h.dispatcher.down(h.root, inside);
    try h.moveAt(below);
    try std.testing.expectEqual(@as(usize, 0), ro.first_line);
    for (1..4) |step| {
        h.owner.scheduler.tick(@as(Ticker.Nanos, @intCast(step)) * drag_scroll_interval);
        try h.pump();
        try std.testing.expectEqual(step, ro.first_line);
    }
    try std.testing.expectEqual(input.TextRange{ .start = 1, .end = 17 }, ro.state.selection().?);
    h.dispatcher.up(h.root, below);
    h.owner.scheduler.tick(4 * drag_scroll_interval);
    try h.pump();
    try std.testing.expectEqual(@as(usize, 3), ro.first_line);

    h.dispatcher.down(h.root, inside);
    try h.moveAt(above);
    h.owner.scheduler.tick(5 * drag_scroll_interval);
    try h.pump();
    try std.testing.expectEqual(@as(usize, 2), ro.first_line);
    try std.testing.expectEqual(input.TextRange{ .start = 9, .end = 13 }, ro.state.selection().?);
    h.dispatcher.cancel();
    h.owner.scheduler.tick(6 * drag_scroll_interval);
    try h.pump();
    try std.testing.expectEqual(@as(usize, 2), ro.first_line);
}

test "multiline Shift arrows keep the anchor across wrapped rows and blank lines through undo" {
    const text = "alpha beta gamma\n\nlast";
    var controller: TextFieldController = .{};
    var field = TextField{ .text = text, .max_lines = 5, .controller = &controller };
    var fixture = try mountLoose(std.testing.allocator, &field);
    const h = &fixture.h;
    defer freeLoose(std.testing.allocator, h, fixture.col);
    controller.setCaret(1);
    try h.pump();
    try focusLoose(h);
    const ro = try fieldRo(h);
    const shift: input.Mods = .{ .shift = true };
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down, .mods = shift }));
    try std.testing.expectEqual(input.TextRange{ .start = 1, .end = 7 }, ro.state.selection().?);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down, .mods = shift }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down, .mods = shift }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down, .mods = shift }));
    try h.pump();
    const selected = ro.state.selection().?;
    try std.testing.expect(selected.end > 18);
    const captured = selected;
    var highlighted_blank = false;
    for (h.canvas.list.primitives.items) |primitive| {
        if (primitive == .rrect and std.meta.eql(primitive.rrect.color, ro.selection_color) and
            primitive.rrect.rect.y == ro.base.origin.y + 3 * ro.line_height) highlighted_blank = true;
    }
    try std.testing.expect(highlighted_blank);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .up, .mods = shift }));
    try std.testing.expectEqual(@as(usize, 1), ro.state.selection().?.start);
    try std.testing.expect(h.focus.dispatch(.{ .keysym = .down, .mods = shift }));
    try std.testing.expectEqual(captured, ro.state.selection().?);
    try std.testing.expect(h.focus.dispatchTextInput(.{ .commit = "X" }));
    try std.testing.expect(h.focus.dispatch(.{ .keysym = input.Keysym.fromCodepoint('z'), .mods = .{ .ctrl = true } }));
    try std.testing.expectEqualStrings(text, controller.text());
    try std.testing.expectEqual(captured, ro.state.selection().?);
}

test "min_lines reserves height while the text is short" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "a", .min_lines = 3, .max_lines = 5 };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try std.testing.expectEqual(@as(f32, 48), (try fieldRo(&m.h)).base.size.height);
}

test "a newline in the text starts a new line" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "one\ntwo", .max_lines = 3 };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();

    const prims = m.h.canvas.list.primitives.items;
    try std.testing.expectEqual(@as(usize, 2), prims.len);
    try std.testing.expectEqualStrings("one", prims[0].text.text);
    try std.testing.expectEqualStrings("two", prims[1].text.text);
    try std.testing.expect(prims[0].text.origin.y != prims[1].text.origin.y);
}

test "the placeholder shows only while the text is empty" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .placeholder = "Type / for commands", .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();

    const muted = phantom.theme.defaultTheme(m.h.owner).colors.fg_muted;
    var found = false;
    for (m.h.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| if (std.mem.eql(u8, t.text, "Type / for commands")) {
            try std.testing.expectEqual(muted, t.color);
            found = true;
        },
        else => {},
    };
    try std.testing.expect(found);

    try controller.setText("x");
    try m.h.pump();
    for (m.h.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| try std.testing.expectEqualStrings("x", t.text),
        else => {},
    };
}

test "on_lines_change reports each change once" {
    const gpa = std.testing.allocator;
    const Spy = struct {
        calls: u32 = 0,
        last: u16 = 0,
        fn onLines(ctx: *anyopaque, lines: u16) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last = lines;
        }
    };
    var spy = Spy{};
    var controller = TextFieldController{};
    var field = TextField{
        .text = "a",
        .max_lines = 3,
        .on_lines_change = Spy.onLines,
        .ctx = &spy,
        .controller = &controller,
    };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);

    try m.h.pump();
    try std.testing.expectEqual(@as(u32, 1), spy.calls);
    try std.testing.expectEqual(@as(u16, 1), spy.last);

    try controller.setText("alpha beta");
    try m.h.pump();
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
    try std.testing.expectEqual(@as(u16, 2), spy.last);

    try m.h.pump();
    try std.testing.expectEqual(@as(u32, 2), spy.calls);
}

fn focusLoose(h: *testing.Harness) !void {
    try h.collectFocus();
    h.focus.focusNext();
}

fn fieldState(h: *testing.Harness) !*TextField.State {
    return h.stateOf(testing.find.byType(TextField), TextField.State);
}

test "a single-line field draws text with a newline on one line" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "a\nb" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    f.harness.viewport = .{ .width = 200, .height = 40 };
    try f.harness.pump();

    const prims = f.harness.canvas.list.primitives.items;
    try std.testing.expectEqual(@as(usize, 1), prims.len);
    try std.testing.expectEqualStrings("a\nb", prims[0].text.text);
    try std.testing.expectEqualStrings("a\nb", (try f.state()).value());
}

test "shift and enter inserts a newline in a multi-line field" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "ab", .max_lines = 3 };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);

    const s = try fieldState(&m.h);
    try std.testing.expect(!m.h.focus.dispatch(.{ .keysym = .enter }));
    try std.testing.expectEqualStrings("ab", s.value());
    try std.testing.expect(m.h.focus.dispatch(.{ .keysym = .enter, .mods = .{ .shift = true } }));
    try std.testing.expectEqualStrings("ab\n", s.value());
}

test "shift and enter does nothing in a single-line field" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "ab" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    _ = f.manager.dispatch(.{ .keysym = .enter, .mods = .{ .shift = true } });
    try std.testing.expectEqualStrings("ab", (try f.state()).value());
}

test "up and down move one visual line and keep the column" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .text = "abcdef\nab\nabcdef", .max_lines = 3, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);
    controller.setCaret(4);
    try m.h.pump();

    _ = m.h.focus.dispatch(.{ .keysym = .down });
    try std.testing.expectEqual(@as(usize, 9), controller.caret());
    try m.h.pump();
    _ = m.h.focus.dispatch(.{ .keysym = .down });
    try std.testing.expectEqual(@as(usize, 14), controller.caret());
}

test "up on the first line goes to the start, down on the last goes to the end" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .text = "abc\ndef", .max_lines = 3, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);
    controller.setCaret(5);
    try m.h.pump();

    _ = m.h.focus.dispatch(.{ .keysym = .up });
    try std.testing.expectEqual(@as(usize, 1), controller.caret());
    _ = m.h.focus.dispatch(.{ .keysym = .up });
    try std.testing.expectEqual(@as(usize, 0), controller.caret());
    // The goal column stays from before the jump to the start.
    _ = m.h.focus.dispatch(.{ .keysym = .down });
    try std.testing.expectEqual(@as(usize, 5), controller.caret());
    _ = m.h.focus.dispatch(.{ .keysym = .down });
    try std.testing.expectEqual(@as(usize, 7), controller.caret());
}

test "up and down stay on the target line where a word broke" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    // Nine cells fit a line, so each line breaks inside the word.
    var field = TextField{ .text = "abcdefghijklmnopqrstuvwxyzA", .max_lines = 3, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);
    const ro = try fieldRo(&m.h);

    _ = m.h.focus.dispatch(.{ .keysym = .up });
    try std.testing.expectEqual(@as(usize, 1), ro.lineOf(controller.caret()));
    try std.testing.expectEqual(@as(usize, 17), controller.caret());
    _ = m.h.focus.dispatch(.{ .keysym = .up });
    try std.testing.expectEqual(@as(usize, 0), ro.lineOf(controller.caret()));
    try std.testing.expectEqual(@as(usize, 8), controller.caret());
    _ = m.h.focus.dispatch(.{ .keysym = .down });
    try std.testing.expectEqual(@as(usize, 1), ro.lineOf(controller.caret()));
    try std.testing.expectEqual(@as(usize, 17), controller.caret());
}

test "home and end work on the visual line" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .text = "alpha beta gamma", .max_lines = 3, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);
    controller.setCaret(8);

    _ = m.h.focus.dispatch(.{ .keysym = .home });
    try std.testing.expectEqual(@as(usize, 6), controller.caret());
    _ = m.h.focus.dispatch(.{ .keysym = .end });
    try std.testing.expectEqual(@as(usize, 10), controller.caret());
}

test "on_key still sees up, down and enter first" {
    const gpa = std.testing.allocator;
    const Owner = struct {
        seen: u32 = 0,
        fn onKey(ctx: *anyopaque, ev: input.KeyEvent) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (ev.keysym) {
                .up, .down, .enter, .escape => {
                    self.seen += 1;
                    return true;
                },
                else => return false,
            }
        }
    };
    var owner = Owner{};
    var controller = TextFieldController{};
    var field = TextField{
        .text = "ab\ncd",
        .max_lines = 3,
        .on_key = Owner.onKey,
        .ctx = &owner,
        .controller = &controller,
    };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);

    _ = m.h.focus.dispatch(.{ .keysym = .up });
    _ = m.h.focus.dispatch(.{ .keysym = .down });
    _ = m.h.focus.dispatch(.{ .keysym = .enter, .mods = .{ .shift = true } });
    _ = m.h.focus.dispatch(.{ .keysym = .escape });
    try std.testing.expectEqual(@as(u32, 4), owner.seen);
    try std.testing.expectEqual(@as(usize, 5), controller.caret());
    try std.testing.expectEqualStrings("ab\ncd", controller.text());
    try std.testing.expect((try fieldState(&m.h)).focused);
}

test "a paste keeps newlines in a multi-line field and flattens them in a single-line one" {
    const gpa = std.testing.allocator;
    {
        var field = TextField{ .max_lines = 3 };
        var m = try mountLoose(gpa, &field);
        defer freeLoose(gpa, &m.h, m.col);
        try m.h.pump();
        try focusLoose(&m.h);
        _ = m.h.focus.dispatch(.{ .keysym = .no_symbol, .text = "a\r\nb\nc" });
        try std.testing.expectEqualStrings("a\nb\nc", (try fieldState(&m.h)).value());
    }
    {
        var field = TextField{};
        var f = try Fixture.init(gpa, &field);
        defer f.deinit();
        try f.focus();
        f.typeText("a\r\nb\nc");
        try std.testing.expectEqualStrings("a b c", (try f.state()).value());
    }
}

test "the controller reports lines and the caret's first and last line" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    try std.testing.expectEqual(@as(u16, 1), controller.lines());
    try std.testing.expect(controller.caretOnFirstLine());
    try std.testing.expect(controller.caretOnLastLine());

    var field = TextField{ .text = "a\nb\nc", .max_lines = 3, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();

    try std.testing.expectEqual(@as(u16, 3), controller.lines());
    try std.testing.expect(controller.caretOnLastLine());
    try std.testing.expect(!controller.caretOnFirstLine());

    controller.setCaret(0);
    try std.testing.expect(controller.caretOnFirstLine());
    try std.testing.expect(!controller.caretOnLastLine());
}

test "two keys between frames still move by line" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .text = "abc\ndef\nghi", .max_lines = 3, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);
    controller.setCaret(1);

    _ = m.h.focus.dispatch(.{ .keysym = .down });
    _ = m.h.focus.dispatch(.{ .keysym = .down });
    try std.testing.expectEqual(@as(usize, 9), controller.caret());
}

test "a field under a tight parent paints and scrolls inside its box" {
    const gpa = std.testing.allocator;
    const Spy = struct {
        last: u16 = 0,
        fn onLines(ctx: *anyopaque, lines: u16) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = lines;
        }
    };
    var spy = Spy{};
    var field = TextField{ .text = "a\nb", .max_lines = 3, .on_lines_change = Spy.onLines, .ctx = &spy };
    var box = phantom.SizedBox{ .height = 16, .child = field.widget() };
    var m = try mountLooseWidget(gpa, box.widget());
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);
    try m.h.pump();

    var runs: usize = 0;
    var caret: ?geom.PhysicalRect = null;
    for (m.h.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| {
            runs += 1;
            try std.testing.expectEqualStrings("b", t.text);
        },
        .rrect => |r| caret = r.rect,
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), runs);
    const rect = caret orelse return error.NoCaret;
    try std.testing.expect(rect.y >= 0);
    try std.testing.expect(rect.y + rect.height <= 16);
    try std.testing.expectEqual(@as(u16, 2), spy.last);
}

test "alt and enter inserts a newline in a multi-line field" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "ab", .max_lines = 3 };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    try focusLoose(&m.h);

    try std.testing.expect(m.h.focus.dispatch(.{ .keysym = .enter, .mods = .{ .alt = true } }));
    try std.testing.expectEqualStrings("ab\n", (try fieldState(&m.h)).value());
}

test "alt and enter does nothing in a single-line field" {
    const gpa = std.testing.allocator;
    var field = TextField{ .text = "ab" };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.focus();

    _ = f.manager.dispatch(.{ .keysym = .enter, .mods = .{ .alt = true } });
    try std.testing.expectEqualStrings("ab", (try f.state()).value());
}

test "a controller inserts at the caret like a paste" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    try controller.insert("ignored");

    var recorder = Recorder{};
    var field = TextField{
        .text = "ac",
        .max_lines = 3,
        .controller = &controller,
        .on_change = Recorder.onChange,
        .ctx = &recorder,
    };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();

    controller.setCaret(1);
    try controller.insert("b\r\n");
    try std.testing.expectEqualStrings("ab\nc", controller.text());
    try std.testing.expectEqual(@as(usize, 3), controller.caret());
    try std.testing.expectEqual(@as(u32, 1), recorder.calls);
    try std.testing.expectEqualStrings("ab\nc", recorder.text());
}

test "a line query after a caret move keeps the text and updates the size" {
    const gpa = std.testing.allocator;
    var controller = TextFieldController{};
    var field = TextField{ .text = "a", .max_lines = 3, .controller = &controller };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();
    const ro = try fieldRo(&m.h);

    const before = ro.text.ptr;
    controller.setCaret(0);
    try std.testing.expect(controller.caretOnFirstLine());
    try std.testing.expectEqual(before, ro.text.ptr);

    try controller.setText("a\nb");
    try std.testing.expect(controller.caretOnLastLine());
    try std.testing.expectEqual(@as(f32, 32), ro.base.size.height);
}

test "a long placeholder stays inside a narrow multi-line field" {
    const gpa = std.testing.allocator;
    var field = TextField{ .max_lines = 3, .placeholder = "Type a message for the agent" };
    var m = try mountLoose(gpa, &field);
    defer freeLoose(gpa, &m.h, m.col);
    try m.h.pump();

    var runs: usize = 0;
    for (m.h.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| {
            runs += 1;
            const last = t.glyphs[t.glyphs.len - 1];
            try std.testing.expect(t.origin.x + last.x + 8 <= 80);
        },
        else => {},
    };
    try std.testing.expect(runs > 0);
}

test "an outlined TextField uses surface_low, outline_variant at rest and error_color with an error" {
    const gpa = std.testing.allocator;
    var field = TextField{ .id = "prompt", .outlined = true };
    var f = try Fixture.init(gpa, &field);
    defer f.deinit();
    try f.refresh();
    try f.harness.pump();
    const theme = theme_mod.defaultTheme(f.harness.owner);
    const items = f.harness.canvas.list.primitives.items;
    try std.testing.expectEqual(theme.color(.surface_low), items[0].rrect.color);
    try std.testing.expectEqual(theme.color(.outline_variant), items[1].rrect.color);
    try std.testing.expectEqual(@as(f32, 1), items[1].rrect.stroke_width);

    var invalid_field = TextField{ .id = "bad", .outlined = true, .error_text = "Required" };
    var invalid = try Fixture.init(gpa, &invalid_field);
    defer invalid.deinit();
    try invalid.refresh();
    try invalid.harness.pump();
    try std.testing.expectEqual(theme.color(.error_color), invalid.harness.canvas.list.primitives.items[1].rrect.color);
    var helper: ?phantom.Color = null;
    for (invalid.harness.canvas.list.primitives.items) |p| switch (p) {
        .text => |t| if (std.mem.eql(u8, t.text, "Required")) {
            helper = t.color;
        },
        else => {},
    };
    try std.testing.expectEqual(theme.color(.on_error_container), helper.?);
}
