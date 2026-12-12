//! Test root for the llama.cpp router catalog module (ai/llama.zig). Lives at
//! the src/ level so it can import both ai/ and core/ (a module rooted at
//! src/ai cannot import ../core).
const std = @import("std");
const llama = @import("ai/llama.zig");

test {
    std.testing.refAllDecls(llama);
}
