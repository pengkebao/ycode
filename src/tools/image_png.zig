//! PNG decode / encode, std-only (zlib inflate + deflate from std.compress).
//!
//! Decode: 1/2/4/8/16-bit, gray / RGB with or without alpha, palette (+ tRNS),
//! Adam7 interlace. 16-bit is reduced to 8-bit (the output is 8-bit RGBA).
//! Output: 8-bit RGBA.
//! Encode: 8-bit RGBA, filter 0 per scanline (deflate does the real work).

const std = @import("std");
const resize = @import("image_resize.zig");

const Image = resize.Image;
const Error = resize.Error;

const sig = "\x89PNG\r\n\x1a\n";

const Ihdr = struct {
    width: u32,
    height: u32,
    bit_depth: u8,
    color_type: u8, // 0 gray, 2 rgb, 3 palette, 4 gray+alpha, 6 rgba
    interlace: u8, // 0 none, 1 adam7
};

/// Everything the pixel writer needs.
const Ctx = struct {
    out: []u8,
    w: usize,
    channels: u8,
    bits: u8,
    palette: []const [3]u8,
    trns: []const u8,
    trns_rgb: ?[6]u16, // color-type 0 (gray in [0]) / 2 (r,g,b in [0..3]) key, 16-bit
    color_type: u8,
};

/// Decode a PNG into 8-bit RGBA.
pub fn decode(alloc: std.mem.Allocator, bytes: []const u8) Error!Image {
    if (bytes.len < 57 or !std.mem.eql(u8, bytes[0..8], sig)) return error.Corrupt;

    var ihdr: Ihdr = undefined;
    var have_ihdr = false;
    var palette_buf: [256][3]u8 = undefined;
    var palette_len: usize = 0;
    var trns_buf: [256]u8 = @splat(255);
    var trns_len: usize = 0;
    var trns_rgb: ?[6]u16 = null;
    // IDAT segments: (offset, length) pairs. A decoder that writes PNG in
    // 16 KB chunks (macOS screencapture, Playwright, most encoders) emits
    // MANY IDAT chunks; each is a separate chunk frame (len+type+data+crc),
    // so the segments are NOT byte-contiguous in the file. The old code
    // compared "end of previous segment" against "data_start of the next"
    // (which skips len+type) — off by the 12-byte chunk framing — and every
    // multi-IDAT PNG failed as Corrupt, silently falling back to sending
    // the ORIGINAL (uncompressed) bytes to the model. We keep the segments
    // and concatenate right before inflate instead.
    //
    // The list is UNBOUNDED: a fixed cap (the first cut used 64) silently
    // drops segments past the limit — the concatenated stream is then
    // truncated, inflate fails with ReadFailed, and the image falls back to
    // the original bytes (the very bug we are fixing). 2600x1400 screenshots
    // already emit 91 chunks.
    var idat_segs = std.array_list.Managed(struct { off: usize, len: usize }).init(alloc);
    defer idat_segs.deinit();

    var i: usize = 8;
    while (i + 12 <= bytes.len) {
        const len: usize = std.mem.readInt(u32, bytes[i..][0..4], .big);
        const ctype = bytes[i + 4 ..][0..4];
        const data_start = i + 8;
        if (len > bytes.len or data_start + len + 4 > bytes.len) return error.Corrupt;
        const data = bytes[data_start..][0..len];
        const crc_stored = std.mem.readInt(u32, bytes[data_start + len ..][0..4], .big);
        const crc_calc = std.hash.Crc32.hash(bytes[i + 4 .. data_start + len]);
        if (crc_calc != crc_stored) return error.Corrupt;

        if (std.mem.eql(u8, ctype, "IHDR")) {
            if (len != 13) return error.Corrupt;
            ihdr = .{
                .width = std.mem.readInt(u32, data[0..4], .big),
                .height = std.mem.readInt(u32, data[4..8], .big),
                .bit_depth = data[8],
                .color_type = data[9],
                .interlace = data[12],
            };
            if (ihdr.width == 0 or ihdr.height == 0) return error.Corrupt;
            if (ihdr.width > 1 << 15 or ihdr.height > 1 << 15) return error.TooLarge;
            if (ihdr.interlace > 1) return error.Corrupt;
            const valid = switch (ihdr.color_type) {
                0 => ihdr.bit_depth == 1 or ihdr.bit_depth == 2 or ihdr.bit_depth == 4 or ihdr.bit_depth == 8 or ihdr.bit_depth == 16,
                2 => ihdr.bit_depth == 8 or ihdr.bit_depth == 16,
                3 => ihdr.bit_depth == 1 or ihdr.bit_depth == 2 or ihdr.bit_depth == 4 or ihdr.bit_depth == 8,
                4 => ihdr.bit_depth == 8 or ihdr.bit_depth == 16,
                6 => ihdr.bit_depth == 8 or ihdr.bit_depth == 16,
                else => false,
            };
            if (!valid) return error.Corrupt;
            have_ihdr = true;
        } else if (std.mem.eql(u8, ctype, "PLTE")) {
            if (len % 3 != 0 or len / 3 > 256) return error.Corrupt;
            palette_len = len / 3;
            for (0..palette_len) |p| {
                palette_buf[p] = .{ data[p * 3], data[p * 3 + 1], data[p * 3 + 2] };
            }
        } else if (std.mem.eql(u8, ctype, "tRNS")) {
            if (ihdr.color_type == 3) {
                if (len > 256) return error.Corrupt;
                trns_len = len;
                for (0..trns_len) |p| trns_buf[p] = data[p];
            } else if (ihdr.color_type == 2 and len == 6) {
                trns_rgb = .{
                    std.mem.readInt(u16, data[0..2], .big), std.mem.readInt(u16, data[2..4], .big),
                    std.mem.readInt(u16, data[4..6], .big), 0, 0, 0,
                };
            } else if (ihdr.color_type == 0 and len == 2) {
                trns_rgb = .{ std.mem.readInt(u16, data[0..2], .big), 0, 0, 0, 0, 0 };
            }
        } else if (std.mem.eql(u8, ctype, "IDAT")) {
            idat_segs.append(.{ .off = data_start, .len = len }) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, ctype, "IEND")) {
            break;
        }
        i = data_start + len + 4;
    }
    if (!have_ihdr or idat_segs.items.len == 0) return error.Corrupt;

    // Concatenate the IDAT segments (usually 1 for small PNGs, 20+ for
    // real screenshots) into one contiguous zlib stream.
    var total: usize = 0;
    for (idat_segs.items) |seg| total += seg.len;
    const idat_buf = try alloc.alloc(u8, total);
    errdefer alloc.free(idat_buf);
    var copy_at: usize = 0;
    for (idat_segs.items) |seg| {
        @memcpy(idat_buf[copy_at..][0..seg.len], bytes[seg.off..][0..seg.len]);
        copy_at += seg.len;
    }
    const raw = try inflate(alloc, idat_buf);
    defer alloc.free(raw);
    defer alloc.free(idat_buf);

    const channels: usize = switch (ihdr.color_type) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.Corrupt,
    };
    const bits: usize = if (ihdr.color_type == 3) 8 else ihdr.bit_depth;
    const w: usize = ihdr.width;
    const h: usize = ihdr.height;
    const out = try alloc.alloc(u8, w * h * 4);
    errdefer alloc.free(out);

    var ctx = Ctx{
        .out = out,
        .w = w,
        .channels = @intCast(channels),
        .bits = @intCast(bits),
        .palette = palette_buf[0..palette_len],
        .trns = trns_buf[0..trns_len],
        .trns_rgb = trns_rgb,
        .color_type = ihdr.color_type,
    };

    if (ihdr.interlace == 1) {
        const xorig = [7]usize{ 0, 4, 0, 2, 0, 1, 0 };
        const yorig = [7]usize{ 0, 0, 4, 0, 2, 0, 1 };
        const xstep = [7]usize{ 8, 8, 4, 4, 2, 2, 1 };
        const ystep = [7]usize{ 8, 8, 8, 4, 4, 2, 2 };
        var pos: usize = 0;
        for (0..7) |p| {
            const pw = if (w > xorig[p]) (w - xorig[p] + xstep[p] - 1) / xstep[p] else 0;
            const ph = if (h > yorig[p]) (h - yorig[p] + ystep[p] - 1) / ystep[p] else 0;
            if (pw == 0 or ph == 0) continue;
            const stride = (pw * bits * channels + 7) / 8;
            pos = try unfilterPass(raw, pos, pw, ph, stride, bits, channels, &ctx, xorig[p], yorig[p], xstep[p], ystep[p]);
        }
    } else {
        const stride = (w * bits * channels + 7) / 8;
        _ = try unfilterPass(raw, 0, w, h, stride, bits, channels, &ctx, 0, 0, 1, 1);
    }

    return .{ .width = ihdr.width, .height = ihdr.height, .rgba = out };
}

/// Reverse the per-scanline filters of one (sub-)image and emit its pixels.
/// Returns the raw-stream offset after the last row.
fn unfilterPass(
    raw: []const u8,
    start: usize,
    pw: usize,
    ph: usize,
    stride: usize,
    bits: usize,
    channels: usize,
    ctx: *Ctx,
    xorig: usize,
    yorig: usize,
    xstep: usize,
    ystep: usize,
) Error!usize {
    const bpp = @max(1, (bits * channels) / 8); // filter offset in bytes
    var prev = std.heap.page_allocator.alloc(u8, stride) catch return error.OutOfMemory;
    defer std.heap.page_allocator.free(prev);
    @memset(prev, 0);
    var cur = std.heap.page_allocator.alloc(u8, stride) catch return error.OutOfMemory;
    defer std.heap.page_allocator.free(cur);

    var pos = start;
    var y: usize = 0;
    while (y < ph) : (y += 1) {
        if (pos + 1 + stride > raw.len) return error.Corrupt;
        const ft = raw[pos];
        pos += 1;
        @memcpy(cur, raw[pos .. pos + stride]);
        pos += stride;
        switch (ft) {
            0 => {},
            1 => { // Sub
                var x = bpp;
                while (x < stride) : (x += 1) cur[x] = cur[x] +% cur[x - bpp];
            },
            2 => { // Up
                for (0..stride) |x| cur[x] = cur[x] +% prev[x];
            },
            3 => { // Average
                for (0..stride) |x| {
                    const left: u16 = if (x >= bpp) cur[x - bpp] else 0;
                    cur[x] = cur[x] +% @as(u8, @truncate((left + @as(u16, prev[x])) / 2));
                }
            },
            4 => { // Paeth
                var x: usize = 0;
                while (x < stride) : (x += 1) {
                    const a: i32 = if (x >= bpp) cur[x - bpp] else 0;
                    const b: i32 = prev[x];
                    const c: i32 = if (x >= bpp) prev[x - bpp] else 0;
                    const p = a + b - c;
                    const pa = @abs(p - a);
                    const pb = @abs(p - b);
                    const pc = @abs(p - c);
                    const pred: u8 = if (pa <= pb and pa <= pc) @intCast(a) else if (pb <= pc) @intCast(b) else @intCast(c);
                    cur[x] = cur[x] +% pred;
                }
            },
            else => return error.Corrupt,
        }
        // Emit this row's pixels.
        var x: usize = 0;
        while (x < pw) : (x += 1) {
            const px = pixelAt(cur, x, bits, channels);
            try writePixel(ctx, xorig + x * xstep, yorig + y * ystep, px);
        }
        std.mem.swap([]u8, &prev, &cur);
    }
    return pos;
}

/// A pixel's samples: for whole-byte samples a slice into the scanline; for
/// sub-byte (1/2/4-bit) samples the containing byte plus the bit offset of
/// the first sample inside it.
const Px = struct {
    bytes: []const u8,
    /// Bit offset of sample 0 within bytes[0] (0 for whole-byte samples).
    bit0: usize,
    bits: usize,
    /// Read sample `k` (0-based channel) as a raw value of `bits` width
    /// (16-bit samples are returned as-is, 8-bit as the byte, sub-byte
    /// extracted MSB-first).
    fn sample(self: Px, k: usize) u16 {
        const bit_off = self.bit0 + k * self.bits;
        if (self.bits == 16) return std.mem.readInt(u16, self.bytes[bit_off / 8 ..][0..2], .big);
        if (self.bits == 8) return self.bytes[bit_off / 8];
        const byte = self.bytes[bit_off / 8];
        const in_byte: u3 = @intCast(bit_off % 8);
        const shift: u3 = @intCast(8 - self.bits - in_byte);
        const mask: u8 = @intCast((@as(u16, 1) << @intCast(self.bits)) - 1);
        return (byte >> shift) & mask;
    }
};

fn pixelAt(row: []const u8, x: usize, bits: usize, channels: usize) Px {
    const bit_off = x * bits * channels;
    const byte_off = bit_off / 8;
    const nbytes = @max(1, (bits * channels) / 8);
    return .{ .bytes = row[byte_off .. byte_off + nbytes], .bit0 = bit_off % 8, .bits = bits };
}

fn writePixel(ctx: *Ctx, x: usize, y: usize, px: Px) Error!void {
    const o = (y * ctx.w + x) * 4;
    const bits = ctx.bits;
    switch (ctx.color_type) {
        0 => {
            const g = px.sample(0);
            const v = scale8(g, bits);
            out4(ctx.out, o, v, v, v, 255);
            if (ctx.trns_rgb) |key| {
                if (key[0] == g) ctx.out[o + 3] = 0;
            }
        },
        2 => {
            const r = px.sample(0);
            const g = px.sample(1);
            const b = px.sample(2);
            out4(ctx.out, o, scale8(r, bits), scale8(g, bits), scale8(b, bits), 255);
            if (ctx.trns_rgb) |key| {
                if (key[0] == r and key[1] == g and key[2] == b) ctx.out[o + 3] = 0;
            }
        },
        3 => {
            const idx: usize = px.sample(0);
            if (idx >= ctx.palette.len) return error.Corrupt;
            const p = ctx.palette[idx];
            out4(ctx.out, o, p[0], p[1], p[2], if (idx < ctx.trns.len) ctx.trns[idx] else 255);
        },
        4 => {
            const g = scale8(px.sample(0), bits);
            const a = scale8(px.sample(1), bits);
            out4(ctx.out, o, g, g, g, a);
        },
        6 => {
            out4(ctx.out, o, scale8(px.sample(0), bits), scale8(px.sample(1), bits), scale8(px.sample(2), bits), scale8(px.sample(3), bits));
        },
        else => return error.Corrupt,
    }
}

fn out4(out: []u8, o: usize, r: u8, g: u8, b: u8, a: u8) void {
    out[o] = r;
    out[o + 1] = g;
    out[o + 2] = b;
    out[o + 3] = a;
}

/// Scale a sample of `bits` width to 8 bits.
fn scale8(v: u16, bits: usize) u8 {
    return switch (bits) {
        16 => @intCast(v >> 8),
        8 => @intCast(v),
        4 => @intCast(v * 17), // 0..15 → 0..255
        2 => @intCast(v * 85),
        1 => @intCast(v * 255),
        else => 0,
    };
}

fn inflate(alloc: std.mem.Allocator, src: []const u8) Error![]u8 {
    var in: std.Io.Reader = .fixed(src);
    var decomp: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    _ = decomp.reader.streamRemaining(&aw.writer) catch return error.Corrupt;
    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

// ── encode ───────────────────────────────────────────────────────────

pub fn encode(alloc: std.mem.Allocator, img: Image) Error![]u8 {
    const w: usize = img.width;
    const h: usize = img.height;
    // RGB when every pixel is opaque (smaller), RGBA otherwise.
    var has_alpha = false;
    var i: usize = 3;
    while (i < img.rgba.len) : (i += 4) {
        if (img.rgba[i] != 255) {
            has_alpha = true;
            break;
        }
    }
    const channels: usize = if (has_alpha) 4 else 3;
    const stride = w * channels;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const ow = &out.writer;
    ow.writeAll(sig) catch return error.OutOfMemory;

    // IHDR
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = if (has_alpha) 6 else 2; // color type
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try writeChunk(ow, "IHDR", &ihdr);

    // IDAT: zlib stream of (filter-byte + row) records. Compressed straight
    // into a scratch buffer, then wrapped in a chunk.
    const deflate_buf = try alloc.alloc(u8, std.compress.flate.max_window_len * 2);
    defer alloc.free(deflate_buf);
    // Compress.init asserts an output buffer > 8 bytes: pre-size the sink.
    var zbuf: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(alloc, 4096) catch return error.OutOfMemory;
    defer zbuf.deinit();
    var comp = std.compress.flate.Compress.init(&zbuf.writer, deflate_buf, .zlib, .level_6) catch return error.OutOfMemory;
    const row = try alloc.alloc(u8, stride);
    defer alloc.free(row);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const s = img.rgba[y * w * 4 ..][0 .. w * 4];
        if (has_alpha) {
            @memcpy(row, s);
        } else {
            var x: usize = 0;
            while (x < w) : (x += 1) {
                row[x * 3] = s[x * 4];
                row[x * 3 + 1] = s[x * 4 + 1];
                row[x * 3 + 2] = s[x * 4 + 2];
            }
        }
        comp.writer.writeAll(&[_]u8{0}) catch return error.OutOfMemory; // filter None
        comp.writer.writeAll(row) catch return error.OutOfMemory;
    }
    comp.finish() catch return error.OutOfMemory;
    try writeChunk(ow, "IDAT", zbuf.written());

    // IEND
    try writeChunk(ow, "IEND", &.{});
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeChunk(w: *std.Io.Writer, ctype: *const [4]u8, data: []const u8) Error!void {
    var lenb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lenb, @intCast(data.len), .big);
    w.writeAll(&lenb) catch return error.OutOfMemory;
    w.writeAll(ctype) catch return error.OutOfMemory;
    w.writeAll(data) catch return error.OutOfMemory;
    var crc = std.hash.Crc32.init();
    crc.update(ctype);
    crc.update(data);
    var crcb: [4]u8 = undefined;
    std.mem.writeInt(u32, &crcb, crc.final(), .big);
    w.writeAll(&crcb) catch return error.OutOfMemory;
}

// ── tests ────────────────────────────────────────────────────────────

const testing = std.testing;

fn expectPx(img: Image, x: usize, y: usize, r: u8, g: u8, b: u8, a: u8) !void {
    const o = (y * img.width + x) * 4;
    try testing.expectEqualSlices(u8, &.{ r, g, b, a }, img.rgba[o .. o + 4]);
}

test "png decode: multi-IDAT chunks (real screenshots split at 16 KB)" {
    // Regression: macOS screencapture / Playwright / most encoders write
    // IDAT in multiple chunks. The old contiguity check compared
    // "end of previous segment" with "data_start of the next" — which
    // skips the 12-byte chunk framing — so EVERY multi-IDAT PNG failed
    // as Corrupt and read-of-image silently sent the original bytes.
    const a = testing.allocator;
    var px: [40 * 30 * 4]u8 = undefined;
    var y: usize = 0;
    while (y < 30) : (y += 1) {
        var x: usize = 0;
        while (x < 40) : (x += 1) {
            const i = (y * 40 + x) * 4;
            px[i] = @intCast(x * 6);
            px[i + 1] = @intCast(y * 8);
            px[i + 2] = @intCast((x + y) * 3);
            px[i + 3] = 255;
        }
    }
    const src = Image{ .width = 40, .height = 30, .rgba = &px };
    const whole = try encode(a, src);
    defer a.free(whole);

    // Parse the encoded PNG into chunks, then re-emit: sig + IHDR +
    // IDAT re-split into 500-byte frames + IEND.
    var chunks = std.array_list.Managed(struct { typ: [4]u8, data: []const u8 }).init(a);
    defer {
        for (chunks.items) |c| a.free(c.data);
        chunks.deinit();
    }
    var i: usize = 8;
    while (i + 12 <= whole.len) {
        const len = std.mem.readInt(u32, whole[i..][0..4], .big);
        const typ = whole[i + 4 ..][0..4];
        const data = try a.dupe(u8, whole[i + 8 ..][0..len]);
        try chunks.append(.{ .typ = typ.*, .data = data });
        i += 12 + len;
        if (std.mem.eql(u8, typ[0..], "IEND")) break;
    }

    // Collect the concatenated IDAT payload.
    var idat = std.array_list.Managed(u8).init(a);
    defer idat.deinit();
    for (chunks.items) |c| {
        if (std.mem.eql(u8, c.typ[0..], "IDAT")) try idat.appendSlice(c.data);
    }

    // Re-emit.
    var out = std.array_list.Managed(u8).init(a);
    defer out.deinit();
    try out.appendSlice(&[_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A });
    const appendChunk = struct {
        fn f(o: *std.array_list.Managed(u8), typ: []const u8, data: []const u8) !void {
            var hdr: [8]u8 = undefined;
            std.mem.writeInt(u32, hdr[0..4], @intCast(data.len), .big);
            @memcpy(hdr[4..8], typ);
            try o.appendSlice(&hdr);
            try o.appendSlice(data);
            // PNG CRC covers type+data ONLY (not the length field).
            var crc_buf = try a.alloc(u8, 4 + data.len);
            defer a.free(crc_buf);
            @memcpy(crc_buf[0..4], typ);
            @memcpy(crc_buf[4..], data);
            var crc_bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &crc_bytes, std.hash.Crc32.hash(crc_buf), .big);
            try o.appendSlice(&crc_bytes);
        }
    }.f;
    for (chunks.items) |c| {
        if (std.mem.eql(u8, c.typ[0..], "IHDR")) try appendChunk(&out, c.typ[0..], c.data);
    }
    var k: usize = 0;
    while (k < idat.items.len) {
        const n = @min(500, idat.items.len - k);
        try appendChunk(&out, &.{ 'I', 'D', 'A', 'T' }, idat.items[k..][0..n]);
        k += n;
    }
    try appendChunk(&out, &.{ 'I', 'E', 'N', 'D' }, &.{});

    var img = try decode(a, out.items);
    defer img.deinit(a);
    try testing.expectEqual(@as(u32, 40), img.width);
    try testing.expectEqual(@as(u32, 30), img.height);
    try expectPx(img, 0, 0, 0, 0, 0, 255);
    try expectPx(img, 39, 29, @intCast(39 * 6), @intCast(29 * 8), @intCast((39 + 29) * 3), 255);
}

test "png decode: more than 64 IDAT chunks (unbounded segment list)" {
    // Regression: the segment list was a fixed [64] array; anything past
    // 64 chunks was silently dropped, the concatenated stream truncated,
    // inflate failed ReadFailed → Corrupt → the image fell back to the
    // ORIGINAL bytes. A 2600x1400 screenshot already emits 91 chunks at
    // 16 KB. Re-emit the encoded PNG with tiny chunks so the count blows
    // past 64 without needing a huge file.
    const a = testing.allocator;
    var px: [40 * 30 * 4]u8 = undefined;
    var y: usize = 0;
    while (y < 30) : (y += 1) {
        var x: usize = 0;
        while (x < 40) : (x += 1) {
            const i = (y * 40 + x) * 4;
            px[i] = @intCast(x * 6);
            px[i + 1] = @intCast(y * 8);
            px[i + 2] = @intCast((x + y) * 3);
            px[i + 3] = 255;
        }
    }
    const src = Image{ .width = 40, .height = 30, .rgba = &px };
    const whole = try encode(a, src);
    defer a.free(whole);

    // Collect the IDAT payload, then re-emit as 16-byte chunks (~90+ for a
    // 40x30 RGBA image: stride 160 x 30 rows = 4800 raw bytes, zlib'd
    // well under 2 KB → 16-byte chunks yield >100 IDAT frames).
    var idat = std.array_list.Managed(u8).init(a);
    defer idat.deinit();
    var i: usize = 8;
    var ihdr: []const u8 = &.{};
    while (i + 12 <= whole.len) {
        const len = std.mem.readInt(u32, whole[i..][0..4], .big);
        const typ = whole[i + 4 ..][0..4];
        if (std.mem.eql(u8, typ[0..], "IHDR")) {
            ihdr = try a.dupe(u8, whole[i + 8 ..][0..len]);
        } else if (std.mem.eql(u8, typ[0..], "IDAT")) {
            try idat.appendSlice(whole[i + 8 ..][0..len]);
        }
        i += 12 + len;
        if (std.mem.eql(u8, typ[0..], "IEND")) break;
    }
    try testing.expect(idat.items.len > 64 * 16); // ensure >64 chunks at 16 B
    defer a.free(ihdr);

    var out = std.array_list.Managed(u8).init(a);
    defer out.deinit();
    try out.appendSlice(&[_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A });
    const appendChunk = struct {
        fn f(o: *std.array_list.Managed(u8), alloc: std.mem.Allocator, typ: []const u8, data: []const u8) !void {
            var hdr: [8]u8 = undefined;
            std.mem.writeInt(u32, hdr[0..4], @intCast(data.len), .big);
            @memcpy(hdr[4..8], typ);
            try o.appendSlice(&hdr);
            try o.appendSlice(data);
            var crc_buf = try alloc.alloc(u8, 4 + data.len);
            defer alloc.free(crc_buf);
            @memcpy(crc_buf[0..4], typ);
            @memcpy(crc_buf[4..], data);
            var crc_bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &crc_bytes, std.hash.Crc32.hash(crc_buf), .big);
            try o.appendSlice(&crc_bytes);
        }
    }.f;
    try appendChunk(&out, a, &.{ 'I', 'H', 'D', 'R' }, ihdr);
    var k: usize = 0;
    while (k < idat.items.len) {
        const n = @min(16, idat.items.len - k);
        try appendChunk(&out, a, &.{ 'I', 'D', 'A', 'T' }, idat.items[k..][0..n]);
        k += n;
    }
    try appendChunk(&out, a, &.{ 'I', 'E', 'N', 'D' }, &.{});

    var img = try decode(a, out.items);
    defer img.deinit(a);
    try testing.expectEqual(@as(u32, 40), img.width);
    try testing.expectEqual(@as(u32, 30), img.height);
    try expectPx(img, 0, 0, 0, 0, 0, 255);
    try expectPx(img, 39, 29, @intCast(39 * 6), @intCast(29 * 8), @intCast((39 + 29) * 3), 255);
}

test "png decode: RGBA 8-bit with every filter type (0..4)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/rgba_filters.png"));
    defer img.deinit(a);
    try testing.expectEqual(@as(u32, 4), img.width);
    try testing.expectEqual(@as(u32, 5), img.height);
    // Row y: (x*60, y*100, (x+y)*30, 255 if x<3 else 128); filter = y.
    var y: usize = 0;
    while (y < 5) : (y += 1) {
        var x: usize = 0;
        while (x < 4) : (x += 1) {
            try expectPx(img, x, y, @intCast((x * 60) % 256), @intCast((y * 100) % 256), @intCast(((x + y) * 30) % 256), if (x < 3) 255 else 128);
        }
    }
}

test "png decode: RGB 8-bit opaque (Up / Paeth filters)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/rgb.png"));
    defer img.deinit(a);
    try expectPx(img, 0, 0, 255, 0, 0, 255);
    try expectPx(img, 1, 0, 0, 255, 0, 255);
    try expectPx(img, 2, 0, 0, 0, 255, 255);
    try expectPx(img, 0, 1, 10, 20, 30, 255);
    try expectPx(img, 1, 1, 200, 150, 100, 255);
    try expectPx(img, 2, 1, 0, 0, 0, 255);
}

test "png decode: palette + tRNS (Sub filter)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/palette_trns.png"));
    defer img.deinit(a);
    try expectPx(img, 0, 0, 255, 0, 0, 255);
    try expectPx(img, 1, 0, 0, 255, 0, 0); // fully transparent
    try expectPx(img, 2, 0, 0, 0, 255, 128); // half
    try expectPx(img, 3, 0, 255, 255, 255, 255);
}

test "png decode: gray 8-bit (Sub filter)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/gray8.png"));
    defer img.deinit(a);
    try expectPx(img, 0, 0, 0, 0, 0, 255);
    try expectPx(img, 1, 0, 64, 64, 64, 255);
    try expectPx(img, 2, 0, 128, 128, 128, 255);
    try expectPx(img, 3, 0, 255, 255, 255, 255);
}

test "png decode: gray 1-bit (sub-byte samples)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/gray1.png"));
    defer img.deinit(a);
    try expectPx(img, 0, 0, 255, 255, 255, 255);
    try expectPx(img, 1, 0, 0, 0, 0, 255);
    try expectPx(img, 6, 0, 255, 255, 255, 255);
    try expectPx(img, 7, 0, 0, 0, 0, 255);
}

test "png decode: gray 4-bit (sub-byte, Sub filter)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/gray4.png"));
    defer img.deinit(a);
    // 0,5,10,15 → ×17
    try expectPx(img, 0, 0, 0, 0, 0, 255);
    try expectPx(img, 1, 0, 85, 85, 85, 255);
    try expectPx(img, 2, 0, 170, 170, 170, 255);
    try expectPx(img, 3, 0, 255, 255, 255, 255);
}

test "png decode: 16-bit RGB reduced to 8-bit (Paeth)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/rgb16.png"));
    defer img.deinit(a);
    try expectPx(img, 0, 0, 0x80, 0xFF, 0x01, 255);
    try expectPx(img, 1, 0, 0x12, 0xAB, 0x00, 255);
}

test "png decode: RGB with tRNS colour key" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/rgb_trns_key.png"));
    defer img.deinit(a);
    try expectPx(img, 0, 0, 255, 0, 0, 0); // key match → transparent
    try expectPx(img, 1, 0, 10, 20, 30, 255);
}

test "png decode: rejects garbage" {
    const a = testing.allocator;
    try testing.expectError(error.Corrupt, decode(a, "not a png at all................................"));
    try testing.expectError(error.Corrupt, decode(a, "\x89PNG\r\n\x1a\n"));
}

test "png encode → decode roundtrip RGBA (has alpha)" {
    const a = testing.allocator;
    const px = [_]u8{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 128,
    };
    const img = Image{ .width = 2, .height = 2, .rgba = @constCast(&px) };
    const enc = try encode(a, img);
    defer a.free(enc);
    try testing.expect(std.mem.startsWith(u8, enc, sig));
    try testing.expectEqual(@as(u8, 6), enc[25]); // RGBA
    var back = try decode(a, enc);
    defer back.deinit(a);
    try testing.expectEqual(@as(u32, 2), back.width);
    try testing.expectEqual(@as(u32, 2), back.height);
    try testing.expectEqualSlices(u8, &px, back.rgba);
}

test "png encode → decode roundtrip opaque (RGB output)" {
    const a = testing.allocator;
    const px = [_]u8{
        1, 2,   3,   255,
        4, 5,   6,   255,
        7, 8,   9,   255,
        10, 200, 250, 255,
    };
    const img = Image{ .width = 2, .height = 2, .rgba = @constCast(&px) };
    const enc = try encode(a, img);
    defer a.free(enc);
    try testing.expectEqual(@as(u8, 2), enc[25]); // RGB since all opaque
    var back = try decode(a, enc);
    defer back.deinit(a);
    try testing.expectEqualSlices(u8, &px, back.rgba);
}

test "png encode: 2000x1500 UI-like screenshot compresses well under the 4.5 MB cap" {
    const a = testing.allocator;
    const w: usize = 2000;
    const h: usize = 1500;
    const px = try a.alloc(u8, w * h * 4);
    defer a.free(px);
    // Large flat panels with text-like stripes: what real screenshots look
    // like, and what PNG (filter 0 + deflate) is good at.
    var y: usize = 0;
    while (y < h) : (y += 1) {
        const panel = (y / 250) % 3;
        const base: u8 = switch (panel) {
            0 => 30,
            1 => 200,
            else => 90,
        };
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const o = (y * w + x) * 4;
            const stripe: u8 = if ((x / 7) % 4 == 0 and (y % 18) < 12) 255 else base;
            px[o] = stripe;
            px[o + 1] = stripe;
            px[o + 2] = if (panel == 1) base else stripe;
            px[o + 3] = 255;
        }
    }
    const img = Image{ .width = @intCast(w), .height = @intCast(h), .rgba = px };
    const enc = try encode(a, img);
    defer a.free(enc);
    const b64 = (enc.len + 2) / 3 * 4;
    try testing.expect(b64 < 4_500_000);
}
