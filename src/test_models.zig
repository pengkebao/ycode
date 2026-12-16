//! Test root for the models.* registry/wire module (ai/models_api.zig).
//! Lives at the src/ level so it can import both ai/ and core/.
const std = @import("std");
const models_api = @import("ai/models_api.zig");

test {
    std.testing.refAllDecls(models_api);
}

const config = @import("core/config.zig");

// models.json `input` array gates supports_images: a text-only model
// (input:["text"]) must NOT receive image_url parts (GLM 400 1210
// "messages.content.type 参数非法"), an image-capable one keeps them,
// and a missing field keeps the permissive default.
test "models.json input array gates supports_images" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const tmp_path = root_buf[0..root_len];

    const models_json =
        \\{ "providers": { "p": { "baseUrl": "https://example.invalid/v1", "api": "openai-completions", "apiKey": "k",
        \\  "models": [
        \\    { "id": "text-only", "input": ["text"] },
        \\    { "id": "vision", "input": ["text", "image"] },
        \\    { "id": "unspecified" }
        \\  ] } } }
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "models.json", .data = models_json });

    // Environ carrying YCODE_AGENT_DIR=<tmp> (POSIX: array of KEY=VALUE C
    // strings).
    const env_buf = try std.fmt.allocPrint(alloc, "YCODE_AGENT_DIR={s}\x00", .{tmp_path});
    defer alloc.free(env_buf);
    const env_entry: [*:0]const u8 = @ptrCast(env_buf.ptr);
    const entries: [1]?[*:0]const u8 = .{env_entry};
    const env_slice: [:null]const ?[*:0]const u8 = @ptrCast(&entries);
    const environ: std.process.Environ = .{ .block = .{ .slice = env_slice } };

    var cfg = try config.load(io, alloc, environ);
    defer cfg.deinit(alloc);

    const m_text = cfg.findModel("p/text-only") orelse return error.ModelMissing;
    try std.testing.expect(!m_text.supports_images);
    const m_vision = cfg.findModel("p/vision") orelse return error.ModelMissing;
    try std.testing.expect(m_vision.supports_images);
    const m_default = cfg.findModel("p/unspecified") orelse return error.ModelMissing;
    try std.testing.expect(m_default.supports_images);
}
