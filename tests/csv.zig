const std = @import("std");
const z = @import("zerial");
const testing = std.testing;
const gpa = testing.allocator;

const Row = struct {
    id: u32,
    name: []const u8,
    note: ?[]const u8 = null,
    price: f64 = 0,
    ok: bool = false,
    pub const zerial_schema = .{ .fields = .{ .id = .{ .min = 1 } } };
};

const rows = [_]Row{
    .{ .id = 1, .name = "a,b", .note = "", .price = 1.5, .ok = true },
    .{ .id = 2, .name = "say \"hi\"\nthere" },
};
const text = "id,name,note,price,ok\n1,\"a,b\",\"\",1.5,true\n2,\"say \"\"hi\"\"\nthere\",,0.0,false\n";

test "document round trip keeps empty text and null apart" {
    const out = try z.toOwnedSlice(z.csv, gpa, @as([]const Row, &rows), .{});
    defer gpa.free(out);
    try testing.expectEqualStrings(text, out);
    const back = try z.fromSlice(z.csv, []const Row, gpa, out, .{});
    defer back.deinit();
    try testing.expectEqualDeep(@as([]const Row, &rows), back.value);
}

test "columns in any order, unknown columns, CRLF, BOM, no final break" {
    const v = try z.fromSlice(z.csv, []const Row, gpa, "\xef\xbb\xbfname,x,id\r\nn,1,\"5\"\r\n\r\nm,2,6", .{});
    defer v.deinit();
    try testing.expectEqualDeep(@as([]const Row, &.{ .{ .id = 5, .name = "n" }, .{ .id = 6, .name = "m" } }), v.value);
}

test "no header and another separator" {
    const P = struct { a: u8, b: ?u8 };
    const opts: z.CsvOptions = .{ .header = false, .separator = ';' };
    const v = try z.fromSlice(z.csv, []const P, gpa, "1;2\n3;\n", .{ .csv = opts });
    defer v.deinit();
    try testing.expectEqualDeep(@as([]const P, &.{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = null } }), v.value);
    const out = try z.toOwnedSlice(z.csv, gpa, v.value, .{ .csv = opts });
    defer gpa.free(out);
    try testing.expectEqualStrings("1;2\n3;\n", out);
}

test "single nullable column" {
    const P = struct { a: ?u8 };
    const v: []const P = &.{ .{ .a = 1 }, .{ .a = null }, .{ .a = 3 } };
    inline for (.{ true, false }) |header| {
        const out = try z.toOwnedSlice(z.csv, gpa, v, .{ .csv = .{ .header = header } });
        defer gpa.free(out);
        const back = try z.fromSlice(z.csv, []const P, gpa, out, .{ .csv = .{ .header = header } });
        defer back.deinit();
        try testing.expectEqualDeep(v, back.value);
    }
}

test "malformed" {
    const P = struct { a: u8, b: u8 };
    for ([_][]const u8{ "a,b\n1\n", "a,b\n1,2,3\n", "a,b\n1,\"2", "a,b\n1,\"2\"x\n", "a,b\n1,x\"2\n", "a,b\n1,1_0\n", "a\n1\n" }) |bad| {
        if (z.fromSlice(z.csv, []const P, gpa, bad, .{})) |v| {
            v.deinit();
            std.debug.print("accepted: {s}\n", .{bad});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    const empty = try z.fromSlice(z.csv, []const P, gpa, "", .{});
    defer empty.deinit();
    try testing.expectEqual(0, empty.value.len);
}

test "streaming records in constant memory" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var writer: z.csv.RecordWriter(Row) = .init(&out.writer, .{});
    for (rows) |row| try writer.write(row);
    try testing.expectEqualStrings(text, out.written());

    var source: std.Io.Reader = .fixed(text);
    var storage: [128]u8 = undefined;
    var records: z.csv.RecordReader(Row) = .init(&source, &storage, .{});
    for (rows) |row| try testing.expectEqualDeep(row, (try records.next()).?);
    try testing.expectEqual(null, try records.next());
}

test "streaming continues after a bad record" {
    var source: std.Io.Reader = .fixed("id,name\n0,a\nx,b\n3,c\n");
    var storage: [64]u8 = undefined;
    var issues: [4]z.Issue = undefined;
    var diags: z.Diagnostics = .init(&issues);
    var records: z.csv.RecordReader(Row) = .init(&source, &storage, .{ .diagnostics = &diags });
    try testing.expectError(error.ValidationFailed, records.next());
    try testing.expectError(error.TypeMismatch, records.next());
    try testing.expectEqual(3, (try records.next()).?.id);
    try testing.expectEqualStrings("[1].id", diags.issues()[1].path());

    var long: std.Io.Reader = .fixed("id,name\n1," ++ "x" ** 100);
    var tight: z.csv.RecordReader(Row) = .init(&long, &storage, .{});
    try testing.expectError(error.StorageTooSmall, tight.next());
}
