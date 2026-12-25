//! One set of types and values, run through every format that can express them.

const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;

const all = .{ z.json, z.msgpack, z.cbor, z.zon, z.yaml };

fn roundTrip(v: anytype) !void {
    const T = @TypeOf(v);
    inline for (all) |F| {
        errdefer std.debug.print("format: {s}\n", .{F.caps.name});
        inline for (.{ false, true }) |pretty| {
            const text = try z.toOwnedSlice(F, gpa, v, .{ .pretty = pretty });
            defer gpa.free(text);
            errdefer std.debug.print("encoded: {s}\n", .{text});
            const owned = try z.fromSlice(F, T, gpa, text, .{});
            defer owned.deinit();
            try testing.expectEqualDeep(v, owned.value);

            const storage = try gpa.alignedAlloc(u8, .@"16", 1 << 16);
            defer gpa.free(storage);
            try testing.expectEqualDeep(v, try z.fromSliceFixed(F, T, text, storage, .{}));

            var reader: std.Io.Reader = .fixed(text);
            const streamed = try z.fromReader(F, T, gpa, &reader, .{});
            defer streamed.deinit();
            try testing.expectEqualDeep(v, streamed.value);
        }
    }
}

test "integers" {
    try roundTrip([_]i64{ 0, 1, -1, 23, 24, 127, 128, 255, 256, -32, -33, -128, -129, 65535, 65536, -32769, std.math.maxInt(i64), std.math.minInt(i64) });
    try roundTrip([_]u64{ 0, 4294967295, 4294967296, std.math.maxInt(u64) });
    try roundTrip([_]i7{ -64, 63 });
}

test "floats" {
    try roundTrip([_]f64{ 0, 1, -1.5, 0.1, 1e300, 5e-324, 1e16, 1e-7, 123456789.125, std.math.floatMax(f64) });
    try roundTrip([_]f32{ 0.1, 16777216, 1e-40, std.math.floatMax(f32) });
    try roundTrip(@as(f16, 0.333));
}

test "special floats where the format has them" {
    inline for (.{ z.msgpack, z.cbor, z.zon, z.yaml }) |F| {
        const text = try z.toOwnedSlice(F, gpa, [_]f64{ std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) }, .{});
        defer gpa.free(text);
        const v = try z.fromSlice(F, [3]f64, gpa, text, .{});
        defer v.deinit();
        try testing.expect(v.value[0] == std.math.inf(f64) and v.value[1] == -std.math.inf(f64) and std.math.isNan(v.value[2]));
    }
    try testing.expectError(error.UnsupportedValue, z.toOwnedSlice(z.json, gpa, std.math.nan(f64), .{}));
}

test "text" {
    try roundTrip([_][]const u8{
        "",     "plain",      "two words", " lead",     "trail ",    "null", "true",       "no",          "~",
        "12",   "1.5",        "0x1f",      ".inf",      "-",         "- a",  "a: b",       "a #b",        "#c",
        "it's", "say \"hi\"", "back\\",    "new\nline", "\ttab\r\n",
        "é漢😀",
        "'",    "[x]",        "{y}",       "&anchor",   "*alias",    "!tag", "|",          ">",           "%d",
        "@at",  "`tick",      "---",       "...",       "\x00\x01",  "\x7f", "\u{2028}",   "\u{feff}bom", "a,b",
        "?",    ": ",         "key:",      "x" ** 300,  "\u{85}",    "<<",   "2024-01-01", "a\n\n  b\n",  "@\"x\"",
    });
}

const Shape = union(enum) {
    circle: struct { r: f64 },
    path: []const [2]i32,
    empty,
};

const Tagged = union(enum) {
    a: struct { n: u8 },
    b,
    pub const zerial_schema = .{ .tag = .{ .internal = "kind" } };
};

const Adjacent = union(enum) {
    a: []const u8,
    b,
    pub const zerial_schema = .{ .tag = .{ .adjacent = .{ .tag = "t", .content = "c" } } };
};

const Everything = struct {
    flag: bool,
    maybe: ?u8,
    nothing: ?u8 = null,
    mode: enum { on, off },
    nested: struct { list: []const []const u8, deep: []const []const []const u8 },
    empty_list: []const u8 = "",
    no_items: []const u32 = &.{},
    shapes: []const Shape,
    tagged: []const Tagged,
    adjacent: []const Adjacent,
    labels: z.Map([]const u32),
    pair: struct { u8, bool },
    blob: []const u8,
    @"odd name": u8 = 1,

    pub const zerial_schema = .{ .fields = .{ .blob = .{ .bytes = .base64 } } };
};

test "structures" {
    try roundTrip(Everything{
        .flag = true,
        .maybe = 3,
        .mode = .off,
        .nested = .{ .list = &.{ "a", "b" }, .deep = &.{ &.{}, &.{ "x", "" } } },
        .shapes = &.{ .{ .circle = .{ .r = 2.5 } }, .empty, .{ .path = &.{ .{ 1, 2 }, .{ -3, 4 } } }, .{ .path = &.{} } },
        .tagged = &.{ .{ .a = .{ .n = 1 } }, .b },
        .adjacent = &.{ .{ .a = "x" }, .b },
        .labels = .{ .entries = &.{ .{ .key = "", .value = &.{} }, .{ .key = "a b: c", .value = &.{ 1, 2 } }, .{ .key = "7", .value = &.{3} } } },
        .pair = .{ 9, false },
        .blob = "\x00\x01\xfe",
    });
    try roundTrip(@as(Shape, .empty));
    try roundTrip(@as(?u8, null));
    try roundTrip(@as([]const []const u32, &.{ &.{}, &.{ 1, 2 }, &.{3} }));
}

test "invalid UTF-8 is never written" {
    inline for (all) |F| try testing.expectError(error.InvalidUtf8, z.toOwnedSlice(F, gpa, @as([]const u8, "\xff"), .{}));
}

test "wrong kinds are reported alike" {
    const T = struct { a: struct { b: []const u8 } };
    const Wrong = struct { a: struct { b: bool } };
    inline for (all) |F| {
        const text = try z.toOwnedSlice(F, gpa, Wrong{ .a = .{ .b = true } }, .{});
        defer gpa.free(text);
        var storage: [1]z.Issue = undefined;
        var diags: z.Diagnostics = .init(&storage);
        try testing.expectError(error.TypeMismatch, z.fromSlice(F, T, gpa, text, .{ .diagnostics = &diags }));
        try testing.expectEqualStrings("a.b", diags.issues()[0].path());
    }
}
