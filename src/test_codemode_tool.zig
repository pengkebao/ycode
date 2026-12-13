//! Test root for the codemode tool (tools/codemode.zig). Lives at the src/
//! level so it can import both tools/ and js/ (a module rooted at src/tools
//! cannot import ../js).
const std = @import("std");
const codemode_tool = @import("tools/codemode.zig");
const tools = @import("tools/registry.zig");
const config = @import("core/config.zig");

/// Build a minimal classifier Model row (owned strings) for the models.*
/// sandbox test.
fn mkClassifierModel(alloc: std.mem.Allocator, provider: []const u8, id: []const u8) config.Config.Model {
    return .{
        .provider = alloc.dupe(u8, provider) catch unreachable,
        .id = alloc.dupe(u8, id) catch unreachable,
        .name = alloc.dupe(u8, "Test Classifier") catch unreachable,
        .base_url = alloc.dupe(u8, "http://127.0.0.1:1") catch unreachable,
        .api_key = alloc.dupe(u8, "") catch unreachable,
        .api = alloc.dupe(u8, "openai-decisions") catch unreachable,
        .model_type = .classifier,
    };
}

test {
    std.testing.refAllDecls(codemode_tool);
}

test "codemode e2e: script calls the real bash tool" {
    const alloc = std.testing.allocator;
    var reg = tools.Registry.init(alloc);
    defer reg.deinit();
    try tools.registerAll(&reg);

    const cm = reg.find("codemode") orelse return error.CodemodeMissing;
    try std.testing.expect(cm.active);

    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = std.testing.io, .cwd = ".", .registry = &reg };
    const res = cm.execute(cm, "{\"code\":\"const v = await tools.bash({ command: 'echo from-bash' }); return v.trim();\",\"timeout\":10000}", &ctx);
    defer alloc.free(@constCast(res.content));
    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "from-bash") != null);
}

test "codemode e2e: timeout is reported" {
    const alloc = std.testing.allocator;
    var reg = tools.Registry.init(alloc);
    defer reg.deinit();
    try tools.registerAll(&reg);

    const cm = reg.find("codemode").?;
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = std.testing.io, .cwd = ".", .registry = &reg };
    const res = cm.execute(cm, "{\"code\":\"while(true){}\",\"timeout\":150}", &ctx);
    defer alloc.free(@constCast(res.content));
    try std.testing.expect(res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "timed out") != null);
}

test "codemode e2e: models.* registry lookups (no network)" {
    const alloc = std.testing.allocator;
    var reg = tools.Registry.init(alloc);
    defer reg.deinit();
    try tools.registerAll(&reg);

    // Build a classifier provider (one classifier model, no chat models).
    const clf = mkClassifierModel(alloc, "testprov", "clf-1");
    defer {
        alloc.free(clf.provider);
        alloc.free(clf.id);
        alloc.free(clf.name);
        alloc.free(clf.base_url);
        alloc.free(clf.api_key);
        alloc.free(clf.api);
    }
    const special = &[_]config.Config.Model{clf};
    const prov = alloc.create(codemode_tool.ModelsProvider) catch unreachable;
    defer alloc.destroy(@as(*codemode_tool.ModelsProvider, @ptrFromInt(@intFromPtr(prov))));
    @as(*codemode_tool.ModelsProvider, @ptrFromInt(@intFromPtr(prov))).* = .{ .chat = &.{}, .special = special, .io = std.testing.io };

    const cm = reg.find("codemode").?;
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = std.testing.io, .cwd = ".", .registry = &reg, .models_provider = prov };

    // getModelsOfType lists the classifier.
    const r1 = cm.execute(cm, "{\"code\":\"const ms = await models.getModelsOfType('classifier'); return ms.length + ':' + ms[0].provider + '/' + ms[0].id;\",\"timeout\":10000}", &ctx);
    defer alloc.free(@constCast(r1.content));
    try std.testing.expect(!r1.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r1.content, "1:testprov/clf-1") != null);

    // getModelOfType returns the row.
    const r2 = cm.execute(cm, "{\"code\":\"const m = await models.getModelOfType('classifier','testprov','clf-1'); return m ? (m.id + ':' + m.type) : 'null';\",\"timeout\":10000}", &ctx);
    defer alloc.free(@constCast(r2.content));
    try std.testing.expect(!r2.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r2.content, "clf-1:classifier") != null);

    // getAvailableOfType: classifier with empty api_key is NOT available.
    const r3 = cm.execute(cm, "{\"code\":\"const ms = await models.getAvailableOfType('classifier'); return 'n=' + ms.length;\",\"timeout\":10000}", &ctx);
    defer alloc.free(@constCast(r3.content));
    try std.testing.expect(!r3.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r3.content, "n=0") != null);
}

test "codemode e2e: models global absent without a provider" {
    const alloc = std.testing.allocator;
    var reg = tools.Registry.init(alloc);
    defer reg.deinit();
    try tools.registerAll(&reg);

    const cm = reg.find("codemode").?;
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = std.testing.io, .cwd = ".", .registry = &reg };
    const res = cm.execute(cm, "{\"code\":\"return typeof models;\",\"timeout\":10000}", &ctx);
    defer alloc.free(@constCast(res.content));
    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "undefined") != null);
}
