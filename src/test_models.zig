//! Test root for the models.* registry/wire module (ai/models_api.zig).
//! Lives at the src/ level so it can import both ai/ and core/.
const std = @import("std");
const models_api = @import("ai/models_api.zig");

test {
    std.testing.refAllDecls(models_api);
}
