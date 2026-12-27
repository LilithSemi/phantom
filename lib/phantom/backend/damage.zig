//! The pixels that change from one display list to the next, found from where
//! each primitive draws and not from the pixels.
const std = @import("std");
const dl = @import("../display_list.zig");
const geom = @import("../geometry.zig");

/// A box of pixels from (x0, y0) up to but not including (x1, y1).
pub const Box = struct {
    x0: i32 = 0,
    y0: i32 = 0,
    x1: i32 = 0,
    y1: i32 = 0,

    pub fn isEmpty(b: Box) bool {
        return b.x1 <= b.x0 or b.y1 <= b.y0;
    }

    /// The smallest box that holds both.
    pub fn join(a: Box, b: Box) Box {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }

    pub fn intersect(a: Box, b: Box) Box {
        const r: Box = .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
        return if (r.isEmpty()) .{} else r;
    }

    pub fn overlaps(a: Box, b: Box) bool {
        return !a.intersect(b).isEmpty();
    }

    fn eql(a: Box, b: Box) bool {
        if (a.isEmpty() or b.isEmpty()) return a.isEmpty() and b.isEmpty();
        return std.meta.eql(a, b);
    }
};

/// Where one primitive draws.
pub const Footprint = struct {
    /// All pixels the primitive can write.
    box: Box = .{},
    /// The scroll offset the primitive draws under.
    offset: geom.PhysicalOffset = .zero,
    /// The pixels a backdrop blur reads. Empty for other primitives.
    reads: Box = .{},

    fn eql(a: Footprint, b: Footprint) bool {
        return a.box.eql(b.box) and a.reads.eql(b.reads) and std.meta.eql(a.offset, b.offset);
    }
};

/// The box of pixels that can differ between the frame of `old` and the frame of
/// `new`, or null when no pixel differs. Each list has one footprint for each
/// primitive, else this returns `full`.
///
/// The primitives at the start and at the end that are the same in both lists
/// draw the same pixels, so only the primitives between them are part of the
/// box. A backdrop blur after them reads pixels, so it is part of the box when
/// it reads a pixel in the box.
pub fn between(
    old: []const dl.Primitive,
    old_fp: []const Footprint,
    new: []const dl.Primitive,
    new_fp: []const Footprint,
    full: Box,
) ?Box {
    if (old.len != old_fp.len or new.len != new_fp.len) return full;
    const same = struct {
        fn f(a: dl.Primitive, a_fp: Footprint, b: dl.Primitive, b_fp: Footprint) bool {
            return a_fp.eql(b_fp) and dl.primitiveEql(a, b);
        }
    }.f;

    var head: usize = 0;
    while (head < old.len and head < new.len and same(old[head], old_fp[head], new[head], new_fp[head])) head += 1;
    var tail: usize = 0;
    while (tail < old.len - head and tail < new.len - head) : (tail += 1) {
        const i = old.len - 1 - tail;
        const j = new.len - 1 - tail;
        if (!same(old[i], old_fp[i], new[j], new_fp[j])) break;
    }

    var box: Box = .{};
    for (old_fp[head .. old.len - tail]) |f| box = box.join(f.box);
    for (new_fp[head .. new.len - tail]) |f| box = box.join(f.box);
    if (box.isEmpty()) return null;

    // A blur that grows the box can change what a later blur reads.
    var grew = true;
    while (grew) {
        grew = false;
        for (new_fp[new.len - tail ..]) |f| {
            if (!f.reads.overlaps(box)) continue;
            const joined = box.join(f.box);
            if (std.meta.eql(joined, box)) continue;
            box = joined;
            grew = true;
        }
    }
    box = box.intersect(full);
    return if (box.isEmpty()) null else box;
}

fn rrect(x: f32, color: f32) dl.Primitive {
    return .{ .rrect = .{
        .rect = .{ .x = x, .y = 0, .width = 4, .height = 4 },
        .radius = 0,
        .color = .{ .r = color, .g = 0, .b = 0 },
    } };
}

fn at(x: i32) Footprint {
    return .{ .box = .{ .x0 = x, .y0 = 0, .x1 = x + 4, .y1 = 4 } };
}

const full_box: Box = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 100 };

test "the same list changes no pixel" {
    const prims = [_]dl.Primitive{ rrect(0, 1), rrect(10, 1) };
    const fps = [_]Footprint{ at(0), at(10) };
    try std.testing.expect(between(&prims, &fps, &prims, &fps, full_box) == null);
}

test "a changed primitive gives its box" {
    const old = [_]dl.Primitive{ rrect(0, 1), rrect(10, 1), rrect(20, 1) };
    const new = [_]dl.Primitive{ rrect(0, 1), rrect(10, 0.5), rrect(20, 1) };
    const fps = [_]Footprint{ at(0), at(10), at(20) };
    try std.testing.expectEqual(at(10).box, between(&old, &fps, &new, &fps, full_box).?);
}

test "a moved primitive gives its old and its new box" {
    const old = [_]dl.Primitive{ rrect(0, 1), rrect(10, 1) };
    const new = [_]dl.Primitive{ rrect(0, 1), rrect(30, 1) };
    const old_fp = [_]Footprint{ at(0), at(10) };
    const new_fp = [_]Footprint{ at(0), at(30) };
    try std.testing.expectEqual(Box{ .x0 = 10, .y0 = 0, .x1 = 34, .y1 = 4 }, between(&old, &old_fp, &new, &new_fp, full_box).?);
}

test "an added and a removed primitive give their boxes" {
    const old = [_]dl.Primitive{ rrect(0, 1), rrect(20, 1) };
    const new = [_]dl.Primitive{ rrect(0, 1), rrect(10, 1), rrect(20, 1) };
    const old_fp = [_]Footprint{ at(0), at(20) };
    const new_fp = [_]Footprint{ at(0), at(10), at(20) };
    try std.testing.expectEqual(at(10).box, between(&old, &old_fp, &new, &new_fp, full_box).?);
    try std.testing.expectEqual(at(10).box, between(&new, &new_fp, &old, &old_fp, full_box).?);
}

test "the same primitive under another scroll offset is a change" {
    const prims = [_]dl.Primitive{rrect(0, 1)};
    const old_fp = [_]Footprint{at(0)};
    var new_fp = old_fp;
    new_fp[0].offset = .{ .x = 0, .y = 3 };
    try std.testing.expectEqual(at(0).box, between(&prims, &old_fp, &prims, &new_fp, full_box).?);
}

test "a change inside no visible pixel changes nothing" {
    const old = [_]dl.Primitive{rrect(0, 1)};
    const new = [_]dl.Primitive{rrect(0, 0.5)};
    const fps = [_]Footprint{.{}};
    try std.testing.expect(between(&old, &fps, &new, &fps, full_box) == null);
}

test "a later blur that reads the box joins it, and so can the blur after it" {
    const old = [_]dl.Primitive{ rrect(0, 1), rrect(40, 1), rrect(80, 1) };
    const new = [_]dl.Primitive{ rrect(0, 0.5), rrect(40, 1), rrect(80, 1) };
    // The second reads the first, the third reads the second.
    const blur_a: Footprint = .{ .box = at(40).box, .reads = .{ .x0 = 2, .y0 = 0, .x1 = 44, .y1 = 4 } };
    const blur_b: Footprint = .{ .box = at(80).box, .reads = .{ .x0 = 42, .y0 = 0, .x1 = 84, .y1 = 4 } };
    const fps = [_]Footprint{ at(0), blur_a, blur_b };
    try std.testing.expectEqual(Box{ .x0 = 0, .y0 = 0, .x1 = 84, .y1 = 4 }, between(&old, &fps, &new, &fps, full_box).?);
}

test "footprints that do not match the primitives give the full box" {
    const prims = [_]dl.Primitive{rrect(0, 1)};
    const fps = [_]Footprint{at(0)};
    try std.testing.expectEqual(full_box, between(&prims, &fps, &prims, &.{}, full_box).?);
}

test "the box stays inside the full box" {
    const old = [_]dl.Primitive{rrect(0, 1)};
    const new = [_]dl.Primitive{rrect(0, 0.5)};
    const fps = [_]Footprint{.{ .box = .{ .x0 = -5, .y0 = -5, .x1 = 200, .y1 = 3 } }};
    try std.testing.expectEqual(Box{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 3 }, between(&old, &fps, &new, &fps, full_box).?);
}
