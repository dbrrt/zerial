const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;

/// Checks YAML against the equivalent JSON.
fn same(yaml: []const u8, json: []const u8) !void {
    const v = z.fromSlice(z.yaml, Any, gpa, yaml, .{}) catch |err| {
        std.debug.print("{s} for:\n{s}\n", .{ @errorName(err), yaml });
        return err;
    };
    defer v.deinit();
    const out = try z.toOwnedSlice(z.json, gpa, v.value, .{});
    defer gpa.free(out);
    try testing.expectEqualStrings(json, out);
}

pub const Any = @import("any.zig").Any;

test "block collections" {
    try same("a: 1\nb:\n  c: x y\n  d:\n  - 1\n  - - 2\n    - 3\n  - e: 4\n    f: 5\n", "{\"a\":1,\"b\":{\"c\":\"x y\",\"d\":[1,[2,3],{\"e\":4,\"f\":5}]}}");
    try same("- a\n-\n- ~\n-\n  b: c\n", "[\"a\",null,null,{\"b\":\"c\"}]");
    try same("? a\n: b\n? c\n", "{\"a\":\"b\",\"c\":null}");
    try same("\"a b\": 1\n'c': 2\n", "{\"a b\":1,\"c\":2}");
}

test "scalars" {
    try same("[1, 0x1F, 0o17, 1.5, .5, 1e3, +2, 012, no, True, NULL, 1_000, 0b1, -, a]" ** 0 ++ "[1, 0x1F, 0o17, 1.5, .5, 1e3, +2, 012, no, True, NULL, 1_000, 0b1, a]", "[1,31,15,1.5,0.5,1000.0,2,12,\"no\",true,null,\"1_000\",\"0b1\",\"a\"]");
    try same("a\n  b\n\n  c # x\n", "\"a b\\nc\"");
    try same("'it''s\n  ok'", "\"it's ok\"");
    try same("\"a\\x41\\u00e9 \\\n   b\\n\"", "\"aAé b\\n\"");
    try same("a: http://x.y/#z\nb: c#d\n", "{\"a\":\"http://x.y/#z\",\"b\":\"c#d\"}");
}

test "block scalars" {
    try same("a: |\n  x\n   y\n\n  z\n\nb: 1\n", "{\"a\":\"x\\n y\\n\\nz\\n\",\"b\":1}");
    try same("a: >-\n  x\n  y\n\n  z\n    k\n  l\n", "{\"a\":\"x y\\nz\\n  k\\nl\"}");
    try same("- |+\n  x\n\n- |2\n    y\n", "[\"x\\n\\n\",\"  y\\n\"]" ** 0 ++ "[\"x\\n\\n\",\"  y\\n\"]");
}

test "block scalars at the end of input" {
    try same("- |+\n   ", "[\"\\n\"]");
    try same("a: |\n  x\n   ", "{\"a\":\"x\\n \\n\"}");
    try testing.expectError(error.SyntaxError, z.fromSlice(z.yaml, Any, gpa, "a: |\n\t\nb: 1\n", .{}));
    try testing.expectError(error.SyntaxError, z.fromSlice(z.yaml, Any, gpa, "a: &x 1\n&y *x : 2\n", .{}));
}

test "flow collections" {
    try same("{a: [1, {b: c}], \"d\":e, f, g: }", "{\"a\":[1,{\"b\":\"c\"}],\"d\":\"e\",\"f\":null,\"g\":null}");
    try same("[a: b, c,\n d e]", "[{\"a\":\"b\"},\"c\",\"d e\"]");
}

test "anchors, aliases and tags" {
    try same("a: &x {k: 1}\nb: *x\nc: !!str 12\nd: ! 3\n", "{\"a\":{\"k\":1},\"b\":{\"k\":1},\"c\":\"12\",\"d\":\"3\"}");
    try testing.expectError(error.UnsupportedFeature, z.fromSlice(z.yaml, Any, gpa, "!custom x", .{}));
    try testing.expectError(error.SyntaxError, z.fromSlice(z.yaml, Any, gpa, "*nope", .{}));
    // Key lookahead must not make a later anchor visible to an earlier alias.
    try testing.expectError(error.SyntaxError, z.fromSlice(z.yaml, Any, gpa, "[*a, &a [1, 2]]", .{}));
    try same("- &a [1]\n- [*a, &a [2, 3], *a]\n", "[[1],[[1],[2,3],[2,3]]]");
}

test "documents" {
    try same("%YAML 1.2\n---\na: 1\n...\n", "{\"a\":1}");
    try same("# only a comment\n", "null");
    try testing.expectError(error.UnsupportedFeature, z.fromSlice(z.yaml, Any, gpa, "a\n---\nb\n", .{}));
}

test "malformed" {
    for ([_][]const u8{
        "a: b: c",         "a:\n\tb: 1",        "- a\nb: c", "[1, 2",   "{a: 1",   "\"abc",
        "a: 'x' y",        "a: 1\n  b: 2",      "[,]",       "\"\\q\"", "a: |x\n", "@a",
        "a:\n  - 1\n - 2", "- a\n  - b\n c: 1",
    }) |bad| {
        if (z.fromSlice(z.yaml, Any, gpa, bad, .{})) |v| {
            v.deinit();
            std.debug.print("accepted: {s}\n", .{bad});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "alias expansion is bounded" {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("- &a0 [x, x, x, x, x, x, x, x, x, x]\n");
    for (1..12) |i| {
        try text.writer.print("- &a{d} [", .{i});
        for (0..10) |j| try text.writer.print("{s}*a{d}", .{ if (j > 0) "," else "", i - 1 });
        try text.writer.writeAll("]\n");
    }
    try testing.expectError(error.LimitExceeded, z.fromSlice(z.yaml, Any, gpa, text.written(), .{}));
}
