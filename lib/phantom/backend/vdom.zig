//! The web backend's frame as a small tree of DOM nodes. `build` turns a
//! display list into this tree. `dom_calls.render` patches the DOM to match it and
//! `dom.renderPage` prints it as HTML and CSS, so both give the same markup.

const std = @import("std");
const display_list = @import("../display_list.zig");
const geometry = @import("../geometry.zig");
const dom = @import("dom.zig");
const text = @import("../text.zig");
const image_mod = @import("../image/Image.zig");
const pointer = @import("../pointer.zig");
const icon_builtin = @import("../icon/builtin.zig");
const svg_path = @import("../icon/svg_path.zig");
const FaultSink = @import("../FaultSink.zig");
const semantics = @import("../semantics.zig");

/// How many clip and scroll regions can nest. A region past this is not opened
/// and a fault is reported. A real page nests a few at most, so this catches a
/// malformed display list.
pub const max_region_depth = 32;

/// The deepest a tree can be: the container, two nodes for each scroll region,
/// and an svg holding a path.
pub const max_tree_depth = 1 + 2 * max_region_depth + 2;

pub const Kind = enum { element, element_svg };

pub const Attr = struct { name: []const u8, value: []const u8 };

/// The scroll state of a region in one frame, as values that stay valid after
/// the display list is gone.
pub const Scroll = struct {
    offset: geometry.PhysicalOffset,
    /// `ScrollRegion.moved`. A change from the last frame means phantom moved
    /// the region.
    moved: u32,
    /// Called only in the frame that built this value. After that it is only
    /// compared.
    handlers: ?*pointer.PointerHandlers,
    inert: bool = false,
};

pub const Node = struct {
    kind: Kind,
    tag: []const u8,
    style: []const u8 = "",
    attrs: []const Attr = &.{},
    text: []const u8 = "",
    children: []const Node = &.{},
    /// Scroll regions carry their render object's handlers, the match key.
    key: ?*const anyopaque = null,
    /// Set on the outer node of a scroll region. Its only child is the inner
    /// node that holds the content.
    scroll: ?Scroll = null,
    /// For an img, a hash of the encoded bytes. A diff compares this in place
    /// of the long data url in `src`.
    src_hash: u64 = 0,
};

/// The `:hover`, `:active` and cursor rules of one interactive class. `hash`
/// is the hash in the class name.
pub const Rule = struct { hash: u64, css: []const u8 };

pub const Tree = struct {
    root: Node,
    /// One entry for each class, in the order the frame first uses them.
    rules: []const Rule,
    /// The number of nodes in `root`, `root` included.
    count: usize,
    /// The fonts the text uses, one for each `text.Font.id`, in the order the
    /// frame first uses them.
    fonts: []const *text.Font,
    /// The page background behind the container.
    background: geometry.Color,
};

/// The CSS family name for a font, from `text.Font.id`. The page declares each
/// face once, so a name from the font's position in one frame would name a
/// different font in a frame that uses a different set. An address changes
/// between runs and between targets.
pub fn fontFamily(buf: []u8, font_ptr: *const text.Font) []const u8 {
    std.debug.assert(buf.len >= family_len);
    return std.fmt.bufPrint(buf, "pf-{x:0>16}", .{font_ptr.id}) catch unreachable;
}

/// The buffer `fontFamily` needs: "pf-" and a u64 in hex.
pub const family_len = 3 + 16;

/// Room for "border-color:rgba(255,255,255," and an alpha from `dom.alpha`.
const state_decl_len = 64;
/// "pb-" and a u64 in hex.
const class_len = 3 + 16;

/// The declaration a :hover or :active rule sets, such as
/// `background:rgba(1,2,3,0.5)`.
fn stateDecl(buf: *[state_decl_len]u8, prop: []const u8, c: geometry.Color) []const u8 {
    var abuf: [8]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}:rgba({d},{d},{d},{s})", .{ prop, dom.ch(c.r), dom.ch(c.g), dom.ch(c.b), dom.alpha(&abuf, c.a) }) catch unreachable;
}

/// A gradient stop offset printed as a CSS percent with `{f}`, with at most two
/// decimals and no trailing zeros.
const Percent = struct {
    offset: f32,

    pub fn format(self: Percent, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const max = 1.0e6;
        const v: f64 = if (std.math.isNan(self.offset)) 0 else std.math.clamp(self.offset, -max, max);
        const units: i64 = @intFromFloat(@round(v * 10000.0));
        if (units < 0) try w.writeByte('-');
        const abs = @abs(units);
        try w.print("{d}", .{abs / 100});
        const frac = abs % 100;
        if (frac != 0) {
            var buf: [2]u8 = undefined;
            const digits = std.fmt.bufPrint(&buf, "{d:0>2}", .{frac}) catch unreachable;
            try w.print(".{s}", .{std.mem.trimEnd(u8, digits, "0")});
        }
        try w.writeByte('%');
    }
};

fn percent(offset: f32) Percent {
    return .{ .offset = offset };
}

/// One open element while `build` walks the list. A scroll region keeps its
/// outer node here and collects its content under the inner node.
const Frame = struct {
    node: Node,
    outer: ?Node = null,
    children: std.ArrayList(Node) = .empty,
    origin: ?geometry.PhysicalOffset = null,
};

const Builder = struct {
    arena: std.mem.Allocator,
    sink: ?*FaultSink,
    stack: [max_region_depth + 1]Frame = undefined,
    depth: usize = 0,
    /// Opens refused past `max_region_depth`, so a later pop can tell it was
    /// never recorded.
    skipped: usize = 0,
    rules: std.ArrayList(Rule) = .empty,
    fonts: std.ArrayList(*text.Font) = .empty,
    count: usize = 1,
    /// The scroll regions opened so far. The page reports a scroll by this
    /// index.
    regions: usize = 0,

    fn top(self: *Builder) *Frame {
        return &self.stack[self.depth];
    }

    fn offset(self: *Builder) geometry.PhysicalOffset {
        return self.top().origin orelse .zero;
    }

    fn add(self: *Builder, node: Node) !void {
        try self.top().children.append(self.arena, node);
        self.count += 1;
    }

    fn open(self: *Builder, frame: Frame, what: []const u8) bool {
        if (self.depth >= max_region_depth) {
            self.skipped += 1;
            if (self.sink) |s| s.report(.region_overflow, what);
            return false;
        }
        self.depth += 1;
        self.stack[self.depth] = frame;
        self.count += if (frame.outer == null) 1 else 2;
        return true;
    }

    /// Closes the top region into its parent. A pop with no open region is a
    /// malformed list and does nothing.
    fn close(self: *Builder) !void {
        if (self.skipped > 0) {
            self.skipped -= 1;
            return;
        }
        if (self.depth == 0) return;
        const frame = &self.stack[self.depth];
        var node = frame.node;
        node.children = frame.children.items;
        if (frame.outer) |outer_node| {
            var outer = outer_node;
            const inner = try self.arena.alloc(Node, 1);
            inner[0] = node;
            outer.children = inner;
            node = outer;
        }
        self.depth -= 1;
        try self.top().children.append(self.arena, node);
    }

    fn rrect(self: *Builder, r: display_list.RRect) !void {
        const o = self.offset();
        var abuf: [8]u8 = undefined;
        const stroked = r.stroke_width > 0;
        const gradient = if (stroked) null else r.gradient;
        // The class rule holds the corners and the gradient. An element style
        // would win over the rule, so the style leaves these out.
        const radius = if (r.corners != null) "" else try self.arena.print(";border-radius:{f}", .{dom.rem(r.radius)});
        const paint = if (stroked)
            try self.arena.print(";box-sizing:border-box;border:{f} solid rgba({d},{d},{d},{s});background:transparent", .{ dom.rem(r.stroke_width), dom.ch(r.color.r), dom.ch(r.color.g), dom.ch(r.color.b), dom.alpha(&abuf, r.color.a) })
        else if (gradient != null)
            ""
        else
            try self.arena.print(";background:rgba({d},{d},{d},{s})", .{ dom.ch(r.color.r), dom.ch(r.color.g), dom.ch(r.color.b), dom.alpha(&abuf, r.color.a) });
        const style = try self.arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f}{s}{s}", .{ dom.rem(r.rect.x - o.x), dom.rem(r.rect.y - o.y), dom.rem(r.rect.width), dom.rem(r.rect.height), radius, paint });

        var shape: std.ArrayList(u8) = .empty;
        if (r.corners) |k| try shape.print(self.arena, "border-radius:{f} {f} {f} {f}", .{ dom.rem(k.tl), dom.rem(k.tr), dom.rem(k.br), dom.rem(k.bl) });
        if (gradient) |g| {
            std.debug.assert(g.stops.len == 2);
            if (shape.items.len > 0) try shape.append(self.arena, ';');
            try shape.print(self.arena, "background-image:linear-gradient({d}deg", .{g.angle});
            for (g.stops) |stop| {
                try shape.print(self.arena, ",rgba({d},{d},{d},{s}) {f}", .{ dom.ch(stop.color.r), dom.ch(stop.color.g), dom.ch(stop.color.b), dom.alpha(&abuf, stop.color.a), percent(stop.offset) });
            }
            try shape.append(self.arena, ')');
        }

        const interactive = r.hover_color != null or r.active_color != null;
        if (!interactive and shape.items.len == 0) {
            return self.add(.{ .kind = .element, .tag = "div", .style = style });
        }

        // The class name is a hash of the rule text, so the same colours give
        // the same class on every frame.
        const prop = if (stroked) "border-color" else "background";
        var hover_buf: [state_decl_len]u8 = undefined;
        var active_buf: [state_decl_len]u8 = undefined;
        const hover = if (r.hover_color) |h| stateDecl(&hover_buf, prop, h) else "";
        const active = if (r.active_color) |ac| stateDecl(&active_buf, prop, ac) else "";
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(hover);
        hasher.update("|");
        hasher.update(active);
        if (shape.items.len > 0) {
            hasher.update("|");
            hasher.update(shape.items);
        }
        const hash = hasher.final();
        const cls = try self.arena.print("pb-{x}", .{hash});
        std.debug.assert(cls.len <= class_len);

        const attrs = try self.arena.alloc(Attr, 1);
        attrs[0] = .{ .name = "class", .value = cls };
        try self.add(.{ .kind = .element, .tag = "div", .style = style, .attrs = attrs });

        for (self.rules.items) |rule| {
            if (rule.hash == hash) return;
        }
        var css: std.ArrayList(u8) = .empty;
        if (shape.items.len > 0) try css.print(self.arena, ".{s}{{{s}}}", .{ cls, shape.items });
        // The page sets the base colour on the element, and an element style
        // wins over a rule that is not important. So a colour the tree draws
        // for a key press does not show while the pointer is over the element.
        if (hover.len > 0) try css.print(self.arena, ".{s}:hover{{{s} !important}}", .{ cls, hover });
        if (active.len > 0) try css.print(self.arena, ".{s}:active{{{s} !important}}", .{ cls, active });
        // A pointer cursor tells the visitor that the rectangle responds to a tap.
        if (interactive) try css.print(self.arena, ".{s}{{cursor:pointer}}", .{cls});
        try self.rules.append(self.arena, .{ .hash = hash, .css = css.items });
    }

    /// A div of the rect size with the box shadow in its class rule. A box
    /// shadow shows only outside the border box, so the div needs no fill. The
    /// div lets pointer events through to what is under it.
    fn shadow(self: *Builder, s: display_list.Shadow) !void {
        const o = self.offset();
        var abuf: [8]u8 = undefined;
        const style = try self.arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f};border-radius:{f}", .{ dom.rem(s.rect.x - o.x), dom.rem(s.rect.y - o.y), dom.rem(s.rect.width), dom.rem(s.rect.height), dom.rem(s.radius) });
        const decl = try self.arena.print("box-shadow:{f} {f} {f} {f} rgba({d},{d},{d},{s});pointer-events:none", .{ dom.rem(s.offset.x), dom.rem(s.offset.y), dom.rem(s.blur), dom.rem(s.spread), dom.ch(s.color.r), dom.ch(s.color.g), dom.ch(s.color.b), dom.alpha(&abuf, s.color.a) });
        try self.ruleDiv(style, decl);
    }

    /// A div of the rect size that blurs what is behind it and fills with the
    /// tint. The div lets pointer events through to what is under it.
    fn backdropBlur(self: *Builder, b: display_list.BackdropBlur) !void {
        const o = self.offset();
        var abuf: [8]u8 = undefined;
        // Corners go in the class rule, as an rrect puts them.
        const radius = if (b.corners != null) "" else try self.arena.print(";border-radius:{f}", .{dom.rem(b.radius)});
        const style = try self.arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f}{s}", .{ dom.rem(b.rect.x - o.x), dom.rem(b.rect.y - o.y), dom.rem(b.rect.width), dom.rem(b.rect.height), radius });
        const corners = if (b.corners) |k| try self.arena.print("border-radius:{f} {f} {f} {f};", .{ dom.rem(k.tl), dom.rem(k.tr), dom.rem(k.br), dom.rem(k.bl) }) else "";
        const sigma = dom.rem(b.sigma);
        const decl = try self.arena.print("{s}backdrop-filter:blur({f});-webkit-backdrop-filter:blur({f});background:rgba({d},{d},{d},{s});pointer-events:none", .{ corners, sigma, sigma, dom.ch(b.tint.r), dom.ch(b.tint.g), dom.ch(b.tint.b), dom.alpha(&abuf, b.tint.a) });
        try self.ruleDiv(style, decl);
    }

    /// A div with `style` and a class whose rule holds `decl`.
    fn ruleDiv(self: *Builder, style: []const u8, decl: []const u8) !void {
        const hash = std.hash.Wyhash.hash(0, decl);
        const cls = try self.arena.print("pb-{x}", .{hash});
        std.debug.assert(cls.len <= class_len);

        const attrs = try self.arena.alloc(Attr, 1);
        attrs[0] = .{ .name = "class", .value = cls };
        try self.add(.{ .kind = .element, .tag = "div", .style = style, .attrs = attrs });

        for (self.rules.items) |rule| {
            if (rule.hash == hash) return;
        }
        try self.rules.append(self.arena, .{ .hash = hash, .css = try self.arena.print(".{s}{{{s}}}", .{ cls, decl }) });
    }

    fn image(self: *Builder, img: display_list.ImagePrimitive) !void {
        const im: *image_mod.Image = @ptrCast(@alignCast(img.image));
        // An image with no encoded bytes has nothing an <img> can show.
        if (im.bytes.len == 0) return;
        const o = self.offset();
        const style = try self.arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f}", .{ dom.rem(img.rect.x - o.x), dom.rem(img.rect.y - o.y), dom.rem(img.rect.width), dom.rem(img.rect.height) });
        const enc = std.base64.standard.Encoder;
        const prefix = try self.arena.print("data:{s};base64,", .{image_mod.Image.mime(im.format)});
        const src = try self.arena.alloc(u8, prefix.len + enc.calcSize(im.bytes.len));
        @memcpy(src[0..prefix.len], prefix);
        _ = enc.encode(src[prefix.len..], im.bytes);
        const attrs = try self.arena.alloc(Attr, 1);
        attrs[0] = .{ .name = "src", .value = src };
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(prefix);
        hasher.update(im.bytes);
        try self.add(.{ .kind = .element, .tag = "img", .style = style, .attrs = attrs, .src_hash = hasher.final() });
    }

    fn icon(self: *Builder, ic: display_list.IconPrimitive) !void {
        const o = self.offset();
        const icon_path = icon_builtin.pathFor(ic.id);

        // The viewBox is the authoring grid and width and height are the size
        // the frontend asked for, so the browser does the scaling and one
        // centreline serves every size. The stroke width stays in grid units.
        var gbuf: [svg_path.coord_len]u8 = undefined;
        const grid_s = svg_path.coord(&gbuf, icon_builtin.grid);
        const svg_attrs = try self.arena.alloc(Attr, 2);
        svg_attrs[0] = .{ .name = "viewBox", .value = try self.arena.print("0 0 {s} {s}", .{ grid_s, grid_s }) };
        // Without this the browser centres the square grid in a box that is
        // not square and the mark comes out short.
        svg_attrs[1] = .{ .name = "preserveAspectRatio", .value = "none" };
        // The size is in the style, because the width and height attributes
        // take no rem.
        const style = try self.arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f}", .{ dom.rem(ic.origin.x - o.x), dom.rem(ic.origin.y - o.y), dom.rem(ic.size.width), dom.rem(ic.size.height) });

        var abuf: [8]u8 = undefined;
        var sbuf: [svg_path.coord_len]u8 = undefined;
        const path_attrs = try self.arena.alloc(Attr, 6);
        path_attrs[0] = .{ .name = "d", .value = try svg_path.data(self.arena, icon_path, icon_builtin.grid) };
        // A centreline filled rather than stroked draws as a solid blob.
        path_attrs[1] = .{ .name = "fill", .value = "none" };
        path_attrs[2] = .{ .name = "stroke", .value = try self.arena.print("rgba({d},{d},{d},{s})", .{ dom.ch(ic.color.r), dom.ch(ic.color.g), dom.ch(ic.color.b), dom.alpha(&abuf, ic.color.a) }) };
        path_attrs[3] = .{ .name = "stroke-width", .value = try self.arena.dupe(u8, svg_path.coord(&sbuf, icon_path.stroke.width)) };
        path_attrs[4] = .{ .name = "stroke-linecap", .value = svg_path.lineCap(icon_path.stroke.cap) };
        path_attrs[5] = .{ .name = "stroke-linejoin", .value = svg_path.lineJoin(icon_path.stroke.join) };

        // `<title>` is the accessible name of an inline SVG, and a screen
        // reader reads the first child, so it comes before the path. An icon
        // with no name gets no title, because an empty title announces nothing.
        const children = try self.arena.alloc(Node, if (ic.label == null) 1 else 2);
        if (ic.label) |name| {
            children[0] = .{ .kind = .element_svg, .tag = "title", .text = try self.arena.dupe(u8, name) };
        }
        children[children.len - 1] = .{ .kind = .element_svg, .tag = "path", .attrs = path_attrs };
        self.count += children.len;
        try self.add(.{ .kind = .element_svg, .tag = "svg", .style = style, .attrs = svg_attrs, .children = children });
    }

    fn textRun(self: *Builder, run: display_list.TextRun) !void {
        // A zero length run has nothing to draw. Its slice can also carry a
        // dangling pointer, which the host reads before the length.
        if (run.text.len == 0) return;
        const o = self.offset();
        const font_ptr: *text.Font = @ptrCast(@alignCast(run.font));
        var fam: [family_len]u8 = undefined;
        var tbuf: [8]u8 = undefined;
        // `white-space:pre` keeps the line breaks and spaces this framework
        // already chose. Without it the browser collapses runs of spaces and
        // can break the run again.
        const style = try self.arena.print("position:absolute;left:{f};top:{f};white-space:pre;font-family:{s};font-size:{f};color:rgba({d},{d},{d},{s}){s}{s}", .{
            dom.rem(run.origin.x - o.x),
            dom.rem(run.origin.y - o.y),
            fontFamily(&fam, font_ptr),
            dom.rem(run.size),
            dom.ch(run.color.r),
            dom.ch(run.color.g),
            dom.ch(run.color.b),
            dom.alpha(&tbuf, run.color.a),
            if (run.italic and !font_ptr.isItalic()) ";font-style:italic" else "",
            if (run.underline) ";text-decoration:underline" else "",
        });
        try self.add(.{
            .kind = .element,
            .tag = "div",
            .style = style,
            .text = try self.arena.dupe(u8, run.text),
            .attrs = if (run.accessibility_hidden) &.{.{ .name = "aria-hidden", .value = "true" }} else &.{},
        });
        for (self.fonts.items) |seen| {
            if (seen.id == font_ptr.id) return;
        }
        try self.fonts.append(self.arena, font_ptr);
    }

    fn pushScroll(self: *Builder, sr: display_list.ScrollRegion) !void {
        const o = self.offset();
        const attrs = try self.arena.alloc(Attr, 1);
        attrs[0] = .{ .name = "data-phantom-scroll", .value = try self.arena.print("{d}", .{self.regions}) };
        // The outer div is the scrolling window. The inner div is the full
        // content area that scrolls inside it.
        const overflow_x = if (sr.content.width > sr.viewport.width) "scroll" else "hidden";
        const overflow_y = if (sr.content.height > sr.viewport.height) "scroll" else "hidden";
        const scrollbar = if (sr.scrollbar) |colors| blk: {
            var thumb_alpha: [16]u8 = undefined;
            var track_alpha: [16]u8 = undefined;
            break :blk try self.arena.print(";scrollbar-width:thin;scrollbar-color:rgba({d},{d},{d},{s}) rgba({d},{d},{d},{s})", .{
                dom.ch(colors.thumb.r), dom.ch(colors.thumb.g), dom.ch(colors.thumb.b), dom.alpha(&thumb_alpha, colors.thumb.a),
                dom.ch(colors.track.r), dom.ch(colors.track.g), dom.ch(colors.track.b), dom.alpha(&track_alpha, colors.track.a),
            });
        } else "";
        const outer: Node = .{
            .kind = .element,
            .tag = "div",
            .style = try self.arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f};overflow-x:{s};overflow-y:{s}{s}{s}{s}", .{ dom.rem(sr.viewport.x - o.x), dom.rem(sr.viewport.y - o.y), dom.rem(sr.viewport.width), dom.rem(sr.viewport.height), overflow_x, overflow_y, scrollbar, if (sr.inert) ";pointer-events:none" else "", if (sr.host_scroll_anchor) "" else ";overflow-anchor:none" }),
            .attrs = attrs,
            .key = sr.handlers,
            .scroll = .{ .offset = sr.offset, .moved = sr.moved, .handlers = if (sr.inert) null else sr.handlers, .inert = sr.inert },
        };
        const inner: Node = .{
            .kind = .element,
            .tag = "div",
            .style = try self.arena.print("position:relative;width:{f};height:{f}", .{ dom.rem(sr.content.width), dom.rem(sr.content.height) }),
        };
        if (self.open(.{ .node = inner, .outer = outer, .origin = .{ .x = sr.viewport.x, .y = sr.viewport.y } }, "scroll region nesting exceeded max_region_depth, region skipped")) {
            self.regions += 1;
        }
    }

    fn pushClip(self: *Builder, cr: display_list.ClipRegion) !void {
        const o = self.offset();
        // A browser clips to the full rounded shape, so this backend honours
        // the radius exactly.
        const node: Node = .{
            .kind = .element,
            .tag = "div",
            .style = try self.arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f};border-radius:{f};overflow:hidden{s}", .{ dom.rem(cr.rect.x - o.x), dom.rem(cr.rect.y - o.y), dom.rem(cr.rect.width), dom.rem(cr.rect.height), dom.rem(cr.radius), if (cr.pointer_transparent) ";pointer-events:none" else "" }),
        };
        _ = self.open(.{ .node = node, .origin = .{ .x = cr.rect.x, .y = cr.rect.y } }, "clip region nesting exceeded max_region_depth, region skipped");
    }
};

fn isSliderStep(delta: f64, step: f64) bool {
    const count = delta / step;
    return std.math.isFinite(count) and @abs(@round(count) - count) <= count * std.math.floatEps(f64) * 4;
}

fn semanticNodes(arena: std.mem.Allocator, nodes: []const semantics.Node, index: *usize, parent: ?semantics.Id, depth: usize) error{OutOfMemory}![]const Node {
    var children: std.ArrayList(Node) = .empty;
    while (index.* < nodes.len and nodes[index.*].parent == parent) {
        const node = nodes[index.*];
        index.* += 1;
        const properties = node.properties;
        var attrs: std.ArrayList(Attr) = .empty;
        const id = try arena.print("{d}", .{node.id});
        try attrs.append(arena, .{ .name = "data-phantom-semantic-id", .value = id });
        try attrs.append(arena, .{ .name = "data-phantom-focused", .value = if (node.focused) "true" else "false" });
        if (node.focusable) try attrs.append(arena, .{ .name = "tabindex", .value = "-1" });
        if (properties.name.len != 0) {
            try attrs.append(arena, .{ .name = "aria-label", .value = try arena.dupe(u8, properties.name) });
        }
        if (properties.disabled) try attrs.append(arena, .{ .name = "disabled", .value = "" });
        if (properties.has_listbox) try attrs.append(arena, .{ .name = "aria-haspopup", .value = "listbox" });
        if (properties.has_dialog) try attrs.append(arena, .{ .name = "aria-haspopup", .value = "dialog" });
        if (properties.current_date) try attrs.append(arena, .{ .name = "aria-current", .value = "date" });
        if (properties.has_menu) try attrs.append(arena, .{ .name = "aria-haspopup", .value = "menu" });
        if (properties.expanded) |expanded| {
            try attrs.append(arena, .{ .name = "aria-expanded", .value = if (expanded) "true" else "false" });
        }
        if (properties.disclosure_id) |disclosure_id| {
            const panel_id = try arena.print("phantom-disclosure-{d}", .{disclosure_id});
            if (properties.expanded == null) {
                try attrs.append(arena, .{ .name = "id", .value = panel_id });
            } else if (properties.expanded.?) {
                try attrs.append(arena, .{ .name = "aria-controls", .value = panel_id });
            }
        }
        if (properties.current_page) try attrs.append(arena, .{ .name = "aria-current", .value = "page" });
        if (properties.required) try attrs.append(arena, .{ .name = "aria-required", .value = "true" });
        if (properties.error_message.len != 0) try attrs.append(arena, .{ .name = "aria-invalid", .value = "true" });
        const detail = if (properties.error_message.len > 0) properties.error_message else if (properties.has_listbox) properties.value else properties.description;
        if (detail.len > 0) {
            const detail_id = try arena.print("phantom-detail-{s}", .{id});
            try attrs.append(arena, .{ .name = "aria-describedby", .value = detail_id });
            try children.append(arena, .{
                .kind = .element,
                .tag = "span",
                .attrs = try arena.dupe(Attr, &.{ .{ .name = "id", .value = detail_id }, .{ .name = "hidden", .value = "" } }),
                .text = try arena.dupe(u8, detail),
            });
        }
        if (properties.role == .text_field) {
            try children.append(arena, .{
                .kind = .element,
                .tag = "span",
                .attrs = &.{
                    .{ .name = "aria-live", .value = "polite" },
                    .{ .name = "aria-atomic", .value = "true" },
                },
                .text = if (node.focused) try arena.dupe(u8, properties.error_message) else "",
            });
        }
        var tag: []const u8 = "div";
        var text_value: []const u8 = "";
        switch (properties.role) {
            .radio_group => try attrs.append(arena, .{ .name = "role", .value = "radiogroup" }),
            .tab_list => try attrs.append(arena, .{ .name = "role", .value = "tablist" }),
            .tab, .tab_panel => {
                const tab = properties.tab.?;
                const tab_id = try arena.print("phantom-tab-{d}-{d}", .{ tab.group, tab.index });
                const panel_id = try arena.print("phantom-panel-{d}-{d}", .{ tab.group, tab.index });
                if (properties.role == .tab) {
                    tag = "button";
                    try attrs.appendSlice(arena, &.{
                        .{ .name = "type", .value = "button" },
                        .{ .name = "role", .value = "tab" },
                        .{ .name = "id", .value = tab_id },
                        .{ .name = "aria-selected", .value = if (tab.selected) "true" else "false" },
                    });
                    if (tab.selected) try attrs.append(arena, .{ .name = "aria-controls", .value = panel_id });
                } else try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = "tabpanel" },
                    .{ .name = "id", .value = panel_id },
                    .{ .name = "aria-labelledby", .value = tab_id },
                });
            },
            .group => try attrs.append(arena, .{ .name = "role", .value = "group" }),
            .navigation, .main, .form => try attrs.append(arena, .{ .name = "role", .value = @tagName(properties.role) }),
            .heading => try attrs.appendSlice(arena, &.{
                .{ .name = "role", .value = "heading" },
                .{ .name = "aria-level", .value = try arena.print("{d}", .{@backingInt(properties.heading_level)}) },
            }),
            .table => {
                const table = properties.table.?;
                try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = "grid" },
                    .{ .name = "aria-rowcount", .value = try arena.print("{d}", .{table.rows + 1}) },
                    .{ .name = "aria-colcount", .value = try arena.print("{d}", .{table.columns}) },
                });
                if (table.selected_at != null) try attrs.append(arena, .{ .name = "aria-multiselectable", .value = "true" });
            },
            .table_row => {
                try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = "row" },
                    .{ .name = "aria-rowindex", .value = try arena.print("{d}", .{if (properties.row_index) |row| row + 2 else 1}) },
                });
                if (properties.selected) |selected| try attrs.append(arena, .{ .name = "aria-selected", .value = if (selected) "true" else "false" });
            },
            .column_header => {
                const header = properties.header.?;
                if (properties.activate != null) {
                    tag = "button";
                    try attrs.append(arena, .{ .name = "type", .value = "button" });
                }
                try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = "columnheader" },
                    .{ .name = "aria-colindex", .value = try arena.print("{d}", .{header.index + 1}) },
                });
                if (header.sort) |sort| try attrs.append(arena, .{ .name = "aria-sort", .value = @tagName(sort) });
            },
            .table_cell => {
                try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = "gridcell" },
                    .{ .name = "aria-colindex", .value = try arena.print("{d}", .{properties.column_index.? + 1}) },
                });
                if (properties.selected) |selected| try attrs.append(arena, .{ .name = "aria-selected", .value = if (selected) "true" else "false" });
            },
            .dialog => try attrs.appendSlice(arena, &.{
                .{ .name = "role", .value = "dialog" },
                .{ .name = "aria-modal", .value = "true" },
            }),
            .menu => try attrs.append(arena, .{ .name = "role", .value = "menu" }),
            .tree => try attrs.append(arena, .{ .name = "role", .value = "tree" }),
            .tree_item => {
                try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = "treeitem" },
                    .{ .name = "aria-level", .value = try arena.print("{d}", .{properties.tree_level orelse 1}) },
                });
                if (properties.selected) |selected| try attrs.append(arena, .{ .name = "aria-selected", .value = if (selected) "true" else "false" });
            },
            .listbox => {
                try attrs.append(arena, .{ .name = "role", .value = "listbox" });
                if (properties.multiselectable) try attrs.append(arena, .{ .name = "aria-multiselectable", .value = "true" });
            },
            .option => {
                tag = "button";
                try attrs.appendSlice(arena, &.{
                    .{ .name = "type", .value = "button" },
                    .{ .name = "role", .value = "option" },
                    .{ .name = "aria-selected", .value = if (properties.selected == true) "true" else "false" },
                });
            },
            .link => try attrs.append(arena, .{ .name = "role", .value = "link" }),
            .button, .switch_control, .menu_item, .radio_button => {
                tag = "button";
                try attrs.append(arena, .{ .name = "type", .value = "button" });
                if (properties.role == .menu_item) try attrs.append(arena, .{ .name = "role", .value = "menuitem" });
                if (properties.role == .switch_control or properties.role == .radio_button) try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = if (properties.role == .radio_button) "radio" else "switch" },
                    .{ .name = "aria-checked", .value = if (properties.checked) "true" else "false" },
                });
            },
            .separator => {
                const range = properties.range.?;
                try attrs.appendSlice(arena, &.{
                    .{ .name = "role", .value = "separator" },
                    .{ .name = "aria-orientation", .value = "vertical" },
                    .{ .name = "aria-valuemin", .value = try arena.print("{d}", .{range.minimum}) },
                    .{ .name = "aria-valuemax", .value = try arena.print("{d}", .{range.maximum}) },
                    .{ .name = "aria-valuenow", .value = try arena.print("{d}", .{range.current}) },
                });
            },
            .slider => {
                tag = "input";
                const range = properties.range.?;
                const value = try arena.print("{d}", .{range.current});
                const step = if (range.step > 0 and
                    isSliderStep(range.maximum - range.minimum, range.step) and
                    isSliderStep(range.current - range.minimum, range.step))
                    try arena.print("{d}", .{range.step})
                else
                    "any";
                try attrs.appendSlice(arena, &.{
                    .{ .name = "type", .value = "range" },
                    .{ .name = "min", .value = try arena.print("{d}", .{range.minimum}) },
                    .{ .name = "max", .value = try arena.print("{d}", .{range.maximum}) },
                    .{ .name = "step", .value = step },
                    .{ .name = "value", .value = value },
                    .{ .name = "data-phantom-range", .value = value },
                });
                if (range.text.len != 0) {
                    try attrs.append(arena, .{ .name = "aria-valuetext", .value = try arena.dupe(u8, range.text) });
                }
            },
            .text_field => {
                const value = if (properties.protected) "" else try arena.dupe(u8, properties.value);
                try attrs.append(arena, .{ .name = "data-phantom-value", .value = value });
                if (properties.multiline and !properties.protected) {
                    tag = "textarea";
                    text_value = value;
                } else {
                    tag = "input";
                    try attrs.appendSlice(arena, &.{
                        .{ .name = "type", .value = if (properties.protected) "password" else "text" },
                        .{ .name = "value", .value = value },
                    });
                }
            },
        }
        const first_child = index.*;
        // Deep custom hierarchies still expose their descendants. Flatten the
        // tail before reaching the DOM walker's recursion limit.
        const descendants = try semanticNodes(arena, nodes, index, node.id, depth + 1);
        const nested = depth < max_region_depth and std.mem.eql(u8, tag, "div");
        if (properties.activate != null and !properties.disabled) {
            try attrs.append(arena, .{ .name = "data-phantom-activate", .value = "" });
        }
        try children.append(arena, .{
            .kind = .element,
            .tag = tag,
            .style = if (first_child == index.* or !nested)
                try arena.print("position:absolute;left:{f};top:{f};width:{f};height:{f}", .{
                    dom.rem(node.bounds.x), dom.rem(node.bounds.y), dom.rem(node.bounds.width), dom.rem(node.bounds.height),
                })
            else
                "",
            .key = @ptrFromInt(node.id),
            .attrs = attrs.items,
            .text = text_value,
            .children = if (nested) descendants else &.{},
        });
        if (!nested) try children.appendSlice(arena, descendants);
    }
    return children.items;
}

/// Build the tree for one frame. Every string and slice in the tree is in
/// `arena`, so the tree does not borrow from `list`. `sink` gets a fault for
/// each region nested past `max_region_depth`.
pub fn build(arena: std.mem.Allocator, list: display_list.DisplayList, viewport: geometry.PhysicalSize, bg: geometry.Color, sink: ?*FaultSink) !Tree {
    var b: Builder = .{ .arena = arena, .sink = sink };
    b.stack[0] = .{ .node = .{
        .kind = .element,
        .tag = "div",
        .style = try arena.print("position:relative;width:{f};height:{f};background:rgb({d},{d},{d})", .{ dom.rem(viewport.width), dom.rem(viewport.height), dom.ch(bg.r), dom.ch(bg.g), dom.ch(bg.b) }),
    } };

    for (list.primitives.items) |p| switch (p) {
        .rrect => |r| try b.rrect(r),
        .shadow => |s| try b.shadow(s),
        .backdrop_blur => |blur| try b.backdropBlur(blur),
        .image => |img| try b.image(img),
        // A hosted client texture has no representation in a browser build.
        .texture => {},
        .icon => |ic| try b.icon(ic),
        .text => |run| try b.textRun(run),
        .push_scroll => |sr| try b.pushScroll(sr),
        .push_clip => |cr| try b.pushClip(cr),
        .pop_scroll, .pop_clip => try b.close(),
    };
    // A region with no pop still keeps its content.
    while (b.depth > 0) try b.close();

    if (list.semantics.len != 0) {
        var index: usize = 0;
        const overlay: Node = .{
            .kind = .element,
            .tag = "div",
            .style = "position:absolute;inset:0;overflow:hidden;opacity:0;pointer-events:none",
            .attrs = &.{.{ .name = "data-phantom-accessibility", .value = "" }},
            .children = try semanticNodes(arena, list.semantics, &index, null, 0),
        };
        b.count += countNodes(overlay) - 1;
        try b.add(overlay);
    }
    // Keep the live region mounted before the first update. Replacing the
    // child also lets identical messages be announced on separate actions.
    if (list.announcement) |announcement| {
        const status: Node = .{
            .kind = .element,
            .tag = "div",
            .style = "position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%)",
            .attrs = &.{ .{ .name = "role", .value = "status" }, .{ .name = "aria-atomic", .value = "true" } },
            .children = if (announcement.sequence == 0) &.{} else try arena.dupe(Node, &.{.{
                .kind = .element,
                .tag = "span",
                .key = @ptrFromInt(announcement.sequence),
                .text = try arena.dupe(u8, announcement.message),
            }}),
        };
        b.count += status.children.len;
        try b.add(status);
    }
    var root = b.stack[0].node;
    root.children = b.stack[0].children.items;
    return .{ .root = root, .rules = b.rules.items, .count = b.count, .fonts = b.fonts.items, .background = bg };
}

fn countNodes(node: Node) usize {
    var n: usize = 1;
    for (node.children) |c| n += countNodes(c);
    return n;
}

fn testBuild(arena: std.mem.Allocator, list: display_list.DisplayList) !Tree {
    return build(arena, list, .{ .width = 200, .height = 100 }, geometry.Color.rgb(0, 0, 0), null);
}

test "vdom: the root is the container sized to the viewport with the background" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const list: display_list.DisplayList = .{};
    const tree = try build(arena_state.allocator(), list, .{ .width = 300, .height = 150 }, geometry.Color.rgb(1, 0, 0), null);
    try std.testing.expectEqualStrings("div", tree.root.tag);
    try std.testing.expectEqualStrings("position:relative;width:18.75rem;height:9.375rem;background:rgb(255,0,0)", tree.root.style);
    try std.testing.expectEqual(@as(usize, 0), tree.root.children.len);
    try std.testing.expectEqual(@as(usize, 1), tree.count);
}

test "vdom: a plain rrect is one div with no class and adds no rule" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 10, .y = 20, .width = 30, .height = 40 }, .radius = 4, .color = geometry.Color.rgb(1, 0, 0) } });
    const tree = try testBuild(arena_state.allocator(), list);
    try std.testing.expectEqual(@as(usize, 1), tree.root.children.len);
    const node = tree.root.children[0];
    try std.testing.expectEqualStrings("position:absolute;left:0.625rem;top:1.25rem;width:1.875rem;height:2.5rem;border-radius:0.25rem;background:rgba(255,0,0,1)", node.style);
    try std.testing.expectEqual(@as(usize, 0), node.attrs.len);
    try std.testing.expectEqual(@as(usize, 0), tree.rules.len);
}

test "vdom: two interactive rrects of one colour share a class and one rule" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    const button: display_list.Primitive = .{ .rrect = .{
        .rect = .{ .x = 0, .y = 0, .width = 80, .height = 40 },
        .radius = 4,
        .color = geometry.Color.rgb(0, 0, 1),
        .hover_color = geometry.Color.rgb(0, 0, 0.5),
    } };
    try list.append(gpa, button);
    try list.append(gpa, button);
    const tree = try testBuild(arena_state.allocator(), list);
    const a = tree.root.children[0].attrs;
    const b = tree.root.children[1].attrs;
    try std.testing.expectEqualStrings("class", a[0].name);
    try std.testing.expect(std.mem.startsWith(u8, a[0].value, "pb-"));
    try std.testing.expectEqualStrings(a[0].value, b[0].value);
    try std.testing.expectEqual(@as(usize, 1), tree.rules.len);
    var want: [96]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, tree.rules[0].css, try std.fmt.bufPrint(&want, ".{s}:hover{{background:rgba(0,0,128,1) !important}}", .{a[0].value})) != null);
    try std.testing.expect(std.mem.indexOf(u8, tree.rules[0].css, "{cursor:pointer}") != null);
    try std.testing.expect(std.mem.indexOf(u8, tree.rules[0].css, ":active") == null);
}

test "vdom: a scroll region is an outer node with its key and one inner node holding the content" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var target: u8 = 0;
    var handlers = pointer.PointerHandlers{ .ctx = &target };
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .push_scroll = .{
        .viewport = .{ .x = 10, .y = 20, .width = 100, .height = 50 },
        .offset = .{ .x = 0, .y = 7 },
        .content = .{ .width = 100, .height = 300 },
        .scrollbar = .{ .thumb = geometry.Color.rgb(1, 0, 0), .track = geometry.Color.rgb(0, 0, 0) },
        .handlers = &handlers,
        .moved = 3,
    } });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 10, .y = 120, .width = 80, .height = 20 }, .radius = 0, .color = geometry.Color.rgb(1, 0, 0) } });
    try list.append(gpa, .{ .pop_scroll = {} });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 1, .y = 2, .width = 3, .height = 4 }, .radius = 0, .color = geometry.Color.rgb(1, 0, 0) } });
    const tree = try testBuild(arena_state.allocator(), list);

    try std.testing.expectEqual(@as(usize, 2), tree.root.children.len);
    const outer = tree.root.children[0];
    try std.testing.expectEqualStrings("position:absolute;left:0.625rem;top:1.25rem;width:6.25rem;height:3.125rem;overflow-x:hidden;overflow-y:scroll;scrollbar-width:thin;scrollbar-color:rgba(255,0,0,1) rgba(0,0,0,1)", outer.style);
    try std.testing.expectEqual(@as(?*const anyopaque, &handlers), outer.key);
    try std.testing.expectEqual(@as(u32, 3), outer.scroll.?.moved);
    try std.testing.expectEqual(@as(f32, 7), outer.scroll.?.offset.y);
    try std.testing.expectEqual(@as(?*pointer.PointerHandlers, &handlers), outer.scroll.?.handlers);
    try std.testing.expectEqualStrings("data-phantom-scroll", outer.attrs[0].name);
    try std.testing.expectEqualStrings("0", outer.attrs[0].value);
    try std.testing.expectEqual(@as(usize, 1), outer.children.len);
    const inner = outer.children[0];
    try std.testing.expectEqualStrings("position:relative;width:6.25rem;height:18.75rem", inner.style);
    try std.testing.expectEqual(@as(?Scroll, null), inner.scroll);
    try std.testing.expectEqual(@as(usize, 0), inner.attrs.len);
    try std.testing.expectEqualStrings("position:absolute;left:0;top:6.25rem;width:5rem;height:1.25rem;border-radius:0;background:rgba(255,0,0,1)", inner.children[0].style);
    // After the pop the next rrect is back in the container's space.
    try std.testing.expect(std.mem.startsWith(u8, tree.root.children[1].style, "position:absolute;left:0.0625rem;top:0.125rem;"));
    try std.testing.expectEqual(countNodes(tree.root), tree.count);
}

test "vdom: a clip nested in a scroll is placed in the scroll's space and holds its own content" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .push_scroll = .{
        .viewport = .{ .x = 10, .y = 20, .width = 100, .height = 100 },
        .offset = .{ .x = 0, .y = 0 },
        .content = .{ .width = 100, .height = 300 },
    } });
    try list.append(gpa, .{ .push_clip = .{ .rect = .{ .x = 30, .y = 50, .width = 40, .height = 40 }, .radius = 6 } });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 35, .y = 55, .width = 5, .height = 5 }, .radius = 0, .color = geometry.Color.rgb(1, 0, 0) } });
    try list.append(gpa, .{ .pop_clip = {} });
    try list.append(gpa, .{ .pop_scroll = {} });
    const tree = try testBuild(arena_state.allocator(), list);

    const outer = tree.root.children[0];
    try std.testing.expectEqual(@as(?*const anyopaque, null), outer.key);
    try std.testing.expect(outer.scroll != null);
    const clip = outer.children[0].children[0];
    try std.testing.expectEqualStrings("position:absolute;left:1.25rem;top:1.875rem;width:2.5rem;height:2.5rem;border-radius:0.375rem;overflow:hidden", clip.style);
    try std.testing.expect(std.mem.startsWith(u8, clip.children[0].style, "position:absolute;left:0.3125rem;top:0.3125rem;"));
    try std.testing.expectEqual(@as(usize, 5), tree.count);
}

test "vdom: an icon is an svg holding a title and a stroked path" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .icon = .{
        .id = .torii,
        .size = .{ .width = 40, .height = 32 },
        .color = geometry.Color.rgb(1, 0, 0),
        .origin = .{ .x = 6, .y = 9 },
        .label = "Gate",
    } });
    const tree = try testBuild(arena_state.allocator(), list);

    const svg = tree.root.children[0];
    try std.testing.expectEqual(Kind.element_svg, svg.kind);
    try std.testing.expectEqualStrings("svg", svg.tag);
    try std.testing.expectEqualStrings("position:absolute;left:0.375rem;top:0.5625rem;width:2.5rem;height:2rem", svg.style);
    try std.testing.expectEqualStrings("0 0 24 24", svg.attrs[0].value);
    try std.testing.expectEqualStrings("none", svg.attrs[1].value);
    try std.testing.expectEqual(@as(usize, 2), svg.attrs.len);
    try std.testing.expectEqual(@as(usize, 2), svg.children.len);
    try std.testing.expectEqualStrings("title", svg.children[0].tag);
    try std.testing.expectEqualStrings("Gate", svg.children[0].text);
    const path = svg.children[1];
    try std.testing.expectEqualStrings("path", path.tag);
    try std.testing.expectEqual(Kind.element_svg, path.kind);
    try std.testing.expect(std.mem.startsWith(u8, path.attrs[0].value, "M3.84 3.218Q12 4.887 20.16 3.218"));
    try std.testing.expectEqualStrings("none", path.attrs[1].value);
    try std.testing.expectEqualStrings("rgba(255,0,0,1)", path.attrs[2].value);
    try std.testing.expectEqualStrings("1.7", path.attrs[3].value);
    try std.testing.expectEqual(@as(usize, 4), tree.count);
}

test "vdom: a text run is a div holding its text, and an empty run makes no node" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var font = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer font.deinit(gpa);
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .text = .{ .glyphs = &.{}, .text = "", .font = &font, .size = 16, .color = geometry.Color.rgb(1, 1, 1), .origin = .{ .x = 0, .y = 0 } } });
    try list.append(gpa, .{ .text = .{ .glyphs = &.{}, .text = "  hi", .font = &font, .size = 16, .color = geometry.Color.rgb(1, 1, 1), .origin = .{ .x = 5, .y = 8 }, .underline = true } });
    const tree = try testBuild(arena_state.allocator(), list);

    try std.testing.expectEqual(@as(usize, 1), tree.root.children.len);
    const node = tree.root.children[0];
    try std.testing.expectEqualStrings("  hi", node.text);
    var fam: [family_len]u8 = undefined;
    var want: [256]u8 = undefined;
    const style = try std.fmt.bufPrint(&want, "position:absolute;left:0.3125rem;top:0.5rem;white-space:pre;font-family:{s};font-size:1rem;color:rgba(255,255,255,1);text-decoration:underline", .{fontFamily(&fam, &font)});
    try std.testing.expectEqualStrings(style, node.style);
}

test "vdom: a region nested past the limit reports a fault and its content goes to the parent" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var sink = FaultSink{};
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    for (0..max_region_depth + 1) |_| {
        try list.append(gpa, .{ .push_clip = .{ .rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 } } });
    }
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 1, .y = 1, .width = 1, .height = 1 }, .radius = 0, .color = geometry.Color.rgb(1, 0, 0) } });
    for (0..max_region_depth + 1) |_| try list.append(gpa, .{ .pop_clip = {} });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 2, .y = 2, .width = 1, .height = 1 }, .radius = 0, .color = geometry.Color.rgb(1, 0, 0) } });
    const tree = try build(arena_state.allocator(), list, .{ .width = 10, .height = 10 }, geometry.Color.rgb(0, 0, 0), &sink);

    try std.testing.expectEqual(FaultSink.FaultCode.region_overflow, sink.first.?.code);
    // The first clip and the trailing rrect sit in the container.
    try std.testing.expectEqual(@as(usize, 2), tree.root.children.len);
    var node = tree.root.children[0];
    var levels: usize = 1;
    while (node.children.len > 0 and std.mem.endsWith(u8, node.children[0].style, "overflow:hidden")) : (levels += 1) {
        node = node.children[0];
    }
    try std.testing.expectEqual(@as(usize, max_region_depth), levels);
    try std.testing.expectEqual(@as(usize, 1), node.children.len);
    try std.testing.expectEqual(countNodes(tree.root), tree.count);
}

test "vdom: a region with no pop keeps its content, and a stray pop changes nothing" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .pop_clip = {} });
    try list.append(gpa, .{ .push_clip = .{ .rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 } } });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 1, .y = 1, .width = 1, .height = 1 }, .radius = 0, .color = geometry.Color.rgb(1, 0, 0) } });
    const tree = try testBuild(arena_state.allocator(), list);
    try std.testing.expectEqual(@as(usize, 1), tree.root.children.len);
    try std.testing.expectEqual(@as(usize, 1), tree.root.children[0].children.len);
    try std.testing.expectEqual(@as(usize, 3), tree.count);
}

test "vdom: an image with encoded bytes is an img with a data url, and one without makes no node" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const png_bytes = &[_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01 };
    var img = image_mod.Image.fromBytes(png_bytes, 10, 10);
    const rgba: [16]u8 = @splat(255);
    var raw = image_mod.Image.fromRgba(&rgba, 2, 2);
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .image = .{ .image = &raw, .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 } } });
    try list.append(gpa, .{ .image = .{ .image = &img, .rect = .{ .x = 5, .y = 15, .width = 64, .height = 32 } } });
    const tree = try testBuild(arena_state.allocator(), list);
    try std.testing.expectEqual(@as(usize, 1), tree.root.children.len);
    const node = tree.root.children[0];
    try std.testing.expectEqualStrings("img", node.tag);
    try std.testing.expectEqualStrings("position:absolute;left:0.3125rem;top:0.9375rem;width:4rem;height:2rem", node.style);
    try std.testing.expectEqualStrings("src", node.attrs[0].name);
    try std.testing.expectEqualStrings("data:image/png;base64,iVBORw0KGgoAAQ==", node.attrs[0].value);
}

test "vdom: scroll regions are numbered in the order they open, nested ones included" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const region: display_list.Primitive = .{ .push_scroll = .{
        .viewport = .{ .x = 0, .y = 0, .width = 50, .height = 50 },
        .offset = .zero,
        .content = .{ .width = 50, .height = 200 },
    } };
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, region);
    try list.append(gpa, region);
    try list.append(gpa, .{ .pop_scroll = {} });
    try list.append(gpa, .{ .pop_scroll = {} });
    try list.append(gpa, region);
    try list.append(gpa, .{ .pop_scroll = {} });
    const tree = try testBuild(arena_state.allocator(), list);

    const first = tree.root.children[0];
    const nested = first.children[0].children[0];
    const last = tree.root.children[1];
    try std.testing.expectEqualStrings("0", first.attrs[0].value);
    try std.testing.expectEqualStrings("1", nested.attrs[0].value);
    try std.testing.expectEqualStrings("2", last.attrs[0].value);
}

test "vdom: the image hash follows the bytes, not the buffer that holds them" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var a_bytes = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01 };
    var b_bytes = a_bytes;
    var a = image_mod.Image.fromBytes(&a_bytes, 10, 10);
    var b = image_mod.Image.fromBytes(&b_bytes, 10, 10);
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .image = .{ .image = &a, .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 } } });
    try list.append(gpa, .{ .image = .{ .image = &b, .rect = .{ .x = 0, .y = 0, .width = 2, .height = 2 } } });
    const same = try testBuild(arena_state.allocator(), list);
    try std.testing.expect(same.root.children[0].src_hash != 0);
    try std.testing.expectEqual(same.root.children[0].src_hash, same.root.children[1].src_hash);

    b_bytes[9] = 0x02;
    const changed = try testBuild(arena_state.allocator(), list);
    try std.testing.expect(changed.root.children[0].src_hash != changed.root.children[1].src_hash);
}

test "vdom: a font family comes from the font bytes, so two loads of one file share it" {
    const gpa = std.testing.allocator;
    var a = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer a.deinit(gpa);
    var b = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer b.deinit(gpa);
    var fam_a: [family_len]u8 = undefined;
    var fam_b: [family_len]u8 = undefined;
    // A literal, so a change in the hash or a target that hashes differently fails here.
    try std.testing.expectEqualStrings("pf-0b107d216918b3e5", fontFamily(&fam_a, &a));
    try std.testing.expectEqualStrings(fontFamily(&fam_a, &a), fontFamily(&fam_b, &b));
}

const test_stops = [_]display_list.GradientStop{
    .{ .offset = 0, .color = geometry.Color.rgb(1, 0, 0) },
    .{ .offset = 1, .color = geometry.Color.rgb(0, 0, 1) },
};

test "vdom: a gradient rrect is one div with a class whose rule has the linear gradient" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .rrect = .{
        .rect = .{ .x = 10, .y = 20, .width = 30, .height = 40 },
        .radius = 4,
        .color = geometry.Color.rgb(0, 1, 0),
        .gradient = .{ .stops = &test_stops },
    } });
    const tree = try testBuild(arena_state.allocator(), list);
    try std.testing.expectEqual(@as(usize, 1), tree.root.children.len);
    const node = tree.root.children[0];
    // The color is not drawn, and an element style would hide the class rule.
    try std.testing.expectEqualStrings("position:absolute;left:0.625rem;top:1.25rem;width:1.875rem;height:2.5rem;border-radius:0.25rem", node.style);
    try std.testing.expectEqual(@as(usize, 1), node.attrs.len);
    const cls = node.attrs[0].value;
    try std.testing.expect(std.mem.startsWith(u8, cls, "pb-"));
    try std.testing.expectEqual(@as(usize, 1), tree.rules.len);
    var want: [160]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&want, ".{s}{{background-image:linear-gradient(180deg,rgba(255,0,0,1) 0%,rgba(0,0,255,1) 100%)}}", .{cls}),
        tree.rules[0].css,
    );
}

test "vdom: two equal gradients share a class and one rule, another angle gets its own" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    const other_stops = test_stops;
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 0, .y = 0, .width = 8, .height = 8 }, .radius = 0, .color = .{}, .gradient = .{ .stops = &test_stops } } });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 0, .y = 8, .width = 8, .height = 8 }, .radius = 0, .color = .{}, .gradient = .{ .stops = &other_stops } } });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 0, .y = 16, .width = 8, .height = 8 }, .radius = 0, .color = .{}, .gradient = .{ .angle = 90, .stops = &test_stops } } });
    const tree = try testBuild(arena_state.allocator(), list);
    const a = tree.root.children[0].attrs[0].value;
    const b = tree.root.children[1].attrs[0].value;
    const c = tree.root.children[2].attrs[0].value;
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(!std.mem.eql(u8, a, c));
    try std.testing.expectEqual(@as(usize, 2), tree.rules.len);
    try std.testing.expect(std.mem.indexOf(u8, tree.rules[1].css, "linear-gradient(90deg,") != null);
}

test "vdom: corners write a four value border radius in the class rule and none in the style" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .rrect = .{
        .rect = .{ .x = 0, .y = 0, .width = 32, .height = 32 },
        .radius = 4,
        .color = geometry.Color.rgb(1, 0, 0),
        .corners = .{ .tl = 0, .tr = 2, .br = 4, .bl = 6 },
        .hover_color = geometry.Color.rgb(0, 1, 0),
    } });
    const tree = try testBuild(arena_state.allocator(), list);
    const node = tree.root.children[0];
    try std.testing.expectEqualStrings("position:absolute;left:0;top:0;width:2rem;height:2rem;background:rgba(255,0,0,1)", node.style);
    const cls = node.attrs[0].value;
    var want: [192]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&want, ".{0s}{{border-radius:0 0.125rem 0.25rem 0.375rem}}.{0s}:hover{{background:rgba(0,255,0,1) !important}}.{0s}{{cursor:pointer}}", .{cls}),
        tree.rules[0].css,
    );
}

test "vdom: a stroke ignores the gradient and keeps its solid border" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .rrect = .{
        .rect = .{ .x = 0, .y = 0, .width = 16, .height = 16 },
        .radius = 0,
        .color = geometry.Color.rgb(1, 0, 0),
        .stroke_width = 2,
        .gradient = .{ .stops = &test_stops },
    } });
    const tree = try testBuild(arena_state.allocator(), list);
    const node = tree.root.children[0];
    try std.testing.expect(std.mem.indexOf(u8, node.style, "border:0.125rem solid rgba(255,0,0,1)") != null);
    try std.testing.expectEqual(@as(usize, 0), node.attrs.len);
    try std.testing.expectEqual(@as(usize, 0), tree.rules.len);
}

const test_shadow: display_list.Shadow = .{
    .rect = .{ .x = 16, .y = 32, .width = 64, .height = 48 },
    .radius = 8,
    .offset = .{ .x = 0, .y = 4 },
    .blur = 8,
    .spread = 2,
    .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.3 },
};

test "vdom: a shadow is a div the size of its rect before the surface, with a box shadow rule" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .shadow = test_shadow });
    try list.append(gpa, .{ .rrect = .{ .rect = test_shadow.rect, .radius = 8, .color = geometry.Color.rgb(1, 1, 1) } });
    const tree = try testBuild(arena_state.allocator(), list);
    try std.testing.expectEqual(@as(usize, 2), tree.root.children.len);
    const node = tree.root.children[0];
    try std.testing.expectEqualStrings("position:absolute;left:1rem;top:2rem;width:4rem;height:3rem;border-radius:0.5rem", node.style);
    const cls = node.attrs[0].value;
    try std.testing.expect(std.mem.startsWith(u8, cls, "pb-"));
    try std.testing.expectEqual(@as(usize, 1), tree.rules.len);
    var want: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&want, ".{s}{{box-shadow:0 0.25rem 0.5rem 0.125rem rgba(0,0,0,0.3);pointer-events:none}}", .{cls}),
        tree.rules[0].css,
    );
    try std.testing.expect(std.mem.indexOf(u8, tree.root.children[1].style, "background:rgba(255,255,255,1)") != null);
}

test "vdom: equal shadows share one rule, and offset, blur, spread and color each make a new one" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    var moved = test_shadow;
    moved.rect.y += 100;
    var dx = test_shadow;
    dx.offset.x = 1;
    var blur = test_shadow;
    blur.blur = 9;
    var spread = test_shadow;
    spread.spread = 0;
    var color = test_shadow;
    color.color.a = 0.5;
    for ([_]display_list.Shadow{ test_shadow, moved, dx, blur, spread, color }) |s| try list.append(gpa, .{ .shadow = s });
    const tree = try testBuild(arena_state.allocator(), list);
    const kids = tree.root.children;
    try std.testing.expectEqualStrings(kids[0].attrs[0].value, kids[1].attrs[0].value);
    for (kids[2..], 2..) |a, i| {
        for (kids[0..i]) |b| try std.testing.expect(!std.mem.eql(u8, a.attrs[0].value, b.attrs[0].value));
    }
    try std.testing.expectEqual(@as(usize, 5), tree.rules.len);
}

test "vdom: a backdrop blur is a div with the blur and the tint in its class rule" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .backdrop_blur = .{
        .rect = .{ .x = 16, .y = 32, .width = 64, .height = 48 },
        .radius = 8,
        .sigma = 12,
        .tint = .{ .r = 1, .g = 1, .b = 1, .a = 0.2 },
    } });
    const tree = try testBuild(arena_state.allocator(), list);
    const node = tree.root.children[0];
    try std.testing.expectEqualStrings("position:absolute;left:1rem;top:2rem;width:4rem;height:3rem;border-radius:0.5rem", node.style);
    const cls = node.attrs[0].value;
    try std.testing.expectEqual(@as(usize, 1), tree.rules.len);
    var want: [192]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&want, ".{s}{{backdrop-filter:blur(0.75rem);-webkit-backdrop-filter:blur(0.75rem);background:rgba(255,255,255,0.2);pointer-events:none}}", .{cls}),
        tree.rules[0].css,
    );
}

test "vdom: a backdrop blur with corners puts them in its class rule" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var list: display_list.DisplayList = .{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .backdrop_blur = .{
        .rect = .{ .x = 16, .y = 32, .width = 64, .height = 48 },
        .radius = 8,
        .sigma = 12,
        .tint = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .corners = .{ .tl = 0, .tr = 8, .br = 8, .bl = 0 },
    } });
    const tree = try testBuild(arena_state.allocator(), list);
    const node = tree.root.children[0];
    try std.testing.expectEqualStrings("position:absolute;left:1rem;top:2rem;width:4rem;height:3rem", node.style);
    var want: [192]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&want, ".{s}{{border-radius:0 0.5rem 0.5rem 0;backdrop-filter:blur(0.75rem);-webkit-backdrop-filter:blur(0.75rem);background:rgba(0,0,0,0);pointer-events:none}}", .{node.attrs[0].value}),
        tree.rules[0].css,
    );
}
