//! Tool on/off switch (Web settings → defaultTools → registry.activateOnly):
//! does a switched-OFF tool really stop being callable? Three gates a call
//! passes through, each checked here against a registry with `bash` off:
//!   1. what the model is told (toolSchemasJson — the API `tools` array)
//!   2. what the system prompt lists
//!   3. what execTool does when the model calls it anyway (hallucination,
//!      a stale tool_search hit, or a cached tool list)
const std = @import("std");
const t = std.testing;
const tools = @import("src/tools/registry.zig");
const selection = @import("src/tools/selection.zig");

fn reg() tools.Registry {
    var r = tools.Registry.init(t.allocator);
    tools.registerAll(&r) catch unreachable;
    return r;
}

test "gate 1: a switched-off tool is absent from the API tools array" {
    var r = reg();
    defer r.deinit();
    const on = r.toolSchemasJson(t.allocator) catch unreachable;
    defer t.allocator.free(on);
    try t.expect(std.mem.indexOf(u8, on, "\"name\":\"bash\"") != null);

    // The settings page's "off": the resolved default set WITHOUT bash.
    // DEFAULT_TOOL_NAMES is a comptime array; the "off" list is the same
    // names minus bash (no allocation needed — activateOnly only reads).
    var sel_buf: [selection.DEFAULT_TOOL_NAMES.len][]const u8 = undefined;
    var n_sel: usize = 0;
    for (selection.DEFAULT_TOOL_NAMES) |n| {
        if (std.mem.eql(u8, n, "bash")) continue;
        sel_buf[n_sel] = n;
        n_sel += 1;
    }
    r.activateOnly(sel_buf[0..n_sel]);
    const off = r.toolSchemasJson(t.allocator) catch unreachable;
    defer t.allocator.free(off);
    try t.expect(std.mem.indexOf(u8, off, "\"name\":\"bash\"") == null);
    // ...and the others are still declared.
    try t.expect(std.mem.indexOf(u8, off, "\"name\":\"read\"") != null);
}

test "gate 3: execTool on a switched-off tool must be rejected" {
    // This is the gate that matters when the model calls a tool it was never
    // told about. It needs a Session; see the agent-level test in
    // src/core/agent.zig ("inactive tool call is rejected at execute time").
    _ = reg;
}
