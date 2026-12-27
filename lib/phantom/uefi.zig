//! The UEFI host. It draws the tree on the GOP framebuffer through the software
//! rasterizer and takes keys from the console input.
const std = @import("std");
const phantom = @import("../phantom.zig");
const tui_pixels = @import("backend/tui_pixels.zig");
const damage = @import("backend/damage.zig");
pub const pixels = @import("uefi/pixels.zig");
pub const keys = @import("uefi/keys.zig");

const efi = std.os.uefi;
const BootServices = efi.tables.BootServices;
const Gop = efi.protocol.GraphicsOutput;
const TextInputEx = efi.protocol.SimpleTextInputEx;
const TextInput = efi.protocol.SimpleTextInput;

/// The period of the clock timer.
pub const tick_ns: u64 = 16 * std.time.ns_per_ms;

pub const Options = struct {
    title: []const u8 = "phantom",
    /// Reverse-DNS id of the app. Kept for parity with the other hosts.
    app_id: []const u8 = "phantom",
    /// Where recovered faults go. Null drops them. The console output can draw
    /// on the same screen as the GOP, so the session does not open it itself.
    diagnostics: ?*std.Io.Writer = null,
    /// Sees each key before the widgets. `.handled` keeps the key from the
    /// widgets and the next frame builds the tree again. Use it to change a
    /// model that the widgets read: change the model here and return `.handled`,
    /// and the next frame shows the change. `.quit` ends the session, so `run`
    /// returns. `.ignored` sends the key to the widgets.
    on_key: ?*const fn (ctx: ?*anyopaque, key: phantom.input.KeyEvent) KeyVerdict = null,
    on_key_ctx: ?*anyopaque = null,
};

pub const KeyVerdict = keys.Verdict;

pub const Uefi = struct {
    /// Run the tree until the session stops. The app owns the firmware for as
    /// long as this runs. Without a GOP this returns `error.NoGraphicsOutput`
    /// before the first frame.
    pub fn run(gpa: std.mem.Allocator, root: phantom.Root, opts: Options) !void {
        var session: Session = undefined;
        try session.init(gpa, root, opts);
        defer session.deinit();
        while (try session.step()) {}
    }
};

const Input = union(enum) {
    ex: *TextInputEx,
    simple: *TextInput,
    none,

    fn event(self: Input) ?efi.Event {
        return switch (self) {
            .ex => |p| p.wait_for_key_ex,
            .simple => |p| p.wait_for_key,
            .none => null,
        };
    }

    /// The next key stroke, or null when no key is waiting.
    fn read(self: Input) !?keys.Scan {
        switch (self) {
            .ex => |p| {
                const k = p.readKeyStroke() catch |err| switch (err) {
                    error.NotReady => return null,
                    else => return err,
                };
                return .{
                    .scan_code = k.input.scan_code,
                    .unicode_char = k.input.unicode_char,
                    .shift_state = @bitCast(k.state.shift),
                };
            },
            .simple => |p| {
                const k = p.readKeyStroke() catch |err| switch (err) {
                    error.NotReady => return null,
                    else => return err,
                };
                return .{ .scan_code = k.scan_code, .unicode_char = k.unicode_char };
            },
            .none => return null,
        }
    }
};

/// How a frame reaches the screen.
const Output = union(enum) {
    /// A linear framebuffer in a format that `pixels` can write.
    linear: struct { base: []u8, stride: usize, format: pixels.Format },
    /// Any other GOP. The frame goes through `blt` from a BGRX buffer.
    blt: []Gop.BltPixel,
};

/// One running UEFI app. `init`, then `step` until it returns false, then
/// `deinit`. Build it at a stable address, because the owner keeps pointers
/// into its fields.
pub const Session = struct {
    gpa: std.mem.Allocator,
    opts: Options,
    bs: *BootServices,
    gop: *Gop,
    output: Output,
    input: Input,
    timer: efi.Event,
    /// The timer signals seen so far. Each is one `tick_ns` of the clock when
    /// the CPU has no counter.
    ticks: u64,
    counter: ?Counter,
    viewport: phantom.PhysicalSize,
    root: phantom.Root,
    /// True when `el` is the tree of `root` and not an error box.
    mounted: bool,
    /// The next frame builds the tree again from `root`.
    stale: bool,

    arena: std.heap.ArenaAllocator,
    sink: phantom.FaultSink,
    owner: phantom.BuildOwner,
    focus_mgr: phantom.FocusManager,
    el: *phantom.Element,
    canvas: phantom.Canvas,
    surface: tui_pixels.PixelSurface,
    /// The display list on screen now. A frame with the same list is not drawn.
    snapshot: phantom.display_list.Snapshot,
    /// Where each primitive of `snapshot` draws.
    shown: std.ArrayList(damage.Footprint),
    /// Where each primitive of the frame in progress draws.
    next: std.ArrayList(damage.Footprint),
    /// The pixels the frame in progress changes, or null for none.
    changed: ?pixels.Rect,
    dispatch: phantom.input.Dispatcher,
    running: bool,

    /// Find the display and the keyboard and mount the tree. On failure this
    /// undoes what it did, so the caller must not call `deinit`.
    pub fn init(self: *Session, gpa: std.mem.Allocator, root: phantom.Root, opts: Options) !void {
        self.gpa = gpa;
        self.opts = opts;
        self.bs = efi.system_table.boot_services orelse return error.NoBootServices;
        self.gop = (try self.bs.locateProtocol(Gop, null)) orelse return error.NoGraphicsOutput;

        const info = self.gop.mode.info;
        const width: u32 = info.horizontal_resolution;
        const height: u32 = info.vertical_resolution;
        if (width == 0 or height == 0) return error.NoGraphicsOutput;
        self.viewport = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) };

        const linear_format: ?pixels.Format = switch (info.pixel_format) {
            .red_green_blue_reserved_8_bit_per_color => .rgbx,
            .blue_green_red_reserved_8_bit_per_color => .bgrx,
            else => null,
        };
        const fb_base = self.gop.mode.frame_buffer_base;
        self.output = if (linear_format != null and fb_base != 0) .{ .linear = .{
            .base = @as([*]u8, @ptrFromInt(fb_base))[0..self.gop.mode.frame_buffer_size],
            .stride = info.pixels_per_scan_line,
            .format = linear_format.?,
        } } else .{ .blt = try gpa.alloc(Gop.BltPixel, @as(usize, width) * height) };
        errdefer if (self.output == .blt) gpa.free(self.output.blt);

        self.input = findInput(self.bs);
        self.timer = try self.bs.createEvent(.{ .timer = true }, .{});
        errdefer self.bs.closeEvent(self.timer) catch {};
        try self.bs.setTimer(self.timer, .periodic, tick_ns / 100);
        self.ticks = 0;
        self.counter = Counter.calibrate(self.bs);

        self.arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.arena.deinit();
        self.sink = .{ .diagnostics = opts.diagnostics };
        self.owner = .{ .gpa = gpa, .sink = &self.sink, .io = std.Io.failing };
        errdefer self.owner.deinit();

        _ = try phantom.View.open(&self.owner, .{
            .title = opts.title,
            .size = .{ .width = self.viewport.width, .height = self.viewport.height },
        });
        const view = self.owner.activeView().?;

        // The tree calls back into the focus manager when it comes down, so the
        // manager must outlive it.
        self.focus_mgr = .{};
        errdefer self.focus_mgr.deinit(gpa);
        self.owner.focus = &self.focus_mgr;

        var bctx = phantom.BuildContext{ .arena = self.arena.allocator(), .owner = &self.owner };
        const root_widget = root.call(&bctx);
        var mq = phantom.MediaQuery{ .data = &view.metrics, .child = root_widget };
        self.root = root;
        self.mounted = self.sink.ok();
        self.stale = false;
        self.el = if (self.mounted)
            try mq.widget().mount(&bctx, null)
        else eb: {
            const errbox = phantom.ErrorBox{};
            break :eb try errbox.widget().mount(&bctx, null);
        };
        errdefer self.el.deinit(gpa);

        self.canvas = phantom.Canvas.init(gpa);
        self.canvas.sink = &self.sink;
        errdefer self.canvas.deinit();

        self.surface = try tui_pixels.PixelSurface.init(gpa, std.Io.failing, width, height);
        errdefer self.surface.deinit();
        self.owner.render_device = .{ .device_ptr = &self.surface.device, .context_ptr = &self.surface.ctx };
        self.snapshot = .{};
        self.shown = .empty;
        self.next = .empty;
        self.changed = null;
        self.surface.backend.retain = .{ .footprints = &self.next, .ctx = self, .damage = onDamage };

        self.dispatch = .{};
        self.owner.dispatcher = &self.dispatch;
        self.running = true;
    }

    /// The tree comes down before the focus manager, see `init`.
    pub fn deinit(self: *Session) void {
        self.snapshot.deinit(self.gpa);
        self.shown.deinit(self.gpa);
        self.next.deinit(self.gpa);
        self.surface.deinit();
        self.canvas.deinit();
        self.el.deinit(self.gpa);
        self.focus_mgr.deinit(self.gpa);
        self.owner.deinit();
        self.arena.deinit();
        self.bs.closeEvent(self.timer) catch {};
        if (self.output == .blt) self.gpa.free(self.output.blt);
        self.* = undefined;
    }

    /// Draw one frame, then sleep until the next tick or key, then dispatch the
    /// keys. Returns false once the session has stopped.
    pub fn step(self: *Session) !bool {
        if (!self.running) return false;
        try self.renderFrame();
        try self.wait();
        self.pumpInput();
        return self.running;
    }

    /// Stop at the end of the current step.
    pub fn requestStop(self: *Session) void {
        self.running = false;
    }

    /// Build the tree again from the root and draw the next frame, also when
    /// the display list does not change. Call it after a change to a model
    /// that the widgets read.
    pub fn invalidate(self: *Session) void {
        self.stale = true;
        self.snapshot.reset();
    }

    /// The session clock in nanoseconds. Without a CPU counter it counts timer
    /// signals. A periodic timer signal does not queue, so that clock runs
    /// slow while a frame takes longer than a tick.
    pub fn now(self: *const Session) phantom.Scheduler.Nanos {
        if (self.counter) |c| return c.elapsed();
        return @as(phantom.Scheduler.Nanos, self.ticks) * tick_ns;
    }

    fn wait(self: *Session) !void {
        var events: [2]efi.Event = undefined;
        events[0] = self.timer;
        var n: usize = 1;
        if (self.input.event()) |e| {
            events[1] = e;
            n = 2;
        }
        _, const index = try self.bs.waitForEvent(events[0..n]);
        if (index == 0) self.ticks += 1;
    }

    fn renderFrame(self: *Session) !void {
        var bctx = phantom.BuildContext{ .arena = self.arena.allocator(), .owner = &self.owner };
        self.owner.scheduler.tick(self.now());
        if (self.stale) {
            self.stale = false;
            self.rebuildRoot(&bctx);
        }
        self.owner.flushDirty(&bctx);
        try self.focus_mgr.collect(self.gpa, self.el);

        self.canvas.clear();
        const ro = self.el.renderObject() orelse return error.NoRootRenderObject;
        _ = ro.layout(phantom.BoxConstraints.tightScaled(self.viewport, 1.0));
        try self.focus_mgr.paintWithPopup(ro, &self.canvas, self.owner.popup);

        defer _ = self.arena.reset(.retain_capacity);
        const list = self.canvas.list;
        if (self.snapshot.previous() != null and self.snapshot.matches(list)) return;
        // After a failure the screen can differ from the snapshot, so the next
        // frame draws all pixels.
        errdefer self.snapshot.reset();
        self.changed = null;
        const rgba = try self.surface.renderFrame(list, phantom.ColorScheme.tokyoNight().bg);
        if (self.changed) |rect| try self.present(rgba, rect);
        std.mem.swap(std.ArrayList(damage.Footprint), &self.shown, &self.next);
        try self.snapshot.capture(self.gpa, list);
    }

    /// Called by the renderer with the footprints of the frame in progress.
    fn onDamage(ctx: *anyopaque, footprints: []const damage.Footprint) ?damage.Box {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const full: damage.Box = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(self.surface.width), .y1 = @intCast(self.surface.height) };
        const box = if (self.snapshot.previous()) |old|
            damage.between(old, self.shown.items, self.canvas.list.primitives.items, footprints, full) orelse return null
        else
            full;
        self.changed = .{
            .x = @intCast(box.x0),
            .y = @intCast(box.y0),
            .w = @intCast(box.x1 - box.x0),
            .h = @intCast(box.y1 - box.y0),
        };
        return box;
    }

    /// Show the pixels of `rect`. The other pixels on screen stay as they are.
    fn present(self: *Session, rgba: []const u8, rect: pixels.Rect) !void {
        const width: usize = self.surface.width;
        switch (self.output) {
            .linear => |fb| pixels.convertRect(fb.base, fb.stride, rgba, width, rect, fb.format),
            .blt => |buf| {
                pixels.convertRect(std.mem.sliceAsBytes(buf), width, rgba, width, rect, .bgrx);
                const delta = width * @sizeOf(Gop.BltPixel);
                try self.gop.blt(buf.ptr, .blt_buffer_to_video, rect.x, rect.y, rect.x, rect.y, rect.w, rect.h, delta);
            },
        }
    }

    fn pumpInput(self: *Session) void {
        var text_buf: [4]u8 = undefined;
        while (true) {
            const scan = self.input.read() catch |err| {
                // The loop goes on, so a later key can still arrive.
                self.diagnostic("uefi key read failed: {t}\n", .{err});
                self.sink.report(.protocol, "uefi key read failed");
                return;
            } orelse return;
            const ev = keys.toKeyEvent(scan, &text_buf) orelse continue;
            switch (keys.route(self.opts.on_key, self.opts.on_key_ctx, ev)) {
                // The screen still shows the snapshot, so only the
                // primitives that change draw again.
                .hook => self.stale = true,
                .quit => {
                    self.requestStop();
                    return;
                },
                .widgets => _ = self.focus_mgr.dispatch(ev),
            }
        }
    }

    /// A stateful widget below the root builds again in this update, so it
    /// reads the model again.
    fn rebuildRoot(self: *Session, bctx: *phantom.BuildContext) void {
        if (!self.mounted) return;
        const view = self.owner.activeView() orelse return;
        var mq = phantom.MediaQuery{ .data = &view.metrics, .child = self.root.call(bctx) };
        mq.widget().update(self.el, bctx) catch |err| {
            self.diagnostic("uefi root build failed: {t}\n", .{err});
            self.sink.report(.build_failed, "uefi root build failed");
        };
    }

    fn diagnostic(self: *Session, comptime fmt: []const u8, args: anytype) void {
        const w = self.sink.diagnostics orelse return;
        w.print(fmt, args) catch {};
        w.flush() catch {};
    }
};

/// A free-running CPU counter, so that the clock follows real time while a
/// frame takes longer than a tick. The UEFI time service can have a
/// resolution of one second.
const Counter = struct {
    start: u64,
    /// Counts per second, found with `stall` at start.
    hz: u64,

    const calibrate_us = 10_000;

    fn calibrate(bs: *BootServices) ?Counter {
        const before = read() orelse return null;
        bs.stall(calibrate_us) catch return null;
        const after = read() orelse return null;
        if (after <= before) return null;
        return .{ .start = after, .hz = (after - before) * (std.time.us_per_s / calibrate_us) };
    }

    fn elapsed(self: Counter) phantom.Scheduler.Nanos {
        const counts = (read() orelse self.start) -% self.start;
        return @intCast(@as(u128, counts) * std.time.ns_per_s / self.hz);
    }

    fn read() ?u64 {
        return switch (@import("builtin").cpu.arch) {
            .riscv64 => asm volatile ("rdtime %[r]"
                : [r] "=r" (-> u64),
            ),
            .aarch64 => asm volatile ("mrs %[r], cntvct_el0"
                : [r] "=r" (-> u64),
            ),
            .x86_64 => blk: {
                var lo: u32 = undefined;
                var hi: u32 = undefined;
                asm volatile ("rdtsc"
                    : [lo] "={eax}" (lo),
                      [hi] "={edx}" (hi),
                );
                break :blk @as(u64, hi) << 32 | lo;
            },
            else => null,
        };
    }
};

fn findInput(bs: *BootServices) Input {
    const st = efi.system_table;
    if (st.console_in_handle) |handle| {
        if (bs.handleProtocol(TextInputEx, handle) catch null) |ex| return .{ .ex = ex };
    }
    if (st.con_in) |simple| return .{ .simple = simple };
    return .none;
}
