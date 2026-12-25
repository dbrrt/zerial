//! `compare generate <file>` writes the shared input; `compare read <file>` measures zerial.

const std = @import("std");
const z = @import("zerial");

const Record = struct {
    id: u64,
    name: []const u8,
    email: []const u8,
    active: bool,
    score: f64,
    tags: []const []const u8,
    address: Address,
    bio: []const u8,

    pub const zerial_schema = .{ .fields = .{
        .id = .{ .min = 1 },
        .name = .{ .min_len = 1, .max_len = 64 },
        .email = .{ .min_len = 3, .max_len = 64 },
        .score = .{ .min = 0 },
        .tags = .{ .max_len = 8 },
    } };
};

const Address = struct {
    street: []const u8,
    city: []const u8,
    zip: u32,
    pub const zerial_schema = .{ .fields = .{ .zip = .{ .min = 1000, .max = 9999 } } };
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    if (std.mem.eql(u8, args[1], "generate")) {
        const records = try arena.alloc(Record, 5000);
        for (records, 0..) |*r, i| r.* = .{
            .id = i * 7919 + 1,
            .name = "Ada Lovelace",
            .email = "ada@example.com",
            .active = i % 2 == 0,
            .score = @as(f64, @floatFromInt(i)) * 1.37,
            .tags = &.{ "alpha", "beta", "gamma" },
            .address = .{ .street = "12 St James's Square", .city = "Zürich", .zip = 8001 },
            .bio = if (i % 4 == 0) "Line one\nLine \"two\"" else "A plain sentence of ordinary length, without any escapes in it.",
        };
        const text = try z.toOwnedSlice(z.json, arena, @as([]const Record, records), .{});
        return cwd.writeFile(init.io, .{ .sub_path = args[2], .data = text });
    }
    const text = try cwd.readFileAlloc(init.io, args[2], arena, .unlimited);
    var samples: std.ArrayList(u64) = .empty;
    const start = std.Io.Clock.awake.now(init.io);
    while (start.durationTo(std.Io.Clock.awake.now(init.io)).nanoseconds < 3 * std.time.ns_per_s) {
        const t = std.Io.Clock.awake.now(init.io);
        const v = try z.fromSlice(z.json, []const Record, std.heap.smp_allocator, text, .{});
        if (v.value.len != 5000) return error.WrongCount;
        v.deinit();
        try samples.append(arena, @intCast(t.durationTo(std.Io.Clock.awake.now(init.io)).nanoseconds));
    }
    std.mem.sortUnstable(u64, samples.items, {}, std.sort.asc(u64));
    std.debug.print("{d}\n", .{samples.items[samples.items.len / 2]});
}
