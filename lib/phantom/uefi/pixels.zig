const std = @import("std");

pub const Format = enum { rgbx, bgrx };

/// One RGBA8 pixel row converted to the framebuffer layout, 4 bytes per pixel.
pub fn convertRow(dst: []u8, src: []const u8, format: Format) void {
    std.debug.assert(dst.len == src.len and src.len % 4 == 0);
    var i: usize = 0;
    while (i < src.len) : (i += 4) {
        switch (format) {
            .rgbx => {
                dst[i] = src[i];
                dst[i + 1] = src[i + 1];
                dst[i + 2] = src[i + 2];
            },
            .bgrx => {
                dst[i] = src[i + 2];
                dst[i + 1] = src[i + 1];
                dst[i + 2] = src[i];
            },
        }
        dst[i + 3] = 0;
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
    std.debug.assert(stride >= width);
    std.debug.assert(src.len == width * height * 4);
    if (height == 0) return;
    std.debug.assert(dst.len >= ((height - 1) * stride + width) * 4);
    const row_bytes = width * 4;
    for (0..height) |y| {
        const d = y * stride * 4;
        const s = y * row_bytes;
        convertRow(dst[d..][0..row_bytes], src[s..][0..row_bytes], format);
    }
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
