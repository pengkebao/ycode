//! Test root for the web tools (P1). src/-rooted: registry.zig imports pull
//! in codemode.zig whose ../ imports rule out a src/tools/ zig test root.
const std = @import("std");
test {
    _ = @import("tools/web.zig");
}
