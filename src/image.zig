//! 160x144 reference image decoder (PPM, PGM, PNG) and framebuffer comparator.

const std = @import("std");
const gb_core = @import("gb_core");

pub const width: usize = gb_core.screen_width;
pub const height: usize = gb_core.screen_height;
pub const pixel_count: usize = width * height;
pub const rgb_len: usize = pixel_count * 3;

pub const RgbImage = [rgb_len]u8;

pub const LoadError = error{
    UnsupportedFormat,
    InvalidHeader,
    UnsupportedDimensions,
    UnsupportedColorFormat,
    TruncatedData,
    DecompressFailed,
    InvalidFilter,
    OutOfMemory,
};

pub const CompareResult = struct {
    matches: bool,
    mismatch_count: usize,
    first_mismatch_x: u16 = 0,
    first_mismatch_y: u16 = 0,
    actual_rgb: [3]u8 = .{ 0, 0, 0 },
    expected_rgb: [3]u8 = .{ 0, 0, 0 },
};

/// Converts a 160x144 DMG shade framebuffer (values 0..3) into packed 24-bit RGB bytes.
pub fn framebufferToRgb(framebuffer: *const [gb_core.framebuffer_len]u8) RgbImage {
    var out: RgbImage = undefined;
    for (framebuffer, 0..) |shade, i| {
        const rgb = gb_core.default_palette[shade & 0x03];
        const base = i * 3;
        out[base] = rgb[0];
        out[base + 1] = rgb[1];
        out[base + 2] = rgb[2];
    }
    return out;
}

/// Encodes a 160x144 RGB image as a binary Netpbm P6 PPM file.
pub fn encodePpm(gpa: std.mem.Allocator, rgb: *const RgbImage) std.mem.Allocator.Error![]u8 {
    const header = "P6\n160 144\n255\n";
    const out = try gpa.alloc(u8, header.len + rgb_len);
    @memcpy(out[0..header.len], header);
    @memcpy(out[header.len..], rgb);
    return out;
}

/// Compares two 160x144 RGB images pixel-by-pixel.
pub fn compareRgb(actual: *const RgbImage, expected: *const RgbImage) CompareResult {
    var result: CompareResult = .{
        .matches = true,
        .mismatch_count = 0,
    };

    for (0..height) |y| {
        for (0..width) |x| {
            const base = (y * width + x) * 3;
            const a = actual[base .. base + 3];
            const e = expected[base .. base + 3];
            if (a[0] != e[0] or a[1] != e[1] or a[2] != e[2]) {
                if (result.matches) {
                    result.matches = false;
                    result.first_mismatch_x = @intCast(x);
                    result.first_mismatch_y = @intCast(y);
                    result.actual_rgb = .{ a[0], a[1], a[2] };
                    result.expected_rgb = .{ e[0], e[1], e[2] };
                }
                result.mismatch_count += 1;
            }
        }
    }
    return result;
}

/// Decodes a 160x144 reference image from PPM (P6), PGM (P5), or PNG bytes.
pub fn decodeReferenceImage(gpa: std.mem.Allocator, bytes: []const u8) LoadError!RgbImage {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) {
        return decodePng(gpa, bytes);
    }
    if (bytes.len >= 2 and bytes[0] == 'P' and (bytes[1] == '5' or bytes[1] == '6')) {
        return decodeNetpbm(bytes);
    }
    return error.UnsupportedFormat;
}

fn isAsciiSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn nextNetpbmToken(data: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < data.len) {
        if (data[pos.*] == '#') {
            while (pos.* < data.len and data[pos.*] != '\n') : (pos.* += 1) {}
            continue;
        }
        if (isAsciiSpace(data[pos.*])) {
            pos.* += 1;
            continue;
        }
        break;
    }
    if (pos.* >= data.len) return null;
    const start = pos.*;
    while (pos.* < data.len and !isAsciiSpace(data[pos.*]) and data[pos.*] != '#') : (pos.* += 1) {}
    return data[start..pos.*];
}

fn decodeNetpbm(bytes: []const u8) LoadError!RgbImage {
    var pos: usize = 0;
    const magic = nextNetpbmToken(bytes, &pos) orelse return error.InvalidHeader;
    const is_rgb = std.mem.eql(u8, magic, "P6");
    const is_gray = std.mem.eql(u8, magic, "P5");
    if (!is_rgb and !is_gray) return error.UnsupportedFormat;

    const w_tok = nextNetpbmToken(bytes, &pos) orelse return error.InvalidHeader;
    const h_tok = nextNetpbmToken(bytes, &pos) orelse return error.InvalidHeader;
    const max_tok = nextNetpbmToken(bytes, &pos) orelse return error.InvalidHeader;

    const img_w = std.fmt.parseInt(usize, w_tok, 10) catch return error.InvalidHeader;
    const img_h = std.fmt.parseInt(usize, h_tok, 10) catch return error.InvalidHeader;
    const max_val = std.fmt.parseInt(usize, max_tok, 10) catch return error.InvalidHeader;

    if (img_w != width or img_h != height) return error.UnsupportedDimensions;
    if (max_val != 255) return error.UnsupportedColorFormat;

    // Netpbm binary data begins after a single whitespace byte following maxval.
    if (pos >= bytes.len or !isAsciiSpace(bytes[pos])) return error.InvalidHeader;
    pos += 1;

    const payload = bytes[pos..];
    var out: RgbImage = undefined;
    if (is_rgb) {
        if (payload.len < rgb_len) return error.TruncatedData;
        @memcpy(&out, payload[0..rgb_len]);
    } else {
        if (payload.len < pixel_count) return error.TruncatedData;
        for (0..pixel_count) |i| {
            const g = payload[i];
            out[i * 3] = g;
            out[i * 3 + 1] = g;
            out[i * 3 + 2] = g;
        }
    }
    return out;
}

fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ai: i32 = a;
    const bi: i32 = b;
    const ci: i32 = c;
    const p = ai + bi - ci;
    const pa = @abs(p - ai);
    const pb = @abs(p - bi);
    const pc = @abs(p - ci);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

fn decodePng(gpa: std.mem.Allocator, bytes: []const u8) LoadError!RgbImage {
    var pos: usize = 8; // Skip 8-byte PNG signature.
    var saw_ihdr = false;
    var color_type: u8 = 0;

    var palette: [256][3]u8 = @splat(.{ 0, 0, 0 });
    var palette_len: usize = 0;

    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    while (pos + 12 <= bytes.len) {
        const chunk_len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const chunk_type = bytes[pos + 4 .. pos + 8];
        const data_start = pos + 8;
        const data_end = data_start + chunk_len;
        if (data_end + 4 > bytes.len) return error.TruncatedData;
        const chunk_data = bytes[data_start..data_end];
        pos = data_end + 4; // Skip CRC32.

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_data.len != 13) return error.InvalidHeader;
            const img_w = std.mem.readInt(u32, chunk_data[0..4], .big);
            const img_h = std.mem.readInt(u32, chunk_data[4..8], .big);
            const bit_depth = chunk_data[8];
            color_type = chunk_data[9];
            const compression = chunk_data[10];
            const filter_method = chunk_data[11];
            const interlace = chunk_data[12];

            if (img_w != width or img_h != height) return error.UnsupportedDimensions;
            if (bit_depth != 8 or compression != 0 or filter_method != 0 or interlace != 0) {
                return error.UnsupportedColorFormat;
            }
            saw_ihdr = true;
        } else if (std.mem.eql(u8, chunk_type, "PLTE")) {
            if (chunk_data.len % 3 != 0 or chunk_data.len > 256 * 3) return error.InvalidHeader;
            palette_len = chunk_data.len / 3;
            for (0..palette_len) |i| {
                palette[i] = .{ chunk_data[i * 3], chunk_data[i * 3 + 1], chunk_data[i * 3 + 2] };
            }
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try idat.appendSlice(gpa, chunk_data);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            break;
        }
    }

    if (!saw_ihdr or idat.items.len == 0) return error.InvalidHeader;

    const bpp: usize = switch (color_type) {
        0, 3 => 1, // Grayscale or Indexed
        2 => 3, // RGB
        4 => 2, // Grayscale + Alpha
        6 => 4, // RGBA
        else => return error.UnsupportedColorFormat,
    };

    const stride = width * bpp;
    const expected_raw_len = height * (1 + stride);

    var in_reader: std.Io.Reader = .fixed(idat.items);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    var decompress: std.compress.flate.Decompress = .init(&in_reader, .zlib, &.{});
    _ = decompress.reader.streamRemaining(&aw.writer) catch return error.DecompressFailed;

    const raw = aw.written();
    if (raw.len < expected_raw_len) return error.TruncatedData;

    const prev_row = try gpa.alloc(u8, stride);
    defer gpa.free(prev_row);
    @memset(prev_row, 0);

    const curr_row = try gpa.alloc(u8, stride);
    defer gpa.free(curr_row);

    var out: RgbImage = undefined;
    for (0..height) |y| {
        const row_in = raw[y * (1 + stride) ..][0 .. 1 + stride];
        const filter_type = row_in[0];
        const scanline = row_in[1..];

        for (0..stride) |i| {
            const x_byte = scanline[i];
            const a: u8 = if (i >= bpp) curr_row[i - bpp] else 0;
            const b: u8 = prev_row[i];
            const c: u8 = if (i >= bpp) prev_row[i - bpp] else 0;

            curr_row[i] = switch (filter_type) {
                0 => x_byte,
                1 => x_byte +% a,
                2 => x_byte +% b,
                3 => x_byte +% @as(u8, @intCast((@as(u16, a) + @as(u16, b)) >> 1)),
                4 => x_byte +% paethPredictor(a, b, c),
                else => return error.InvalidFilter,
            };
        }

        for (0..width) |x| {
            const dst = (y * width + x) * 3;
            switch (color_type) {
                0 => {
                    const g = curr_row[x];
                    out[dst] = g;
                    out[dst + 1] = g;
                    out[dst + 2] = g;
                },
                2 => {
                    out[dst] = curr_row[x * 3];
                    out[dst + 1] = curr_row[x * 3 + 1];
                    out[dst + 2] = curr_row[x * 3 + 2];
                },
                3 => {
                    const idx = curr_row[x];
                    if (idx >= palette_len) return error.InvalidHeader;
                    out[dst] = palette[idx][0];
                    out[dst + 1] = palette[idx][1];
                    out[dst + 2] = palette[idx][2];
                },
                4 => {
                    const g = curr_row[x * 2];
                    out[dst] = g;
                    out[dst + 1] = g;
                    out[dst + 2] = g;
                },
                6 => {
                    out[dst] = curr_row[x * 4];
                    out[dst + 1] = curr_row[x * 4 + 1];
                    out[dst + 2] = curr_row[x * 4 + 2];
                },
                else => unreachable,
            }
        }

        @memcpy(prev_row, curr_row);
    }

    return out;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "PPM round-trip and pixel comparison" {
    const gpa = std.testing.allocator;

    var fb: [gb_core.framebuffer_len]u8 = @splat(0);
    fb[0] = 3; // (0, 0) = black
    fb[5 * width + 10] = 1; // (10, 5) = light gray

    const rgb = framebufferToRgb(&fb);
    const ppm = try encodePpm(gpa, &rgb);
    defer gpa.free(ppm);

    const decoded = try decodeReferenceImage(gpa, ppm);
    const match_res = compareRgb(&rgb, &decoded);
    try std.testing.expect(match_res.matches);
    try std.testing.expectEqual(@as(usize, 0), match_res.mismatch_count);

    // Mutate one pixel and verify mismatch reporting.
    var mutated = decoded;
    const idx = (5 * width + 10) * 3;
    mutated[idx] = 0x12;
    const diff_res = compareRgb(&rgb, &mutated);
    try std.testing.expect(!diff_res.matches);
    try std.testing.expectEqual(@as(usize, 1), diff_res.mismatch_count);
    try std.testing.expectEqual(@as(u16, 10), diff_res.first_mismatch_x);
    try std.testing.expectEqual(@as(u16, 5), diff_res.first_mismatch_y);
    try std.testing.expectEqual([3]u8{ 0xAA, 0xAA, 0xAA }, diff_res.actual_rgb);
    try std.testing.expectEqual([3]u8{ 0x12, 0xAA, 0xAA }, diff_res.expected_rgb);
}

test "PGM (P5) reference image decoding with comments" {
    const gpa = std.testing.allocator;
    const header = "P5\n# DMG reference\n160 144\n255\n";
    var buf = try gpa.alloc(u8, header.len + pixel_count);
    defer gpa.free(buf);
    @memcpy(buf[0..header.len], header);
    @memset(buf[header.len..], 0x55);

    const decoded = try decodeReferenceImage(gpa, buf);
    try std.testing.expectEqual(@as(u8, 0x55), decoded[0]);
    try std.testing.expectEqual(@as(u8, 0x55), decoded[1]);
    try std.testing.expectEqual(@as(u8, 0x55), decoded[2]);
    try std.testing.expectEqual(@as(u8, 0x55), decoded[rgb_len - 1]);
}

fn appendPngChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), chunk_type: *const [4]u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len_buf);
    try out.appendSlice(gpa, chunk_type);
    try out.appendSlice(gpa, data);

    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, crc.final(), .big);
    try out.appendSlice(gpa, &crc_buf);
}

test "PNG (8-bit RGB, stored zlib stream) decoding" {
    const gpa = std.testing.allocator;

    // Build a minimal valid 160x144 RGB PNG with stored (uncompressed) zlib blocks.
    const stride = width * 3;
    const raw_len = height * (1 + stride);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);

    for (0..height) |y| {
        const row = raw[y * (1 + stride) ..][0 .. 1 + stride];
        row[0] = 0; // Filter: None
        for (0..width) |x| {
            const val: u8 = if (x == 3 and y == 7) 0x00 else 0xFF;
            row[1 + x * 3] = val;
            row[1 + x * 3 + 1] = val;
            row[1 + x * 3 + 2] = val;
        }
    }

    // Wrap raw scanlines in a valid RFC 1950 zlib stream using DEFLATE stored blocks (BTYPE=00).
    var zlib_stream: std.ArrayList(u8) = .empty;
    defer zlib_stream.deinit(gpa);
    try zlib_stream.appendSlice(gpa, &.{ 0x78, 0x01 }); // zlib header (no compression)

    var adler: std.hash.Adler32 = .{};
    adler.update(raw);

    var offset: usize = 0;
    while (offset < raw.len) {
        const remaining = raw.len - offset;
        const block_len: u16 = @intCast(@min(remaining, 65535));
        const is_final: u8 = if (offset + block_len == raw.len) 1 else 0;
        try zlib_stream.append(gpa, is_final);
        var len_le: [2]u8 = undefined;
        var nlen_le: [2]u8 = undefined;
        std.mem.writeInt(u16, &len_le, block_len, .little);
        std.mem.writeInt(u16, &nlen_le, ~block_len, .little);
        try zlib_stream.appendSlice(gpa, &len_le);
        try zlib_stream.appendSlice(gpa, &nlen_le);
        try zlib_stream.appendSlice(gpa, raw[offset .. offset + block_len]);
        offset += block_len;
    }

    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler.adler, .big);
    try zlib_stream.appendSlice(gpa, &adler_be);

    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(gpa);
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // RGB
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try appendPngChunk(gpa, &png, "IHDR", &ihdr);
    try appendPngChunk(gpa, &png, "IDAT", zlib_stream.items);
    try appendPngChunk(gpa, &png, "IEND", &.{});

    const decoded = try decodeReferenceImage(gpa, png.items);

    var fb: [gb_core.framebuffer_len]u8 = @splat(0);
    fb[7 * width + 3] = 3; // (3, 7) = black
    const actual_rgb = framebufferToRgb(&fb);

    const cmp = compareRgb(&actual_rgb, &decoded);
    try std.testing.expect(cmp.matches);
}
