//! Naming, flattening, unions, codecs and compile-time rejection.

const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;

fn expectJson(v: anytype, text: []const u8) !void {
    const out = try z.toOwnedSlice(z.json, gpa, v, .{});
    defer gpa.free(out);
    try testing.expectEqualStrings(text, out);
    const back = try z.fromSlice(z.json, @TypeOf(v), gpa, text, .{});
    defer back.deinit();
    try testing.expectEqualDeep(v, back.value);
}

const Paging = struct {
    page_size: u32 = 10,
    pub const zerial_schema = .{ .rename_all = .camel_case };
};

const Query = struct {
    full_text: []const u8,
    paging: Paging = .{},
    kind: enum { exact } = .exact,
    cache: u8 = 9,
    note: ?[]const u8 = null,

    pub const zerial_schema = .{
        .rename_all = .kebab_case,
        .fields = .{
            .paging = .{ .flatten = true },
            .kind = .{ .rename = "type", .aliases = .{ "k", "sort" } },
            .cache = .{ .skip = true },
            .note = .{ .omit_null = true },
        },
    };
};

test "rename, flatten, skip and omit_null" {
    try expectJson(Query{ .full_text = "x", .paging = .{ .page_size = 5 } },
        \\{"full-text":"x","pageSize":5,"type":"exact"}
    );
    try expectJson(Query{ .full_text = "x", .note = "n" },
        \\{"full-text":"x","pageSize":10,"type":"exact","note":"n"}
    );
}

test "aliases and escaped keys" {
    const q = try z.fromSlice(z.json, Query, gpa,
        \\{"full\u002dtext":"x","sort":"exact"}
    , .{});
    defer q.deinit();
    try testing.expectEqualStrings("x", q.value.full_text);
}

test "enum names follow the rename rule" {
    const Level = enum {
        very_high,
        low,
        pub const zerial_schema = .{ .rename_all = .screaming_snake_case, .fields = .{ .low = .{ .rename = "lo" } } };
    };
    try expectJson([_]Level{ .very_high, .low }, "[\"VERY_HIGH\",\"lo\"]");
}

const Circle = struct { r: f64 };
const Rect = struct { w: f64, h: f64 };

test "externally tagged union" {
    const Shape = union(enum) { circle: Circle, rect: Rect, unit };
    try expectJson(Shape{ .circle = .{ .r = 1 } }, "{\"circle\":{\"r\":1.0}}");
    try expectJson(@as(Shape, .unit), "\"unit\"");
    try testing.expectError(error.UnknownVariant, z.fromSlice(z.json, Shape, gpa, "\"nope\"", .{}));
    try testing.expectError(error.TypeMismatch, z.fromSlice(z.json, Shape, gpa, "\"circle\"", .{}));
    try testing.expectError(error.TypeMismatch, z.fromSlice(z.json, Shape, gpa, "{}", .{}));
    try testing.expectError(error.TypeMismatch, z.fromSlice(z.json, Shape, gpa, "{\"unit\":null,\"circle\":{\"r\":1}}", .{}));
}

test "internally tagged union, tag in any position" {
    const Shape = union(enum) {
        circle: Circle,
        rect: Rect,
        unit,
        pub const zerial_schema = .{ .tag = .{ .internal = "type" } };
    };
    try expectJson(Shape{ .rect = .{ .w = 1, .h = 2 } }, "{\"type\":\"rect\",\"w\":1.0,\"h\":2.0}");
    try expectJson(@as(Shape, .unit), "{\"type\":\"unit\"}");
    const s = try z.fromSlice(z.json, Shape, gpa, "{\"r\":3,\"x\":[{}],\"type\":\"circle\"}", .{});
    defer s.deinit();
    try testing.expectEqual(3, s.value.circle.r);
    // The tag itself is not an unknown field.
    const strict = try z.fromSlice(z.json, Shape, gpa, "{\"r\":3,\"type\":\"circle\"}", .{ .unknown_fields = .reject });
    strict.deinit();
    try testing.expectError(error.MissingField, z.fromSlice(z.json, Shape, gpa, "{\"r\":3}", .{}));
}

test "adjacently tagged union" {
    const Event = union(enum) {
        moved: [2]i32,
        closed,
        pub const zerial_schema = .{ .tag = .{ .adjacent = .{ .tag = "t", .content = "c" } } };
    };
    try expectJson(Event{ .moved = .{ 1, -2 } }, "{\"t\":\"moved\",\"c\":[1,-2]}");
    try expectJson(@as(Event, .closed), "{\"t\":\"closed\"}");
    const e = try z.fromSlice(z.json, Event, gpa, "{\"c\":[4,5],\"t\":\"moved\"}", .{});
    defer e.deinit();
    try testing.expectEqual([2]i32{ 4, 5 }, e.value.moved);
    try testing.expectError(error.MissingField, z.fromSlice(z.json, Event, gpa, "{\"t\":\"moved\"}", .{}));
}

/// Any JSON value, as a user might declare it.
const Any = union(enum) {
    nil,
    boolean: bool,
    int: i64,
    float: f64,
    text: []const u8,
    list: []const Any,
    object: z.Map(Any),
    pub const zerial_schema = .{ .tag = .untagged };
};

test "untagged and recursive union" {
    try expectJson(Any{ .list = &.{
        .nil,
        .{ .boolean = true },
        .{ .int = 3 },
        .{ .float = 2.5 },
        .{ .text = "s" },
        .{ .object = .{ .entries = &.{.{ .key = "k", .value = .{ .list = &.{} } }} } },
    } }, "[null,true,3,2.5,\"s\",{\"k\":[]}]");
}

const Node = struct { v: u8, next: ?*const Node = null };

test "recursive type through pointers" {
    const tail: Node = .{ .v = 2 };
    try expectJson(Node{ .v = 1, .next = &tail }, "{\"v\":1,\"next\":{\"v\":2,\"next\":null}}");
}

test "writing a pointer cycle fails" {
    var a: Node = .{ .v = 1 };
    a.next = &a;
    try testing.expectError(error.DepthExceeded, z.toOwnedSlice(z.json, gpa, a, .{}));
}

test "maps" {
    const M = std.array_hash_map.String(u8);
    const m = try z.fromSlice(z.json, M, gpa, "{\"a\":1,\"b\":2}", .{});
    defer m.deinit();
    try testing.expectEqual(2, m.value.get("b").?);
    try testing.expectError(error.DuplicateField, z.fromSlice(z.json, M, gpa, "{\"a\":1,\"a\":2}", .{}));

    const E = z.Map(u8);
    try testing.expectError(error.DuplicateField, z.fromSlice(z.json, E, gpa, "{\"a\":1,\"b\":3,\"a\":2}", .{}));
    const last = try z.fromSlice(z.json, E, gpa, "{\"a\":1,\"b\":3,\"a\":2,\"c\":4,\"b\":5}", .{ .duplicate_keys = .use_last });
    defer last.deinit();
    try testing.expectEqualDeep(E{ .entries = &.{
        .{ .key = "a", .value = 2 }, .{ .key = "c", .value = 4 }, .{ .key = "b", .value = 5 },
    } }, last.value);
}

const Seconds = struct {
    n: u32,

    pub const zerial_schema = .{ .with = struct {
        pub const Repr = z.Bounded(u8, 16);
        pub fn read(text: Repr) !Seconds {
            if (!std.mem.endsWith(u8, text.slice(), "s")) return error.MissingUnit;
            return .{ .n = try std.fmt.parseInt(u32, text.slice()[0 .. text.len - 1], 10) };
        }
        pub fn write(v: Seconds) Repr {
            var out: Repr = .{};
            out.len = (std.fmt.bufPrint(&out.buffer, "{d}s", .{v.n}) catch unreachable).len;
            return out;
        }
    } };
};

test "codec on a type and on a field" {
    try expectJson([_]Seconds{.{ .n = 30 }}, "[\"30s\"]");
    const Negated = struct {
        pub const Repr = i32;
        pub fn read(v: i32) i32 {
            return -v;
        }
        pub fn write(v: i32) i32 {
            return -v;
        }
    };
    const T = struct {
        v: ?i32,
        pub const zerial_schema = .{ .fields = .{ .v = .{ .with = Negated } } };
    };
    try expectJson([_]T{ .{ .v = 4 }, .{ .v = null } }, "[{\"v\":-4},{\"v\":null}]");

    var storage: [1]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&storage);
    try testing.expectError(error.ValidationFailed, z.fromSlice(z.json, Seconds, gpa, "\"30\"", .{ .diagnostics = &diags }));
    try testing.expectEqualStrings("MissingUnit", diags.issues()[0].message);
}

test "tuples, arrays, sentinels, bytes" {
    const T = struct {
        pair: struct { u8, []const u8 },
        grid: [2][2]i8,
        code: [3]u8,
        z: [:0]const u8,
        blob: []const u8,
        key: [4]u8,
        pub const zerial_schema = .{ .fields = .{ .blob = .{ .bytes = .base64 }, .key = .{ .bytes = .hex } } };
    };
    const v: T = .{
        .pair = .{ 1, "x" },
        .grid = .{ .{ 1, 2 }, .{ 3, 4 } },
        .code = "abc".*,
        .z = "end",
        .blob = "\x00\xffhello",
        .key = .{ 0xde, 0xad, 0xbe, 0xef },
    };
    const text =
        \\{"pair":[1,"x"],"grid":[[1,2],[3,4]],"code":"abc","z":"end","blob":"AP9oZWxsbw==","key":"deadbeef"}
    ;
    const out = try z.toOwnedSlice(z.json, gpa, v, .{});
    defer gpa.free(out);
    try testing.expectEqualStrings(text, out);
    const back = try z.fromSlice(z.json, T, gpa, text, .{});
    defer back.deinit();
    try testing.expectEqualStrings(v.blob, back.value.blob);
    try testing.expectEqual(v.key, back.value.key);
    try testing.expectEqual(v.grid, back.value.grid);
    try testing.expectEqualStrings("end", back.value.z);
    try testing.expectEqual(0, back.value.z[3]);
}

fn expectProblem(comptime F: type, comptime T: type, comptime use: z.schema.Use, comptime needle: []const u8) !void {
    const message = comptime z.schema.problem(F.caps, T, use) orelse return error.TestExpectedProblem;
    if (std.mem.indexOf(u8, message, needle) == null) {
        std.debug.print("expected '{s}' in '{s}'\n", .{ needle, message });
        return error.TestUnexpectedResult;
    }
}

test "unsuitable types are explained at compile time" {
    try expectProblem(z.json, struct { inner: struct { cb: *const fn () void } }, .write, ".inner.cb");
    try expectProblem(z.json, struct { p: [*]u8 }, .write, "many-item");
    try expectProblem(z.json, struct { m: std.array_hash_map.String(u8) }, .read_fixed, "need an allocator");
    try expectProblem(z.json, struct {
        a: u8,
        pub const zerial_schema = .{ .fields = .{ .a = .{ .mni = 1 } } };
    }, .write, "unknown option 'mni'");
    try expectProblem(z.json, struct {
        a: u8,
        pub const zerial_schema = .{ .fields = .{ .b = .{} } };
    }, .write, "unknown field 'b'");
    try expectProblem(z.json, struct {
        a: u8,
        pub const zerial_schema = .{ .renameall = .camel_case };
    }, .write, "'renameall'");
    try expectProblem(z.json, struct {
        a: []const u8,
        pub const zerial_schema = .{ .fields = .{ .a = .{ .bytes = .native } } };
    }, .write, "choose .base64 or .hex");
    try expectProblem(z.json, struct {
        a: []const u8,
        pub const zerial_schema = .{ .fields = .{ .a = .{ .min = 1 } } };
    }, .write, "apply to numbers");
    try expectProblem(z.json, struct {
        a: u8,
        b: u8,
        pub const zerial_schema = .{ .fields = .{ .a = .{ .rename = "b" } } };
    }, .write, "share the name 'b'");
    try expectProblem(z.csv, []const struct { a: struct { b: u8 } }, .write, "cannot hold nested values");
    try expectProblem(z.csv, struct { a: u8 }, .write, "list of records");
    try testing.expectEqual(null, comptime z.schema.problem(z.json.caps, Any, .read_fixed));
}
