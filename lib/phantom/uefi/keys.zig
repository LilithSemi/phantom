const std = @import("std");
const input = @import("../input.zig");

const Keysym = input.Keysym;

/// One key stroke from Simple Text Input Ex. `shift_state` is the raw
/// `KeyState.shift_state`. Its bits count only when bit 31 is set.
pub const Scan = struct {
    scan_code: u16 = 0,
    unicode_char: u16 = 0,
    shift_state: u32 = 0,
};

const shift_valid: u32 = 0x8000_0000;
const right_shift: u32 = 0x01;
const left_shift: u32 = 0x02;
const right_ctrl: u32 = 0x04;
const left_ctrl: u32 = 0x08;
const right_alt: u32 = 0x10;
const left_alt: u32 = 0x20;
const right_logo: u32 = 0x40;
const left_logo: u32 = 0x80;

/// What a hook did with a key.
pub const Verdict = enum { ignored, handled, quit };

/// Sees a key before the widgets.
pub const Hook = *const fn (ctx: ?*anyopaque, key: input.KeyEvent) Verdict;

pub const Route = enum { hook, quit, widgets };

/// Give the key to the hook first. A key that the hook handles or quits on does
/// not go to the widgets.
pub fn route(hook: ?Hook, ctx: ?*anyopaque, key: input.KeyEvent) Route {
    const f = hook orelse return .widgets;
    return switch (f(ctx, key)) {
        .ignored => .widgets,
        .handled => .hook,
        .quit => .quit,
    };
}

pub fn mods(shift_state: u32) input.Mods {
    if (shift_state & shift_valid == 0) return .{};
    return .{
        .shift = shift_state & (right_shift | left_shift) != 0,
        .ctrl = shift_state & (right_ctrl | left_ctrl) != 0,
        .alt = shift_state & (right_alt | left_alt) != 0,
        .super = shift_state & (right_logo | left_logo) != 0,
    };
}

fn scanKeysym(scan_code: u16) ?Keysym {
    return switch (scan_code) {
        0x01 => .up,
        0x02 => .down,
        0x03 => .right,
        0x04 => .left,
        0x05 => .home,
        0x06 => .end,
        0x07 => .insert,
        0x08 => .delete,
        0x09 => .page_up,
        0x0A => .page_down,
        0x0B => .f1,
        0x0C => .f2,
        0x0D => .f3,
        0x0E => .f4,
        0x0F => .f5,
        0x10 => .f6,
        0x11 => .f7,
        0x12 => .f8,
        0x13 => .f9,
        0x14 => .f10,
        0x15 => .f11,
        0x16 => .f12,
        0x17 => .escape,
        else => null,
    };
}

/// The key event for one stroke, or null when it is no key Phantom knows.
/// Text goes into `text_buf` and is valid until the next call.
pub fn toKeyEvent(scan: Scan, text_buf: *[4]u8) ?input.KeyEvent {
    var m = mods(scan.shift_state);
    if (scanKeysym(scan.scan_code)) |sym| return .{ .keysym = sym, .mods = m };

    const c = scan.unicode_char;
    const sym: Keysym = switch (c) {
        0 => return null,
        0x08, 0x7F => .backspace,
        0x09 => .tab,
        0x0A, 0x0D => .enter,
        0x01...0x07, 0x0B, 0x0C, 0x0E...0x1A => blk: {
            // A control code is the letter with ctrl held. 0x01 is ctrl and a.
            m.ctrl = true;
            break :blk Keysym.fromCodepoint(@as(u21, c) + 0x60);
        },
        0x1B...0x1F, 0x80...0x9F => return null,
        // A surrogate half is no full codepoint, so it gives no event.
        0xD800...0xDFFF => return null,
        else => Keysym.fromCodepoint(c),
    };

    // A shortcut carries no text, the same rule the terminal decoder follows.
    var text: ?[]const u8 = null;
    if (!m.ctrl and !m.alt) {
        if (sym.toCodepoint()) |cp| {
            const n = std.unicode.utf8Encode(cp, text_buf) catch unreachable;
            text = text_buf[0..n];
        }
    }
    return .{ .keysym = sym, .text = text, .mods = m };
}

const testing = std.testing;

fn expectKey(expected: Keysym, scan: Scan) !input.KeyEvent {
    var buf: [4]u8 = undefined;
    const ev = toKeyEvent(scan, &buf) orelse return error.TestExpectedKey;
    try testing.expectEqual(expected, ev.keysym);
    return ev;
}

test "scan codes map to named keys with no text" {
    const table = [_]struct { u16, Keysym }{
        .{ 0x01, .up },        .{ 0x02, .down },   .{ 0x03, .right },
        .{ 0x04, .left },      .{ 0x05, .home },   .{ 0x06, .end },
        .{ 0x07, .insert },    .{ 0x08, .delete }, .{ 0x09, .page_up },
        .{ 0x0A, .page_down }, .{ 0x0B, .f1 },     .{ 0x0C, .f2 },
        .{ 0x0D, .f3 },        .{ 0x0E, .f4 },     .{ 0x0F, .f5 },
        .{ 0x10, .f6 },        .{ 0x11, .f7 },     .{ 0x12, .f8 },
        .{ 0x13, .f9 },        .{ 0x14, .f10 },    .{ 0x15, .f11 },
        .{ 0x16, .f12 },       .{ 0x17, .escape },
    };
    for (table) |row| {
        const ev = try expectKey(row[1], .{ .scan_code = row[0] });
        try testing.expectEqual(null, ev.text);
        try testing.expect(ev.mods.none());
    }
}

test "backspace, tab and enter come from the unicode char" {
    try testing.expectEqual(null, (try expectKey(.backspace, .{ .unicode_char = 0x08 })).text);
    try testing.expectEqual(null, (try expectKey(.tab, .{ .unicode_char = 0x09 })).text);
    try testing.expectEqual(null, (try expectKey(.enter, .{ .unicode_char = 0x0D })).text);
}

test "printable ascii gives its keysym and text" {
    const ev = try expectKey(Keysym.fromCodepoint('a'), .{ .unicode_char = 'a' });
    try testing.expectEqualStrings("a", ev.text.?);
}

test "a non-ascii codepoint gives utf-8 text" {
    const ev = try expectKey(Keysym.fromCodepoint(0x3042), .{ .unicode_char = 0x3042 });
    try testing.expectEqualStrings("\u{3042}", ev.text.?);
}

test "a surrogate half gives no event" {
    var buf: [4]u8 = undefined;
    try testing.expectEqual(null, toKeyEvent(.{ .unicode_char = 0xD83D }, &buf));
    try testing.expectEqual(null, toKeyEvent(.{ .unicode_char = 0xDE00 }, &buf));
}

test "left and right modifier bits set the mods" {
    const v = shift_valid;
    try testing.expectEqual(input.Mods{ .shift = true }, mods(v | right_shift));
    try testing.expectEqual(input.Mods{ .shift = true }, mods(v | left_shift));
    try testing.expectEqual(input.Mods{ .ctrl = true }, mods(v | right_ctrl));
    try testing.expectEqual(input.Mods{ .ctrl = true }, mods(v | left_ctrl));
    try testing.expectEqual(input.Mods{ .alt = true }, mods(v | right_alt));
    try testing.expectEqual(input.Mods{ .alt = true }, mods(v | left_alt));
    try testing.expectEqual(input.Mods{ .super = true }, mods(v | right_logo));
    try testing.expectEqual(input.Mods{ .super = true }, mods(v | left_logo));
}

test "modifier bits do not count without the valid bit" {
    try testing.expect(mods(left_shift | left_ctrl | left_alt | left_logo).none());
    const ev = try expectKey(.up, .{ .scan_code = 0x01, .shift_state = left_shift });
    try testing.expect(ev.mods.none());
}

test "shift and tab is tab with shift, as the terminal decoder reports it" {
    const ev = try expectKey(.tab, .{ .unicode_char = 0x09, .shift_state = shift_valid | left_shift });
    try testing.expect(ev.mods.shift);
    try testing.expectEqual(null, ev.text);
}

test "shift and a letter keeps the text" {
    const ev = try expectKey(Keysym.fromCodepoint('A'), .{ .unicode_char = 'A', .shift_state = shift_valid | right_shift });
    try testing.expect(ev.mods.shift);
    try testing.expectEqualStrings("A", ev.text.?);
}

test "a control code is the letter with ctrl and no text" {
    const a = try expectKey(Keysym.fromCodepoint('a'), .{ .unicode_char = 0x01 });
    try testing.expect(a.mods.ctrl);
    try testing.expectEqual(null, a.text);
    const z = try expectKey(Keysym.fromCodepoint('z'), .{ .unicode_char = 0x1A });
    try testing.expect(z.mods.ctrl);
    try testing.expectEqual(null, z.text);
}

test "a letter with ctrl or alt held carries no text" {
    const c = try expectKey(Keysym.fromCodepoint('c'), .{ .unicode_char = 'c', .shift_state = shift_valid | left_ctrl });
    try testing.expectEqual(null, c.text);
    const x = try expectKey(Keysym.fromCodepoint('x'), .{ .unicode_char = 'x', .shift_state = shift_valid | right_alt });
    try testing.expectEqual(null, x.text);
}

test "an unknown scan code with no unicode char gives null" {
    var buf: [4]u8 = undefined;
    try testing.expectEqual(null, toKeyEvent(.{ .scan_code = 0x68 }, &buf));
    try testing.expectEqual(null, toKeyEvent(.{}, &buf));
}

const HookProbe = struct {
    calls: u32 = 0,
    take: Verdict,
    last: ?Keysym = null,

    fn hook(ctx: ?*anyopaque, key: input.KeyEvent) Verdict {
        const self: *HookProbe = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.last = key.keysym;
        return self.take;
    }
};

test "with no hook every key goes to the widgets" {
    try testing.expectEqual(Route.widgets, route(null, null, .{ .keysym = .tab }));
}

test "a key the hook uses does not go to the widgets" {
    var probe: HookProbe = .{ .take = .handled };
    const plus = Keysym.fromCodepoint('+');
    try testing.expectEqual(Route.hook, route(HookProbe.hook, &probe, .{ .keysym = plus, .text = "+" }));
    try testing.expectEqual(1, probe.calls);
    try testing.expectEqual(plus, probe.last.?);
}

test "a key the hook refuses goes to the widgets after the hook sees it" {
    var probe: HookProbe = .{ .take = .ignored };
    try testing.expectEqual(Route.widgets, route(HookProbe.hook, &probe, .{ .keysym = .enter }));
    try testing.expectEqual(1, probe.calls);
    try testing.expectEqual(Keysym.enter, probe.last.?);
}

test "a hook can end the session" {
    var probe: HookProbe = .{ .take = .quit };
    try testing.expectEqual(Route.quit, route(HookProbe.hook, &probe, .{ .keysym = .escape }));
    try testing.expectEqual(1, probe.calls);
}
