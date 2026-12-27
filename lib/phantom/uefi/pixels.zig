const std = @import("std");
const builtin = @import("builtin");

pub const Format = enum { rgbx, bgrx };

/// A rectangle of pixels.
pub const Rect = struct { x: usize, y: usize, w: usize, h: usize };

/// One RGBA8 pixel row converted to the framebuffer layout, 4 bytes per pixel.
pub fn convertRow(dst: []u8, src: []const u8, format: Format) void {
    std.debug.assert(dst.len == src.len and src.len % 4 == 0);
    switch (format) {
        inline else => |f| rowAs(f, dst, src),
    }
}

/// A tightly packed RGBA8 surface converted to a framebuffer whose rows are
/// `stride` pixels apart. The bytes after `width` in each row do not change.
pub fn convertSurface(
    dst: []u8,
    stride: usize,
    src: []const u8,
    width: usize,
    height: usize,
    format: Format,
) void {
    std.debug.assert(src.len == width * height * 4);
    convertRect(dst, stride, src, width, .{ .x = 0, .y = 0, .w = width, .h = height }, format);
}

/// The pixels in `rect` of a tightly packed RGBA8 surface `width` pixels wide,
/// converted to the same place in a framebuffer whose rows are `stride` pixels
/// apart. The other framebuffer bytes do not change.
pub fn convertRect(
    dst: []u8,
    stride: usize,
    src: []const u8,
    width: usize,
    rect: Rect,
    format: Format,
) void {
    std.debug.assert(stride >= width);
    std.debug.assert(rect.x + rect.w <= width);
    if (rect.w == 0 or rect.h == 0) return;
    std.debug.assert(src.len >= (rect.y + rect.h) * width * 4);
    std.debug.assert(dst.len >= ((rect.y + rect.h - 1) * stride + rect.x + rect.w) * 4);
    const row_bytes = rect.w * 4;
    for (rect.y..rect.y + rect.h) |y| {
        const d = (y * stride + rect.x) * 4;
        const s = (y * width + rect.x) * 4;
        convertRow(dst[d..][0..row_bytes], src[s..][0..row_bytes], format);
    }
}

fn rowAs(comptime format: Format, dst: []u8, src: []const u8) void {
    const n = src.len / 4;
    const da = @intFromPtr(dst.ptr);
    const sa = @intFromPtr(src.ptr);
    if (builtin.cpu.arch.endian() != .little or da % 4 != 0 or sa % 4 != 0) {
        for (0..n) |i| {
            const p = src[i * 4 ..][0..4];
            const v = pack(format, u32, std.mem.readInt(u32, p, .little));
            dst[i * 4 ..][0..4].* = .{ @truncate(v), @truncate(v >> 8), @truncate(v >> 16), 0 };
        }
        return;
    }

    const d32: [*]u32 = @ptrCast(@alignCast(dst.ptr));
    const s32: [*]const u32 = @ptrCast(@alignCast(src.ptr));
    var i: usize = 0;
    // Two pixels in each 64 bit word when both rows can reach 8 byte alignment.
    if ((da ^ sa) % 8 == 0 and n >= 2) {
        if (da % 8 != 0) {
            d32[0] = pack(format, u32, s32[0]);
            i = 1;
        }
        const pairs = (n - i) / 2;
        const d64: [*]u64 = @ptrCast(@alignCast(d32 + i));
        const s64: [*]const u64 = @ptrCast(@alignCast(s32 + i));
        for (d64[0..pairs], s64[0..pairs]) |*d, s| d.* = pack(format, u64, s);
        i += pairs * 2;
    }
    for (d32[i..n], s32[i..n]) |*d, s| d.* = pack(format, u32, s);
}

/// Little endian RGBA8 pixels in each 32 bit lane of `w`, in the framebuffer
/// layout with a zero pad byte.
inline fn pack(comptime format: Format, comptime T: type, w: T) T {
    // One bit at the bottom of each 32 bit lane.
    const lanes: T = std.math.maxInt(T) / 0xffff_ffff;
    return switch (format) {
        .rgbx => w & lanes * 0x00ff_ffff,
        .bgrx => {
            // Red xor blue in the low byte, then xor it into both bytes.
            const d = ((w >> 16) ^ w) & lanes * 0x0000_00ff;
            return (w ^ (d | d << 16)) & lanes * 0x00ff_ffff;
        },
    };
}

test "bgrx swaps red and blue and clears the pad byte" {
    const src = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255 };
    var dst: [8]u8 = undefined;
    convertRow(&dst, &src, .bgrx);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0, 6, 5, 4, 0 }, &dst);
}

test "rgbx keeps order and clears the pad byte" {
    const src = [_]u8{ 1, 2, 3, 255 };
    var dst: [4]u8 = undefined;
    convertRow(&dst, &src, .rgbx);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0 }, &dst);
}

test "surface with a stride equal to the width" {
    const src = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255, 10, 11, 12, 255 };
    var dst: [16]u8 = undefined;
    convertSurface(&dst, 2, &src, 2, 2, .bgrx);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 0, 6, 5, 4, 0, 9, 8, 7, 0, 12, 11, 10, 0 }, &dst);
}

test "surface with a stride larger than the width keeps the row padding" {
    const src = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255 };
    // One pixel per row, three pixels of stride.
    var dst: [20]u8 = @splat(0xAA);
    convertSurface(&dst, 3, &src, 1, 2, .rgbx);
    try std.testing.expectEqualSlices(u8, &.{
        1,    2,    3,    0,
        0xAA, 0xAA, 0xAA, 0xAA,
        0xAA, 0xAA, 0xAA, 0xAA,
        4,    5,    6,    0,
        0xAA, 0xAA, 0xAA, 0xAA,
    }, &dst);
}

test "surface with no rows writes nothing" {
    var dst: [4]u8 = @splat(0xAA);
    convertSurface(&dst, 1, &.{}, 1, 0, .bgrx);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xAA, 0xAA, 0xAA }, &dst);
}

/// The bytes of one pixel converted one byte at a time, for the tests.
fn slowPixel(format: Format, p: []const u8) [4]u8 {
    return switch (format) {
        .rgbx => .{ p[0], p[1], p[2], 0 },
        .bgrx => .{ p[2], p[1], p[0], 0 },
    };
}

fn fillPattern(buf: []u8, seed: u8) void {
    for (buf, 0..) |*b, i| b.* = @truncate(i *% 37 +% seed);
}

test "rows of every length and alignment match the byte conversion" {
    var src_buf: [8 * 4 + 64]u8 align(8) = undefined;
    var dst_buf: [8 * 4 + 64]u8 align(8) = undefined;
    fillPattern(&src_buf, 11);
    for ([_]Format{ .rgbx, .bgrx }) |format| {
        for (0..13) |n| {
            for ([_]usize{ 0, 1, 4, 8, 12 }) |src_off| {
                for ([_]usize{ 0, 2, 4, 8 }) |dst_off| {
                    @memset(&dst_buf, 0xAA);
                    const src = src_buf[src_off..][0 .. n * 4];
                    const dst = dst_buf[dst_off..][0 .. n * 4];
                    convertRow(dst, src, format);
                    for (0..n) |i| {
                        try std.testing.expectEqualSlices(u8, &slowPixel(format, src[i * 4 ..][0..4]), dst[i * 4 ..][0..4]);
                    }
                    for (dst_buf[0..dst_off]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
                    for (dst_buf[dst_off + n * 4 ..]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
                }
            }
        }
    }
}

test "a rect gives the full conversion inside it and leaves the rest alone" {
    const width = 7;
    const height = 5;
    const stride = 9;
    var src: [width * height * 4]u8 align(4) = undefined;
    fillPattern(&src, 3);
    var full: [stride * height * 4]u8 align(8) = @splat(0xAA);
    convertSurface(&full, stride, &src, width, height, .bgrx);

    const rects = [_]Rect{
        .{ .x = 0, .y = 0, .w = width, .h = height },
        .{ .x = 0, .y = 0, .w = 1, .h = 1 },
        .{ .x = width - 1, .y = height - 1, .w = 1, .h = 1 },
        .{ .x = 1, .y = 2, .w = 3, .h = 2 },
        .{ .x = 2, .y = 0, .w = width - 2, .h = height },
        .{ .x = 3, .y = 1, .w = 4, .h = 4 },
        .{ .x = 4, .y = 4, .w = 0, .h = 1 },
    };
    for (rects) |r| {
        var dst: [stride * height * 4]u8 align(8) = @splat(0xAA);
        convertRect(&dst, stride, &src, width, r, .bgrx);
        for (0..height) |y| {
            for (0..stride) |x| {
                const o = (y * stride + x) * 4;
                const inside = x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
                const want: []const u8 = if (inside) full[o..][0..4] else &.{ 0xAA, 0xAA, 0xAA, 0xAA };
                try std.testing.expectEqualSlices(u8, want, dst[o..][0..4]);
            }
        }
    }
}
