//! MessagePack. Extension types, including timestamps, can only be skipped.

const std = @import("std");
const types = @import("../types.zig");
const Token = types.Token;
const Str = types.Str;
const Frame = types.Frame;
const Error = types.ReadError;
const WriteError = types.WriteError;
const Writer = std.Io.Writer;

pub const caps: types.Capabilities = .{ .name = "MessagePack", .native_bytes = true };

pub const Decoder = struct {
    input: []const u8,
    pos: usize = 0,
    at: usize = 0,

    pub const untyped = false;
    pub const positional = false;

    pub fn init(input: []const u8, _: types.DecoderContext) Error!Decoder {
        return .{ .input = input };
    }

    pub fn cursor(self: *const Decoder) usize {
        return self.pos;
    }

    pub fn finish(self: *Decoder) Error!void {
        self.at = self.pos;
        if (self.pos != self.input.len) return error.TrailingData;
    }

    fn take(self: *Decoder, n: u64) Error![]const u8 {
        if (n > self.input.len - self.pos) return error.UnexpectedEnd;
        const len: usize = @intCast(n);
        defer self.pos += len;
        return self.input[self.pos..][0..len];
    }

    fn read(self: *Decoder, comptime T: type) Error!T {
        const b = try self.take(@sizeOf(T));
        return std.mem.readInt(T, b[0..@sizeOf(T)], .big);
    }

    fn string(self: *Decoder, n: u64) Error!Token {
        const s = try self.take(n);
        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        return .{ .string = .{ .raw = s } };
    }

    /// Every element needs at least one byte, so impossible counts fail before any allocation.
    fn container(self: *Decoder, n: u64, comptime is_map: bool) Error!Token {
        const least = if (is_map) n * 2 else n;
        if (least > self.input.len - self.pos) return error.UnexpectedEnd;
        const frame: Frame = .{ .remaining = n };
        return if (is_map) .{ .map = frame } else .{ .seq = frame };
    }

    fn ext(self: *Decoder, n: u64) Error!Token {
        _ = try self.take(1);
        _ = try self.take(n);
        return .{ .other = "extension type" };
    }

    pub fn value(self: *Decoder) Error!Token {
        self.at = self.pos;
        const b = (try self.take(1))[0];
        return switch (b) {
            0x00...0x7f => .{ .int = b },
            0x80...0x8f => self.container(b & 0x0f, true),
            0x90...0x9f => self.container(b & 0x0f, false),
            0xa0...0xbf => self.string(b & 0x1f),
            0xc0 => .null,
            0xc1 => error.SyntaxError,
            0xc2 => .{ .bool = false },
            0xc3 => .{ .bool = true },
            0xc4 => .{ .bytes = .{ .raw = try self.take(try self.read(u8)) } },
            0xc5 => .{ .bytes = .{ .raw = try self.take(try self.read(u16)) } },
            0xc6 => .{ .bytes = .{ .raw = try self.take(try self.read(u32)) } },
            0xc7 => self.ext(try self.read(u8)),
            0xc8 => self.ext(try self.read(u16)),
            0xc9 => self.ext(try self.read(u32)),
            0xca => .{ .float = @as(f32, @bitCast(try self.read(u32))) },
            0xcb => .{ .float = @bitCast(try self.read(u64)) },
            0xcc => .{ .int = try self.read(u8) },
            0xcd => .{ .int = try self.read(u16) },
            0xce => .{ .int = try self.read(u32) },
            0xcf => .{ .int = try self.read(u64) },
            0xd0 => .{ .int = try self.read(i8) },
            0xd1 => .{ .int = try self.read(i16) },
            0xd2 => .{ .int = try self.read(i32) },
            0xd3 => .{ .int = try self.read(i64) },
            0xd4...0xd8 => self.ext(@as(u64, 1) << @intCast(b - 0xd4)),
            0xd9 => self.string(try self.read(u8)),
            0xda => self.string(try self.read(u16)),
            0xdb => self.string(try self.read(u32)),
            0xdc => self.container(try self.read(u16), false),
            0xdd => self.container(try self.read(u32), false),
            0xde => self.container(try self.read(u16), true),
            0xdf => self.container(try self.read(u32), true),
            0xe0...0xff => .{ .int = @as(i8, @bitCast(b)) },
        };
    }

    pub fn elem(self: *Decoder, frame: *Frame) Error!?Token {
        if (frame.remaining.? == 0) return null;
        frame.remaining.? -= 1;
        return try self.value();
    }

    pub fn entry(self: *Decoder, frame: *Frame) Error!?Token {
        return self.elem(frame);
    }

    pub fn unescape(s: Str, w: *Writer) Writer.Error!void {
        try w.writeAll(s.raw);
    }
};

pub const Encoder = struct {
    w: *Writer,

    pub const native_bytes = true;

    pub fn init(w: *Writer, _: *const types.WriteOptions) Encoder {
        return .{ .w = w };
    }

    pub fn finish(_: *Encoder) WriteError!void {}

    fn tagged(self: *Encoder, tag: u8, comptime T: type, v: T) WriteError!void {
        try self.w.writeByte(tag);
        try self.w.writeInt(T, v, .big);
    }

    pub fn nil(self: *Encoder) WriteError!void {
        try self.w.writeByte(0xc0);
    }

    pub fn boolean(self: *Encoder, v: bool) WriteError!void {
        try self.w.writeByte(if (v) 0xc3 else 0xc2);
    }

    pub fn int(self: *Encoder, v: anytype) WriteError!void {
        if (v >= 0) {
            const u = std.math.cast(u64, v) orelse return error.UnsupportedValue;
            if (u <= 0x7f) return self.w.writeByte(@intCast(u));
            if (u <= 0xff) return self.tagged(0xcc, u8, @intCast(u));
            if (u <= 0xffff) return self.tagged(0xcd, u16, @intCast(u));
            if (u <= 0xffffffff) return self.tagged(0xce, u32, @intCast(u));
            return self.tagged(0xcf, u64, u);
        }
        const i = std.math.cast(i64, v) orelse return error.UnsupportedValue;
        if (i >= -32) return self.w.writeByte(@bitCast(@as(i8, @intCast(i))));
        if (i >= std.math.minInt(i8)) return self.tagged(0xd0, u8, @bitCast(@as(i8, @intCast(i))));
        if (i >= std.math.minInt(i16)) return self.tagged(0xd1, i16, @intCast(i));
        if (i >= std.math.minInt(i32)) return self.tagged(0xd2, i32, @intCast(i));
        return self.tagged(0xd3, i64, i);
    }

    pub fn float(self: *Encoder, v: anytype) WriteError!void {
        if (@typeInfo(@TypeOf(v)).float.bits <= 32) return self.tagged(0xca, u32, @bitCast(@as(f32, v)));
        const wide: f64 = @floatCast(v);
        if (wide != v and !std.math.isNan(v)) return error.UnsupportedValue;
        return self.tagged(0xcb, u64, @bitCast(wide));
    }

    fn len32(n: usize) WriteError!u32 {
        return std.math.cast(u32, n) orelse error.UnsupportedValue;
    }

    pub fn string(self: *Encoder, s: []const u8) WriteError!void {
        const n = try len32(s.len);
        if (n < 32) {
            try self.w.writeByte(0xa0 | @as(u8, @intCast(n)));
        } else if (n <= 0xff) {
            try self.tagged(0xd9, u8, @intCast(n));
        } else if (n <= 0xffff) {
            try self.tagged(0xda, u16, @intCast(n));
        } else try self.tagged(0xdb, u32, n);
        try self.w.writeAll(s);
    }

    pub fn symbol(self: *Encoder, s: []const u8) WriteError!void {
        try self.string(s);
    }

    pub fn bytes(self: *Encoder, s: []const u8) WriteError!void {
        const n = try len32(s.len);
        if (n <= 0xff) {
            try self.tagged(0xc4, u8, @intCast(n));
        } else if (n <= 0xffff) {
            try self.tagged(0xc5, u16, @intCast(n));
        } else try self.tagged(0xc6, u32, n);
        try self.w.writeAll(s);
    }

    pub fn seq(self: *Encoder, len: usize) WriteError!Frame {
        const n = try len32(len);
        if (n < 16) {
            try self.w.writeByte(0x90 | @as(u8, @intCast(n)));
        } else if (n <= 0xffff) {
            try self.tagged(0xdc, u16, @intCast(n));
        } else try self.tagged(0xdd, u32, n);
        return .{};
    }

    pub fn elem(_: *Encoder, _: *Frame) WriteError!void {}
    pub fn endSeq(_: *Encoder, _: *Frame) WriteError!void {}

    pub fn map(self: *Encoder, len: usize) WriteError!Frame {
        const n = try len32(len);
        if (n < 16) {
            try self.w.writeByte(0x80 | @as(u8, @intCast(n)));
        } else if (n <= 0xffff) {
            try self.tagged(0xde, u16, @intCast(n));
        } else try self.tagged(0xdf, u32, n);
        return .{};
    }

    pub fn key(self: *Encoder, _: *Frame, name: []const u8) WriteError!void {
        try self.string(name);
    }

    pub fn endMap(_: *Encoder, _: *Frame) WriteError!void {}
};
