// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Control-sequence introducers and terminators shared by every protocol.
//! Reference: ECMA-48 (5th ed.) §5.3-5.4; xterm "Control Sequences" document.

pub const ESC = "\x1b";
pub const BEL = "\x07";
/// Control Sequence Introducer.
pub const CSI = "\x1b[";
/// Operating System Command introducer.
pub const OSC = "\x1b]";
/// Device Control String introducer.
pub const DCS = "\x1bP";
/// Application Program Command introducer (used by the Kitty graphics protocol).
pub const APC = "\x1b_";
/// String Terminator (ESC \).
pub const ST = "\x1b\\";
