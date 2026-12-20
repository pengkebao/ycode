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

test "httpGet: loopback target deinit-safe (no ProxyState segfault)" {
    // Regression: ProxyState.map was a bare `= undefined` pointer; loopback
    // targets skip installProxy so deinit dereferenced it and segfaulted on
    // EVERY loopback httpGet. A closed loopback port refuses fast, but the
    // call must return a clean error and tear down the proxy state without
    // crashing. (Hermetic: 127.0.0.1 is local, CI-safe.)
    const io = std.Io.Threaded.global_single_threaded.io();
    const gpa = std.heap.page_allocator;
    var got_err = false;
    var success = false;
    blk: {
        const res = web.httpGet(gpa, io, std.process.Environ.empty, "http://127.0.0.1:1/", 1024, null, null, null) catch break :blk;
        // Success is unexpected for a closed port; free and fall through.
        gpa.free(res.body);
        gpa.free(res.content_type);
        success = true;
    }
    got_err = !success;
    // A closed loopback port must refuse (no success), and the call must
    // have torn down its proxy state without crashing (the regression).
    try testing.expect(got_err);
}
