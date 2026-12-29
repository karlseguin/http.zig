const std = @import("std");
const builtin = @import("builtin");
const metrics = @import("metrics.zig");

const Allocator = std.mem.Allocator;

const backend_supports_vectors = switch (builtin.zig_backend) {
    .stage2_llvm, .stage2_c => true,
    else => false,
};

pub const Url = struct {
    raw: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",

    pub fn parse(raw: []const u8) Url {
        var path = raw;
        var query: []const u8 = "";

        if (std.mem.indexOfScalar(u8, raw, '?')) |index| {
            path = raw[0..index];
            query = raw[index + 1 ..];
        }

        return .{
            .raw = raw,
            .path = path,
            .query = query,
        };
    }

    // the special "*" url, which is valid in HTTP OPTIONS request.
    pub fn star() Url {
        return .{
            .raw = "*",
            .path = "*",
            .query = "",
        };
    }

    pub const UnescapeResult = struct {
        // Set to the value, whether or not it required unescaped.
        value: []const u8,

        // true if the value WAS unescaped AND placed in buffer
        buffered: bool,
    };
    // std.Url.unescapeString has 2 problems
    //   First, it doesn't convert '+' -> ' '
    //   Second, it _always_ allocates a new string even if nothing needs to
    //   be unescaped
    // When we _have_ to unescape a key or value, we'll try to store the new
    // value in our static buffer (if we have space), else we'll fallback to
    // allocating memory in the arena.
    inline fn matchEscapeChunk(comptime width: comptime_int, slice: *const [width]u8, comptime include_plus: bool) ?usize {
        const Block = @Vector(width, u8);
        const block: Block = slice.*;
        if (comptime builtin.cpu.arch.endian() == .little) {
            const MaskInt = @Int(.unsigned, width);
            const bits: MaskInt = if (include_plus) blk: {
                const MaskVec = @Vector(width, u1);
                const m_pct: MaskVec = @bitCast(block == @as(Block, @splat('%')));
                const m_plus: MaskVec = @bitCast(block == @as(Block, @splat('+')));
                break :blk @bitCast(m_pct | m_plus);
            } else @bitCast(block == @as(Block, @splat('%')));
            if (bits != 0) return @ctz(bits);
            return null;
        }
        const matches = if (include_plus)
            @select(bool, block == @as(Block, @splat('%')), @as(@Vector(width, bool), @splat(true)), block == @as(Block, @splat('+')))
        else
            (block == @as(Block, @splat('%')));
        return if (std.simd.firstTrue(matches)) |lane| @as(usize, lane) else null;
    }

    inline fn findEscapePos(input: []const u8, start: usize, comptime include_plus: bool, comptime use_8b: bool) ?usize {
        var i = start;
        if (comptime backend_supports_vectors) {
            if (comptime std.simd.suggestVectorLength(u8)) |raw_len| {
                // Cap main stride at 32 bytes so 16..63-byte query values hit SIMD
                // instead of falling through to the scalar tail on 64-byte targets.
                const vec_len = @min(raw_len, 32);
                const rem = input.len - i;
                if (rem >= vec_len) {
                    while (i + vec_len <= input.len) : (i += vec_len) {
                        if (matchEscapeChunk(vec_len, input[i..][0..vec_len], include_plus)) |lane| {
                            return i + lane;
                        }
                    }
                    if (i < input.len) {
                        const tail = input.len - vec_len;
                        if (matchEscapeChunk(vec_len, input[tail..][0..vec_len], include_plus)) |lane| {
                            return tail + lane;
                        }
                    }
                    return null;
                }
                if (comptime vec_len >= 32) {
                    if (rem >= 16) {
                        if (matchEscapeChunk(16, input[i..][0..16], include_plus)) |lane| return i + lane;
                        const tail = input.len - 16;
                        if (tail > i) {
                            if (matchEscapeChunk(16, input[tail..][0..16], include_plus)) |lane| return tail + lane;
                        }
                        return null;
                    }
                }
                if (comptime use_8b) {
                    if (rem >= 8) {
                        if (matchEscapeChunk(8, input[i..][0..8], include_plus)) |lane| return i + lane;
                        const tail = input.len - 8;
                        if (tail > i) {
                            if (matchEscapeChunk(8, input[tail..][0..8], include_plus)) |lane| return tail + lane;
                        }
                        return null;
                    }
                }
            }
        }
        while (i < input.len) : (i += 1) {
            const b = input[i];
            if (b == '%' or (include_plus and b == '+')) return i;
        }
        return null;
    }

    inline fn replacePlusChunk(comptime width: comptime_int, dst: *[width]u8, src: *const [width]u8) void {
        const Block = @Vector(width, u8);
        const block: Block = src.*;
        dst.* = @select(u8, block == @as(Block, @splat('+')), @as(Block, @splat(' ')), block);
    }

    fn replacePlus(out: []u8, input: []const u8, start: usize) void {
        var i = start;
        if (comptime backend_supports_vectors) {
            if (comptime std.simd.suggestVectorLength(u8)) |raw_len| {
                const vec_len = @min(raw_len, 32);
                const rem = input.len - i;
                if (rem >= vec_len) {
                    while (i + vec_len <= input.len) : (i += vec_len) {
                        replacePlusChunk(vec_len, out[i..][0..vec_len], input[i..][0..vec_len]);
                    }
                    if (i < input.len) {
                        const tail = input.len - vec_len;
                        replacePlusChunk(vec_len, out[tail..][0..vec_len], input[tail..][0..vec_len]);
                    }
                    return;
                }
                if (comptime vec_len >= 32) {
                    if (rem >= 16) {
                        replacePlusChunk(16, out[i..][0..16], input[i..][0..16]);
                        const tail = input.len - 16;
                        if (tail > i) {
                            replacePlusChunk(16, out[tail..][0..16], input[tail..][0..16]);
                        }
                        return;
                    }
                }
                if (rem >= 8) {
                    replacePlusChunk(8, out[i..][0..8], input[i..][0..8]);
                    const tail = input.len - 8;
                    if (tail > i) {
                        replacePlusChunk(8, out[tail..][0..8], input[tail..][0..8]);
                    }
                    return;
                }
            }
        }
        while (i < input.len) : (i += 1) {
            const b = input[i];
            out[i] = if (b == '+') ' ' else b;
        }
    }

    pub fn unescape(allocator: Allocator, buffer: []u8, input: []const u8) !UnescapeResult {
        const first = findEscapePos(input, 0, true, true) orelse {
            return .{ .value = input, .buffered = false };
        };
        return unescapeSlow(allocator, buffer, input, first);
    }

    noinline fn unescapeSlow(allocator: Allocator, buffer: []u8, input: []const u8, first: usize) !UnescapeResult {
        var unescaped_len = input.len;
        var in_i: usize = first;
        while (in_i < input.len) {
            if (input[in_i] == '%') {
                if (in_i + 2 >= input.len or !std.ascii.isHex(input[in_i + 1]) or !std.ascii.isHex(input[in_i + 2])) {
                    return error.InvalidEscapeSequence;
                }
                in_i += 3;
                unescaped_len -= 2;
            } else {
                in_i = findEscapePos(input, in_i + 1, false, false) orelse break;
            }
        }

        var out = buffer;
        var buffered = true;
        if (buffer.len < unescaped_len) {
            out = try allocator.alloc(u8, unescaped_len);
            metrics.allocUnescape(unescaped_len);
            buffered = false;
        }

        if (first > 0) {
            @memcpy(out[0..first], input[0..first]);
        }

        if (unescaped_len == input.len) {
            replacePlus(out, input, first);
            return .{ .value = out[0..unescaped_len], .buffered = buffered };
        }

        in_i = first;
        for (first..unescaped_len) |i| {
            const b = input[in_i];
            if (b == '%') {
                out[i] = decodeHex(input[in_i + 1]) << 4 | decodeHex(input[in_i + 2]);
                in_i += 3;
            } else if (b == '+') {
                out[i] = ' ';
                in_i += 1;
            } else {
                out[i] = b;
                in_i += 1;
            }
        }

        return .{ .value = out[0..unescaped_len], .buffered = buffered };
    }

    pub fn isValid(url: []const u8) bool {
        var rest = url;

        if (comptime backend_supports_vectors) {
            if (comptime std.simd.suggestVectorLength(u8)) |vector_len| {
                while (rest.len >= vector_len) {
                    const block: @Vector(vector_len, u8) = rest[0..vector_len].*;
                    if (@reduce(.Min, block) < 32 or @reduce(.Max, block) > 126) {
                        return false;
                    }
                    rest = rest[vector_len..];
                }
            }
        }

        for (rest) |c| {
            if (c < 32 or c > 126) {
                return false;
            }
        }

        return true;
    }
};

/// converts ascii to unsigned int of appropriate size
pub fn asUint(comptime string: anytype) @Int(
    .unsigned,
    @bitSizeOf(@TypeOf(string.*)) - 8, // (- 8) to exclude sentinel 0
) {
    const byteLength = @sizeOf(@TypeOf(string.*)) - 1;
    const expectedType = *const [byteLength:0]u8;
    if (@TypeOf(string) != expectedType) {
        @compileError("expected : " ++ @typeName(expectedType) ++ ", got: " ++ @typeName(@TypeOf(string)));
    }

    return @bitCast(@as(*const [byteLength]u8, string).*);
}

const HEX_DECODE_ARRAY = blk: {
    var all: ['f' - '0' + 1]u8 = undefined;
    for ('0'..('9' + 1)) |b| all[b - '0'] = b - '0';
    for ('A'..('F' + 1)) |b| all[b - '0'] = b - 'A' + 10;
    for ('a'..('f' + 1)) |b| all[b - '0'] = b - 'a' + 10;
    break :blk all;
};

inline fn decodeHex(char: u8) u8 {
    return @as([*]const u8, @ptrFromInt((@intFromPtr(&HEX_DECODE_ARRAY) - @as(usize, '0'))))[char];
}

const t = @import("t.zig");
test "url: parse" {
    {
        // absolute root
        const url = Url.parse("/");
        try t.expectString("/", url.raw);
        try t.expectString("/", url.path);
        try t.expectString("", url.query);
    }

    {
        // absolute path
        const url = Url.parse("/a/bc/def");
        try t.expectString("/a/bc/def", url.raw);
        try t.expectString("/a/bc/def", url.path);
        try t.expectString("", url.query);
    }

    {
        // absolute root with query
        const url = Url.parse("/?over=9000");
        try t.expectString("/?over=9000", url.raw);
        try t.expectString("/", url.path);
        try t.expectString("over=9000", url.query);
    }

    {
        // absolute root with empty query
        const url = Url.parse("/?");
        try t.expectString("/?", url.raw);
        try t.expectString("/", url.path);
        try t.expectString("", url.query);
    }

    {
        // absolute path with query
        const url = Url.parse("/hello/teg?duncan=idaho&ghanima=atreides");
        try t.expectString("/hello/teg?duncan=idaho&ghanima=atreides", url.raw);
        try t.expectString("/hello/teg", url.path);
        try t.expectString("duncan=idaho&ghanima=atreides", url.query);
    }
}

test "url: unescape" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    const allocator = arena.allocator();
    defer arena.deinit();

    var buffer: [10]u8 = undefined;

    try t.expectError(error.InvalidEscapeSequence, Url.unescape(t.allocator, &buffer, "%"));
    try t.expectError(error.InvalidEscapeSequence, Url.unescape(t.allocator, &buffer, "%a"));
    try t.expectError(error.InvalidEscapeSequence, Url.unescape(t.allocator, &buffer, "%1"));
    try t.expectError(error.InvalidEscapeSequence, Url.unescape(t.allocator, &buffer, "123%45%6"));
    try t.expectError(error.InvalidEscapeSequence, Url.unescape(t.allocator, &buffer, "%zzzzz"));
    try t.expectError(error.InvalidEscapeSequence, Url.unescape(t.allocator, &buffer, "%0\xff"));

    var res = try Url.unescape(allocator, &buffer, "a+b");
    try t.expectString("a b", res.value);
    try t.expectEqual(true, res.buffered);

    res = try Url.unescape(allocator, &buffer, "a%20b");
    try t.expectString("a b", res.value);
    try t.expectEqual(true, res.buffered);

    const input = "%5C%C3%B6%2F%20%C3%A4%C3%B6%C3%9F%20~~.adas-https%3A%2F%2Fcanvas%3A123%2F%23ads%26%26sad";
    const expected = "\\ö/ äöß ~~.adas-https://canvas:123/#ads&&sad";
    res = try Url.unescape(allocator, &buffer, input);
    try t.expectString(expected, res.value);
    try t.expectEqual(false, res.buffered);

    // Clean inputs across all SIMD width boundaries (0..70, 128) stay zero-copy
    var clean_buf: [128]u8 = undefined;
    for (&clean_buf, 0..) |*dst, i| dst.* = 'a' + @as(u8, @intCast(i % 26));
    var out_buf: [160]u8 = undefined;
    for (0..71) |len| {
        @memset(&out_buf, 0xAA);
        const slice = clean_buf[0..len];
        const r = try Url.unescape(allocator, &out_buf, slice);
        try t.expectEqual(false, r.buffered);
        try t.expectEqual(slice.ptr, r.value.ptr);
        try t.expectString(slice, r.value);
    }
    {
        const r = try Url.unescape(allocator, &out_buf, &clean_buf);
        try t.expectEqual(false, r.buffered);
        try t.expectEqual(clean_buf[0..].ptr, r.value.ptr);
    }

    // Single '+' at every offset across 8B, 16B, and 32B tier lengths (exercises main + overlapping tails)
    var plus_in: [65]u8 = undefined;
    var plus_exp: [65]u8 = undefined;
    for ([_]usize{ 15, 31, 65 }) |len| {
        for (0..len) |pos| {
            @memset(plus_in[0..len], 'x');
            @memset(plus_exp[0..len], 'x');
            plus_in[pos] = '+';
            plus_exp[pos] = ' ';
            const r = try Url.unescape(allocator, &out_buf, plus_in[0..len]);
            try t.expectEqual(true, r.buffered);
            try t.expectString(plus_exp[0..len], r.value);
        }
        // '+' at both ends exercises replacePlus overlapping tail at 8B/16B/32B tiers
        @memset(plus_in[0..len], 'x');
        @memset(plus_exp[0..len], 'x');
        plus_in[0] = '+';
        plus_in[len - 1] = '+';
        plus_exp[0] = ' ';
        plus_exp[len - 1] = ' ';
        const r = try Url.unescape(allocator, &out_buf, plus_in[0..len]);
        try t.expectEqual(true, r.buffered);
        try t.expectString(plus_exp[0..len], r.value);
    }

    // '+'-only lengths covering scalar (<8), 8B, 16B, 32B, and overlapping tail paths
    for ([_]usize{ 1, 7, 8, 9, 15, 16, 17, 24, 31, 32, 33, 48, 65 }) |len| {
        @memset(plus_in[0..len], '+');
        @memset(plus_exp[0..len], ' ');
        const r = try Url.unescape(allocator, &out_buf, plus_in[0..len]);
        try t.expectEqual(true, r.buffered);
        try t.expectString(plus_exp[0..len], r.value);
    }

    // Single '%20' at every offset 0..64 (exercises clean prefix copy + scalar decode)
    var pct_in: [67]u8 = undefined;
    var pct_exp: [65]u8 = undefined;
    for (0..65) |pos| {
        @memset(pct_in[0..pos], 'y');
        pct_in[pos] = '%';
        pct_in[pos + 1] = '2';
        pct_in[pos + 2] = '0';
        @memset(pct_in[pos + 3 ..], 'z');

        @memset(pct_exp[0..pos], 'y');
        pct_exp[pos] = ' ';
        @memset(pct_exp[pos + 1 ..], 'z');

        const r = try Url.unescape(allocator, &out_buf, &pct_in);
        try t.expectEqual(true, r.buffered);
        try t.expectString(&pct_exp, r.value);
    }

    // Invalid escape after valid '+' / '%20' and across SIMD offsets leaves buffer untouched
    for ([_]usize{ 0, 7, 8, 15, 16, 31, 32, 33, 64 }) |prefix_len| {
        var bad_in: [70]u8 = undefined;
        @memset(bad_in[0..prefix_len], 'a');
        if (prefix_len > 2) bad_in[1] = '+';
        bad_in[prefix_len] = '%';
        bad_in[prefix_len + 1] = '2';
        @memset(&out_buf, 0x55);
        try t.expectError(error.InvalidEscapeSequence, Url.unescape(t.allocator, &out_buf, bad_in[0 .. prefix_len + 2]));
        try t.expectEqual(@as(u8, 0x55), out_buf[0]);
    }
}

test "url: isValid" {
    var input: [600]u8 = undefined;
    for ([_]u8{ ' ', 'a', 'Z', '~' }) |c| {
        @memset(&input, c);
        for (0..input.len) |i| {
            try t.expectEqual(true, Url.isValid(input[0..i]));
        }
    }

    var r = t.getRandom();
    const random = r.random();

    for ([_]u8{ 31, 128, 0, 255 }) |c| {
        for (1..input.len) |i| {
            var slice = input[0..i];
            const idx = random.uintAtMost(usize, slice.len - 1);
            slice[idx] = c;
            try t.expectEqual(false, Url.isValid(slice));
            slice[idx] = 'a'; // revert this index to a valid value
        }
    }
}

test "toUint" {
    const ASCII_x = @as(u8, @bitCast([1]u8{'x'}));
    const ASCII_ab = @as(u16, @bitCast([2]u8{ 'a', 'b' }));
    const ASCII_xyz = @as(u24, @bitCast([3]u8{ 'x', 'y', 'z' }));
    const ASCII_abcd = @as(u32, @bitCast([4]u8{ 'a', 'b', 'c', 'd' }));

    try t.expectEqual(ASCII_x, asUint("x"));
    try t.expectEqual(ASCII_ab, asUint("ab"));
    try t.expectEqual(ASCII_xyz, asUint("xyz"));
    try t.expectEqual(ASCII_abcd, asUint("abcd"));

    try t.expectEqual(u8, @TypeOf(asUint("x")));
    try t.expectEqual(u16, @TypeOf(asUint("ab")));
    try t.expectEqual(u24, @TypeOf(asUint("xyz")));
    try t.expectEqual(u32, @TypeOf(asUint("abcd")));
}
