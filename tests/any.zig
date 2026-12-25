const std = @import("std");
const z = @import("zerial");

/// Any value of the common data model.
pub const Any = union(enum) {
    nil,
    boolean: bool,
    int: i64,
    float: f64,
    text: []const u8,
    list: []const Any,
    object: z.Map(Any),
    pub const zerial_schema = .{ .tag = .untagged };

    fn number(v: Any) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => null,
        };
    }

    /// Numbers compare by value, and maps ignore order.
    pub fn eql(a: Any, b: Any) bool {
        if (a.number()) |x| {
            const y = b.number() orelse return false;
            return x == y or (std.math.isNan(x) and std.math.isNan(y));
        }
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        switch (a) {
            .nil => return true,
            .boolean => |x| return x == b.boolean,
            .int, .float => unreachable,
            .text => |x| return std.mem.eql(u8, x, b.text),
            .list => |x| {
                if (x.len != b.list.len) return false;
                for (x, b.list) |i, j| if (!i.eql(j)) return false;
                return true;
            },
            .object => |x| {
                if (x.entries.len != b.object.entries.len) return false;
                for (x.entries) |e| if (!e.value.eql(b.object.get(e.key) orelse return false)) return false;
                return true;
            },
        }
    }
};
