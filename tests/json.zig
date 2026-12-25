const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;

const Role = enum { admin, team_member };
const User = struct {
    id: u64,
    name: []const u8,
    role: Role = .team_member,
    tags: []const []const u8 = &.{},
    score: ?f32 = null,
};

test "round trip" {
    const u: User = .{ .id = 7, .name = "Zoë \"x\"\n", .role = .admin, .tags = &.{ "a", "b" }, .score = 1.5 };
    const text = try z.toOwnedSlice(z.json, gpa, u, .{});
    defer gpa.free(text);
    try testing.expectEqualStrings(
        \\{"id":7,"name":"Zoë \"x\"\n","role":"admin","tags":["a","b"],"score":1.5}
    , text);
    const back = try z.fromSlice(z.json, User, gpa, text, .{});
    defer back.deinit();
    try testing.expectEqualDeep(u, back.value);
}

test "defaults and missing fields" {
    const ok = try z.fromSlice(z.json, User, gpa, "{\"name\":\"a\",\"id\":1}", .{});
    defer ok.deinit();
    try testing.expectEqualDeep(User{ .id = 1, .name = "a" }, ok.value);

    var storage: [2]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&storage);
    try testing.expectError(error.MissingField, z.fromSlice(z.json, User, gpa, "{\"id\":1}", .{ .diagnostics = &diags }));
    try testing.expectEqualStrings("name", diags.issues()[0].path());
}
