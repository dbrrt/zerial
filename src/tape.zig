//! A recorded token sequence. YAML and Pkl fill one, and the reader core plays it back.

const std = @import("std");
const types = @import("types.zig");
const yaml = @import("formats/yaml.zig");
const Token = types.Token;
const Frame = types.Frame;
const Error = types.ReadError;

pub const Item = struct {
    tok: union(enum) {
        null,
        bool: bool,
        int: i64,
        float: f64,
        number: []const u8,
        string: types.Str,
        bytes: []const u8,
        other: []const u8,
        seq,
        map,
        end,
    },
    at: usize = 0,
};

pub const Decoder = struct {
    items: []const Item,
    pos: usize = 0,
    at: usize = 0,

    pub const untyped = false;
    pub const positional = false;

    pub fn cursor(self: *const Decoder) usize {
        return self.pos;
    }

    pub fn finish(_: *Decoder) Error!void {}

    /// Recorded sequences are always balanced, so indexing cannot run off the end.
    pub fn value(self: *Decoder) Error!Token {
        const item = self.items[self.pos];
        self.pos += 1;
        self.at = item.at;
        return switch (item.tok) {
            .null => .null,
            .bool => |v| .{ .bool = v },
            .int => |v| .{ .int = v },
            .float => |v| .{ .float = v },
            .number => |v| .{ .number = v },
            .string => |v| .{ .string = v },
            .bytes => |v| .{ .bytes = .{ .raw = v } },
            .other => |v| .{ .other = v },
            .seq => .{ .seq = .{} },
            .map => .{ .map = .{} },
            .end => unreachable,
        };
    }

    pub fn elem(self: *Decoder, _: *Frame) Error!?Token {
        if (self.items[self.pos].tok == .end) {
            self.pos += 1;
            return null;
        }
        return try self.value();
    }

    pub fn entry(self: *Decoder, frame: *Frame) Error!?Token {
        return self.elem(frame);
    }

    pub const unescape = yaml.unescape;
};
