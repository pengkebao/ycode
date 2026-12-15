//! Test root for the web tools (P1). src/-rooted: registry.zig imports pull
//! in codemode.zig whose ../ imports rule out a src/tools/ zig test root.
const std = @import("std");
const testing = std.testing;
const web = @import("tools/web.zig");
test {
    _ = @import("tools/web.zig");
}

// (Real-network round-trip lives in the E2E notes; unit tests here stay
// hermetic — std has no clean way to read the runtime environ in a 0.17
// test root, and CI must not hit live APIs.)

test {
    _ = @import("tools/todo.zig");
}
