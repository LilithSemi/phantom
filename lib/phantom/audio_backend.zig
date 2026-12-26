//! The audio library for this target. UEFI has no audio, so it gets a stand-in.

pub const chorus = if (@import("builtin").os.tag == .uefi) @import("audio_none.zig") else @import("chorus");
