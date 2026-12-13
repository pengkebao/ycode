//! Test root for the cache-warming economics (ai/cache_warming.zig). Pure.
const std = @import("std");
const cache_warming = @import("ai/cache_warming.zig");

test {
    std.testing.refAllDecls(cache_warming);
}
