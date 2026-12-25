//! The zero-allocation path. None of these tests touches an allocator.

const std = @import("std");
const z = @import("zerial");
const testing = std.testing;

const Reading = struct {
    sensor: []const u8,
    values: z.Bounded(i16, 4) = .{},
    label: z.Bounded(u8, 8) = .{},
};

test "text refers to the input" {
    const input = "{\"sensor\":\"kitchen\",\"values\":[1,-2],\"label\":\"a\\nb\"}";
    const r = try z.fromSliceFixed(z.json, Reading, input, &.{}, .{});
    try testing.expectEqual(@intFromPtr(input.ptr) + 11, @intFromPtr(r.sensor.ptr));
    try testing.expectEqualSlices(i16, &.{ 1, -2 }, r.values.slice());
    try testing.expectEqualStrings("a\nb", r.label.slice());
}

test "capacity and storage errors are distinct" {
    try testing.expectError(error.CapacityExceeded, z.fromSliceFixed(z.json, Reading, "{\"sensor\":\"\",\"values\":[1,2,3,4,5]}", &.{}, .{}));
    try testing.expectError(error.CapacityExceeded, z.fromSliceFixed(z.json, Reading, "{\"sensor\":\"\",\"label\":\"123456789\"}", &.{}, .{}));
    // An escape forces a copy, which needs storage.
    try testing.expectError(error.StorageTooSmall, z.fromSliceFixed(z.json, Reading, "{\"sensor\":\"a\\n\"}", &.{}, .{}));
    var storage: [2]u8 = undefined;
    const r = try z.fromSliceFixed(z.json, Reading, "{\"sensor\":\"a\\n\"}", &storage, .{});
    try testing.expectEqualStrings("a\n", r.sensor);
}

test "lists take exactly the storage they need" {
    var storage: [3 * @sizeOf(u32)]u8 align(4) = undefined;
    const v = try z.fromSliceFixed(z.json, []const u32, "[1,2,3]", &storage, .{});
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, v);
    try testing.expectError(error.StorageTooSmall, z.fromSliceFixed(z.json, []const u32, "[1,2,3,4]", &storage, .{}));
}

test "every format, from a stream" {
    inline for (.{ z.json, z.msgpack, z.cbor, z.zon, z.yaml }) |F| {
        var out: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&out);
        const original: Reading = .{ .sensor = "hall", .values = try .from(&.{ 5, 6 }), .label = try .from("ok") };
        try z.write(F, original, &w, .{});
        var tiny: [1]u8 = undefined;
        var source: testing.Reader = .init(&tiny, &.{.{ .buffer = w.buffered() }});
        var storage: [2048]u8 = undefined;
        const r = try z.fromReaderFixed(F, Reading, &source.interface, &storage, .{});
        try testing.expectEqualStrings("hall", r.sensor);
        try testing.expectEqualSlices(i16, &.{ 5, 6 }, r.values.slice());
        try testing.expectEqualStrings("ok", r.label.slice());

        var again: std.Io.Reader = .fixed(w.buffered());
        var small: [8]u8 = undefined;
        try testing.expectError(error.StorageTooSmall, z.fromReaderFixed(F, Reading, &again, &small, .{}));
    }
}

test "document that exactly fills the storage" {
    var source: std.Io.Reader = .fixed("[1]");
    var storage: [3]u8 = undefined;
    const v = try z.fromReaderFixed(z.json, [1]u16, &source, &storage, .{});
    try testing.expectEqual(1, v[0]);
}

test "failed union attempts give storage back" {
    const U = union(enum) {
        a: struct { x: []const u32, y: bool },
        b: struct { x: []const u32, y: u8 },
        pub const zerial_schema = .{ .tag = .untagged };
    };
    var storage: [2 * @sizeOf(u32)]u8 align(4) = undefined;
    const v = try z.fromSliceFixed(z.json, U, "{\"x\":[1,2],\"y\":3}", &storage, .{});
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, v.b.x);
}

test "aliases are rejected in YAML" {
    var storage: [2048]u8 = undefined;
    try testing.expectError(error.UnsupportedFeature, z.fromSliceFixed(z.yaml, []const u8, "- &a 1\n- *a\n", &storage, .{}));
}
