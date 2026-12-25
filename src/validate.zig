//! Constraint checks, usable while reading and on values built in code.

const std = @import("std");
const schema = @import("schema.zig");
const diagnostics = @import("diagnostics.zig");
const types = @import("types.zig");
const Path = diagnostics.Path;
const Diagnostics = diagnostics.Diagnostics;
const has = schema.has;
const print = std.fmt.comptimePrint;

/// The characters of a text-like value.
pub fn textOf(comptime T: type, v: *const T) []const u8 {
    if (comptime schema.isBounded(T)) return v.slice();
    return switch (@typeInfo(T)) {
        .array => v,
        else => v.*,
    };
}

fn lengthOf(comptime T: type, comptime o: anytype, v: *const T) usize {
    switch (comptime schema.kind(T)) {
        .text => {
            const s = textOf(T, v);
            if (comptime has(o, "bytes")) return s.len;
            // Text length counts characters, not bytes.
            return std.unicode.utf8CountCodepoints(s) catch s.len;
        },
        .map => return v.entries.len,
        .hash_map => return v.count(),
        .bounded => return v.len,
        else => return v.len,
    }
}

/// Checks the constraints in `o` against one non-optional value. Returns a static message.
pub fn check(comptime T: type, comptime o: anytype, v: *const T) ?[]const u8 {
    if (comptime has(o, "min")) {
        // Written so that NaN fails.
        if (!(v.* >= o.min)) return comptime print("must be at least {}", .{o.min});
    }
    if (comptime has(o, "max")) {
        if (!(v.* <= o.max)) return comptime print("must be at most {}", .{o.max});
    }
    if (comptime has(o, "min_len") or has(o, "max_len")) {
        const n = lengthOf(T, o, v);
        if (comptime has(o, "min_len")) {
            if (n < o.min_len) return comptime print("length must be at least {d}", .{o.min_len});
        }
        if (comptime has(o, "max_len")) {
            if (n > o.max_len) return comptime print("length must be at most {d}", .{o.max_len});
        }
    }
    if (comptime has(o, "one_of")) {
        const ok = inline for (o.one_of) |candidate| {
            if (comptime schema.kind(T) == .text) {
                if (std.mem.eql(u8, textOf(T, v), candidate)) break true;
            } else if (v.* == candidate) break true;
        } else false;
        if (!ok) return "must be one of the allowed values";
    }
    if (comptime has(o, "format")) {
        const f: schema.TextFormat = o.format;
        if (!matches(f, textOf(T, v))) return comptime "must be a valid " ++ @tagName(f);
    }
    if (comptime has(o, "check")) {
        if (o.check(v.*)) |message| return message;
    }
    return null;
}

/// Runs the `validate` rule of a record or union, if it has one.
pub fn checkRule(comptime T: type, v: *const T) ?[]const u8 {
    const s = comptime schema.of(T);
    if (comptime has(s, "validate")) return s.validate(v.*);
    return null;
}

pub fn hasRule(comptime T: type) bool {
    return has(schema.of(T), "validate");
}

pub const Error = error{ ValidationFailed, DepthExceeded };

/// Checks every constraint and rule reachable from `v`, reporting all failures.
pub fn validate(v: anytype, diags: ?*Diagnostics) Error!void {
    const T = @TypeOf(v);
    comptime schema.assertUsable(.{ .name = "validation", .native_bytes = true }, T, .write);
    var walker: Walker = .{ .diags = diags };
    const root: Path = .{};
    try walker.walk(T, .{}, &v, &root);
    if (walker.failed) return error.ValidationFailed;
}

const Walker = struct {
    diags: ?*Diagnostics,
    failed: bool = false,
    depth: usize = 0,

    fn report(self: *Walker, path: *const Path, message: []const u8) void {
        self.failed = true;
        if (self.diags) |d| d.add(path, error.ValidationFailed, message, null);
    }

    fn walk(self: *Walker, comptime T: type, comptime o: anytype, v: *const T, path: *const Path) error{DepthExceeded}!void {
        const k = comptime schema.kind(T);
        if (k == .optional) {
            if (v.*) |*payload| try self.walk(k.optional, o, payload, path);
            return;
        }
        if (check(T, o, v)) |message| self.report(path, message);
        // The inside of a codec-backed value belongs to the codec.
        if (comptime schema.codec(T, o) != null) return;
        if (self.depth == 256) return error.DepthExceeded;
        self.depth += 1;
        defer self.depth -= 1;
        const io = comptime schema.itemOptions(o);
        switch (k) {
            .bool, .int, .float, .@"enum", .text => {},
            .optional, .unsupported => comptime unreachable,
            .pointer => |C| try self.walk(C, .{}, v.*, path),
            .array => |C| for (v, 0..) |*item, i| try self.walk(C, io, item, &path.at(i)),
            .slice => |C| for (v.*, 0..) |*item, i| try self.walk(C, io, item, &path.at(i)),
            .bounded => |C| for (v.slice(), 0..) |*item, i| try self.walk(C, io, item, &path.at(i)),
            .map => |C| for (v.entries) |*e| try self.walk(C, io, &e.value, &path.field(e.key)),
            .hash_map => |C| {
                var it = v.iterator();
                while (it.next()) |e| try self.walk(C, io, e.value_ptr, &path.field(e.key_ptr.*));
            },
            .tuple => inline for (@typeInfo(T).@"struct".fields, 0..) |f, i| {
                try self.walk(f.type, .{}, &@field(v, f.name), &path.at(i));
            },
            .record => {
                inline for (@typeInfo(T).@"struct".fields) |f| {
                    const fo = comptime schema.fieldOptions(T, f.name);
                    if (comptime has(fo, "skip") and fo.skip) continue;
                    // Flattened structs share their parent's path, as in the document.
                    const child = if (comptime has(fo, "flatten") and fo.flatten)
                        path.*
                    else
                        path.field(comptime schema.keyOf(T, f.name));
                    try self.walk(f.type, fo, &@field(v, f.name), &child);
                }
                if (checkRule(T, v)) |message| self.report(path, message);
            },
            .@"union" => {
                switch (v.*) {
                    inline else => |*payload, tag| if (@TypeOf(payload.*) != void) {
                        const fo = comptime schema.fieldOptions(T, @tagName(tag));
                        const child = if (comptime schema.tagging(T) == .external)
                            path.field(comptime schema.keyOf(T, @tagName(tag)))
                        else
                            path.*;
                        try self.walk(@TypeOf(payload.*), fo, payload, &child);
                    },
                }
                if (checkRule(T, v)) |message| self.report(path, message);
            },
        }
    }
};

fn matches(f: schema.TextFormat, s: []const u8) bool {
    return switch (f) {
        .email => isEmail(s),
        .uuid => isUuid(s),
        .uri => isUri(s),
        .hostname => isHostname(s),
        .ipv4 => isIpv4(s),
        .date => s.len == 10 and isDate(s),
        .date_time => isDateTime(s),
    };
}

/// A pragmatic check: dot-separated local part and a hostname with at least one dot.
fn isEmail(s: []const u8) bool {
    const at = std.mem.lastIndexOfScalar(u8, s, '@') orelse return false;
    const local = s[0..at];
    const host = s[at + 1 ..];
    if (local.len == 0 or local.len > 64) return false;
    if (local[0] == '.' or local[local.len - 1] == '.') return false;
    if (std.mem.indexOf(u8, local, "..") != null) return false;
    for (local) |c| {
        if (c >= 0x80 or std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) == null) return false;
    }
    return std.mem.indexOfScalar(u8, host, '.') != null and isHostname(host);
}

fn isUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

fn isUri(s: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon == 0 or colon + 1 == s.len or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[0..colon]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    for (s[colon + 1 ..]) |c| {
        if (c <= ' ' or c == 0x7f or std.mem.indexOfScalar(u8, "<>\"{}|\\^`", c) != null) return false;
    }
    return true;
}

fn isHostname(s: []const u8) bool {
    if (s.len == 0 or s.len > 253) return false;
    var labels = std.mem.splitScalar(u8, s, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

fn isIpv4(s: []const u8) bool {
    var parts = std.mem.splitScalar(u8, s, '.');
    var n: usize = 0;
    while (parts.next()) |p| : (n += 1) {
        if (p.len == 0 or p.len > 3 or (p.len > 1 and p[0] == '0')) return false;
        const v = digits(p) orelse return false;
        if (v > 255) return false;
    }
    return n == 4;
}

fn digits(s: []const u8) ?u32 {
    var v: u32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

/// `s` must hold at least 10 bytes.
fn isDate(s: []const u8) bool {
    if (s[4] != '-' or s[7] != '-') return false;
    const y = digits(s[0..4]) orelse return false;
    const m = digits(s[5..7]) orelse return false;
    const d = digits(s[8..10]) orelse return false;
    if (m < 1 or m > 12 or d < 1) return false;
    const leap = (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
    const days: u32 = switch (m) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
    return d <= days;
}

/// RFC 3339 date-time.
fn isDateTime(s: []const u8) bool {
    if (s.len < 20 or !isDate(s) or (s[10] != 'T' and s[10] != 't')) return false;
    if (s[13] != ':' or s[16] != ':') return false;
    const h = digits(s[11..13]) orelse return false;
    const m = digits(s[14..16]) orelse return false;
    const sec = digits(s[17..19]) orelse return false;
    if (h > 23 or m > 59 or sec > 60) return false;
    var i: usize = 19;
    if (s[i] == '.') {
        i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == start) return false;
    }
    const zone = s[i..];
    if (zone.len == 1) return zone[0] == 'Z' or zone[0] == 'z';
    if (zone.len != 6 or (zone[0] != '+' and zone[0] != '-') or zone[3] != ':') return false;
    const zh = digits(zone[1..3]) orelse return false;
    const zm = digits(zone[4..6]) orelse return false;
    return zh <= 23 and zm <= 59;
}

test "text formats" {
    const Case = struct { schema.TextFormat, []const u8, bool };
    for ([_]Case{
        .{ .email, "a.b+c@example.com", true },
        .{ .email, "a@b", false },
        .{ .email, "@example.com", false },
        .{ .email, "a..b@example.com", false },
        .{ .uuid, "123e4567-e89b-12d3-a456-426614174000", true },
        .{ .uuid, "123e4567-e89b-12d3-a456-42661417400g", false },
        .{ .uri, "https://example.com/a?b=c", true },
        .{ .uri, "no scheme", false },
        .{ .hostname, "a-b.example", true },
        .{ .hostname, "-a.example", false },
        .{ .ipv4, "192.168.0.1", true },
        .{ .ipv4, "256.0.0.1", false },
        .{ .ipv4, "1.2.3", false },
        .{ .date, "2024-02-29", true },
        .{ .date, "2023-02-29", false },
        .{ .date_time, "2024-01-01T00:00:00Z", true },
        .{ .date_time, "2024-01-01T00:00:00.123+02:00", true },
        .{ .date_time, "2024-01-01 00:00:00", false },
    }) |c| try std.testing.expectEqual(c[2], matches(c[0], c[1]));
}
