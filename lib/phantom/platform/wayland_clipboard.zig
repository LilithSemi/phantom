//! A separate Wayland connection for the compositor's data-control clipboard.
const std = @import("std");
const wl = @import("wayland");
const platform = @import("../platform.zig");

const Clipboard = @This();
const linux = std.os.linux;
const max_bytes = 16 * 1024 * 1024;
const timeout_ns = 2 * std.time.ns_per_s;

const Protocol = enum {
    ext,
    wlr,

    fn interface(protocol: Protocol) []const u8 {
        return switch (protocol) {
            .ext => "ext_data_control_manager_v1",
            .wlr => "zwlr_data_control_manager_v1",
        };
    }
};

const Mime = enum(u8) {
    plain = 1,
    utf8_string,
    utf8_spaced,
    utf8,

    fn name(mime: Mime) []const u8 {
        return switch (mime) {
            .plain => "text/plain",
            .utf8_string => "UTF8_STRING",
            .utf8_spaced => "text/plain; charset=utf-8",
            .utf8 => "text/plain;charset=utf-8",
        };
    }

    fn parse(value: []const u8) ?Mime {
        for (std.enums.values(Mime)) |mime| {
            if (std.mem.eql(u8, mime.name(), value)) return mime;
        }
        return null;
    }
};

const Source = struct {
    text: []u8,
    cancelled: bool = false,
};

const Sending = struct {
    fd: linux.fd_t,
    source: u32,
    offset: usize = 0,
    deadline: i96,
};

const Receiving = struct {
    fd: linux.fd_t,
    text: std.ArrayList(u8) = .empty,
    deadline: i96,
};

conn: wl.client.Connection,
registry: u32,
barrier: u32,
handshake_deadline: i96,
ready: bool = false,
seat_global: ?u32 = null,
ext_global: ?u32 = null,
wlr_global: ?u32 = null,
manager: u32 = 0,
device: u32 = 0,
offers: std.AutoHashMapUnmanaged(u32, ?Mime) = .empty,
selection: u32 = 0,
sources: std.AutoHashMapUnmanaged(u32, Source) = .empty,
current_source: u32 = 0,
pending_write: ?[]u8 = null,
pending_read: ?platform.ClipboardReadSink = null,
incoming: ?Receiving = null,
outgoing: std.ArrayList(Sending) = .empty,

pub fn init(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Clipboard {
    var conn = try wl.client.connect(gpa, io, path);
    errdefer conn.deinit();
    const registry = try wl.client.getRegistry(&conn);
    const barrier = try wl.client.sync(&conn);
    return .{
        .conn = conn,
        .registry = registry,
        .barrier = barrier,
        .handshake_deadline = std.Io.Clock.now(.awake, io).nanoseconds + timeout_ns,
    };
}

pub fn deinit(self: *Clipboard) void {
    const gpa = self.conn.allocator;
    self.clearIncoming();
    for (self.outgoing.items) |send| _ = linux.close(send.fd);
    self.outgoing.deinit(gpa);
    var sources = self.sources.valueIterator();
    while (sources.next()) |source| gpa.free(source.text);
    self.sources.deinit(gpa);
    self.offers.deinit(gpa);
    if (self.pending_write) |text| gpa.free(text);
    self.conn.deinit();
}

pub fn unavailable(self: *Clipboard) void {
    self.finishRead(null);
}

pub fn read(self: *Clipboard, sink: platform.ClipboardReadSink) bool {
    if (self.pending_read != null) return false;
    self.pending_read = sink;
    return true;
}

pub fn write(self: *Clipboard, text: []const u8) bool {
    if (text.len > max_bytes or !std.unicode.utf8ValidateSlice(text)) return false;
    const gpa = self.conn.allocator;
    const copy = gpa.dupe(u8, text) catch return false;
    if (self.pending_write) |previous| gpa.free(previous);
    self.pending_write = copy;
    return true;
}

pub fn poll(self: *Clipboard) !void {
    // Only consume complete socket messages. The Wayland decoder also collects
    // the file descriptors attached to source.send events.
    var buffer: [8192]u8 = undefined;
    for (0..64) |_| {
        if (!try self.messageReady()) break;
        var event = try wl.client.dispatchOne(&self.conn, &buffer);
        try self.handleEvent(&event);
    }
    if (!self.ready and self.expired(self.handshake_deadline)) return error.ClipboardHandshakeTimedOut;

    if (self.ready) {
        if (self.pending_write) |text| {
            self.pending_write = null;
            try self.publish(text);
        }
        if (self.pending_read != null and self.incoming == null) try self.startRead();
    }
    self.pollReceive();
    self.pollSend();
}

fn messageReady(self: *Clipboard) !bool {
    const fd = self.conn.stream.socket.handle;
    var header: [8]u8 = undefined;
    const received = linux.recvfrom(fd, &header, header.len, linux.MSG.PEEK | linux.MSG.DONTWAIT, null, null);
    switch (linux.errno(received)) {
        .AGAIN, .INTR => return false,
        .SUCCESS => {},
        else => return error.ClipboardDisconnected,
    }
    if (received == 0) return error.ClipboardDisconnected;
    if (received < header.len) return false;

    const message = try wl.Reader.parseHeader(&header);
    if (message.size < header.len) return error.InvalidClipboardMessage;
    var available: c_int = 0;
    if (linux.errno(linux.ioctl(fd, linux.T.FIONREAD, @intFromPtr(&available))) != .SUCCESS)
        return error.ClipboardDisconnected;
    return available >= message.size;
}

fn handleEvent(self: *Clipboard, event: *wl.Reader) !void {
    const id = event.object_id;
    if (id == 1 and event.opcode == 0) return error.ClipboardProtocolError;
    if (id == self.registry and event.opcode == 0) {
        const global = try wl.client.decodeRegistryGlobal(event);
        if (std.mem.eql(u8, global.interface, "wl_seat") and self.seat_global == null) self.seat_global = global.name;
        if (std.mem.eql(u8, global.interface, Protocol.ext.interface())) self.ext_global = global.name;
        if (std.mem.eql(u8, global.interface, Protocol.wlr.interface())) self.wlr_global = global.name;
    } else if (id == self.barrier and event.opcode == 0) {
        if (self.device == 0) {
            try self.bindDevice();
        } else {
            self.ready = true;
        }
    } else if (id == self.device) {
        switch (event.opcode) {
            0 => try self.offers.put(self.conn.allocator, try event.readUint(), null),
            1 => {
                const selection = try event.readUint();
                if (self.selection != selection) try self.destroyOffer(self.selection);
                self.selection = selection;
            },
            2 => return error.ClipboardDeviceFinished,
            3 => try self.destroyOffer(try event.readUint()), // Primary selection is separate.
            else => {},
        }
    } else if (self.offers.getPtr(id)) |offer| {
        if (event.opcode != 0) return;
        const name = (try event.readString()) orelse return;
        const choice = Mime.parse(name) orelse return;
        if (offer.* == null or @backingInt(choice) > @backingInt(offer.*.?)) offer.* = choice;
    } else if (self.sources.getPtr(id)) |source| {
        switch (event.opcode) {
            0 => {
                const name = try event.readString();
                const fd = self.conn.takeFd() orelse return error.ClipboardFileDescriptorMissing;
                if (!self.queueSend(id, name, fd)) _ = linux.close(fd);
            },
            1 => {
                if (self.current_source == id) self.current_source = 0;
                source.cancelled = true;
                try self.sendObject(id, 1, null);
                self.releaseSource(id);
            },
            else => {},
        }
    }
}

fn bindDevice(self: *Clipboard) !void {
    const seat_global = self.seat_global orelse return error.ClipboardSeatUnavailable;
    const selected: Protocol = if (self.ext_global != null) .ext else .wlr;
    const global = self.ext_global orelse self.wlr_global orelse return error.ClipboardProtocolUnavailable;
    self.manager = try wl.client.bindGlobal(&self.conn, self.registry, global, selected.interface(), 1);
    const seat = try wl.client.bindGlobal(&self.conn, self.registry, seat_global, "wl_seat", 1);

    const writer = &self.conn.wire_writer;
    const gpa = self.conn.allocator;
    self.device = self.conn.objects.allocId();
    try writer.begin(gpa, self.manager, 1);
    try writer.writeNewId(gpa, self.device);
    try writer.writeObject(gpa, seat);
    try self.conn.sendMessage(writer.finish());
    self.barrier = try wl.client.sync(&self.conn);
}

fn sendObject(self: *Clipboard, id: u32, opcode: u16, arg: ?u32) !void {
    const writer = &self.conn.wire_writer;
    const gpa = self.conn.allocator;
    try writer.begin(gpa, id, opcode);
    if (arg) |value| try writer.writeUint(gpa, value);
    try self.conn.sendMessage(writer.finish());
}

fn destroyOffer(self: *Clipboard, id: u32) !void {
    if (self.offers.remove(id)) try self.sendObject(id, 1, null);
}

fn publish(self: *Clipboard, text: []u8) !void {
    const gpa = self.conn.allocator;
    const id = self.conn.objects.allocId();
    self.sources.put(gpa, id, .{ .text = text }) catch |err| {
        gpa.free(text);
        return err;
    };
    try self.sendObject(self.manager, 0, id);
    const writer = &self.conn.wire_writer;
    for ([_]Mime{ .utf8, .plain, .utf8_string }) |mime| {
        try writer.begin(gpa, id, 0);
        try writer.writeString(gpa, mime.name());
        try self.conn.sendMessage(writer.finish());
    }
    try self.sendObject(self.device, 0, id);
    self.current_source = id;
}

fn startRead(self: *Clipboard) !void {
    if (self.sources.get(self.current_source)) |source| {
        self.finishRead(source.text);
        return;
    }
    const mime = (self.offers.get(self.selection) orelse null) orelse {
        self.finishRead("");
        return;
    };

    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.ClipboardPipeUnavailable;
    errdefer _ = linux.close(pipe[0]);
    defer _ = linux.close(pipe[1]);
    try nonblocking(pipe[0]);
    const writer = &self.conn.wire_writer;
    const gpa = self.conn.allocator;
    try writer.begin(gpa, self.selection, 0);
    try writer.writeString(gpa, mime.name());
    try wl.shm.sendFd(self.conn.stream.socket.handle, writer.finish(), pipe[1]);
    self.incoming = .{ .fd = pipe[0], .deadline = self.deadline() };
}

fn pollReceive(self: *Clipboard) void {
    const receive = if (self.incoming) |*incoming| incoming else return;
    if (self.expired(receive.deadline)) {
        self.clearIncoming();
        self.finishRead(null);
        return;
    }
    var buffer: [16384]u8 = undefined;
    const count = linux.read(receive.fd, &buffer, buffer.len);
    switch (linux.errno(count)) {
        .SUCCESS => if (count == 0) {
            self.finishRead(if (std.unicode.utf8ValidateSlice(receive.text.items)) receive.text.items else "");
            self.clearIncoming();
        } else {
            if (receive.text.items.len + count <= max_bytes) {
                if (receive.text.appendSlice(self.conn.allocator, buffer[0..count])) |_| {
                    receive.deadline = self.deadline();
                    return;
                } else |_| {}
            }
            self.clearIncoming();
            self.finishRead(null);
        },
        .AGAIN, .INTR => {},
        else => {
            self.clearIncoming();
            self.finishRead(null);
        },
    }
}

fn finishRead(self: *Clipboard, text: ?[]const u8) void {
    const sink = self.pending_read orelse return;
    self.pending_read = null;
    sink.on_text(sink.ctx, text);
}

fn clearIncoming(self: *Clipboard) void {
    if (self.incoming) |*receive| {
        _ = linux.close(receive.fd);
        receive.text.deinit(self.conn.allocator);
        self.incoming = null;
    }
}

fn queueSend(self: *Clipboard, id: u32, name: ?[]const u8, fd: linux.fd_t) bool {
    if (Mime.parse(name orelse return false) == null or self.outgoing.items.len >= 8) return false;
    if (linux.errno(linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC)) != .SUCCESS) return false;
    nonblocking(fd) catch return false;
    self.outgoing.append(self.conn.allocator, .{ .fd = fd, .source = id, .deadline = self.deadline() }) catch return false;
    return true;
}

fn pollSend(self: *Clipboard) void {
    var index: usize = 0;
    while (index < self.outgoing.items.len) {
        const send = &self.outgoing.items[index];
        const source = self.sources.get(send.source).?;
        if (send.offset < source.text.len and !self.expired(send.deadline)) {
            const chunk = source.text[send.offset..][0..@min(65536, source.text.len - send.offset)];
            const count = linux.write(send.fd, chunk.ptr, chunk.len);
            switch (linux.errno(count)) {
                .AGAIN, .INTR => {
                    index += 1;
                    continue;
                },
                .SUCCESS => {
                    send.offset += count;
                    send.deadline = self.deadline();
                    if (send.offset < source.text.len) {
                        index += 1;
                        continue;
                    }
                },
                else => {},
            }
        }
        const completed = self.outgoing.swapRemove(index);
        _ = linux.close(completed.fd);
        self.releaseSource(completed.source);
    }
}

fn releaseSource(self: *Clipboard, id: u32) void {
    const source = self.sources.get(id) orelse return;
    if (!source.cancelled) return;
    for (self.outgoing.items) |send| {
        if (send.source == id) return;
    }
    _ = self.sources.remove(id);
    self.conn.allocator.free(source.text);
}

fn nonblocking(fd: linux.fd_t) !void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return error.ClipboardFileDescriptorUnavailable;
    const bit: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    if (linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | bit)) != .SUCCESS)
        return error.ClipboardFileDescriptorUnavailable;
}

fn deadline(self: *const Clipboard) i96 {
    return std.Io.Clock.now(.awake, self.conn.io).nanoseconds + timeout_ns;
}

fn expired(self: *const Clipboard, until: i96) bool {
    return std.Io.Clock.now(.awake, self.conn.io).nanoseconds >= until;
}

test "Wayland clipboard recognizes UTF-8 text offers" {
    try std.testing.expectEqual(Mime.utf8, Mime.parse("text/plain;charset=utf-8").?);
    try std.testing.expectEqual(Mime.utf8_string, Mime.parse("UTF8_STRING").?);
    try std.testing.expect(Mime.parse("image/png") == null);
}
