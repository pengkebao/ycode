//! Test root for the shell abstraction (tools/shell.zig): spawn/exec,
//! truncation limits, and the PowerShell command-wrapping helpers (E6).
//! Lives at the src/ level so it can import tools/.
const std = @import("std");
const shell = @import("tools/shell.zig");

test {
    std.testing.refAllDecls(shell);
}
