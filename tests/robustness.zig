//! Hostile input, limits and allocation failure.

const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;
const Any = @import("yaml.zig").Any;

const Sample = struct {
    name: []const u8,
    list: []const []const u8,
    map: std.array_hash_map.String(u32),
    entries: z.Map([]const u8),
    ptr: *const u8,
    u: Any,
};

const sample =
    \\{"name":"a\nb","list":["x","y\t"],"map":{"k":1,"l":2},"entries":{"a":"b","c":"d"},"ptr":3,"u":{"q":[1,"s",null]}}
;

const formats = .{ z.json, z.msgpack, z.cbor, z.zon, z.yaml };

fn encoded(comptime F: type) ![]u8 {
    const v = try z.fromSlice(z.json, Sample, gpa, sample, .{});
    defer v.deinit();
    return z.toOwnedSlice(F, gpa, v.value, .{});
}

fn readSample(alloc: std.mem.Allocator, comptime F: type, text: []const u8) !void {
    const v = try z.fromSlice(F, Sample, alloc, text, .{});
    v.deinit();
}

test "every allocation failure is clean" {
    inline for (formats) |F| {
        const text = try encoded(F);
        defer gpa.free(text);
        const run = struct {
            fn run(alloc: std.mem.Allocator, t: []const u8) !void {
                try readSample(alloc, F, t);
            }
        }.run;
        try testing.checkAllAllocationFailures(gpa, run, .{text});
    }
}

test "every truncation and single byte change is handled" {
    inline for (formats) |F| {
        const text = try encoded(F);
        defer gpa.free(text);
        const storage = try gpa.alignedAlloc(u8, .@"16", 1 << 14);
        defer gpa.free(storage);
        for (0..text.len) |i| {
            if (z.fromSlice(F, Sample, gpa, text[0..i], .{})) |v| v.deinit() else |_| {}
            const old = text[i];
            for ([_]u8{ 0, ' ', '"', '\\', ',', ':', '{', ']', 0x7f, 0x9f, 0xdf, 0xff }) |c| {
                text[i] = c;
                if (z.fromSlice(F, Sample, gpa, text, .{ .collect_all = true })) |v| v.deinit() else |_| {}
                _ = z.fromSliceFixed(F, Any, text, storage, .{}) catch {};
            }
            text[i] = old;
        }
    }
}

test "deep nesting is an error, not a crash" {
    const n = 100_000;
    const text = try gpa.alloc(u8, n);
    defer gpa.free(text);
    const Skip = struct { a: u8 = 0 };
    inline for (.{ .{ z.json, '[' }, .{ z.msgpack, 0x91 }, .{ z.cbor, 0x81 }, .{ z.cbor, 0x9f }, .{ z.yaml, '[' }, .{ z.yaml, '-' } }) |case| {
        @memset(text, case[1]);
        if (case[1] == '-') for (text, 0..) |*c, i| {
            if (i % 2 == 1) c.* = ' ';
        };
        try testing.expectError(error.DepthExceeded, z.fromSlice(case[0], Any, gpa, text, .{}));
        if (z.fromSlice(case[0], Skip, gpa, text, .{})) |_| return error.TestUnexpectedResult else |_| {}
    }
    for (0..n / 2) |i| text[i * 2 ..][0..2].* = ".{".*;
    try testing.expectError(error.DepthExceeded, z.fromSlice(z.zon, Any, gpa, text, .{}));
}

test "declared lengths do not drive allocation" {
    // An array and a map claiming 2^32-1 entries.
    const opts: z.ReadOptions = .{ .limits = .{ .max_alloc_bytes = 1024 } };
    inline for (.{ z.msgpack, z.cbor }) |F| {
        const array = if (F == z.msgpack) "\xdd\xff\xff\xff\xff\x01" else "\x9b\xff\xff\xff\xff\xff\xff\xff\xff\x01";
        const text = if (F == z.msgpack) "\xdb\xff\xff\xff\xff\x01" else "\x7b\xff\xff\xff\xff\xff\xff\xff\xff\x01";
        try testing.expectError(error.UnexpectedEnd, z.fromSlice(F, []const u64, gpa, array, opts));
        try testing.expectError(error.UnexpectedEnd, z.fromSlice(F, []const u8, gpa, text, opts));
        var storage: [64]u8 = undefined;
        try testing.expectError(error.UnexpectedEnd, z.fromSliceFixed(F, []const u64, array, &storage, .{}));
    }
}

test "limits" {
    try testing.expectError(error.LimitExceeded, z.fromSlice(z.json, []const u8, gpa, "\"abcdef\"", .{ .limits = .{ .max_input_bytes = 7 } }));
    try testing.expectError(error.LimitExceeded, z.fromSlice(z.json, []const u8, gpa, "\"abcdef\"", .{ .limits = .{ .max_alloc_bytes = 5 } }));
    var r: std.Io.Reader = .fixed("\"abcdef\"");
    try testing.expectError(error.LimitExceeded, z.fromReader(z.json, []const u8, gpa, &r, .{ .limits = .{ .max_input_bytes = 7 } }));
    r = .fixed("\"abcdef\"");
    const v = try z.fromReader(z.json, []const u8, gpa, &r, .{ .limits = .{ .max_input_bytes = 8 } });
    v.deinit();
    try testing.expectError(error.DepthExceeded, z.fromSlice(z.json, Any, gpa, "[[[]]]", .{ .limits = .{ .max_depth = 2 } }));
}

/// Both variants fail only at the innermost value, so naive matching doubles the work per level.
const Fork = union(enum) {
    a: struct { x: *const Fork, a: u8 },
    b: struct { x: *const Fork, b: u8 },
    pub const zerial_schema = .{ .tag = .untagged };
};

test "ambiguous unions cannot cause exponential work" {
    const depth = 60;
    const text = "{\"x\":" ** depth ++ "1" ++ "}" ** depth;
    try testing.expectError(error.LimitExceeded, z.fromSlice(z.json, Fork, gpa, text, .{ .limits = .{ .max_replay_bytes = 1 << 16 } }));
}
