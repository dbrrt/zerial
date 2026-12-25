//! Needs `pkl` on PATH.

const std = @import("std");
const z = @import("zerial");
const pkl = @import("zerial-pkl");
const testing = std.testing;
const gpa = testing.allocator;

const Config = struct {
    name: []const u8,
    port: u16,
    ratio: f64,
    nickname: ?[]const u8,
    tags: []const []const u8,
    none: []const u32,
    labels: z.Map([]const u8),
    ports: []const u16,
    endpoints: []const struct { path: []const u8, method: enum { GET, POST } = .GET },

    pub const zerial_schema = .{ .fields = .{ .port = .{ .min = 1024 } } };
};

const source =
    \\name = "svc"
    \\port = 8080
    \\ratio = 0.5
    \\nickname = null
    \\tags: Listing<String> = new { "a"; "b" }
    \\none: Listing<Int> = new {}
    \\labels: Mapping<String, String> = new { ["env"] = "prod" }
    \\ports = Set(80, 443)
    \\endpoints = new Listing { new { path = "/health" }; new { path = "/x"; method = "POST" } }
;

const json =
    \\{"name":"svc","port":8080,"ratio":0.5,"nickname":null,"tags":["a","b"],"none":[],"labels":{"env":"prod"},
    \\ "ports":[80,443],"endpoints":[{"path":"/health"},{"path":"/x","method":"POST"}]}
;

fn load(comptime T: type, text: []const u8, options: pkl.Options) pkl.Error!z.Owned(T) {
    return pkl.load(T, gpa, testing.io, testing.environ, .{ .text = text }, options);
}

test "a module equals the same data in JSON" {
    const a = try load(Config, source, .{});
    defer a.deinit();
    const b = try z.fromSlice(z.json, Config, gpa, json, .{});
    defer b.deinit();
    try testing.expectEqualDeep(b.value, a.value);
}

test "durations, sizes and expressions" {
    const d = try load(pkl.Duration, "x = 30.s", .{ .expression = "x" });
    defer d.deinit();
    try testing.expectEqualDeep(pkl.Duration{ .value = 30, .unit = .s }, d.value);
    const s = try load(struct { size: pkl.DataSize }, "size = 10.mib", .{});
    defer s.deinit();
    try testing.expectEqual(.mib, s.value.size.unit);
    // A duration never turns into a bare number.
    try testing.expectError(error.TypeMismatch, load(f64, "x = 30.s", .{ .expression = "x" }));
}

test "validation applies" {
    var storage: [1]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&storage);
    const T = struct {
        port: u16,
        pub const zerial_schema = .{ .fields = .{ .port = .{ .min = 1024 } } };
    };
    try testing.expectError(error.ValidationFailed, load(T, "port = 80", .{ .read = .{ .diagnostics = &diags } }));
    try testing.expectEqualStrings("port", diags.issues()[0].path());
}

test "Pkl's own message is available" {
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    try testing.expectError(error.EvaluationFailed, load(Config, "port: String = 1", .{ .evaluation_log = &log.writer }));
    try testing.expect(std.mem.indexOf(u8, log.written(), "String") != null);
}

test "missing evaluator" {
    try testing.expectError(error.EvaluatorUnavailable, load(Config, source, .{ .evaluator = .{ .command = "/nonexistent/pkl" } }));
}

test "modules from files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.pkl", .data = "port = 9000" });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/a.pkl", .{tmp.sub_path});
    const v = try pkl.load(struct { port: u16 }, gpa, testing.io, testing.environ, .{ .path = path }, .{});
    defer v.deinit();
    try testing.expectEqual(9000, v.value.port);
}
