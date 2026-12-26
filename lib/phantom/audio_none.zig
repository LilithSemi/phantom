//! A stand-in for the parts of Chorus that Phantom uses, for targets with no audio.
//! A context never connects, so a player never exists.

const std = @import("std");

pub const Player = struct {
    pub fn init(_: *Context, _: struct {}) error{NoAudio}!*Player {
        return error.NoAudio;
    }

    pub fn deinit(_: *Player) void {}
};

pub const Context = struct {
    disconnected: bool = false,

    pub const Options = struct {
        app_name: []const u8 = "",
        environ: ?*const std.process.Environ.Map = null,
    };

    pub fn init(_: std.mem.Allocator, _: std.Io, _: Options) error{NoAudio}!*Context {
        return error.NoAudio;
    }

    pub fn deinit(_: *Context) void {}

    pub fn dispatch(_: *Context) error{}!u32 {
        return 0;
    }

    pub fn reconnect(_: *Context) error{}!void {}

    pub fn timeoutMs(_: *Context) ?u32 {
        return null;
    }
};
