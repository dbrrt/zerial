const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;

const Account = struct {
    age: u8,
    email: []const u8,
    names: []const []const u8 = &.{},
    plan: []const u8 = "free",
    ratio: ?f64 = null,

    pub const zerial_schema = .{ .fields = .{
        .age = .{ .min = 18, .max = 120 },
        .email = .{ .format = .email },
        .names = .{ .max_len = 2, .items = .{ .min_len = 2 } },
        .plan = .{ .one_of = .{ "free", "pro" } },
        .ratio = .{ .max = 1.0, .check = notHalf },
    } };

    fn notHalf(v: f64) ?[]const u8 {
        return if (v == 0.5) "must not be one half" else null;
    }
};

const Range = struct {
    lo: i32,
    hi: i32,
    pub const zerial_schema = .{ .validate = ordered };
    fn ordered(r: Range) ?[]const u8 {
        return if (r.lo > r.hi) "lo must not exceed hi" else null;
    }
};

fn expectIssue(comptime T: type, input: []const u8, err: anyerror, path: []const u8, message: []const u8) !void {
    var storage: [4]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&storage);
    try testing.expectError(err, z.fromSlice(z.json, T, gpa, input, .{ .diagnostics = &diags }));
    try testing.expectEqual(1, diags.total);
    try testing.expectEqualStrings(path, diags.issues()[0].path());
    try testing.expectEqualStrings(message, diags.issues()[0].message);
}

test "each constraint reports path and rule" {
    const V = error.ValidationFailed;
    try expectIssue(Account, "{\"age\":17,\"email\":\"a@b.co\"}", V, "age", "must be at least 18");
    try expectIssue(Account, "{\"age\":121,\"email\":\"a@b.co\"}", V, "age", "must be at most 120");
    try expectIssue(Account, "{\"age\":20,\"email\":\"nope\"}", V, "email", "must be a valid email");
    try expectIssue(Account, "{\"age\":20,\"email\":\"a@b.co\",\"names\":[\"ab\",\"ü\"]}", V, "names[1]", "length must be at least 2");
    try expectIssue(Account, "{\"age\":20,\"email\":\"a@b.co\",\"names\":[\"ab\",\"ab\",\"ab\"]}", V, "names", "length must be at most 2");
    try expectIssue(Account, "{\"age\":20,\"email\":\"a@b.co\",\"plan\":\"gold\"}", V, "plan", "must be one of the allowed values");
    try expectIssue(Account, "{\"age\":20,\"email\":\"a@b.co\",\"ratio\":0.5}", V, "ratio", "must not be one half");
    try expectIssue([]const Range, "[{\"lo\":1,\"hi\":2},{\"lo\":3,\"hi\":2}]", V, "[1]", "lo must not exceed hi");
    try expectIssue(Account, "{\"age\":300,\"email\":\"a@b.co\"}", error.OutOfRange, "age", "number does not fit u8");
    try expectIssue(Account, "{\"age\":\"x\"}", error.TypeMismatch, "age", "expected an integer");
}

test "offset points at the value" {
    var storage: [1]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&storage);
    const input = "{ \"age\": 7 }";
    try testing.expectError(error.ValidationFailed, z.fromSlice(z.json, Account, gpa, input, .{ .diagnostics = &diags }));
    try testing.expectEqual(std.mem.indexOfScalar(u8, input, '7'), diags.issues()[0].offset);
    try testing.expectFmt("age: must be at least 18 (offset 9)", "{f}", .{diags.issues()[0]});
}

test "collect all" {
    var storage: [8]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&storage);
    const input =
        \\{"age":3,"names":["a",{"x":[1,2]},"cd"],"plan":[[]],"ratio":2}
    ;
    try testing.expectError(error.ValidationFailed, z.fromSlice(z.json, Account, gpa, input, .{ .diagnostics = &diags, .collect_all = true }));
    const expected = [_][]const u8{ "age", "names[0]", "names[1]", "plan", "ratio", "email" };
    try testing.expectEqual(expected.len, diags.total);
    for (expected, diags.issues()) |path, issue| try testing.expectEqualStrings(path, issue.path());

    // Issues beyond the caller's capacity are still counted.
    var one: [1]z.Issue = undefined;
    var small: z.Diagnostics = .init(&one);
    try testing.expectError(error.ValidationFailed, z.fromSlice(z.json, Account, gpa, input, .{ .diagnostics = &small, .collect_all = true }));
    try testing.expectEqual(expected.len, small.total);
    try testing.expectEqual(1, small.issues().len);
}

test "standalone validation applies the same rules" {
    var storage: [8]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&storage);
    const bad: Account = .{ .age = 1, .email = "x", .names = &.{"a"} };
    try testing.expectError(error.ValidationFailed, z.validate(bad, &diags));
    try testing.expectEqual(3, diags.total);
    try testing.expectEqualStrings("names[0]", diags.issues()[2].path());
    try z.validate(Account{ .age = 20, .email = "a@b.co" }, null);
    try testing.expectError(error.ValidationFailed, z.validate(Range{ .lo = 2, .hi = 1 }, null));
}

test "validation can be turned off" {
    const r = try z.fromSlice(z.json, Range, gpa, "{\"lo\":2,\"hi\":1}", .{ .validate = false });
    r.deinit();
}

test "unknown and duplicate fields" {
    try testing.expectError(error.DuplicateField, z.fromSlice(z.json, Range, gpa, "{\"lo\":2,\"lo\":1,\"hi\":3}", .{}));
    const last = try z.fromSlice(z.json, Range, gpa, "{\"lo\":2,\"lo\":1,\"hi\":3}", .{ .duplicate_keys = .use_last });
    defer last.deinit();
    try testing.expectEqual(1, last.value.lo);
    try testing.expectError(error.UnknownField, z.fromSlice(z.json, Range, gpa, "{\"lo\":1,\"hi\":3,\"x\":0}", .{ .unknown_fields = .reject }));
}
