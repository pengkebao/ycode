//! Pure-Zig image resize for the `read` tool (pi parity: utils/image-resize).
//!
//! Why: a `read` of a 4000x3000 screenshot sends ~3 MB of base64 to the
//! provider, which bills images by pixel tiles and caps per-image size
//! (Anthropic 5 MB, OpenAI 20 MB). pi resizes every image through Photon
//! (Rust/WASM) before it enters the context. ycode is zero-dependency, so this
//! module does the same job with std only:
//!
//!   decode (PNG / JPEG)  →  Lanczos3 resize  →  encode (PNG or JPEG)
//!
//! Strategy (pi image-resize-core.js, same constants):
//!   1. If the image is already within maxWidth x maxHeight AND its base64
//!      size is below maxBytes, pass it through untouched.
//!   2. Otherwise resize to fit, try PNG and JPEG (qualities 80,85,70,55,40),
//!      pick the smallest encoding under maxBytes.
//!   3. Still too large: shrink by 0.75x and retry, down to 1x1.
//!
//! Format support: PNG (8/16-bit gray/RGB with or without alpha, palette,
//! Adam7 interlace) and JPEG (baseline + progressive, gray / YCbCr / CMYK,
//! 4:4:4, 4:2:2, 4:2:0, 4:1:1, restart markers). GIF/WebP/BMP are not
//! decodable here; they pass through unchanged (the read tool still sends
//! them, exactly as before).

const std = @import("std");
const png = @import("image_png.zig");
const jpeg = @import("image_jpeg.zig");

pub const Error = error{
    UnsupportedFormat,
    Corrupt,
    TooLarge,
    OutOfMemory,
};

// ── public API ───────────────────────────────────────────────────────

pub const Options = struct {
    max_width: u32 = 2000,
    max_height: u32 = 2000,
    /// Max ENCODED (base64) size in bytes (pi: 4.5 MB).
    max_bytes: usize = 4_500_000,
    jpeg_quality: u8 = 80,
    /// Settings "Auto-resize images" = false (pi images.autoResize):
    /// skip the downscale entirely and hand back the original bytes.
    no_resize: bool = false,
};

pub const Result = struct {
    /// Encoded image bytes (owned by `alloc`). Free with `alloc.free`.
    data: []u8,
    /// "image/png" or "image/jpeg" (static).
    mime: []const u8,
    original_width: u32,
    original_height: u32,
    width: u32,
    height: u32,
    /// True when the output differs from the input.
    was_resized: bool,
};

/// 8-bit RGBA, row-major, no padding.
pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []u8,
    pub fn deinit(self: *const Image, alloc: std.mem.Allocator) void {
        alloc.free(self.rgba);
    }
};

/// Decode + resize + re-encode. `bytes` are the RAW (not base64) image bytes.
/// When the image already fits, `data` is a copy of `bytes` and `mime` is the
/// input mime. Formats this module cannot decode return `error.UnsupportedFormat`.
pub fn process(alloc: std.mem.Allocator, bytes: []const u8, mime_in: []const u8, opts: Options) Error!Result {
    // Format sniffing: the extension-derived mime wins, the magic bytes are
    // the fallback (a .png that is really a JPEG still decodes).
    const is_jpeg = std.mem.eql(u8, mime_in, "image/jpeg") or std.mem.eql(u8, mime_in, "image/jpg") or
        (bytes.len >= 2 and bytes[0] == 0xFF and bytes[1] == 0xD8);
    const is_png = std.mem.eql(u8, mime_in, "image/png") or
        (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n"));
    const kind: Format = if (is_jpeg) .jpeg else if (is_png) .png else return error.UnsupportedFormat;

    var img: Image = switch (kind) {
        .png => png.decode(alloc, bytes) catch |e| return mapDecodeError(e),
        .jpeg => jpeg.decode(alloc, bytes) catch |e| return mapDecodeError(e),
    };
    defer img.deinit(alloc);

    const in_mime: []const u8 = if (kind == .jpeg) "image/jpeg" else "image/png";

    // Step 1: already within every limit (or resizing disabled) → pass through.
    if (opts.no_resize or (img.width <= opts.max_width and img.height <= opts.max_height and base64Len(bytes.len) < opts.max_bytes)) {
        const copy = try alloc.dupe(u8, bytes);
        return .{
            .data = copy,
            .mime = in_mime,
            .original_width = img.width,
            .original_height = img.height,
            .width = img.width,
            .height = img.height,
            .was_resized = false,
        };
    }

    // Step 2: fit inside the box, then pick the smallest encoding.
    var tw = img.width;
    var th = img.height;
    if (tw > opts.max_width) {
        th = @intFromFloat(@round(@as(f64, @floatFromInt(th)) * @as(f64, @floatFromInt(opts.max_width)) / @as(f64, @floatFromInt(tw))));
        tw = opts.max_width;
    }
    if (th > opts.max_height) {
        tw = @intFromFloat(@round(@as(f64, @floatFromInt(tw)) * @as(f64, @floatFromInt(opts.max_height)) / @as(f64, @floatFromInt(th))));
        th = opts.max_height;
    }
    tw = @max(1, tw);
    th = @max(1, th);

    // Quality ladder (pi: Set of [jpegQuality, 85, 70, 55, 40]), de-duplicated.
    var quality_steps: [5]u8 = undefined;
    var n_steps: usize = 0;
    for ([_]u8{ opts.jpeg_quality, 85, 70, 55, 40 }) |q| {
        if (std.mem.indexOfScalar(u8, quality_steps[0..n_steps], q) == null) {
            quality_steps[n_steps] = q;
            n_steps += 1;
        }
    }

    var cur_w = tw;
    var cur_h = th;
    while (true) {
        var resized: Image = img;
        var need_free = false;
        if (cur_w != img.width or cur_h != img.height) {
            resized = try resizeLanczos3(alloc, img, cur_w, cur_h);
            need_free = true;
        }
        defer if (need_free) resized.deinit(alloc);

        var best: ?[]u8 = null;
        var best_mime: []const u8 = "image/png";
        var best_len: usize = std.math.maxInt(usize);

        if (png.encode(alloc, resized)) |encoded| {
            const l = base64Len(encoded.len);
            if (l < best_len) {
                if (best) |b| alloc.free(b);
                best = encoded;
                best_len = l;
                best_mime = "image/png";
            } else {
                alloc.free(encoded);
            }
        } else |_| {}

        for (quality_steps[0..n_steps]) |q| {
            const encoded = jpeg.encode(alloc, resized, q) catch continue;
            const l = base64Len(encoded.len);
            if (l < best_len) {
                if (best) |b| alloc.free(b);
                best = encoded;
                best_len = l;
                best_mime = "image/jpeg";
            } else {
                alloc.free(encoded);
            }
        }

        if (best) |b| {
            if (best_len < opts.max_bytes) {
                return .{
                    .data = b,
                    .mime = best_mime,
                    .original_width = img.width,
                    .original_height = img.height,
                    .width = cur_w,
                    .height = cur_h,
                    .was_resized = true,
                };
            }
            alloc.free(b);
        }

        // Step 3: shrink 0.75x and retry.
        if (cur_w == 1 and cur_h == 1) break;
        const nw = if (cur_w == 1) 1 else @max(1, cur_w * 3 / 4);
        const nh = if (cur_h == 1) 1 else @max(1, cur_h * 3 / 4);
        if (nw == cur_w and nh == cur_h) break;
        cur_w = nw;
        cur_h = nh;
    }
    return error.TooLarge;
}

fn mapDecodeError(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Corrupt,
    };
}

fn base64Len(n: usize) usize {
    return (n + 2) / 3 * 4;
}

const Format = enum { png, jpeg };

// ── resampling ───────────────────────────────────────────────────────

/// One tap: source index + weight.
const Tap = struct { i: u32, w: f32 };

/// Per-destination-index tap table for one axis.
const Axis = struct {
    taps: []Tap,
    /// taps[start[d] .. start[d] + count[d]]
    start: []u32,
    count: []u8,
};

/// Lanczos3 (a = 3) kernel, normalised so the taps of each destination index
/// sum to exactly 1 (avoids DC ripple / brightness drift).
fn buildAxis(alloc: std.mem.Allocator, src_len: usize, dst_len: usize) Error!Axis {
    const scale = @as(f64, @floatFromInt(src_len)) / @as(f64, @floatFromInt(dst_len));
    const support = @max(1.0, scale) * 3.0; // downsampling widens the window
    const start = try alloc.alloc(u32, dst_len);
    errdefer alloc.free(start);
    const count = try alloc.alloc(u8, dst_len);
    errdefer alloc.free(count);
    // Upper bound on taps: 2*support+1, rounded up generously.
    const max_taps: usize = @intFromFloat(@ceil(support * 2.0) + 2);
    const taps = try alloc.alloc(Tap, dst_len * max_taps);
    errdefer alloc.free(taps);

    var d: usize = 0;
    while (d < dst_len) : (d += 1) {
        const center = (@as(f64, @floatFromInt(d)) + 0.5) * scale - 0.5;
        var lo = @as(i64, @intFromFloat(@floor(center - support)));
        var hi = @as(i64, @intFromFloat(@ceil(center + support)));
        lo = @max(0, lo);
        hi = @min(@as(i64, @intCast(src_len)) - 1, hi);
        var n: usize = 0;
        var sum: f64 = 0;
        var s = lo;
        while (s <= hi) : (s += 1) {
            const t = (@as(f64, @floatFromInt(s)) - center) / scale;
            const w = lanczos3(t);
            if (w == 0) continue;
            taps[d * max_taps + n] = .{ .i = @intCast(s), .w = @floatCast(w) };
            sum += w;
            n += 1;
        }
        if (n == 0) {
            // Degenerate (should not happen): nearest source.
            const nearest: u32 = @intCast(@min(src_len - 1, @max(0, @as(i64, @intFromFloat(@round(center))))));
            taps[d * max_taps] = .{ .i = nearest, .w = 1.0 };
            n = 1;
            sum = 1;
        }
        // Normalise.
        var k: usize = 0;
        while (k < n) : (k += 1) {
            taps[d * max_taps + k].w = @floatCast(taps[d * max_taps + k].w / sum);
        }
        start[d] = @intCast(d * max_taps);
        count[d] = @intCast(n);
    }
    return .{ .taps = taps, .start = start, .count = count };
}

fn freeAxis(alloc: std.mem.Allocator, a: Axis) void {
    alloc.free(a.taps);
    alloc.free(a.start);
    alloc.free(a.count);
}

fn lanczos3(x: f64) f64 {
    const a = 3.0;
    const ax = @abs(x);
    if (ax < 1e-8) return 1.0;
    if (ax >= a) return 0.0;
    const px = ax * std.math.pi;
    return @sin(px) * @sin(px / a) / (px * (px / a));
}

/// Lanczos3 separable resize with premultiplied alpha (no dark fringes on
/// transparent edges). Matches pi's photon SamplingFilter.Lanczos3.
pub fn resizeLanczos3(alloc: std.mem.Allocator, src: Image, dst_w: u32, dst_h: u32) Error!Image {
    if (dst_w == 0 or dst_h == 0) return error.Corrupt;
    const dw: usize = dst_w;
    const dh: usize = dst_h;
    const sw: usize = src.width;
    const sh: usize = src.height;
    if (dw == sw and dh == sh) {
        return .{ .width = dst_w, .height = dst_h, .rgba = try alloc.dupe(u8, src.rgba) };
    }

    // Horizontal pass: (sw x sh) → mid (dw x sh), premultiplied floats.
    const mid = try alloc.alloc(f32, dw * sh * 4);
    defer alloc.free(mid);
    const ax = try buildAxis(alloc, sw, dw);
    defer freeAxis(alloc, ax);

    var y: usize = 0;
    while (y < sh) : (y += 1) {
        const srow = src.rgba[y * sw * 4 ..][0 .. sw * 4];
        const mrow = mid[y * dw * 4 ..][0 .. dw * 4];
        var x: usize = 0;
        while (x < dw) : (x += 1) {
            const ts = ax.taps[ax.start[x]..][0..ax.count[x]];
            var r: f32 = 0;
            var g: f32 = 0;
            var b: f32 = 0;
            var a: f32 = 0;
            for (ts) |t| {
                const p = t.i * 4;
                const af = @as(f32, srow[p + 3]) / 255.0;
                r += t.w * @as(f32, srow[p]) * af;
                g += t.w * @as(f32, srow[p + 1]) * af;
                b += t.w * @as(f32, srow[p + 2]) * af;
                a += t.w * af;
            }
            mrow[x * 4] = r;
            mrow[x * 4 + 1] = g;
            mrow[x * 4 + 2] = b;
            mrow[x * 4 + 3] = a;
        }
    }

    // Vertical pass: mid (dw x sh) → out (dw x dh), unpremultiply at the end.
    const out = try alloc.alloc(u8, dw * dh * 4);
    errdefer alloc.free(out);
    const ay = try buildAxis(alloc, sh, dh);
    defer freeAxis(alloc, ay);

    var dy: usize = 0;
    while (dy < dh) : (dy += 1) {
        const ts = ay.taps[ay.start[dy]..][0..ay.count[dy]];
        var dx: usize = 0;
        while (dx < dw) : (dx += 1) {
            var r: f32 = 0;
            var g: f32 = 0;
            var b: f32 = 0;
            var a: f32 = 0;
            for (ts) |t| {
                const p = (t.i * dw + dx) * 4;
                r += t.w * mid[p];
                g += t.w * mid[p + 1];
                b += t.w * mid[p + 2];
                a += t.w * mid[p + 3];
            }
            const o = (dy * dw + dx) * 4;
            if (a > 1e-6) {
                // mid channels are premultiplied by alpha in [0,1]: divide
                // back out, then the value is already in 0..255.
                const inv = 1.0 / a;
                out[o] = clampU8(r * inv);
                out[o + 1] = clampU8(g * inv);
                out[o + 2] = clampU8(b * inv);
                out[o + 3] = clampU8(a * 255.0);
            } else {
                out[o] = 0;
                out[o + 1] = 0;
                out[o + 2] = 0;
                out[o + 3] = 0;
            }
        }
    }
    return .{ .width = dst_w, .height = dst_h, .rgba = out };
}

fn clampU8(v: f32) u8 {
    if (v <= 0) return 0;
    if (v >= 255) return 255;
    return @intFromFloat(v + 0.5);
}

// ── tests ────────────────────────────────────────────────────────────

test "lanczos3 kernel" {
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), lanczos3(0), 1e-9);
    try std.testing.expectEqual(@as(f64, 0.0), lanczos3(3.0));
    try std.testing.expect(lanczos3(1.5) < 0); // negative lobe
}

test "resize identity returns a copy" {
    const a = std.testing.allocator;
    const src = Image{ .width = 2, .height = 1, .rgba = try a.dupe(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }) };
    defer src.deinit(a);
    var out = try resizeLanczos3(a, src, 2, 1);
    defer out.deinit(a);
    try std.testing.expectEqualSlices(u8, src.rgba, out.rgba);
}

test "resize 4x1 → 2x1 averages pairs (solid rows stay solid)" {
    const a = std.testing.allocator;
    const src = Image{ .width = 4, .height = 1, .rgba = try a.dupe(u8, &.{
        10, 20, 30,  255, 10, 20, 30,  255, 200, 210, 220, 255, 200, 210, 220, 255,
    }) };
    defer src.deinit(a);
    var out = try resizeLanczos3(a, src, 2, 1);
    defer out.deinit(a);
    try std.testing.expectEqual(@as(u32, 2), out.width);
    try std.testing.expectEqual(@as(u32, 1), out.height);
    // Solid colour (far from the edge between the two halves) is preserved
    // exactly because every tap set sums to 1.
    var solid = Image{ .width = 8, .height = 1, .rgba = try a.alloc(u8, 8 * 4) };
    defer solid.deinit(a);
    for (0..8) |i| {
        solid.rgba[i * 4] = 10;
        solid.rgba[i * 4 + 1] = 20;
        solid.rgba[i * 4 + 2] = 30;
        solid.rgba[i * 4 + 3] = 255;
    }
    var out2 = try resizeLanczos3(a, solid, 3, 1);
    defer out2.deinit(a);
    for (0..3) |i| try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, out2.rgba[i * 4 ..][0..4]);
    // The two halves stay recognisably distinct (left dark, right bright).
    try std.testing.expect(out.rgba[0] < 100);
    try std.testing.expect(out.rgba[4] > 150);
}

// ── end-to-end tests ─────────────────────────────────────────────────

const testing = std.testing;

/// Map a [-1,1] wave to a clamped 0..255 byte.
fn wave(v: f32) u8 {
    const x = 127.5 + 127.5 * v;
    return if (x <= 0) 0 else if (x >= 255) 255 else @intFromFloat(x);
}

/// Build a w x h RGBA test image (owned by `a`).
fn makeImage(a: std.mem.Allocator, w: usize, h: usize) !Image {
    const px = try a.alloc(u8, w * h * 4);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const o = (y * w + x) * 4;
            px[o] = @intCast((x * 255) / @max(1, w - 1));
            px[o + 1] = @intCast((y * 255) / @max(1, h - 1));
            px[o + 2] = if ((x / 8) % 2 == 0) 200 else 40;
            px[o + 3] = 255;
        }
    }
    return .{ .width = @intCast(w), .height = @intCast(h), .rgba = px };
}

test "process: a PNG already within limits passes through byte-for-byte" {
    const a = testing.allocator;
    var img = try makeImage(a, 300, 200);
    defer img.deinit(a);
    const png_bytes = try png.encode(a, img);
    defer a.free(png_bytes);

    const r = try process(a, png_bytes, "image/png", .{});
    defer a.free(r.data);
    try testing.expect(!r.was_resized);
    try testing.expectEqualStrings("image/png", r.mime);
    try testing.expectEqualSlices(u8, png_bytes, r.data);
    try testing.expectEqual(@as(u32, 300), r.width);
    try testing.expectEqual(@as(u32, 200), r.height);
}

test "process: an oversized PNG is resized to fit 2000x2000 and re-encoded smaller" {
    const a = testing.allocator;
    var img = try makeImage(a, 4000, 3000);
    defer img.deinit(a);
    const png_bytes = try png.encode(a, img);
    defer a.free(png_bytes);

    const r = try process(a, png_bytes, "image/png", .{});
    defer a.free(r.data);
    try testing.expect(r.was_resized);
    try testing.expectEqual(@as(u32, 2000), r.width);
    try testing.expectEqual(@as(u32, 1500), r.height);
    try testing.expectEqual(@as(u32, 4000), r.original_width);
    try testing.expectEqual(@as(u32, 3000), r.original_height);
    try testing.expect(r.data.len < png_bytes.len);
    // Output decodes back to the advertised size.
    var back = switch (r.mime[5]) {
        'p' => try png.decode(a, r.data),
        else => try jpeg.decode(a, r.data),
    };
    defer back.deinit(a);
    try testing.expectEqual(@as(u32, 2000), back.width);
    try testing.expectEqual(@as(u32, 1500), back.height);
}

test "process: a JPEG already within limits passes through untouched" {
    const a = testing.allocator;
    var img = try makeImage(a, 160, 120);
    defer img.deinit(a);
    const jpg = try jpeg.encode(a, img, 85);
    defer a.free(jpg);

    const r = try process(a, jpg, "image/jpeg", .{});
    defer a.free(r.data);
    try testing.expect(!r.was_resized);
    try testing.expectEqualStrings("image/jpeg", r.mime);
    try testing.expectEqualSlices(u8, jpg, r.data);
}

test "process: max_bytes forces a re-encode even when dimensions fit" {
    const a = testing.allocator;
    // A smooth photo-like gradient: JPEG compresses it far better than PNG,
    // so a budget under the PNG size must be met by switching to JPEG —
    // exactly pi's "pick the smaller of PNG and JPEG" step.
    const w: usize = 800;
    const h: usize = 600;
    const px = try a.alloc(u8, w * h * 4); // owned by `img` below
    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const o = (y * w + x) * 4;
            const fx: f32 = @as(f32, @floatFromInt(x)) / @as(f32, w);
            const fy: f32 = @as(f32, @floatFromInt(y)) / @as(f32, h);
            px[o] = wave(@sin(fx * 6.0));
            px[o + 1] = wave(@cos(fy * 5.0));
            px[o + 2] = wave(@sin((fx + fy) * 3.0));
            px[o + 3] = 255;
        }
    }
    var img = Image{ .width = @intCast(w), .height = @intCast(h), .rgba = px };
    defer img.deinit(a);
    const png_bytes = try png.encode(a, img);
    defer a.free(png_bytes);
    const budget: usize = (png_bytes.len + 2) / 3 * 4 / 3; // a third of the PNG
    const r = try process(a, png_bytes, "image/png", .{ .max_bytes = budget });
    defer a.free(r.data);
    try testing.expect(r.was_resized);
    try testing.expectEqualStrings("image/jpeg", r.mime);
    try testing.expectEqual(@as(u32, 800), r.width); // dimensions kept, encoding changed
    try testing.expect((r.data.len + 2) / 3 * 4 < budget);
}

test "process: max_bytes below anything achievable shrinks dimensions (0.75x loop)" {
    const a = testing.allocator;
    var img = try makeImage(a, 2000, 1500);
    defer img.deinit(a);
    const png_bytes = try png.encode(a, img);
    defer a.free(png_bytes);
    const r = try process(a, png_bytes, "image/png", .{ .max_bytes = 30_000 });
    defer a.free(r.data);
    try testing.expect(r.was_resized);
    try testing.expect(r.width < 2000 or r.height < 1500);
    try testing.expect((r.data.len + 2) / 3 * 4 < 30_000);
}

test "process: mime mismatch is resolved by magic bytes" {
    const a = testing.allocator;
    var img = try makeImage(a, 64, 64);
    defer img.deinit(a);
    const jpg = try jpeg.encode(a, img, 85);
    defer a.free(jpg);
    // Claimed PNG, really JPEG: the sniff must decode it as JPEG.
    const r = try process(a, jpg, "image/png", .{});
    defer a.free(r.data);
    try testing.expectEqualStrings("image/jpeg", r.mime);
    try testing.expectEqualSlices(u8, jpg, r.data);
}

test "process: unsupported format is reported, not corrupted" {
    const a = testing.allocator;
    try testing.expectError(error.UnsupportedFormat, process(a, "GIF89a\x01\x00\x01\x00\x00\x00\x00;", "image/gif", .{}));
    try testing.expectError(error.Corrupt, process(a, "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dBROKEN", "image/png", .{}));
}
