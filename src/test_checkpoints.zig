//! Test root for the checkpoints module (src/-rooted: checkpoints.zig's
//! ../tools/shell.zig import rules out a src/core/ zig test root).
const std = @import("std");
test {
    _ = @import("core/checkpoints.zig");
}
