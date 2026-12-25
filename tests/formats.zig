//! Behaviour specific to MessagePack, CBOR, ZON and pretty printing.

const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;

fn hex(comptime F: type, v: anytype, comptime expected: []const u8) !void {
    const out = try z.toOwnedSlice(F, gpa, v, .{});
    defer gpa.free(out);
    try testing.expectFmt(expected, "{x}", .{out});
}

fn readHex(comptime F: type, comptime T: type, comptime text: []const u8) !z.Owned(T) {
    var buf: [text.len / 2]u8 = undefined;
    return z.fromSlice(F, T, gpa, try std.fmt.hexToBytes(&buf, text), .{});
}

test "msgpack encodings" {
    try hex(z.msgpack, .{ @as(u8, 127), @as(u8, 128), @as(i8, -32), @as(i8, -33), @as(u16, 256) }, "957fcc80e0d0dfcd0100");
    try hex(z.msgpack, struct { a: ?bool, s: []const u8 }{ .a = null, .s = "hi" }, "82a161c0a173a26869");
}

test "msgpack extension types can be skipped but not read" {
    // {"t": timestamp ext, "a": 1}
    const v = try readHex(z.msgpack, struct { a: u8 }, "82a174d6ff00000000a16101");
    v.deinit();
    try testing.expectError(error.TypeMismatch, readHex(z.msgpack, struct { t: u8 }, "81a174d6ff00000000"));
}

test "cbor encodings are shortest" {
    try hex(z.cbor, .{ @as(f64, 1.5), @as(f64, 100000.0), @as(f64, 1.1) }, "83f93e00fa47c35000fb3ff199999999999a");
    try hex(z.cbor, .{ @as(i64, -500), @as(i128, -18446744073709551616) }, "823901f33bffffffffffffffff");
    try testing.expectError(error.UnsupportedValue, z.toOwnedSlice(z.cbor, gpa, @as(u128, 1 << 64), .{}));
}

test "cbor indefinite lengths, tags and bignums" {
    const T = struct { s: []const u8, l: []const u8, n: u128 };
    // {_ "s": (_ "ab", "c"), "l": 0("x"), "n": 2(h'010000000000000000')}
    const v = try readHex(z.cbor, T, "bf61737f6261626163ff616cc06178616ec249010000000000000000ff");
    defer v.deinit();
    try testing.expectEqualStrings("abc", v.value.s);
    try testing.expectEqualStrings("x", v.value.l);
    try testing.expectEqual(1 << 64, v.value.n);
}

test "zon matches the standard library" {
    const T = struct { name: []const u8, nums: []const i32, kind: enum { a, b }, inner: struct { x: f32 }, opt: ?u8 };
    const v: T = .{ .name = "q\"\n", .nums = &.{ 1, -2 }, .kind = .b, .inner = .{ .x = 0.25 }, .opt = null };
    inline for (.{ false, true }) |pretty| {
        const text = try z.toOwnedSlice(z.zon, gpa, v, .{ .pretty = pretty });
        defer gpa.free(text);
        const sentinel = try gpa.dupeZ(u8, text);
        defer gpa.free(sentinel);
        const theirs = try std.zon.parse.fromSliceAlloc(T, gpa, sentinel, null, .{});
        defer std.zon.parse.free(gpa, theirs);
        try testing.expectEqualDeep(v, theirs);
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.zon.stringify.serialize(v, .{}, &out.writer);
    const ours = try z.fromSlice(z.zon, T, gpa, out.written(), .{});
    defer ours.deinit();
    try testing.expectEqualDeep(v, ours.value);
}

test "zon syntax" {
    const T = struct { a: u32, b: []const u8, c: u21, d: f64, e: []const u8, @"f g": u8 };
    const v = try z.fromSlice(z.zon, T, gpa,
        \\// comment
        \\.{
        \\    .a = 0xff_ff, // trailing
        \\    .b = "\u{e9}\x41",
        \\    .c = 'é',
        \\    .d = 1_0.5e1,
        \\    .e =
        \\        \\one
        \\        \\two \n
        \\    ,
        \\    .@"f g" = 0b11,
        \\}
    , .{});
    defer v.deinit();
    try testing.expectEqualDeep(T{ .a = 0xffff, .b = "éA", .c = 'é', .d = 105, .e = "one\ntwo \\n", .@"f g" = 3 }, v.value);
}

test "pretty json" {
    const out = try z.toOwnedSlice(z.json, gpa, .{ .a = [_]u16{ 1, 2 }, .b = [0]u16{}, .c = struct {}{} }, .{ .pretty = true });
    defer gpa.free(out);
    try testing.expectEqualStrings(
        \\{
        \\  "a": [
        \\    1,
        \\    2
        \\  ],
        \\  "b": [],
        \\  "c": {}
        \\}
    , out);
}

test "malformed zon" {
    for ([_][]const u8{ "'ab'", "'\xf0a'", "'\xffabc'", "''", "'", "'\\", ".{", ".{.a", ".{.a=", ".@", ".@\"", "0x", "1__0", "\\", "-", "- 1", "-e.", "-e5", "-.5", ".{,}" }) |bad| {
        if (z.fromSlice(z.zon, u32, gpa, bad, .{})) |v| {
            v.deinit();
            std.debug.print("accepted: {s}\n", .{bad});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}
