//! Test root for the llama.cpp router catalog module (ai/llama.zig). Lives at
//! the src/ level so it can import both ai/ and core/ (a module rooted at
//! src/ai cannot import ../core).
const std = @import("std");
const llama = @import("ai/llama.zig");

test {
    std.testing.refAllDecls(llama);
}

test "uriEncode: unreserved pass, space/other encoded" {
    var al = std.testing.allocator;
    // Unreserved + '/' + ':' pass through; space, '&', '=' encoded.
    const a = try llama.uriEncode(al, "gpt/gguf:q4");
    defer al.free(a);
    try std.testing.expectEqualStrings("gpt/gguf:q4", a);
    const b = try llama.uriEncode(al, "a b&c=d");
    defer al.free(b);
    try std.testing.expectEqualStrings("a%20b%26c%3Dd", b);
    const c = try llama.uriEncode(al, "");
    defer al.free(c);
    try std.testing.expectEqualStrings("", c);
}
