// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Declarations of the C functions in third_party/audio (ua.h). Programs that
//! use this must link the `ua` library the build makes.

pub const Dec = opaque {};
pub extern fn ua_dec_open(path: [*:0]const u8, rate: *u32, channels: *u32, total_frames: *u64) ?*Dec;
pub extern fn ua_dec_read(d: *Dec, out: [*]i16, frames: usize) usize;
pub extern fn ua_dec_close(d: *Dec) void;

pub const Out = opaque {};
pub extern fn ua_out_open(rate: u32, channels: u32, use_null: c_int) ?*Out;
pub extern fn ua_out_write(o: *Out, frames: [*]const i16, count: usize) usize;
pub extern fn ua_out_played(o: *Out) u64;
pub extern fn ua_out_drain(o: *Out) void;
pub extern fn ua_out_pause(o: *Out, paused: c_int) void;
pub extern fn ua_out_close(o: *Out) void;
