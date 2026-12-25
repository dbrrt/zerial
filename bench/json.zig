//! JSON into structs, compared with std.json on the same input and allocator.
//! Reports the median of many runs, interleaved so both see the same machine conditions.

const std = @import("std");
const z = @import("zerial");

const Record = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    active: bool,
    score: f64,
    tags: []const []const u8,
    address: struct { street: []const u8, city: []const u8, zip: u32 },
    bio: []const u8,
};

const rounds = 60;

fn zerialRead(gpa: std.mem.Allocator, text: []const u8) !usize {
    const v = try z.fromSlice(z.json, []const Record, gpa, text, .{});
    defer v.deinit();
    return v.value.len;
}

fn stdRead(gpa: std.mem.Allocator, text: []const u8) !usize {
    // alloc_always matches zerial's default of copying text out of the input.
    const v = try std.json.parseFromSlice([]const Record, gpa, text, .{ .allocate = .alloc_always });
    defer v.deinit();
    return v.value.len;
}

fn zerialWrite(gpa: std.mem.Allocator, records: []const Record) !usize {
    const out = try z.toOwnedSlice(z.json, gpa, records, .{});
    defer gpa.free(out);
    return out.len;
}

fn stdWrite(gpa: std.mem.Allocator, records: []const Record) !usize {
    const out = try std.json.Stringify.valueAlloc(gpa, records, .{});
    defer gpa.free(out);
    return out.len;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const records = try arena.alloc(Record, 5000);
    for (records, 0..) |*r, i| r.* = .{
        .id = i * 7919,
        .name = "Ada Lovelace",
        .email = "ada@example.com",
        .active = i % 2 == 0,
        .score = @as(f64, @floatFromInt(i)) * 1.37,
        .tags = &.{ "alpha", "beta", "gamma" },
        .address = .{ .street = "12 St James's Square", .city = "Zürich", .zip = 8001 },
        .bio = if (i % 4 == 0) "Line one\nLine \"two\"" else "A plain sentence of ordinary length, without any escapes in it.",
    };
    const text = try z.toOwnedSlice(z.json, arena, @as([]const Record, records), .{});

    try compare(init.io, gpa, "read", text.len, zerialRead, stdRead, text);
    try compare(init.io, gpa, "write", text.len, zerialWrite, stdWrite, @as([]const Record, records));
}

fn compare(io: std.Io, gpa: std.mem.Allocator, label: []const u8, size: usize, ours: anytype, theirs: anytype, input: anytype) !void {
    var samples: [2][rounds]u64 = undefined;
    for (0..rounds) |i| {
        inline for (.{ ours, theirs }, 0..) |f, which| {
            const start = std.Io.Clock.awake.now(io);
            std.mem.doNotOptimizeAway(try f(gpa, input));
            samples[which][i] = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
        }
    }
    var speed: [2]f64 = undefined;
    for (&samples, &speed) |*s, *out| {
        std.mem.sortUnstable(u64, s, {}, std.sort.asc(u64));
        out.* = @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(s[rounds / 2])) * 1000;
    }
    std.debug.print("{s:<6} zerial {d:>6.0} MB/s   std.json {d:>6.0} MB/s   ratio {d:.2}\n", .{ label, speed[0], speed[1], speed[0] / speed[1] });
}
