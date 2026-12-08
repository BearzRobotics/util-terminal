// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The result type shared by all functional checks.

pub const Outcome = enum {
    /// The terminal did what was asked.
    pass,
    /// The terminal answered, but not as required (or with an error).
    fail,
    /// The terminal did not reply.
    no_reply,
    /// Not run because a check it depends on did not pass.
    skipped,
};

pub const Result = struct {
    outcome: Outcome,
    /// Detail for the user. May hold untrusted bytes from the terminal's
    /// reply, which borrow from the caller's buffer; empty if there is none.
    message: []const u8 = "",
};
