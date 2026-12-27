const std = @import("std");
const builtin = @import("builtin");
const prism = @import("prism");
const hal = prism.hal;
const dl = @import("../display_list.zig");
const geom = @import("../geometry.zig");
const text = @import("../text.zig");
const GlyphAtlas = @import("glyph_atlas.zig");
const image_mod = @import("../image/Image.zig");
const icon_builtin = @import("../icon/builtin.zig");
const icon_stroke = @import("../icon/stroke.zig");
const raster = @import("../text/raster.zig");

const vs_src = @embedFile("../shaders/rrect.vert.glsl");
const fs_src = @embedFile("../shaders/rrect.frag.glsl");
const text_vs_src = @embedFile("../shaders/text.vert.glsl");
const text_fs_src = @embedFile("../shaders/text.frag.glsl");
const image_fs_src = @embedFile("../shaders/image.frag.glsl");
const blur_vs_src = @embedFile("../shaders/blur.vert.glsl");
const blur_fs_src = @embedFile("../shaders/blur.frag.glsl");
const FaultSink = @import("../FaultSink.zig");
const damage = @import("damage.zig");

/// The taps on each side of a blur pass. A wider blur spaces them out.
const blur_taps: f32 = 7;

/// tan(12 degrees): how far an italic glyph leans for each pixel above the baseline.
const italic_slant: f32 = 0.2126;

const Vtx = extern struct {
    x: f32,
    y: f32,
    lx: f32,
    ly: f32,
    hx: f32,
    hy: f32,
    r: f32,
    sw: f32,
    cr: f32,
    cg: f32,
    cb: f32,
    ca: f32,
    // Corner radii. The software driver takes 16 scalar inputs at most and
    // this vertex has 16, so a gradient goes in the vertex colors.
    tl: f32,
    tr: f32,
    br: f32,
    bl: f32,
};

/// Text vertex: clip-space position, atlas UV, and per-glyph color.
/// Stride 32 bytes: aPos@0(vec2), aUV@8(vec2), aColor@16(vec4).
const TVtx = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
};

fn attrFormat(n: u8) hal.Format {
    return switch (n) {
        2 => .r32g32_float,
        4 => .r32g32b32a32_float,
        else => .r32g32b32_float,
    };
}

fn attrOffset(name: []const u8) u32 {
    if (std.mem.eql(u8, name, "aPos")) return 0;
    if (std.mem.eql(u8, name, "aLocal")) return 8;
    if (std.mem.eql(u8, name, "aParams")) return 16;
    if (std.mem.eql(u8, name, "aCorners")) return 48;
    return 32; // aColor
}

/// Blur vertex. It has its own pipeline because the rect vertex is at the
/// 16 scalar input limit of the software driver. This one is at it too.
const BVtx = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    lx: f32,
    ly: f32,
    // Half size of the mask, the sigma in taps and the taps on each side.
    hx: f32,
    hy: f32,
    sigma: f32,
    taps: f32,
    // UV step of one tap.
    su: f32,
    sv: f32,
    // Mask corner radii.
    tl: f32,
    tr: f32,
    br: f32,
    bl: f32,
};

fn blurAttrOffset(name: []const u8) u32 {
    if (std.mem.eql(u8, name, "aPos")) return @offsetOf(BVtx, "x");
    if (std.mem.eql(u8, name, "aUV")) return @offsetOf(BVtx, "u");
    if (std.mem.eql(u8, name, "aLocal")) return @offsetOf(BVtx, "lx");
    if (std.mem.eql(u8, name, "aBox")) return @offsetOf(BVtx, "hx");
    if (std.mem.eql(u8, name, "aStep")) return @offsetOf(BVtx, "su");
    return @offsetOf(BVtx, "tl"); // aCorners
}

fn textAttrOffset(name: []const u8) u32 {
    if (std.mem.eql(u8, name, "aPos")) return 0;
    if (std.mem.eql(u8, name, "aUV")) return 8;
    return 16; // aColor
}

// Map a device pixel to clip space. The frontend uses a non-GL, top-left origin
// (py=0 is the top). A GL framebuffer is bottom-left origin, and an offscreen
// image target reads back the same way (the `glReadPixels` convention): there is
// no top-left offscreen case. `flip_y` decides which side cancels the mismatch.
// True flips the mapping here so top-left frontend content lands upright in the
// buffer, which is what `App.run`'s on-screen surface does and what
// `tui_pixels.zig`'s offscreen surface does too. False leaves the mapping
// unflipped and pushes the correction onto the reader instead, which is the path
// `testing.zig` takes: it inverts the row it checks at its image and text
// goldens.
fn toClip(px: f32, py: f32, vp: geom.PhysicalSize, flip_y: bool) [2]f32 {
    const y = if (flip_y) py / vp.height * 2.0 - 1.0 else 1.0 - py / vp.height * 2.0;
    return .{ px / vp.width * 2.0 - 1.0, y };
}

/// Which pipeline consumes a draw, and therefore which vertex array it indexes.
/// `.text` and `.image` share the TVtx array because a glyph quad and an image
/// quad have the same vertex layout.
const DrawKind = enum { rect, text, image };

/// One draw, recorded in display-list order. The frontend paints back to front,
/// so a draw must never be reordered past another: a wallpaper image emitted
/// before a bar has to reach the target before the bar, and a dock icon emitted
/// after its background has to reach it after.
const Draw = struct {
    kind: DrawKind,
    scissor: ?hal.ScissorRect,
    start: u32,
    count: u32,
    /// Bound for an `.image` draw. A `.text` draw binds the glyph atlas instead
    /// and a `.rect` draw samples nothing.
    texture: ?*hal.Resource = null,
};

/// Collects a frame's geometry into two vertex arrays and records the draws that
/// consume them, keeping display-list order. A run of consecutive same-kind
/// primitives becomes ONE draw; the run closes when the kind changes, when the
/// scissor changes, or at an image (which needs its own texture bind).
const Batcher = struct {
    gpa: std.mem.Allocator,
    verts: std.ArrayList(Vtx) = .empty,
    tverts: std.ArrayList(TVtx) = .empty,
    draws: std.ArrayList(Draw) = .empty,
    scissor: ?hal.ScissorRect = null,
    /// The kind of the open run, or null when no run is open. Never `.image`:
    /// an image is recorded immediately by `appendImage`.
    open: ?DrawKind = null,
    open_start: u32 = 0,

    const Error = std.mem.Allocator.Error;

    fn deinit(self: *Batcher) void {
        self.verts.deinit(self.gpa);
        self.tverts.deinit(self.gpa);
        self.draws.deinit(self.gpa);
    }

    /// The current end of the vertex array that `kind` indexes.
    fn mark(self: *const Batcher, kind: DrawKind) u32 {
        return switch (kind) {
            .rect => @intCast(self.verts.items.len),
            .text, .image => @intCast(self.tverts.items.len),
        };
    }

    /// Close the open run, recording a draw when it produced vertices. A run that
    /// produced none (a text run of whitespace only) records nothing.
    fn flush(self: *Batcher) Error!void {
        const kind = self.open orelse return;
        self.open = null;
        const end = self.mark(kind);
        if (end == self.open_start) return;
        try self.draws.append(self.gpa, .{
            .kind = kind,
            .scissor = self.scissor,
            .start = self.open_start,
            .count = end - self.open_start,
        });
    }

    /// Open a run of `kind`, or continue the one already open. The caller appends
    /// its vertices after this returns.
    fn begin(self: *Batcher, kind: DrawKind) Error!void {
        if (self.open) |open| {
            if (open == kind) return;
            try self.flush();
        }
        self.open = kind;
        self.open_start = self.mark(kind);
    }

    /// Record a single image quad as its own draw. Images cannot share a draw
    /// because each one binds a different texture.
    fn appendImage(self: *Batcher, tex: *hal.Resource, quad: [6]TVtx) Error!void {
        try self.flush();
        const start: u32 = @intCast(self.tverts.items.len);
        try self.tverts.appendSlice(self.gpa, &quad);
        try self.draws.append(self.gpa, .{
            .kind = .image,
            .scissor = self.scissor,
            .start = start,
            .count = 6,
            .texture = tex,
        });
    }

    /// Set the scissor for later draws. Closes the open run so draws already
    /// recorded keep the scissor they were built under.
    fn setScissor(self: *Batcher, rect: ?hal.ScissorRect) Error!void {
        if (std.meta.eql(self.scissor, rect)) return;
        try self.flush();
        self.scissor = rect;
    }

    /// Forget the submitted geometry. The scissor stays for later draws.
    fn reset(self: *Batcher) void {
        std.debug.assert(self.open == null);
        self.verts.clearRetainingCapacity();
        self.tverts.clearRetainingCapacity();
        self.draws.clearRetainingCapacity();
    }

    fn clipGeometry(self: *Batcher, viewport: geom.PhysicalSize, flip_y: bool) !void {
        for (self.draws.items) |draw| {
            if (draw.scissor != null) break;
        } else return;

        var rects: std.ArrayList(Vtx) = .empty;
        errdefer rects.deinit(self.gpa);
        var textured: std.ArrayList(TVtx) = .empty;
        errdefer textured.deinit(self.gpa);
        for (self.draws.items) |*draw| {
            const start = draw.start;
            const end = start + draw.count;
            switch (draw.kind) {
                .rect => {
                    draw.start = @intCast(rects.items.len);
                    try appendClipped(Vtx, self.gpa, &rects, self.verts.items[start..end], draw.scissor, viewport, flip_y);
                    draw.count = @as(u32, @intCast(rects.items.len)) - draw.start;
                },
                .text, .image => {
                    draw.start = @intCast(textured.items.len);
                    try appendClipped(TVtx, self.gpa, &textured, self.tverts.items[start..end], draw.scissor, viewport, flip_y);
                    draw.count = @as(u32, @intCast(textured.items.len)) - draw.start;
                },
            }
        }
        self.verts.deinit(self.gpa);
        self.tverts.deinit(self.gpa);
        self.verts = rects;
        self.tverts = textured;
    }
};

/// Clip in the same coordinate space as the submitted vertices so clipping
/// stays consistent on devices with different scissor and framebuffer origins.
/// Interpolating the attributes preserves glyph UVs and rounded rectangle
/// coordinates along the newly cut edges.
fn appendClipped(comptime Vertex: type, gpa: std.mem.Allocator, out: *std.ArrayList(Vertex), vertices: []const Vertex, scissor: ?hal.ScissorRect, viewport: geom.PhysicalSize, flip_y: bool) !void {
    const rect = scissor orelse return out.appendSlice(gpa, vertices);
    if (rect.width == 0 or rect.height == 0) return;
    const x: f32 = @floatFromInt(rect.x);
    const y: f32 = @floatFromInt(rect.y);
    const start = toClip(x, y, viewport, flip_y);
    const end = toClip(x + @as(f32, @floatFromInt(rect.width)), y + @as(f32, @floatFromInt(rect.height)), viewport, flip_y);
    const bounds = [4]f32{ start[0], end[0], @min(start[1], end[1]), @max(start[1], end[1]) };
    var offset: usize = 0;
    while (offset < vertices.len) : (offset += 3) {
        const triangle = vertices[offset..][0..3];
        const min_x = @min(triangle[0].x, triangle[1].x, triangle[2].x);
        const max_x = @max(triangle[0].x, triangle[1].x, triangle[2].x);
        const min_y = @min(triangle[0].y, triangle[1].y, triangle[2].y);
        const max_y = @max(triangle[0].y, triangle[1].y, triangle[2].y);
        if (max_x <= bounds[0] or min_x >= bounds[1] or max_y <= bounds[2] or min_y >= bounds[3]) continue;
        if (min_x >= bounds[0] and max_x <= bounds[1] and min_y >= bounds[2] and max_y <= bounds[3]) {
            try out.appendSlice(gpa, triangle);
            continue;
        }

        // A triangle clipped by four planes can have at most seven vertices.
        var buffers: [2][8]Vertex = undefined;
        @memcpy(buffers[0][0..3], triangle);
        var count: usize = 3;
        for (bounds, 0..) |edge, side| {
            if (count < 3) break;
            const input = buffers[side % 2][0..count];
            const output = &buffers[(side + 1) % 2];
            count = 0;
            var previous = input[input.len - 1];
            var previous_pos = if (side < 2) previous.x else previous.y;
            var previous_inside = if (side % 2 == 0) previous_pos >= edge else previous_pos <= edge;
            for (input) |current| {
                const pos = if (side < 2) current.x else current.y;
                const inside = if (side % 2 == 0) pos >= edge else pos <= edge;
                if (inside != previous_inside) {
                    const t = (edge - previous_pos) / (pos - previous_pos);
                    var point: Vertex = undefined;
                    inline for (@typeInfo(Vertex).@"struct".field_names) |name| {
                        const a = @field(previous, name);
                        @field(point, name) = a + t * (@field(current, name) - a);
                    }
                    if (side < 2) point.x = edge else point.y = edge;
                    output[count] = point;
                    count += 1;
                }
                if (inside) {
                    output[count] = current;
                    count += 1;
                }
                previous = current;
                previous_pos = pos;
                previous_inside = inside;
            }
        }
        if (count < 3) continue;
        const polygon = buffers[0][0..count];
        for (1..count - 1) |index| {
            try out.appendSlice(gpa, &.{ polygon[0], polygon[index], polygon[index + 1] });
        }
    }
}

/// The scissor for `rect` in framebuffer pixels, with `off` (the open scroll
/// offset) taken out, exactly as `appendQuad` takes it out of a rect's vertices.
/// A rectangle wholly off the left or top edge becomes an empty scissor rather
/// than a negative extent.
fn scissorFor(rect: geom.PhysicalRect, off: geom.PhysicalOffset, viewport: geom.PhysicalSize) hal.ScissorRect {
    if (!std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or
        std.math.isNan(rect.width) or std.math.isNan(rect.height) or
        !std.math.isFinite(off.x) or !std.math.isFinite(off.y) or
        rect.width <= 0 or rect.height <= 0)
    {
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    }
    const x0 = std.math.clamp(rect.x - off.x, 0, viewport.width);
    const y0 = std.math.clamp(rect.y - off.y, 0, viewport.height);
    const x1 = std.math.clamp(rect.x - off.x + rect.width, x0, viewport.width);
    const y1 = std.math.clamp(rect.y - off.y + rect.height, y0, viewport.height);
    return .{
        .x = @intFromFloat(x0),
        .y = @intFromFloat(y0),
        .width = @intFromFloat(x1 - x0),
        .height = @intFromFloat(y1 - y0),
    };
}

/// The overlap of two scissors, or `b` when nothing is clipping yet. A nested
/// clip can only ever narrow its parent, never widen it.
fn intersectScissor(a: ?hal.ScissorRect, b: hal.ScissorRect) hal.ScissorRect {
    const outer = a orelse return b;
    const x0 = @max(outer.x, b.x);
    const y0 = @max(outer.y, b.y);
    const x1 = @min(outer.x + @as(i32, @intCast(outer.width)), b.x + @as(i32, @intCast(b.width)));
    const y1 = @min(outer.y + @as(i32, @intCast(outer.height)), b.y + @as(i32, @intCast(b.height)));
    return .{
        .x = x0,
        .y = y0,
        .width = if (x1 > x0) @intCast(x1 - x0) else 0,
        .height = if (y1 > y0) @intCast(y1 - y0) else 0,
    };
}

fn appendQuad(verts: *std.ArrayList(Vtx), gpa: std.mem.Allocator, r: dl.RRect, vp: geom.PhysicalSize, flip_y: bool, off: geom.PhysicalOffset) !void {
    // A negative width selects the shadow path in the shader.
    std.debug.assert(r.stroke_width >= 0);
    const hx = r.rect.width / 2.0;
    const hy = r.rect.height / 2.0;
    const cx = r.rect.x + hx - off.x;
    const cy = r.rect.y + hy - off.y;
    const local = [4][2]f32{ .{ -hx, -hy }, .{ hx, -hy }, .{ hx, hy }, .{ -hx, hy } };
    const k = r.corners orelse dl.CornerRadii{ .tl = r.radius, .tr = r.radius, .br = r.radius, .bl = r.radius };
    var colors: [4]geom.Color = @splat(r.color);
    if (r.stroke_width <= 0) if (r.gradient) |g| {
        std.debug.assert(g.stops.len == 2);
        // A linear gradient is linear in position, so the interpolated vertex
        // colors draw it exactly. CSS angles start at the top and turn
        // clockwise, and local y points down. The half length puts the far
        // corners on the end stops, as CSS does.
        const rad = std.math.degreesToRadians(g.angle);
        const dx = @sin(rad);
        const dy = -@cos(rad);
        const half = @abs(hx * dx) + @abs(hy * dy);
        for (&colors, local) |*c, l| {
            const t = if (half > 0) (l[0] * dx + l[1] * dy) / half * 0.5 + 0.5 else 0.5;
            c.* = geom.Color.mix(g.stops[0].color, g.stops[1].color, std.math.clamp(t, 0, 1));
        }
    };
    var v: [4]Vtx = undefined;
    for (0..4) |i| {
        const lx = local[i][0];
        const ly = local[i][1];
        const clip = toClip(cx + lx, cy + ly, vp, flip_y);
        const c = colors[i];
        v[i] = .{ .x = clip[0], .y = clip[1], .lx = lx, .ly = ly, .hx = hx, .hy = hy, .r = r.radius, .sw = r.stroke_width, .cr = c.r, .cg = c.g, .cb = c.b, .ca = c.a, .tl = k.tl, .tr = k.tr, .br = k.br, .bl = k.bl };
    }
    const idx = [6]usize{ 0, 1, 2, 0, 2, 3 };
    for (idx) |i| try verts.append(gpa, v[i]);
}

/// A shadow goes through the rect pipeline as a quad grown by the blur. Its
/// stroke width is the negative blur, which selects the soft edge in the shader.
/// The corners carry the offset, spread and radius of the surface, which the
/// shader cuts out. This keeps the vertex at the 16 scalar inputs the software
/// driver accepts.
fn appendShadowQuad(verts: *std.ArrayList(Vtx), gpa: std.mem.Allocator, s: dl.Shadow, vp: geom.PhysicalSize, flip_y: bool, off: geom.PhysicalOffset) !void {
    const hx = @max(s.rect.width / 2.0 + s.spread, 0);
    const hy = @max(s.rect.height / 2.0 + s.spread, 0);
    const radius = @max(s.radius + s.spread, 0);
    // A blur of half a pixel keeps a hard shadow on the shadow path with an
    // anti aliased edge.
    const blur = @max(s.blur, 0.5);
    const cx = s.rect.x + s.rect.width / 2.0 + s.offset.x - off.x;
    const cy = s.rect.y + s.rect.height / 2.0 + s.offset.y - off.y;
    const ex = hx + blur;
    const ey = hy + blur;
    const local = [4][2]f32{ .{ -ex, -ey }, .{ ex, -ey }, .{ ex, ey }, .{ -ex, ey } };
    const c = s.color;
    var v: [4]Vtx = undefined;
    for (&v, local) |*out, l| {
        const clip = toClip(cx + l[0], cy + l[1], vp, flip_y);
        out.* = .{ .x = clip[0], .y = clip[1], .lx = l[0], .ly = l[1], .hx = hx, .hy = hy, .r = radius, .sw = -blur, .cr = c.r, .cg = c.g, .cb = c.b, .ca = c.a, .tl = s.offset.x, .tr = s.offset.y, .br = s.spread, .bl = @max(s.radius, 0) };
    }
    const idx = [6]usize{ 0, 1, 2, 0, 2, 3 };
    for (idx) |i| try verts.append(gpa, v[i]);
}

/// The number of frames an image texture stays after its last draw. A short
/// gap, such as one frame with the image hidden, then does not upload it again.
const image_keep_frames = 4;

pub const PrismBackend = struct {
    gpa: std.mem.Allocator,
    device: prism.Device,
    vs: *hal.ShaderModule,
    fs: *hal.ShaderModule,
    pipeline: *hal.Pipeline,
    atlas: GlyphAtlas,
    text_vs: *hal.ShaderModule,
    text_fs: *hal.ShaderModule,
    text_pipeline: *hal.Pipeline,
    /// The SPIR-V binding for the atlas sampler. The GLSL compiler assigns the
    /// first sampler2D at binding 2 (bindings 0 and 1 are reserved for UBO blocks).
    text_sampler_binding: u32,
    image_fs: *hal.ShaderModule,
    image_pipeline: *hal.Pipeline,
    image_sampler_binding: u32,
    image_textures: std.AutoHashMapUnmanaged(usize, ImageTexture) = .empty,
    /// Counts calls to `render`. Each image texture keeps the frame of its last draw.
    frame: u64 = 0,
    blur_vs: *hal.ShaderModule,
    blur_fs: *hal.ShaderModule,
    /// Writes a horizontal pass into a texture without blending.
    blur_pass_pipeline: *hal.Pipeline,
    /// Blends the vertical pass onto the target.
    blur_pipeline: *hal.Pipeline,
    blur_sampler_binding: u32,
    /// Blur behind a `backdrop_blur`. When false, or after the target could
    /// not be read back, only its tint is drawn.
    blur: bool = true,
    /// Gets `blur_unsupported` once when the target cannot be read back.
    sink: ?*FaultSink = null,
    /// Flip Y in the clip-space transform. A GL framebuffer is bottom-left origin,
    /// the same `glReadPixels` convention whether it is on screen or an offscreen
    /// image target: there is no origin difference between the two to key off of.
    /// True cancels that at draw time, which is what `App.run` does for its
    /// on-screen surface and what `tui_pixels.zig` does for its offscreen one.
    /// False (the default) leaves the buffer bottom-origin and pushes the
    /// correction onto whoever reads it back; `testing.zig` takes that path and
    /// inverts the row it checks at its image and text goldens instead.
    flip_y: bool = false,
    /// Set by a host that keeps the target from one frame to the next.
    retain: ?Retain = null,

    /// `render` writes one footprint for each primitive to `footprints`, then
    /// asks `damage` for the pixels that change. When the list has no backdrop
    /// blur, only those pixels are cleared and drawn, and the other pixels keep
    /// the previous frame. A blur reads the target, so a list with a blur draws
    /// all pixels.
    pub const Retain = struct {
        footprints: *std.ArrayList(damage.Footprint),
        ctx: *anyopaque,
        /// The box of pixels that change, or null when no pixel changes.
        damage: *const fn (ctx: *anyopaque, footprints: []const damage.Footprint) ?damage.Box,
    };

    pub fn init(device: prism.Device, gpa: std.mem.Allocator) !PrismBackend {
        var cvs = try prism.glsl.compileForStageWithLayout(gpa, vs_src, .vertex);
        defer cvs.deinit(gpa);
        const fs_spirv = try prism.glsl.compileForStage(gpa, fs_src, .fragment);
        defer gpa.free(fs_spirv);

        const vs = try device.createShaderModule(.{ .stage = .vertex, .code = cvs.spirv });
        errdefer device.destroyShaderModule(vs);
        const fs = try device.createShaderModule(.{ .stage = .fragment, .code = fs_spirv });
        errdefer device.destroyShaderModule(fs);

        var attrs: [8]hal.VertexAttribute = undefined;
        std.debug.assert(cvs.attributes.len <= attrs.len);
        for (cvs.attributes, 0..) |a, i| {
            attrs[i] = .{ .location = a.location, .format = attrFormat(a.components), .offset = attrOffset(a.name) };
        }

        // TODO(target-format): the offscreen/golden path renders into rgba8_unorm, but the
        // window surface (App.run) is created as xrgb8888. Thread the RenderTarget's format
        // in here and match it before trusting run-hello visually (blocked on visual verify,
        // which itself waits on the wayland.zig keymap-fd fix).
        const pipeline = try device.createPipeline(.{
            .vertex = vs,
            .fragment = fs,
            .vertex_layout = .{ .stride = @sizeOf(Vtx), .attributes = attrs[0..cvs.attributes.len] },
            .color_format = .rgba8_unorm,
            .blend = .{
                .enable = true,
                .src_color = .src_alpha,
                .dst_color = .one_minus_src_alpha,
                .src_alpha = .one,
                .dst_alpha = .one_minus_src_alpha,
            },
        });
        errdefer device.destroyPipeline(pipeline);

        // Text pipeline: compile the text vertex shader with layout to recover attribute
        // locations, compile the text fragment shader to get the sampler binding.
        var text_cvs = try prism.glsl.compileForStageWithLayout(gpa, text_vs_src, .vertex);
        defer text_cvs.deinit(gpa);
        var text_cfs = try prism.glsl.compileForStageWithLayout(gpa, text_fs_src, .fragment);
        defer text_cfs.deinit(gpa);

        const text_vs = try device.createShaderModule(.{ .stage = .vertex, .code = text_cvs.spirv });
        errdefer device.destroyShaderModule(text_vs);
        const text_fs = try device.createShaderModule(.{ .stage = .fragment, .code = text_cfs.spirv });
        errdefer device.destroyShaderModule(text_fs);

        var text_attrs: [8]hal.VertexAttribute = undefined;
        std.debug.assert(text_cvs.attributes.len <= text_attrs.len);
        for (text_cvs.attributes, 0..) |a, i| {
            text_attrs[i] = .{ .location = a.location, .format = attrFormat(a.components), .offset = textAttrOffset(a.name) };
        }

        const text_pipeline = try device.createPipeline(.{
            .vertex = text_vs,
            .fragment = text_fs,
            .vertex_layout = .{ .stride = @sizeOf(TVtx), .attributes = text_attrs[0..text_cvs.attributes.len] },
            .color_format = .rgba8_unorm,
            .blend = .{
                .enable = true,
                .src_color = .src_alpha,
                .dst_color = .one_minus_src_alpha,
                .src_alpha = .one,
                .dst_alpha = .one_minus_src_alpha,
            },
        });
        errdefer device.destroyPipeline(text_pipeline);

        // The GLSL compiler assigns the first sampler2D at binding 2 (bindings 0/1
        // are reserved for default UBO blocks). Record it so render() can pass the
        // correct binding to bindTexture.
        const sampler_binding: u32 = if (text_cfs.samplers.len > 0) text_cfs.samplers[0].binding else 2;

        // Image pipeline: reuse the text vertex shader (same TVtx layout / varyings),
        // compile the image fragment shader (samples full RGBA * opacity).
        var image_cfs = try prism.glsl.compileForStageWithLayout(gpa, image_fs_src, .fragment);
        defer image_cfs.deinit(gpa);

        const image_fs = try device.createShaderModule(.{ .stage = .fragment, .code = image_cfs.spirv });
        errdefer device.destroyShaderModule(image_fs);

        const image_pipeline = try device.createPipeline(.{
            .vertex = text_vs,
            .fragment = image_fs,
            .vertex_layout = .{ .stride = @sizeOf(TVtx), .attributes = text_attrs[0..text_cvs.attributes.len] },
            .color_format = .rgba8_unorm,
            .blend = .{
                .enable = true,
                .src_color = .src_alpha,
                .dst_color = .one_minus_src_alpha,
                .src_alpha = .one,
                .dst_alpha = .one_minus_src_alpha,
            },
        });
        errdefer device.destroyPipeline(image_pipeline);

        const image_sampler_binding: u32 = if (image_cfs.samplers.len > 0) image_cfs.samplers[0].binding else 2;

        var blur_cvs = try prism.glsl.compileForStageWithLayout(gpa, blur_vs_src, .vertex);
        defer blur_cvs.deinit(gpa);
        var blur_cfs = try prism.glsl.compileForStageWithLayout(gpa, blur_fs_src, .fragment);
        defer blur_cfs.deinit(gpa);
        const blur_vs = try device.createShaderModule(.{ .stage = .vertex, .code = blur_cvs.spirv });
        errdefer device.destroyShaderModule(blur_vs);
        const blur_fs = try device.createShaderModule(.{ .stage = .fragment, .code = blur_cfs.spirv });
        errdefer device.destroyShaderModule(blur_fs);
        var blur_attrs: [8]hal.VertexAttribute = undefined;
        std.debug.assert(blur_cvs.attributes.len <= blur_attrs.len);
        for (blur_cvs.attributes, 0..) |a, i| {
            blur_attrs[i] = .{ .location = a.location, .format = attrFormat(a.components), .offset = blurAttrOffset(a.name) };
        }
        const blur_layout: hal.VertexLayout = .{ .stride = @sizeOf(BVtx), .attributes = blur_attrs[0..blur_cvs.attributes.len] };
        const blur_pass_pipeline = try device.createPipeline(.{
            .vertex = blur_vs,
            .fragment = blur_fs,
            .vertex_layout = blur_layout,
            .color_format = .rgba8_unorm,
        });
        errdefer device.destroyPipeline(blur_pass_pipeline);
        const blur_pipeline = try device.createPipeline(.{
            .vertex = blur_vs,
            .fragment = blur_fs,
            .vertex_layout = blur_layout,
            .color_format = .rgba8_unorm,
            .blend = .{
                .enable = true,
                .src_color = .src_alpha,
                .dst_color = .one_minus_src_alpha,
                .src_alpha = .one,
                .dst_alpha = .one_minus_src_alpha,
            },
        });
        errdefer device.destroyPipeline(blur_pipeline);
        const blur_sampler_binding: u32 = if (blur_cfs.samplers.len > 0) blur_cfs.samplers[0].binding else 2;

        var atlas = try GlyphAtlas.init(device, gpa);
        errdefer atlas.deinit(gpa);

        return .{
            .gpa = gpa,
            .device = device,
            .vs = vs,
            .fs = fs,
            .pipeline = pipeline,
            .atlas = atlas,
            .text_vs = text_vs,
            .text_fs = text_fs,
            .text_pipeline = text_pipeline,
            .text_sampler_binding = sampler_binding,
            .image_fs = image_fs,
            .image_pipeline = image_pipeline,
            .image_sampler_binding = image_sampler_binding,
            .blur_vs = blur_vs,
            .blur_fs = blur_fs,
            .blur_pass_pipeline = blur_pass_pipeline,
            .blur_pipeline = blur_pipeline,
            .blur_sampler_binding = blur_sampler_binding,
        };
    }

    const ImageTexture = struct {
        resource: *hal.Resource,
        last_frame: u64,
    };

    pub fn deinit(self: *PrismBackend) void {
        var it = self.image_textures.valueIterator();
        while (it.next()) |tex| {
            self.device.destroyResource(tex.resource);
        }
        self.image_textures.deinit(self.gpa);
        self.device.destroyPipeline(self.blur_pipeline);
        self.device.destroyPipeline(self.blur_pass_pipeline);
        self.device.destroyShaderModule(self.blur_fs);
        self.device.destroyShaderModule(self.blur_vs);
        self.device.destroyPipeline(self.image_pipeline);
        self.device.destroyShaderModule(self.image_fs);
        self.atlas.deinit(self.gpa);
        self.device.destroyPipeline(self.text_pipeline);
        self.device.destroyShaderModule(self.text_fs);
        self.device.destroyShaderModule(self.text_vs);
        self.device.destroyPipeline(self.pipeline);
        self.device.destroyShaderModule(self.fs);
        self.device.destroyShaderModule(self.vs);
    }

    fn ensureImageTexture(self: *PrismBackend, img: *image_mod.Image) !?*hal.Resource {
        const key = img.cache_id;
        if (self.image_textures.getPtr(key)) |t| {
            t.last_frame = self.frame;
            return t.resource;
        }
        // Decode on demand. On corrupt or unsupported format we soft-skip (return null)
        // rather than propagating an error: a missing image should never crash the frame.
        // PrismBackend has no FaultSink reference in v1, so we skip silently here.
        img.ensureDecoded(self.gpa) catch {
            return null;
        };
        const rgba = img.rgba orelse return null;
        const tex = try self.device.createResource(.{ .image = .{ .width = img.width, .height = img.height, .format = .rgba8_unorm, .usage = .{ .sampled = true } } });
        errdefer self.device.destroyResource(tex);
        const dst = try self.device.mapResource(tex);
        @memcpy(dst[0 .. img.width * img.height * 4], rgba[0 .. img.width * img.height * 4]);
        try self.image_textures.put(self.gpa, key, .{ .resource = tex, .last_frame = self.frame });
        return tex;
    }

    /// Free the textures of images not drawn in the last `image_keep_frames`
    /// frames. An image without an `Image.Cache` gets a new cache id on each
    /// mount, so its old texture is never found again. An image drawn again
    /// after this uploads its pixels again.
    fn evictImageTextures(self: *PrismBackend) void {
        var it = self.image_textures.iterator();
        while (it.next()) |entry| {
            if (self.frame - entry.value_ptr.last_frame < image_keep_frames) continue;
            self.device.destroyResource(entry.value_ptr.resource);
            self.image_textures.removeByPtr(entry.key_ptr);
        }
    }

    /// The atlas entry for `id` at `size` device pixels, expanding the centreline
    /// and rasterizing it on a miss. This lives here rather than in GlyphAtlas
    /// because the atlas must not know what an icon path is: it caches coverage,
    /// whatever produced it.
    fn ensureIcon(self: *PrismBackend, id: icon_builtin.Id, size: geom.PhysicalSize) !GlyphAtlas.Entry {
        const key = GlyphAtlas.Key{
            .kind = .icon,
            // Every built-in mark comes from one table, so the id alone separates
            // them and the owner slot stays free for a later per-theme icon set.
            .owner = 0,
            .size_bits = @bitCast(size.width),
            .height_bits = @bitCast(size.height),
            .id = @backingInt(id),
        };
        // Check before stroking: a cache hit must not pay for the expansion.
        if (self.atlas.map.get(key)) |cached| return cached;

        var out = try icon_stroke.expand(self.gpa, icon_builtin.pathFor(id));
        defer out.deinit(self.gpa);
        // The path is authored on the icon grid, so that grid is the unit count
        // the rasterizer scales `size` against. Passing it as the advance too
        // makes the entry's advance the box width, which is what an icon
        // occupies in a row of them.
        var cov = try raster.rasterizeScaled(self.gpa, out, icon_builtin.grid_units, size.width, size.height, icon_builtin.grid_units);
        defer cov.deinit(self.gpa);
        return self.atlas.ensureCoverage(self.gpa, key, cov);
    }

    /// Append the two triangles that draw one atlas bitmap, with its top-left at
    /// `x`, `y` in device pixels and tinted by `color`.
    ///
    /// A glyph, an icon and a mark standing in for a missing glyph are the same
    /// thing here: coverage in one atlas, one pipeline, one tint by vertex
    /// colour. The caller works out where the bitmap goes, which is the only
    /// part that differs between them.
    fn appendCoverageQuad(
        self: *PrismBackend,
        batch: *Batcher,
        entry: GlyphAtlas.Entry,
        x: f32,
        y: f32,
        color: geom.Color,
        viewport: geom.PhysicalSize,
        slant: f32,
        baseline: f32,
    ) !void {
        const w: f32 = @floatFromInt(entry.w);
        const h: f32 = @floatFromInt(entry.h);
        const lean_top = slant * (baseline - y);
        const lean_bottom = slant * (baseline - (y + h));
        const tl = toClip(x + lean_top, y, viewport, self.flip_y);
        const tr = toClip(x + w + lean_top, y, viewport, self.flip_y);
        const br = toClip(x + w + lean_bottom, y + h, viewport, self.flip_y);
        const bl = toClip(x + lean_bottom, y + h, viewport, self.flip_y);
        const cr = color.r;
        const cg = color.g;
        const cb = color.b;
        const ca = color.a;
        // Two triangles (CCW): TL-TR-BR, TL-BR-BL.
        try batch.tverts.append(self.gpa, .{ .x = tl[0], .y = tl[1], .u = entry.u0, .v = entry.v0, .r = cr, .g = cg, .b = cb, .a = ca });
        try batch.tverts.append(self.gpa, .{ .x = tr[0], .y = tr[1], .u = entry.u1, .v = entry.v0, .r = cr, .g = cg, .b = cb, .a = ca });
        try batch.tverts.append(self.gpa, .{ .x = br[0], .y = br[1], .u = entry.u1, .v = entry.v1, .r = cr, .g = cg, .b = cb, .a = ca });
        try batch.tverts.append(self.gpa, .{ .x = tl[0], .y = tl[1], .u = entry.u0, .v = entry.v0, .r = cr, .g = cg, .b = cb, .a = ca });
        try batch.tverts.append(self.gpa, .{ .x = br[0], .y = br[1], .u = entry.u1, .v = entry.v1, .r = cr, .g = cg, .b = cb, .a = ca });
        try batch.tverts.append(self.gpa, .{ .x = bl[0], .y = bl[1], .u = entry.u0, .v = entry.v1, .r = cr, .g = cg, .b = cb, .a = ca });
    }

    /// Rasterize `list` into `target`. The list is walked ONCE and the draws are
    /// emitted in list order, so a primitive covers everything before it and nothing
    /// after it. Consecutive primitives of one kind still share a single draw.
    pub fn render(self: *PrismBackend, ctx: prism.Context, target: *hal.Resource, viewport: geom.PhysicalSize, list: dl.DisplayList, bg: geom.Color) !void {
        self.frame += 1;
        var batch = Batcher{ .gpa = self.gpa };
        defer batch.deinit();
        // The first submit clears the target. A blur submits the draws before it.
        var clear: ?geom.Color = bg;

        var cur_off = geom.PhysicalOffset.zero;
        const Region = struct {
            scissor: ?hal.ScissorRect,
            offset: geom.PhysicalOffset,
        };
        var regions: std.ArrayList(Region) = .empty;
        defer regions.deinit(self.gpa);
        const retain = self.retain;
        if (retain) |r| r.footprints.clearRetainingCapacity();
        for (list.primitives.items) |p| {
            const verts_start = batch.verts.items.len;
            const tverts_start = batch.tverts.items.len;
            const prim_scissor = batch.scissor;
            const prim_off = cur_off;
            var blur_footprint: ?damage.Footprint = null;
            prim: switch (p) {
                .push_clip => |cr| {
                    try regions.append(self.gpa, .{ .scissor = batch.scissor, .offset = cur_off });
                    // The radius is dropped: a rounded scissor needs a clip term in
                    // every fragment shader, and this pass has none. The bounding
                    // rectangle still cuts a child at the boundary.
                    try batch.setScissor(intersectScissor(batch.scissor, scissorFor(cr.rect, cur_off, viewport)));
                },
                .push_scroll => |sr| {
                    try regions.append(self.gpa, .{ .scissor = batch.scissor, .offset = cur_off });
                    const rect = scissorFor(sr.viewport, cur_off, viewport);
                    const full = rect.x == 0 and rect.y == 0 and
                        @as(f32, @floatFromInt(rect.width)) == viewport.width and
                        @as(f32, @floatFromInt(rect.height)) == viewport.height;
                    if (!full) try batch.setScissor(intersectScissor(batch.scissor, rect));
                    cur_off = cur_off.add(sr.offset);
                },
                .pop_scroll, .pop_clip => {
                    const inherited = regions.pop() orelse Region{ .scissor = null, .offset = .zero };
                    try batch.setScissor(inherited.scissor);
                    cur_off = inherited.offset;
                },
                .rrect => |r| {
                    try batch.begin(.rect);
                    try appendQuad(&batch.verts, self.gpa, r, viewport, self.flip_y, cur_off);
                },
                .shadow => |s| {
                    try batch.begin(.rect);
                    try appendShadowQuad(&batch.verts, self.gpa, s, viewport, self.flip_y, cur_off);
                },
                .backdrop_blur => |b| {
                    blur_footprint = .{
                        .box = pixelBox(b.rect, cur_off, prim_scissor, viewport, 1),
                        .offset = cur_off,
                        .reads = if (self.blur and b.sigma > 0) pixelBox(b.rect, cur_off, null, viewport, 3 * b.sigma) else .{},
                    };
                    if (self.blur and b.sigma > 0) {
                        try self.submitBatch(ctx, target, viewport, &batch, clear, null);
                        clear = null;
                        if (!try self.drawBlur(ctx, target, viewport, b, cur_off, batch.scissor)) {
                            self.blur = false;
                            if (self.sink) |sink| sink.report(.blur_unsupported, "the render target cannot be read back, so a backdrop blur draws only its tint");
                        }
                    }
                    if (b.tint.a > 0) {
                        try batch.begin(.rect);
                        try appendQuad(&batch.verts, self.gpa, .{ .rect = b.rect, .radius = b.radius, .color = b.tint, .corners = b.corners }, viewport, self.flip_y, cur_off);
                    }
                },
                .image => |img_prim| {
                    const img: *image_mod.Image = @ptrCast(@alignCast(img_prim.image));
                    const tex = try self.ensureImageTexture(img) orelse break :prim;

                    // Bake the scroll offset in, exactly as appendQuad does for a rect: a
                    // ScrollView paints its child at the unscrolled offset and leaves the
                    // scroll to the backend, so an image inside the region needs the same
                    // shift a rect gets.
                    const r = img_prim.rect;
                    const x0 = r.x - cur_off.x;
                    const y0 = r.y - cur_off.y;
                    const x1 = x0 + r.width;
                    const y1 = y0 + r.height;
                    const tl = toClip(x0, y0, viewport, self.flip_y);
                    const tr = toClip(x1, y0, viewport, self.flip_y);
                    const br = toClip(x1, y1, viewport, self.flip_y);
                    const bl = toClip(x0, y1, viewport, self.flip_y);
                    const op = img_prim.opacity;
                    // Two CCW triangles: TL-TR-BR, TL-BR-BL. The image texture is uploaded
                    // row 0 first, so v=0 selects rgba row 0. V therefore grows downward with
                    // the frontend's top-left screen origin: the top of the quad gets v=0 and
                    // the bottom gets v=1. This matches the glyph atlas, which puts its v0
                    // (the smaller V) at the top of each glyph quad. An inverted V here made
                    // every image render upside down on the window surface.
                    try batch.appendImage(tex, .{
                        .{ .x = tl[0], .y = tl[1], .u = 0, .v = 0, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = tr[0], .y = tr[1], .u = 1, .v = 0, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = br[0], .y = br[1], .u = 1, .v = 1, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = tl[0], .y = tl[1], .u = 0, .v = 0, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = br[0], .y = br[1], .u = 1, .v = 1, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = bl[0], .y = bl[1], .u = 0, .v = 1, .r = 1, .g = 1, .b = 1, .a = op },
                    });
                },
                .texture => |texture_prim| {
                    const tex: *hal.Resource = @ptrCast(@alignCast(texture_prim.texture));
                    const r = texture_prim.rect;
                    const x0 = r.x - cur_off.x;
                    const y0 = r.y - cur_off.y;
                    const x1 = x0 + r.width;
                    const y1 = y0 + r.height;
                    const tl = toClip(x0, y0, viewport, self.flip_y);
                    const tr = toClip(x1, y0, viewport, self.flip_y);
                    const br = toClip(x1, y1, viewport, self.flip_y);
                    const bl = toClip(x0, y1, viewport, self.flip_y);
                    const op = texture_prim.opacity;
                    const tex_u0 = texture_prim.uv.x;
                    const tex_v0 = texture_prim.uv.y;
                    const tex_u1 = tex_u0 + texture_prim.uv.width;
                    const tex_v1 = tex_v0 + texture_prim.uv.height;
                    try batch.appendImage(tex, .{
                        .{ .x = tl[0], .y = tl[1], .u = tex_u0, .v = tex_v0, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = tr[0], .y = tr[1], .u = tex_u1, .v = tex_v0, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = br[0], .y = br[1], .u = tex_u1, .v = tex_v1, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = tl[0], .y = tl[1], .u = tex_u0, .v = tex_v0, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = br[0], .y = br[1], .u = tex_u1, .v = tex_v1, .r = 1, .g = 1, .b = 1, .a = op },
                        .{ .x = bl[0], .y = bl[1], .u = tex_u0, .v = tex_v1, .r = 1, .g = 1, .b = 1, .a = op },
                    });
                },
                .text => |run| {
                    try batch.begin(.text);
                    // Cast the type-erased font pointer back to the concrete type.
                    const font: *text.Font = @ptrCast(@alignCast(run.font));
                    const slant: f32 = if (run.italic and !font.isItalic()) italic_slant else 0;
                    const baseline = run.origin.y + run.ascent - cur_off.y;
                    for (run.glyphs) |g| {
                        // A face with no glyph for this codepoint draws `.notdef`,
                        // which is a replacement box. The bundled faces are display
                        // faces and cover little outside ASCII, so an interface that
                        // writes a tick or a chevron in ordinary text gets boxes here
                        // while a terminal, drawing with its own font, gets the real
                        // character. Standing a built-in mark in its place closes
                        // that split: the two backends show the same thing, and the
                        // caller writes the character it means.
                        //
                        // The mark goes in a square box the size of the text, resting
                        // on the baseline. Every built-in is drawn inside a margin on
                        // a centred grid, so that lands a tick at about cap height
                        // and the midline dots of an ellipsis at about half of it,
                        // which is where each belongs beside text. Layout already
                        // reserved this codepoint's advance, so the mark drops into
                        // the space the box would have taken and nothing shifts.
                        if (!font.hasGlyph(g.cp)) {
                            if (icon_builtin.iconForCodepoint(g.cp)) |id| {
                                const side = run.size;
                                const entry = self.ensureIcon(id, .{ .width = side, .height = side }) catch |err| switch (err) {
                                    error.AtlasFull => continue,
                                    else => return err,
                                };
                                if (entry.w == 0 or entry.h == 0) continue;
                                const mark_baseline = run.origin.y + run.ascent + g.y;
                                // The icon arm below places a bitmap at
                                // `box_top + box_height + entry.top`. With the box
                                // bottom on the baseline that is
                                // `(baseline - side) + side + entry.top`, so the
                                // side cancels and the baseline carries it.
                                try self.appendCoverageQuad(
                                    &batch,
                                    entry,
                                    run.origin.x + g.x + @as(f32, @floatFromInt(entry.left)) - cur_off.x,
                                    mark_baseline + @as(f32, @floatFromInt(entry.top)) - cur_off.y,
                                    run.color,
                                    viewport,
                                    0,
                                    0,
                                );
                                continue;
                            }
                        }
                        const entry = self.atlas.ensure(self.gpa, font, run.size, g.cp) catch |err| switch (err) {
                            error.AtlasFull => continue,
                            else => return err,
                        };
                        // Skip zero-size glyphs (whitespace, missing).
                        if (entry.w == 0 or entry.h == 0) continue;
                        // Compute the device-pixel quad for this glyph bitmap.
                        // The glyph bitmap's top-left in device pixels:
                        //   x = run.origin.x + g.x + entry.left  (left bearing in device px)
                        //   y = run.origin.y + g.y + entry.top   (top is negative above baseline
                        //       in the phantom rasterizer: min_y after Y-flip, so adding it
                        //       moves the quad up toward the cap height)
                        // Glyph x/y are baseline-relative; the baseline sits at
                        // origin.y + ascent (origin is the run's top-left).
                        const gx: f32 = run.origin.x + g.x + @as(f32, @floatFromInt(entry.left)) - cur_off.x;
                        const gy: f32 = run.origin.y + run.ascent + g.y + @as(f32, @floatFromInt(entry.top)) - cur_off.y;
                        try self.appendCoverageQuad(&batch, entry, gx, gy, run.color, viewport, slant, baseline);
                    }
                    if (run.underline and run.glyphs.len > 0) {
                        const last = run.glyphs[run.glyphs.len - 1];
                        const width = last.x + font.advance(last.cp, run.size);
                        const thick = @max(1, @round(run.size / 16));
                        try batch.begin(.rect);
                        try appendQuad(&batch.verts, self.gpa, .{
                            .rect = .{
                                .x = run.origin.x,
                                .y = run.origin.y + run.ascent + @max(1, @round(run.size / 12)),
                                .width = width,
                                .height = thick,
                            },
                            .radius = 0,
                            .color = run.color,
                        }, viewport, self.flip_y, cur_off);
                    }
                },
                .icon => |ic| {
                    // An icon quad is a glyph quad: coverage in the same atlas, the
                    // same pipeline, the same tint by vertex color. So it joins the
                    // open text run rather than opening a pass of its own, which
                    // would reorder it past everything else in the list.
                    try batch.begin(.text);
                    const entry = self.ensureIcon(ic.id, ic.size) catch |err| switch (err) {
                        error.AtlasFull => break :prim,
                        else => return err,
                    };
                    if (entry.w == 0 or entry.h == 0) break :prim;
                    // entry.left/top are the bitmap's top-left in device space, where
                    // the icon grid's own top-left is (0, -height): the rasterizer
                    // flips y, so the grid's top edge lands at minus the box height.
                    // Adding it back turns the offset into one measured down from the
                    // primitive's origin.
                    const ix: f32 = ic.origin.x + @as(f32, @floatFromInt(entry.left)) - cur_off.x;
                    const iy: f32 = ic.origin.y + ic.size.height + @as(f32, @floatFromInt(entry.top)) - cur_off.y;
                    try self.appendCoverageQuad(&batch, entry, ix, iy, ic.color, viewport, 0, 0);
                },
            }
            if (retain) |r| try r.footprints.append(self.gpa, blur_footprint orelse .{
                .box = self.vertexBox(&batch, verts_start, tverts_start, prim_scissor, viewport),
                .offset = prim_off,
            });
        }

        var limit: ?hal.ScissorRect = null;
        if (retain) |r| {
            const changed = r.damage(r.ctx, r.footprints.items);
            // No blur has drawn yet, so the pixels outside the box keep the
            // previous frame, which is also the new frame there.
            if (clear != null) {
                const box = changed orelse {
                    self.evictImageTextures();
                    return;
                };
                limit = self.targetScissor(wholeColumns(box, r.footprints.items), viewport);
            }
        }
        try self.submitBatch(ctx, target, viewport, &batch, clear, limit);
        self.evictImageTextures();
    }

    /// The pixels a primitive writes with the vertices from `verts_start` and
    /// `tverts_start` on, grown by one pixel for the edge pixels.
    fn vertexBox(self: *const PrismBackend, batch: *const Batcher, verts_start: usize, tverts_start: usize, scissor: ?hal.ScissorRect, viewport: geom.PhysicalSize) damage.Box {
        var lo: [2]f32 = .{ std.math.inf(f32), std.math.inf(f32) };
        var hi: [2]f32 = .{ -std.math.inf(f32), -std.math.inf(f32) };
        // `@min` drops a NaN, so a vertex that is not finite makes the box the viewport.
        var finite = true;
        for (batch.verts.items[verts_start..]) |v| {
            finite = finite and std.math.isFinite(v.x + v.y);
            lo = .{ @min(lo[0], v.x), @min(lo[1], v.y) };
            hi = .{ @max(hi[0], v.x), @max(hi[1], v.y) };
        }
        for (batch.tverts.items[tverts_start..]) |v| {
            finite = finite and std.math.isFinite(v.x + v.y);
            lo = .{ @min(lo[0], v.x), @min(lo[1], v.y) };
            hi = .{ @max(hi[0], v.x), @max(hi[1], v.y) };
        }
        if (!finite) return pixelBox(.{ .x = std.math.nan(f32), .y = 0, .width = 0, .height = 0 }, .zero, scissor, viewport, 0);
        if (lo[0] > hi[0] or lo[1] > hi[1]) return .{};
        // From clip space back to pixels, as `toClip` maps them.
        const x0 = (lo[0] + 1) * 0.5 * viewport.width;
        const x1 = (hi[0] + 1) * 0.5 * viewport.width;
        const y0 = if (self.flip_y) (lo[1] + 1) * 0.5 * viewport.height else (1 - hi[1]) * 0.5 * viewport.height;
        const y1 = if (self.flip_y) (hi[1] + 1) * 0.5 * viewport.height else (1 - lo[1]) * 0.5 * viewport.height;
        return pixelBox(.{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 }, .zero, scissor, viewport, 1);
    }

    /// The pixels of `rect` less the scroll offset, grown by `grow`, inside the
    /// viewport and the scissor. A box that is not finite is the full viewport.
    fn pixelBox(rect: geom.PhysicalRect, off: geom.PhysicalOffset, scissor: ?hal.ScissorRect, viewport: geom.PhysicalSize, grow: f32) damage.Box {
        const w = viewport.width;
        const h = viewport.height;
        const x0 = rect.x - off.x - grow;
        const y0 = rect.y - off.y - grow;
        const x1 = rect.x - off.x + rect.width + grow;
        const y1 = rect.y - off.y + rect.height + grow;
        var box: damage.Box = if (std.math.isFinite(x0 + y0 + x1 + y1)) .{
            .x0 = @intFromFloat(std.math.clamp(@floor(x0), 0, w)),
            .y0 = @intFromFloat(std.math.clamp(@floor(y0), 0, h)),
            .x1 = @intFromFloat(std.math.clamp(@ceil(x1), 0, w)),
            .y1 = @intFromFloat(std.math.clamp(@ceil(y1), 0, h)),
        } else .{ .x0 = 0, .y0 = 0, .x1 = @intFromFloat(w), .y1 = @intFromFloat(h) };
        if (scissor) |s| box = box.intersect(.{
            .x0 = s.x,
            .y0 = s.y,
            .x1 = s.x + @as(i32, @intCast(s.width)),
            .y1 = s.y + @as(i32, @intCast(s.height)),
        });
        return if (box.isEmpty()) .{} else box;
    }

    /// `box` grown in x until it holds the columns of each primitive that
    /// overlaps it. The software rasterizer steps the edge values across a row
    /// from the first column of the triangle, so a scissor that cuts a triangle
    /// on the left can change its pixels by a rounding step. Rows are found one
    /// by one, so a cut at the top or the bottom changes nothing.
    fn wholeColumns(box: damage.Box, footprints: []const damage.Footprint) damage.Box {
        var out = box;
        var grew = true;
        while (grew) {
            grew = false;
            for (footprints) |f| {
                if (!f.box.overlaps(out)) continue;
                const x0 = @min(out.x0, f.box.x0);
                const x1 = @max(out.x1, f.box.x1);
                if (x0 == out.x0 and x1 == out.x1) continue;
                out.x0 = x0;
                out.x1 = x1;
                grew = true;
            }
        }
        return out;
    }

    /// `box` as a scissor in target rows, or null when it covers the target. A
    /// target that is not flipped keeps its top row last.
    fn targetScissor(self: *const PrismBackend, box: damage.Box, viewport: geom.PhysicalSize) ?hal.ScissorRect {
        const h: i32 = @intFromFloat(viewport.height);
        const all: damage.Box = .{ .x0 = 0, .y0 = 0, .x1 = @intFromFloat(viewport.width), .y1 = h };
        const b = box.intersect(all);
        if (std.meta.eql(b, all)) return null;
        return .{
            .x = b.x0,
            .y = if (self.flip_y) b.y0 else h - b.y1,
            .width = @intCast(b.x1 - b.x0),
            .height = @intCast(b.y1 - b.y0),
        };
    }

    /// Submit the draws in `batch` and empty it. A `clear` color fills the
    /// target first. A `limit` keeps the clear and the draws inside it.
    fn submitBatch(self: *PrismBackend, ctx: prism.Context, target: *hal.Resource, viewport: geom.PhysicalSize, batch: *Batcher, clear: ?geom.Color, limit: ?hal.ScissorRect) !void {
        try batch.flush();
        if (clear == null and batch.draws.items.len == 0) return;
        defer batch.reset();
        try batch.clipGeometry(viewport, self.flip_y);

        // A fresh vertex buffer per frame, destroyed after submit below. This assumes
        // submit is synchronous (the driver consumes/copies the vertices before returning),
        // which holds for the software golden path and the current window path. TODO: when
        // the north-star app pipelines frames, hold a persistent/growable vbuf instead.
        var vbuf: ?*hal.Resource = null;
        defer if (vbuf) |b| self.device.destroyResource(b);
        if (batch.verts.items.len > 0) {
            const bytes = std.mem.sliceAsBytes(batch.verts.items);
            const b = try self.device.createResource(.{ .buffer = .{ .size = bytes.len, .usage = .{ .vertex = true } } });
            vbuf = b;
            @memcpy(try self.device.mapResource(b), bytes);
        }

        // Glyph quads and image quads share this buffer: both are TVtx, and the image
        // pipeline is built on the text vertex shader, so one buffer serves both and an
        // image costs no extra resource per frame.
        var tvbuf: ?*hal.Resource = null;
        defer if (tvbuf) |b| self.device.destroyResource(b);
        if (batch.tverts.items.len > 0) {
            const bytes = std.mem.sliceAsBytes(batch.tverts.items);
            const b = try self.device.createResource(.{ .buffer = .{ .size = bytes.len, .usage = .{ .vertex = true } } });
            tvbuf = b;
            @memcpy(try self.device.mapResource(b), bytes);
        }

        const cb = try ctx.beginCommands();
        defer cb.deinit();
        try cb.setRenderTarget(target);
        if (limit) |l| try cb.setScissor(l);
        if (clear) |bg| try cb.clear(.{ .r = bg.r, .g = bg.g, .b = bg.b, .a = bg.a });

        // The command stream keeps pipeline, texture and vertex-buffer state between
        // draws, so re-bind only when one of them changes. Two draws split apart purely
        // by a scissor change then cost one extra command, not four.
        var bound_pipeline: ?*hal.Pipeline = null;
        var bound_texture: ?*hal.Resource = null;
        var bound_vbuf: ?*hal.Resource = null;
        for (batch.draws.items) |d| {
            if (d.count == 0) continue;
            const pipeline = switch (d.kind) {
                .rect => self.pipeline,
                .text => self.text_pipeline,
                .image => self.image_pipeline,
            };
            const texture: ?*hal.Resource = switch (d.kind) {
                .rect => null,
                .text => self.atlas.image,
                .image => d.texture,
            };
            // A draw exists only when its kind appended vertices, so the buffer it
            // indexes was created above.
            const buffer = switch (d.kind) {
                .rect => vbuf.?,
                .text, .image => tvbuf.?,
            };
            if (bound_pipeline != pipeline or bound_texture != texture or bound_vbuf != buffer) {
                try cb.bindPipeline(pipeline);
                switch (d.kind) {
                    .rect => {},
                    // The atlas holds coverage in R; the swizzle broadcasts it into alpha.
                    .text => try cb.bindTexture(.{
                        .binding = self.text_sampler_binding,
                        .image = self.atlas.image,
                        .filter = .linear,
                        .swizzle = .{ .one, .one, .one, .r },
                    }),
                    .image => try cb.bindTexture(.{
                        .binding = self.image_sampler_binding,
                        .image = texture.?,
                        .filter = .linear,
                        .min_filter = .linear,
                    }),
                }
                try cb.bindVertexBuffer(buffer);
                bound_pipeline = pipeline;
                bound_texture = texture;
                bound_vbuf = buffer;
            }
            try cb.draw(d.count, d.start);
        }

        try ctx.submit(cb);
    }

    /// Blur the target behind `b` in two passes. The region behind the box,
    /// grown by the blur reach, is read back into a texture. The horizontal
    /// pass writes a second texture and the vertical pass blends it onto the
    /// target inside the rounded box. Returns false when the target cannot be
    /// read back.
    fn drawBlur(self: *PrismBackend, ctx: prism.Context, target: *hal.Resource, viewport: geom.PhysicalSize, b: dl.BackdropBlur, off: geom.PhysicalOffset, scissor: ?hal.ScissorRect) !bool {
        const reach = 3 * b.sigma;
        const taps = @min(blur_taps, @ceil(reach));
        const step = @max(1, reach / blur_taps);
        const x = b.rect.x - off.x;
        const y = b.rect.y - off.y;
        const x0 = std.math.clamp(@floor(x - reach), 0, viewport.width);
        const y0 = std.math.clamp(@floor(y - reach), 0, viewport.height);
        const x1 = std.math.clamp(@ceil(x + b.rect.width + reach), x0, viewport.width);
        const y1 = std.math.clamp(@ceil(y + b.rect.height + reach), y0, viewport.height);
        if (!std.math.isFinite(x0 + x1 + y0 + y1) or x1 - x0 < 1 or y1 - y0 < 1) return true;

        const vw: usize = @intFromFloat(viewport.width);
        const vh: usize = @intFromFloat(viewport.height);
        const px = self.device.mapResource(target) catch return false;
        if (px.len < vw * vh * 4) return false;

        const sx: usize = @intFromFloat(x0);
        const sy: usize = @intFromFloat(y0);
        const sw: u32 = @intFromFloat(x1 - x0);
        const sh: u32 = @intFromFloat(y1 - y0);
        const src = try self.device.createResource(.{ .image = .{ .width = sw, .height = sh, .format = .rgba8_unorm, .usage = .{ .sampled = true } } });
        defer self.device.destroyResource(src);
        const src_px = try self.device.mapResource(src);
        // Texture row 0 is the top of the region. A target that is not flipped
        // keeps its top row last.
        const row_len = @as(usize, sw) * 4;
        for (0..sh) |j| {
            const row = if (self.flip_y) sy + j else vh - 1 - (sy + j);
            @memcpy(src_px[j * row_len ..][0..row_len], px[(row * vw + sx) * 4 ..][0..row_len]);
        }
        self.device.flushMappedImage(src);
        const mid = try self.device.createResource(.{ .image = .{ .width = sw, .height = sh, .format = .rgba8_unorm, .usage = .{ .sampled = true, .render_target = true } } });
        defer self.device.destroyResource(mid);

        const fw: f32 = @floatFromInt(sw);
        const fh: f32 = @floatFromInt(sh);
        const sigma = b.sigma / step;
        var verts: std.ArrayList(BVtx) = .empty;
        defer verts.deinit(self.gpa);
        // The horizontal pass covers all of `mid`. Clip y -1 writes its row 0.
        const pass = [4]BVtx{
            .{ .x = -1, .y = -1, .u = 0, .v = 0, .lx = 0, .ly = 0, .hx = 1, .hy = 1, .sigma = sigma, .taps = taps, .su = step / fw, .sv = 0, .tl = 0, .tr = 0, .br = 0, .bl = 0 },
            .{ .x = 1, .y = -1, .u = 1, .v = 0, .lx = 0, .ly = 0, .hx = 1, .hy = 1, .sigma = sigma, .taps = taps, .su = step / fw, .sv = 0, .tl = 0, .tr = 0, .br = 0, .bl = 0 },
            .{ .x = 1, .y = 1, .u = 1, .v = 1, .lx = 0, .ly = 0, .hx = 1, .hy = 1, .sigma = sigma, .taps = taps, .su = step / fw, .sv = 0, .tl = 0, .tr = 0, .br = 0, .bl = 0 },
            .{ .x = -1, .y = 1, .u = 0, .v = 1, .lx = 0, .ly = 0, .hx = 1, .hy = 1, .sigma = sigma, .taps = taps, .su = step / fw, .sv = 0, .tl = 0, .tr = 0, .br = 0, .bl = 0 },
        };
        const idx = [6]usize{ 0, 1, 2, 0, 2, 3 };
        for (idx) |i| try verts.append(self.gpa, pass[i]);

        const hx = b.rect.width / 2;
        const hy = b.rect.height / 2;
        const k = b.corners orelse dl.CornerRadii{ .tl = b.radius, .tr = b.radius, .br = b.radius, .bl = b.radius };
        const local = [4][2]f32{ .{ -hx, -hy }, .{ hx, -hy }, .{ hx, hy }, .{ -hx, hy } };
        var quad: [6]BVtx = undefined;
        for (&quad, idx) |*out, i| {
            const px_x = x + hx + local[i][0];
            const px_y = y + hy + local[i][1];
            const clip = toClip(px_x, px_y, viewport, self.flip_y);
            out.* = .{ .x = clip[0], .y = clip[1], .u = (px_x - x0) / fw, .v = (px_y - y0) / fh, .lx = local[i][0], .ly = local[i][1], .hx = hx, .hy = hy, .sigma = sigma, .taps = taps, .su = 0, .sv = step / fh, .tl = k.tl, .tr = k.tr, .br = k.br, .bl = k.bl };
        }
        try appendClipped(BVtx, self.gpa, &verts, &quad, scissor, viewport, self.flip_y);
        const count: u32 = @intCast(verts.items.len - 6);
        if (count == 0) return true;

        const bytes = std.mem.sliceAsBytes(verts.items);
        const vbuf = try self.device.createResource(.{ .buffer = .{ .size = bytes.len, .usage = .{ .vertex = true } } });
        defer self.device.destroyResource(vbuf);
        @memcpy(try self.device.mapResource(vbuf), bytes);

        try self.blurPass(ctx, mid, src, self.blur_pass_pipeline, vbuf, 6, 0);
        try self.blurPass(ctx, target, mid, self.blur_pipeline, vbuf, count, 6);
        return true;
    }

    fn blurPass(self: *PrismBackend, ctx: prism.Context, target: *hal.Resource, texture: *hal.Resource, pipeline: *hal.Pipeline, vbuf: *hal.Resource, count: u32, first: u32) !void {
        const cb = try ctx.beginCommands();
        defer cb.deinit();
        try cb.setRenderTarget(target);
        try cb.bindPipeline(pipeline);
        try cb.bindTexture(.{
            .binding = self.blur_sampler_binding,
            .image = texture,
            .filter = .linear,
            .min_filter = .linear,
            .address_u = .clamp_to_edge,
            .address_v = .clamp_to_edge,
        });
        try cb.bindVertexBuffer(vbuf);
        try cb.draw(count, first);
        try ctx.submit(cb);
    }
};

/// Whether prism's compiled-in driver set BUILDS for this target. Not a claim
/// about hardware, and not a claim about what any machine can draw.
///
/// The list is measured, not assumed, and it was measured twice.
///
/// `-Dtarget=aarch64-macos` builds clean with this forced open, prism and
/// lattice both, so DARWIN IS FINE. That is what retired the `os.tag == .linux`
/// this used to be: that form switched off a renderer which works on macOS, and
/// it read as "is there a GPU" when prism ships a CPU rasterizer that wants no
/// GPU anywhere.
///
/// `-Dtarget=x86_64-windows` fails with the default driver set inside prism's
/// NVIDIA driver (`nvidia/transport/linux.zig`), which looked like the whole
/// story: pick `software` alone and Windows would build. It does not. With
/// `-Dgpu-drivers=software` the NVIDIA errors go away and the build then fails
/// inside vulcan, at `vulcan-target/jit_platform.zig`, which has no Windows
/// platform for prism's shader JIT to sit on. So no driver selection reaches a
/// Windows build today and the exception is real rather than a configuration
/// mistake. Not one of these errors is phantom's.
///
/// The way out is in code phantom does not own: a Windows platform in vulcan's
/// JIT. That retires this constant, and nothing in phantom has to change for it.
pub const builds_here = builtin.target.os.tag != .windows;

/// Whether this machine can draw PHANTOM'S primitives, not merely draw.
///
/// prism's `createBestDevice` now checks that the device it hands back can put a
/// triangle on a target, so the old reason for this probe is gone: it used to
/// return the first driver that merely STARTED, and a compute-only driver starts
/// perfectly well. This is the narrower question that remains, and it is a real
/// one, because the two probes ask about different shaders. prism's uses one
/// attribute; phantom's rounded rect uses five, and a driver has been known to
/// draw the first and silently drop the second (prism's software rasterizer
/// dropped every shader with more than eight scalar inputs, which is exactly
/// what phantom's rects have and its text does not).
///
/// So this draws one opaque rectangle THROUGH PHANTOM'S OWN PIPELINE, over a
/// contrasting background, and reads the centre pixel back. Anything other than
/// the rectangle's own colour, including an error anywhere along the way, means
/// this environment cannot rasterize what phantom draws.
///
/// Cached, because the answer cannot change while the process runs and the probe
/// costs a device bring-up. The cache is a file-level global, which this project
/// otherwise avoids: it is justified here because the thing being cached is a
/// property of the MACHINE rather than of any instance, and two callers asking
/// about the same machine must get the same answer.
var raster_probe: ?bool = null;

pub fn canRasterize(gpa: std.mem.Allocator, io: std.Io) bool {
    if (raster_probe) |known| return known;
    const answer = probeRaster(gpa, io) catch false;
    raster_probe = answer;
    return answer;
}

fn probeRaster(gpa: std.mem.Allocator, io: std.Io) !bool {
    const sel = prism.drivers.createBestDevice(gpa, io) orelse return false;
    defer sel.device.deinit();
    const dev = sel.device;

    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const size: u32 = 8;
    const target = try dev.createResource(.{ .image = .{
        .width = size,
        .height = size,
        .format = .rgba8_unorm,
        .usage = .{ .render_target = true },
    } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    // Red over blue, covering the whole target. The two differ in every channel
    // that is checked, so a cleared-but-undrawn frame cannot be mistaken for a
    // drawn one whichever way the driver orders its components.
    try list.append(gpa, .{ .rrect = .{
        .rect = geom.PhysicalRect{ .x = 0, .y = 0, .width = @floatFromInt(size), .height = @floatFromInt(size) },
        .radius = 0,
        .color = geom.Color.rgb(1, 0, 0),
    } });
    try backend.render(
        ctx,
        target,
        geom.PhysicalSize{ .width = @floatFromInt(size), .height = @floatFromInt(size) },
        list,
        geom.Color.rgb(0, 0, 1),
    );

    const px = try dev.mapResource(target);
    const centre = (size / 2 * size + size / 2) * 4;
    if (centre + 2 >= px.len) return false;
    return px[centre] > 200 and px[centre + 2] < 80;
}

/// Skip the calling test when this machine cannot rasterize. See `canRasterize`.
///
/// A skip and not a failure: a test that asserts on rendered pixels is asking a
/// question about phantom, and on a machine whose only driver draws nothing
/// there is no answer to give. Reporting that as a phantom defect would be
/// false, and it would train a reader to ignore these tests everywhere they
/// cannot run.
pub fn requireRaster(gpa: std.mem.Allocator, io: std.Io) !void {
    if (!canRasterize(gpa, io)) return error.SkipZigTest;
}

test "rounded rect leaves its corner as background" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;

    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    // 48x48 box at (8,8) with radius 24: its top-left corner pixel is outside the shape.
    try list.append(gpa, .{ .rrect = .{ .rect = geom.PhysicalRect{ .x = 8, .y = 8, .width = 48, .height = 48 }, .radius = 24, .color = geom.Color.rgb(0, 0, 1) } });

    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0.1, 0.1, 0.1));

    const px = try dev.mapResource(target);
    const center = (H / 2 * W + W / 2) * 4;
    try std.testing.expect(px[center + 2] > 200); // center still blue
    const corner = (9 * W + 9) * 4; // just inside the box's bounding corner, outside the round
    try std.testing.expect(px[corner + 2] < 80); // background, not blue
}

test "PrismBackend draws a solid rect; center pixel reads blue" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;

    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .rrect = .{ .rect = geom.PhysicalRect{ .x = 8, .y = 8, .width = 48, .height = 48 }, .radius = 0, .color = geom.Color.rgb(0, 0, 1) } });

    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0.1, 0.1, 0.1));

    const px = try dev.mapResource(target);
    const off = (H / 2 * W + W / 2) * 4;
    try std.testing.expect(px[off + 2] > 200); // blue high
    try std.testing.expect(px[off + 0] < 60); // red low
}

test "PrismBackend renders a TextRun; glyph pixels appear on the target" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();
    var font = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer font.deinit(gpa);
    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();
    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    // One glyph 'A' at a visible position, white.
    const glyphs = [_]dl.PositionedGlyph{.{ .cp = 'A', .x = 0, .y = 40 }};
    try list.append(gpa, .{ .text = .{ .glyphs = &glyphs, .text = "A", .font = &font, .size = 48, .color = geom.Color.rgb(1, 1, 1), .origin = geom.PhysicalOffset{ .x = 8, .y = 8 } } });
    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0, 0, 0));
    const px = try dev.mapResource(target);
    var lit: u32 = 0;
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        if (px[i] > 40) lit += 1;
    }
    try std.testing.expect(lit > 10); // the glyph drew some lit pixels
}

test "a nested scroll keeps its enclosing clip when it covers the framebuffer" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const selected = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer selected.device.deinit();
    const device = selected.device;
    const context = try device.createContext();
    defer context.deinit();
    var backend = try PrismBackend.init(device, gpa);
    defer backend.deinit();
    var font = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    const side = 64;
    const viewport = geom.PhysicalSize{ .width = side, .height = side };
    const target = try device.createResource(.{ .image = .{
        .width = side,
        .height = side,
        .format = .rgba8_unorm,
        .usage = .{ .render_target = true },
    } });
    defer device.destroyResource(target);
    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .push_clip = .{ .rect = .{ .x = 0, .y = 24, .width = side, .height = 16 } } });
    try list.append(gpa, .{ .push_scroll = .{
        .viewport = .{ .x = 0, .y = 0, .width = side, .height = side },
        .offset = .zero,
        .content = viewport,
    } });
    const glyphs = [_]dl.PositionedGlyph{.{ .cp = 'A', .x = 0, .y = 40 }};
    try list.append(gpa, .{ .text = .{
        .glyphs = &glyphs,
        .text = "A",
        .font = &font,
        .size = 48,
        .color = geom.Color.rgb(1, 1, 1),
        .origin = .{ .x = 8, .y = 8 },
    } });
    try list.append(gpa, .{ .pop_scroll = {} });
    try list.append(gpa, .{ .pop_clip = {} });

    try backend.render(context, target, viewport, list, geom.Color.rgb(0, 0, 0));
    const pixels = try device.mapResource(target);
    var inside: usize = 0;
    for (0..side) |row| {
        for (pixels[row * side * 4 ..][0 .. side * 4], 0..) |channel, column| {
            if (column % 4 != 0 or channel <= 40) continue;
            try std.testing.expect(row >= 24 and row < 40);
            inside += 1;
        }
    }
    try std.testing.expect(inside > 10);
}

fn litEdges(gpa: std.mem.Allocator, italic: bool, underline: bool) !struct { top_left: u32, bottom_left: u32, bottom_row_lit: u32 } {
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();
    var font = try text.Font.load(gpa, text.builtin.mesmerize_rg_bytes);
    defer font.deinit(gpa);
    const W: u32 = 96;
    const H: u32 = 96;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();
    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    const glyphs = [_]dl.PositionedGlyph{.{ .cp = 'l', .x = 0, .y = 0 }};
    try list.append(gpa, .{ .text = .{ .glyphs = &glyphs, .text = "l", .font = &font, .size = 64, .color = geom.Color.rgb(1, 1, 1), .origin = .{ .x = 24, .y = 8 }, .ascent = 64, .italic = italic, .underline = underline } });
    try backend.render(ctx, target, .{ .width = W, .height = H }, list, geom.Color.rgb(0, 0, 0));
    const px = try dev.mapResource(target);
    const leftmost = struct {
        fn row(p: []const u8, w: u32, y: u32) u32 {
            var x: u32 = 0;
            while (x < w) : (x += 1) if (p[(y * w + x) * 4] > 100) return x;
            return w;
        }
    }.row;
    // The offscreen readback inverts rows top-to-bottom relative to device
    // pixel space (see the ordering tests above), so the row that holds the
    // glyph's cap and the row that holds its foot swap places here, and the
    // underline (drawn below the baseline in device space) shows up near the
    // top of the buffer instead of near its bottom.
    var lit_bottom: u32 = 0;
    var x: u32 = 0;
    while (x < W) : (x += 1) if (px[(17 * W + x) * 4] > 100) {
        lit_bottom += 1;
    };
    return .{ .top_left = leftmost(px, W, 8 + 60), .bottom_left = leftmost(px, W, 8 + 20), .bottom_row_lit = lit_bottom };
}

test "an italic run leans right: its top starts further right than its foot" {
    const up = try litEdges(std.testing.allocator, false, false);
    const it = try litEdges(std.testing.allocator, true, false);
    try std.testing.expect(it.top_left > up.top_left + 3);
    try std.testing.expect(@as(i64, it.bottom_left) - @as(i64, up.bottom_left) <= 2);
}

test "an underlined run inks a line under its baseline" {
    const plain = try litEdges(std.testing.allocator, false, false);
    const under = try litEdges(std.testing.allocator, false, true);
    try std.testing.expectEqual(@as(u32, 0), plain.bottom_row_lit);
    try std.testing.expect(under.bottom_row_lit > 4);
}

test "PrismBackend draws an icon primitive tinted, with the gap between its pillars left clear" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    // 48 px across the 24 unit grid, so one grid unit is two device pixels and
    // a grid coordinate g lands at 8 + g * 2 across, 8 + (24 - g) * 2 down.
    try list.append(gpa, .{ .icon = .{
        .id = .torii,
        .size = .{ .width = 48, .height = 48 },
        .color = geom.Color.rgb(1, 0, 0),
        .origin = geom.PhysicalOffset{ .x = 8, .y = 8 },
    } });

    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0, 0, 0));

    const px = try dev.mapResource(target);
    // Inside the left pillar: grid (6.72, 8.5). Red, not white, so the coverage
    // is tinted by the primitive's colour rather than blitted as it is.
    const pillar = (39 * W + 21) * 4;
    try std.testing.expect(px[pillar + 0] > 120);
    try std.testing.expect(px[pillar + 1] < 60 and px[pillar + 2] < 60);
    // The gap between the pillars at the same height: grid (12, 8.5). Still the
    // background. A quad that drew the whole atlas, or one placed without the
    // rasterizer's y flip, covers this pixel.
    const gap = (39 * W + 32) * 4;
    try std.testing.expect(px[gap + 0] < 60);
}

// ---------------------------------------------------------------------------
// Display-list ordering
//
// The renderer used to walk the list twice: rrects and text first, images after.
// Every image therefore covered every rect and glyph regardless of where it sat
// in the list, which hid a top bar behind a wallpaper. The three tests below pin
// both directions of the fix, because a renderer that draws images FIRST fixes
// the wallpaper and breaks a dock icon over its background.
//
// Every rect and image below is centred on the 64x64 target so the offscreen
// readback's vertical inversion (flip_y stays false here) cannot move a sampled
// point out of the region it is meant to test. Image textures are solid colors,
// so linear filtering cannot change the sampled value either.
// ---------------------------------------------------------------------------

/// A 2x2 solid opaque texture in the layout Image.fromRgba borrows.
fn solidRgba(r: u8, g: u8, b: u8) [16]u8 {
    return .{ r, g, b, 0xFF, r, g, b, 0xFF, r, g, b, 0xFF, r, g, b, 0xFF };
}

test "an image listed before a rect draws behind it: the rect's pixels win" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;

    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    const red_px = solidRgba(0xFF, 0x00, 0x00);
    var red = image_mod.fromRgba(&red_px, 2, 2);

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    // Wallpaper shape: a full-target image, then an opaque blue rect over its middle.
    try list.append(gpa, .{ .image = .{ .image = &red, .rect = geom.PhysicalRect{ .x = 0, .y = 0, .width = 64, .height = 64 }, .opacity = 1 } });
    try list.append(gpa, .{ .rrect = .{ .rect = geom.PhysicalRect{ .x = 16, .y = 16, .width = 32, .height = 32 }, .radius = 0, .color = geom.Color.rgb(0, 0, 1) } });

    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0, 0, 0));

    const px = try dev.mapResource(target);
    // Inside the rect: blue, not the image's red. This is the pixel the old
    // image-last pass got wrong.
    const inside = (32 * W + 32) * 4;
    try std.testing.expect(px[inside + 2] > 200);
    try std.testing.expect(px[inside + 0] < 60);
    // Outside the rect: still red, which proves the image drew rather than being dropped.
    const outside = (32 * W + 4) * 4;
    try std.testing.expect(px[outside + 0] > 200);
    try std.testing.expect(px[outside + 2] < 60);
}

test "an image listed after a rect draws in front of it: the image's pixels win" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;

    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    const red_px = solidRgba(0xFF, 0x00, 0x00);
    var red = image_mod.fromRgba(&red_px, 2, 2);

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    // Dock shape: an opaque blue background rect, then an icon image on top of it.
    try list.append(gpa, .{ .rrect = .{ .rect = geom.PhysicalRect{ .x = 0, .y = 0, .width = 64, .height = 64 }, .radius = 0, .color = geom.Color.rgb(0, 0, 1) } });
    try list.append(gpa, .{ .image = .{ .image = &red, .rect = geom.PhysicalRect{ .x = 16, .y = 16, .width = 32, .height = 32 }, .opacity = 1 } });

    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0, 0, 0));

    const px = try dev.mapResource(target);
    // Inside the image: red, not the rect's blue. An over-correction that drew every
    // image first would read blue here.
    const inside = (32 * W + 32) * 4;
    try std.testing.expect(px[inside + 0] > 200);
    try std.testing.expect(px[inside + 2] < 60);
    // Outside the image: the rect.
    const outside = (32 * W + 4) * 4;
    try std.testing.expect(px[outside + 2] > 200);
    try std.testing.expect(px[outside + 0] < 60);
}

test "two images and two rects interleaved stack in list order: the last one covers" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;

    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    const red_px = solidRgba(0xFF, 0x00, 0x00);
    var red = image_mod.fromRgba(&red_px, 2, 2);
    const white_px = solidRgba(0xFF, 0xFF, 0xFF);
    var white = image_mod.fromRgba(&white_px, 2, 2);

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    // Four layers, smallest last: blue rect, red image, green rect, white image.
    try list.append(gpa, .{ .rrect = .{ .rect = geom.PhysicalRect{ .x = 0, .y = 0, .width = 64, .height = 64 }, .radius = 0, .color = geom.Color.rgb(0, 0, 1) } });
    try list.append(gpa, .{ .image = .{ .image = &red, .rect = geom.PhysicalRect{ .x = 0, .y = 0, .width = 64, .height = 64 }, .opacity = 1 } });
    try list.append(gpa, .{ .rrect = .{ .rect = geom.PhysicalRect{ .x = 8, .y = 8, .width = 48, .height = 48 }, .radius = 0, .color = geom.Color.rgb(0, 1, 0) } });
    try list.append(gpa, .{ .image = .{ .image = &white, .rect = geom.PhysicalRect{ .x = 20, .y = 20, .width = 24, .height = 24 }, .opacity = 1 } });

    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0, 0, 0));

    const px = try dev.mapResource(target);
    // Centre: the last layer, the white image.
    const top = (32 * W + 32) * 4;
    try std.testing.expect(px[top + 0] > 200 and px[top + 1] > 200 and px[top + 2] > 200);
    // Inside the green rect but outside the white image: green. A rect batched ahead of
    // the red image would leave red here.
    const mid = (32 * W + 14) * 4;
    try std.testing.expect(px[mid + 1] > 200);
    try std.testing.expect(px[mid + 0] < 60 and px[mid + 2] < 60);
    // Outside the green rect: the red image, which covers the blue rect under it.
    const bottom = (32 * W + 3) * 4;
    try std.testing.expect(px[bottom + 0] > 200);
    try std.testing.expect(px[bottom + 1] < 60 and px[bottom + 2] < 60);
}

test "textures of images no longer drawn are freed, and an image drawn every frame keeps its texture" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;

    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();

    const target = try dev.createResource(.{ .image = .{ .width = 16, .height = 16, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    const px = solidRgba(0xFF, 0x00, 0x00);
    var kept = image_mod.fromRgba(&px, 2, 2);
    var kept_texture: ?*hal.Resource = null;

    // Each frame draws one fresh image, as a remount without an Image.Cache does.
    for (0..32) |_| {
        var fresh = image_mod.fromRgba(&px, 2, 2);
        var list = dl.DisplayList{};
        defer list.deinit(gpa);
        try list.append(gpa, .{ .image = .{ .image = &kept, .rect = .{ .x = 0, .y = 0, .width = 8, .height = 8 }, .opacity = 1 } });
        try list.append(gpa, .{ .image = .{ .image = &fresh, .rect = .{ .x = 8, .y = 8, .width = 8, .height = 8 }, .opacity = 1 } });
        try backend.render(ctx, target, .{ .width = 16, .height = 16 }, list, geom.Color.rgb(0, 0, 0));

        try std.testing.expect(backend.image_textures.count() <= image_keep_frames + 1);
        const entry = backend.image_textures.get(kept.cache_id) orelse return error.TestExpectedEqual;
        if (kept_texture) |t| try std.testing.expectEqual(t, entry.resource);
        kept_texture = entry.resource;
    }
}

test "a rule stretched to its box inks the full height, where a square one leaves a gap" {
    // The rail down the edge of a transcript: one mark per row, each as tall as
    // its row. A square mark in a box one column wide is only as tall as it is
    // wide, so consecutive rows draw a dashed line with blank between them.
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;

    const W: u32 = 64;
    const H: u32 = 64;

    // A box 16 across and 48 down at (8, 8), so the rule's centreline at grid
    // x 12 lands 8 pixels in, and a filled rule covers y 8 through 56.
    const box = geom.PhysicalSize{ .width = 16, .height = 48 };
    const square = geom.PhysicalSize{ .width = 16, .height = 16 };

    for ([_]struct { size: geom.PhysicalSize, tall: bool }{
        .{ .size = box, .tall = true },
        .{ .size = square, .tall = false },
    }) |case| {
        var backend = try PrismBackend.init(dev, gpa);
        defer backend.deinit();
        const ctx = try dev.createContext();
        defer ctx.deinit();
        const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
        defer dev.destroyResource(target);

        var list = dl.DisplayList{};
        defer list.deinit(gpa);
        try list.append(gpa, .{ .icon = .{
            .id = .rule_vertical,
            .size = case.size,
            .color = geom.Color.rgb(1, 0, 0),
            .origin = geom.PhysicalOffset{ .x = 8, .y = 8 },
        } });
        try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0, 0, 0));

        const px = try dev.mapResource(target);

        // Measure the run of inked rows in the column the rule draws in. Where
        // that run sits is not the point and would only pin this harness's y
        // flip (see the torii test above); how long it is, and whether it has a
        // hole in it, is the whole of the bug.
        var first: ?u32 = null;
        var last: u32 = 0;
        var inked: u32 = 0;
        for (0..H) |yy| {
            const y: u32 = @intCast(yy);
            if (px[(y * W + 16) * 4] > 60) {
                if (first == null) first = y;
                last = y;
                inked += 1;
            }
        }
        try std.testing.expect(first != null);
        const span = last - first.? + 1;
        // Continuous, with no row skipped between the two ends. A rail is one
        // line, and a rule that reached its ends through a gap would still draw
        // the dashes this test is about.
        try std.testing.expectEqual(span, inked);

        if (case.tall) {
            // The box is 48 down, and the mark has to cover it.
            try std.testing.expect(span >= 44);
        } else {
            // The square mark is only as tall as the box is wide, which is the
            // 16 that left 32 rows of the row blank.
            try std.testing.expect(span <= 20);
        }
    }
}

test "the atlas keeps one mark at two heights apart" {
    // The key carried only a width once. Two rules of different heights then
    // shared a slot, and whichever rasterised first was drawn for both, which
    // is a rail that changes length when a row above it resizes.
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    var backend = try PrismBackend.init(sel.device, gpa);
    defer backend.deinit();

    const short = try backend.ensureIcon(.rule_vertical, .{ .width = 16, .height = 16 });
    const tall = try backend.ensureIcon(.rule_vertical, .{ .width = 16, .height = 48 });
    try std.testing.expect(tall.h > short.h);
    // And a repeat of the first is still the first: the height must separate the
    // two without breaking the cache for a mark that has not changed.
    const again = try backend.ensureIcon(.rule_vertical, .{ .width = 16, .height = 16 });
    try std.testing.expectEqual(short.h, again.h);
    try std.testing.expectEqual(short.u0, again.u0);
}

/// Render one codepoint as a text run and give back the target's pixels, for the
/// fallback tests below. The caller frees the returned slice.
fn renderOneCodepoint(gpa: std.mem.Allocator, dev: prism.Device, font: *text.Font, cp: u21) ![]u8 {
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();
    const W: u32 = 64;
    const H: u32 = 64;
    const target = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    const glyphs = [_]dl.PositionedGlyph{.{ .cp = cp, .x = 0, .y = 0 }};
    try list.append(gpa, .{ .text = .{
        .glyphs = &glyphs,
        .text = "",
        .font = font,
        .size = 32,
        .color = geom.Color.rgb(1, 1, 1),
        .origin = geom.PhysicalOffset{ .x = 8, .y = 8 },
        .ascent = 40,
    } });
    try backend.render(ctx, target, geom.PhysicalSize{ .width = 64, .height = 64 }, list, geom.Color.rgb(0, 0, 0));
    return gpa.dupe(u8, try dev.mapResource(target));
}

test "a codepoint the face cannot draw becomes its built-in mark" {
    // The bundled faces are display faces with almost nothing outside ASCII, so
    // a tick or a chevron written in ordinary text came out as the replacement
    // box glyph 0 draws, while a terminal showed the real character from its own
    // font. The two backends have to agree.
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    var font = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    // The premise: neither of these is in the face. If one ever is, this test is
    // measuring something else and says so rather than passing quietly.
    try std.testing.expect(!font.hasGlyph('\u{25B8}'));
    try std.testing.expect(!font.hasGlyph('\u{2603}'));

    // U+25B8 has a mark; U+2603, a snowman, does not and keeps the box.
    const marked = try renderOneCodepoint(gpa, sel.device, &font, '\u{25B8}');
    defer gpa.free(marked);
    const unmarked = try renderOneCodepoint(gpa, sel.device, &font, '\u{2603}');
    defer gpa.free(unmarked);

    // Both are glyph 0 to the face, so without the substitution these are the
    // same pixels. That is the whole of the bug, and this is what separates
    // them.
    try std.testing.expect(!std.mem.eql(u8, marked, unmarked));

    // And the mark drew something, rather than the substitution quietly
    // dropping a codepoint it could not blit.
    var lit: u32 = 0;
    var i: usize = 0;
    while (i < marked.len) : (i += 4) {
        if (marked[i] > 40) lit += 1;
    }
    try std.testing.expect(lit > 10);
}

test "the two spellings of one mark draw the same thing" {
    // U+25B6 and U+25B8 are the large and small right-pointing triangles. A
    // caller writes whichever it prefers and means the same mark, so both reach
    // the same built-in and draw identically.
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    var font = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer font.deinit(gpa);

    const large = try renderOneCodepoint(gpa, sel.device, &font, '\u{25B6}');
    defer gpa.free(large);
    const small = try renderOneCodepoint(gpa, sel.device, &font, '\u{25B8}');
    defer gpa.free(small);
    try std.testing.expectEqualSlices(u8, large, small);
}

/// Prints the red channel of one row, so that a failed pixel check shows the row.
fn printRedRow(px: []const u8, width: usize, row: usize) void {
    std.debug.print("row {d}:", .{row});
    for (0..width) |x| std.debug.print(" {d}", .{px[(row * width + x) * 4]});
    std.debug.print("\n", .{});
}

/// Renders a black left half and a white right half on a 64 by 32 target, with
/// a backdrop blur over the middle of the edge, and gives back the pixels.
fn renderBlurOverEdge(gpa: std.mem.Allocator, dev: prism.Device, backend: *PrismBackend, target: *hal.Resource, tint: geom.Color) ![]u8 {
    const ctx = try dev.createContext();
    defer ctx.deinit();
    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 32, .y = 0, .width = 32, .height = 32 }, .radius = 0, .color = geom.Color.rgb(1, 1, 1) } });
    try list.append(gpa, .{ .backdrop_blur = .{ .rect = .{ .x = 16, .y = 8, .width = 32, .height = 16 }, .radius = 4, .sigma = 4, .tint = tint } });
    try backend.render(ctx, target, .{ .width = 64, .height = 32 }, list, geom.Color.rgb(0, 0, 0));
    return dev.mapResource(target);
}

test "a backdrop blur smooths a hard edge inside its rect and leaves the outside unchanged" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();
    const target = try dev.createResource(.{ .image = .{ .width = 64, .height = 32, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);

    const px = try renderBlurOverEdge(gpa, dev, &backend, target, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    // Rows read back inverted. Row 16 is in the rect and row 2 is above it.
    const inside = 31 - 16;
    errdefer printRedRow(px, 64, inside);
    var levels: std.StaticBitSet(256) = .empty;
    for (16..48) |x| {
        const v = px[(inside * 64 + x) * 4];
        levels.set(v);
        try std.testing.expectEqual(v, px[(inside * 64 + x) * 4 + 1]);
    }
    try std.testing.expect(levels.count() >= 4);
    try std.testing.expect(px[(inside * 64 + 30) * 4] > 0);
    try std.testing.expect(px[(inside * 64 + 33) * 4] < 255);
    const above = 31 - 2;
    try std.testing.expectEqual(@as(u8, 0), px[(above * 64 + 31) * 4]);
    try std.testing.expectEqual(@as(u8, 255), px[(above * 64 + 32) * 4]);
    try std.testing.expectEqual(@as(u8, 0), px[(inside * 64 + 8) * 4]);
    try std.testing.expectEqual(@as(u8, 255), px[(inside * 64 + 56) * 4]);
}

test "with the blur pass off a backdrop blur draws its tint" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();
    backend.blur = false;
    const target = try dev.createResource(.{ .image = .{ .width = 64, .height = 32, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);

    const px = try renderBlurOverEdge(gpa, dev, &backend, target, geom.Color.rgb(1, 0, 0));
    const inside = 31 - 16;
    for ([_]usize{ 20, 31, 32, 44 }) |x| {
        try std.testing.expectEqual(@as(u8, 255), px[(inside * 64 + x) * 4]);
        try std.testing.expectEqual(@as(u8, 0), px[(inside * 64 + x) * 4 + 1]);
    }
    try std.testing.expectEqual(@as(u8, 255), px[(inside * 64 + 56) * 4 + 1]);
}

test "a backdrop blur masks each corner by its own radius" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();
    const target = try dev.createResource(.{ .image = .{ .width = 64, .height = 32, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();

    // White from x 20, so the blur brings grey to x 17 where the box covers it.
    var list = dl.DisplayList{};
    defer list.deinit(gpa);
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 20, .y = 0, .width = 44, .height = 32 }, .radius = 0, .color = geom.Color.rgb(1, 1, 1) } });
    try list.append(gpa, .{ .backdrop_blur = .{
        .rect = .{ .x = 16, .y = 8, .width = 32, .height = 16 },
        .radius = 8,
        .sigma = 4,
        .tint = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .corners = .{ .tl = 8, .tr = 0, .br = 0, .bl = 0 },
    } });
    try backend.render(ctx, target, .{ .width = 64, .height = 32 }, list, geom.Color.rgb(0, 0, 0));
    const px = try dev.mapResource(target);
    errdefer printRedRow(px, 64, 31 - 9);
    errdefer printRedRow(px, 64, 31 - 22);
    // Rows read back inverted. The round top left corner leaves (17, 9) black,
    // and the square bottom left corner blurs (17, 22).
    try std.testing.expectEqual(@as(u8, 0), px[((31 - 9) * 64 + 17) * 4]);
    try std.testing.expect(px[((31 - 22) * 64 + 17) * 4] > 0);
}

const RetainCheck = struct {
    old: ?[]const dl.Primitive = null,
    old_fp: []const damage.Footprint = &.{},
    new: []const dl.Primitive = &.{},
    full: damage.Box,
    changed: ?damage.Box = null,

    fn hook(ctx: *anyopaque, fps: []const damage.Footprint) ?damage.Box {
        const self: *RetainCheck = @ptrCast(@alignCast(ctx));
        const old = self.old orelse return self.full;
        self.changed = damage.between(old, self.old_fp, self.new, fps, self.full);
        return self.changed;
    }
};

/// The list keeps a pointer to the stops, so they must not be on the stack.
const retain_stops = [_]dl.GradientStop{
    .{ .offset = 0, .color = geom.Color.rgb(0.2, 0.3, 0.4) },
    .{ .offset = 1, .color = geom.Color.rgb(0.4, 0.1, 0.2) },
};

/// Write `b` over the stack below the caller, so that data a list points to on
/// a stack frame that is gone changes between frames.
noinline fn scribbleStack(b: u8) void {
    var junk: [4096]u8 = undefined;
    @memset(@as([]volatile u8, &junk), b);
}

fn retainFrame(gpa: std.mem.Allocator, font: *text.Font, list: *dl.DisplayList, glyphs: []const dl.PositionedGlyph, label: []const u8, button: geom.Color) !void {
    list.clear();
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 0, .y = 0, .width = 96, .height = 20 }, .radius = 0, .color = .{}, .gradient = .{ .stops = &retain_stops } } });
    try list.append(gpa, .{ .shadow = .{ .rect = .{ .x = 10, .y = 30, .width = 30, .height = 14 }, .radius = 4, .offset = .{ .x = 0, .y = 2 }, .blur = 4, .color = .{ .r = 0, .g = 0, .b = 0, .a = 0.5 } } });
    try list.append(gpa, .{ .push_clip = .{ .rect = .{ .x = 8, .y = 28, .width = 40, .height = 20 } } });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 10.4, .y = 30.3, .width = 29.7, .height = 13.9 }, .radius = 6.5, .color = button } });
    try list.append(gpa, .{ .pop_clip = {} });
    try list.append(gpa, .{ .text = .{ .glyphs = glyphs, .text = label, .font = font, .size = 16, .color = geom.Color.rgb(1, 1, 1), .origin = .{ .x = 4.37, .y = 50.21 }, .ascent = 14.6 } });
    try list.append(gpa, .{ .rrect = .{ .rect = .{ .x = 70, .y = 40, .width = 20, .height = 20 }, .radius = 10, .color = geom.Color.rgb(0, 0.8, 0.3), .stroke_width = 2 } });
}

test "a retained frame draws only the change and matches a full frame" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var font = try text.Font.load(gpa, text.builtin.neuropol_bytes);
    defer font.deinit(gpa);
    const W: u32 = 96;
    const H: u32 = 72;
    const vp: geom.PhysicalSize = .{ .width = W, .height = H };
    const bg = geom.Color.rgb(0.1, 0.1, 0.15);

    const glyphs0 = [_]dl.PositionedGlyph{ .{ .cp = 'T', .x = 0, .y = 0 }, .{ .cp = '0', .x = 11.73, .y = 0 } };
    const glyphs1 = [_]dl.PositionedGlyph{ .{ .cp = 'T', .x = 0, .y = 0 }, .{ .cp = '1', .x = 11.73, .y = 0 } };

    for ([_]bool{ true, false }) |flip| {
        var backend = try PrismBackend.init(dev, gpa);
        defer backend.deinit();
        backend.flip_y = flip;
        const kept = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
        defer dev.destroyResource(kept);
        const fresh = try dev.createResource(.{ .image = .{ .width = W, .height = H, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
        defer dev.destroyResource(fresh);
        const ctx = try dev.createContext();
        defer ctx.deinit();

        var first: dl.DisplayList = .{};
        defer first.deinit(gpa);
        var second: dl.DisplayList = .{};
        defer second.deinit(gpa);
        try retainFrame(gpa, &font, &first, &glyphs0, "T0", geom.Color.rgb(0.3, 0.3, 0.9));
        try retainFrame(gpa, &font, &second, &glyphs1, "T1", geom.Color.rgb(0.9, 0.3, 0.3));

        var shown: std.ArrayList(damage.Footprint) = .empty;
        defer shown.deinit(gpa);
        var next: std.ArrayList(damage.Footprint) = .empty;
        defer next.deinit(gpa);
        var check: RetainCheck = .{ .full = .{ .x0 = 0, .y0 = 0, .x1 = W, .y1 = H } };
        backend.retain = .{ .footprints = &shown, .ctx = &check, .damage = RetainCheck.hook };
        scribbleStack(0x3e);
        try backend.render(ctx, kept, vp, first, bg);

        // A pixel that the change does not reach, set to a value no frame draws.
        const kept_px = try dev.mapResource(kept);
        const row: usize = if (flip) H - 2 else 1;
        const sentinel = (row * W + W - 2) * 4;
        kept_px[sentinel..][0..4].* = .{ 1, 2, 3, 4 };

        check.old = first.primitives.items;
        check.old_fp = shown.items;
        check.new = second.primitives.items;
        backend.retain = .{ .footprints = &next, .ctx = &check, .damage = RetainCheck.hook };
        try backend.render(ctx, kept, vp, second, bg);
        const changed = check.changed.?;
        try std.testing.expect(changed.x1 - changed.x0 < W or changed.y1 - changed.y0 < H);
        try std.testing.expectEqual(@as(usize, second.primitives.items.len), next.items.len);

        backend.retain = null;
        scribbleStack(0x3f);
        try backend.render(ctx, fresh, vp, second, bg);
        const fresh_px = try dev.mapResource(fresh);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, kept_px[sentinel..][0..4]);
        kept_px[sentinel..][0..4].* = fresh_px[sentinel..][0..4].*;
        try std.testing.expectEqualSlices(u8, fresh_px, kept_px);
    }
}

test "a retained frame with no visible change keeps the target" {
    const gpa = std.testing.allocator;
    try requireRaster(gpa, std.testing.io);
    const sel = prism.drivers.createBestDevice(gpa, std.testing.io) orelse return error.NoPrismDevice;
    defer sel.device.deinit();
    const dev = sel.device;
    var backend = try PrismBackend.init(dev, gpa);
    defer backend.deinit();
    backend.flip_y = true;
    const target = try dev.createResource(.{ .image = .{ .width = 8, .height = 8, .format = .rgba8_unorm, .usage = .{ .render_target = true } } });
    defer dev.destroyResource(target);
    const ctx = try dev.createContext();
    defer ctx.deinit();
    var list: dl.DisplayList = .{};
    defer list.deinit(gpa);

    var fps: std.ArrayList(damage.Footprint) = .empty;
    defer fps.deinit(gpa);
    const none = struct {
        fn f(_: *anyopaque, _: []const damage.Footprint) ?damage.Box {
            return null;
        }
    }.f;
    var unused: u8 = 0;
    backend.retain = .{ .footprints = &fps, .ctx = &unused, .damage = none };
    const px = try dev.mapResource(target);
    @memset(px, 7);
    try backend.render(ctx, target, .{ .width = 8, .height = 8 }, list, geom.Color.rgb(1, 1, 1));
    for (px) |b| try std.testing.expectEqual(@as(u8, 7), b);
}

test "whole columns holds each primitive that overlaps the box, rows unchanged" {
    const fps = [_]damage.Footprint{
        .{ .box = .{ .x0 = 0, .y0 = 15, .x1 = 12, .y1 = 18 } },
        .{ .box = .{ .x0 = 30, .y0 = 0, .x1 = 40, .y1 = 5 } },
        .{ .box = .{ .x0 = 24, .y0 = 10, .x1 = 50, .y1 = 12 } },
        .{ .box = .{ .x0 = 5, .y0 = 19, .x1 = 25, .y1 = 30 } },
    };
    const out = PrismBackend.wholeColumns(.{ .x0 = 10, .y0 = 10, .x1 = 20, .y1 = 20 }, &fps);
    try std.testing.expectEqual(damage.Box{ .x0 = 0, .y0 = 10, .x1 = 50, .y1 = 20 }, out);
}
