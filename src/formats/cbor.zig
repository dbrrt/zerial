//! CBOR, RFC 8949. Reads definite and indefinite lengths; writes shortest definite forms.
//! Tags are skipped and their content is read, except bignums, which become integers.

const std = @import("std");
const types = @import("../types.zig");
const Token = types.Token;
const Str = types.Str;
const Frame = types.Frame;
const Error = types.ReadError;
const WriteError = types.WriteError;
const Writer = std.Io.Writer;

pub const caps: types.Capabilities = .{ .name = "CBOR", .native_bytes = true };

const Head = struct { major: u3, info: u5, arg: u64 };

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

    fn head(self: *Decoder) Error!Head {
        const b = (try self.take(1))[0];
        const info: u5 = @truncate(b);
        return .{ .major = @intCast(b >> 5), .info = info, .arg = switch (info) {
            0...23 => info,
            24 => try self.read(u8),
            25 => try self.read(u16),
            26 => try self.read(u32),
            27 => try self.read(u64),
            28...30 => return error.SyntaxError,
            31 => 0,
        } };
    }

    fn string(self: *Decoder, h: Head) Error!Str {
        const is_text = h.major == 3;
        if (h.info != 31) {
            const s = try self.take(h.arg);
            if (is_text and !std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
            return .{ .raw = s };
        }
        const start = self.pos;
        while (true) {
            if (self.pos >= self.input.len) return error.UnexpectedEnd;
            if (self.input[self.pos] == 0xff) break;
            const chunk = try self.head();
            if (chunk.major != h.major or chunk.info == 31) return error.SyntaxError;
            const s = try self.take(chunk.arg);
            if (is_text and !std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
        }
        const raw = self.input[start..self.pos];
        self.pos += 1;
        return .{ .raw = raw, .esc = .cbor_chunks };
    }

    pub fn unescape(s: Str, w: *Writer) Writer.Error!void {
        // Only reached for chunked strings that `string` already validated.
        var d: Decoder = .{ .input = s.raw };
        while (d.pos < d.input.len) {
            const h = d.head() catch unreachable;
            try w.writeAll(d.take(h.arg) catch unreachable);
        }
    }

    fn container(self: *Decoder, h: Head, comptime is_map: bool) Error!Token {
        if (h.info == 31) return if (is_map) .{ .map = .{} } else .{ .seq = .{} };
        // Every element needs at least one byte, so impossible counts fail before any allocation.
        const left = self.input.len - self.pos;
        if (h.arg > (if (is_map) left / 2 else left)) return error.UnexpectedEnd;
        const frame: Frame = .{ .remaining = h.arg };
        return if (is_map) .{ .map = frame } else .{ .seq = frame };
    }

    pub fn value(self: *Decoder) Error!Token {
        self.at = self.pos;
        return self.finishValue(try self.head());
    }

    fn finishValue(self: *Decoder, first: Head) Error!Token {
        var h = first;
        var tag: ?u64 = null;
        while (h.major == 6) {
            if (h.info == 31) return error.SyntaxError;
            tag = h.arg;
            h = try self.head();
        }
        switch (h.major) {
            0, 1 => {
                if (h.info == 31) return error.SyntaxError;
                const n: i128 = h.arg;
                return .{ .int = if (h.major == 0) n else -1 - n };
            },
            2 => {
                const s = try self.string(h);
                if ((tag == 2 or tag == 3) and s.esc == .none) return bignum(s.raw, tag == 3);
                return .{ .bytes = s };
            },
            3 => return .{ .string = try self.string(h) },
            4 => return self.container(h, false),
            5 => return self.container(h, true),
            6 => unreachable,
            7 => return switch (h.info) {
                20 => .{ .bool = false },
                21 => .{ .bool = true },
                22, 23 => .null,
                24 => if (h.arg < 32) error.SyntaxError else .{ .other = "simple value" },
                25 => .{ .float = @as(f16, @bitCast(@as(u16, @intCast(h.arg)))) },
                26 => .{ .float = @as(f32, @bitCast(@as(u32, @intCast(h.arg)))) },
                27 => .{ .float = @bitCast(h.arg) },
                31 => error.SyntaxError,
                else => .{ .other = "simple value" },
            },
        }
    }

    fn bignum(raw: []const u8, negative: bool) Token {
        const digits = std.mem.trimStart(u8, raw, &.{0});
        if (digits.len > 16) return .{ .other = "integer wider than 128 bits" };
        var n: u128 = 0;
        for (digits) |b| n = (n << 8) | b;
        const v = std.math.cast(i128, n) orelse return .{ .other = "integer wider than 128 bits" };
        return .{ .int = if (negative) -1 - v else v };
    }

    /// Returns false at the end of the container.
    fn advance(self: *Decoder, frame: *Frame) Error!bool {
        if (frame.remaining) |*n| {
            if (n.* == 0) return false;
            n.* -= 1;
            return true;
        }
        if (self.pos >= self.input.len) return error.UnexpectedEnd;
        if (self.input[self.pos] != 0xff) return true;
        self.pos += 1;
        return false;
    }

    pub fn elem(self: *Decoder, frame: *Frame) Error!?Token {
        return if (try self.advance(frame)) try self.value() else null;
    }

    pub fn entry(self: *Decoder, frame: *Frame) Error!?Token {
        return self.elem(frame);
    }
};

pub const Encoder = struct {
    w: *Writer,

    pub const native_bytes = true;

    pub fn init(w: *Writer, _: *const types.WriteOptions) Encoder {
        return .{ .w = w };
    }

    pub fn finish(_: *Encoder) WriteError!void {}

    fn head(self: *Encoder, major: u8, n: u64) WriteError!void {
        const m = major << 5;
        if (n < 24) return self.w.writeByte(m | @as(u8, @intCast(n)));
        if (n <= 0xff) return self.w.writeAll(&.{ m | 24, @intCast(n) });
        if (n <= 0xffff) {
            try self.w.writeByte(m | 25);
            return self.w.writeInt(u16, @intCast(n), .big);
        }
        if (n <= 0xffffffff) {
            try self.w.writeByte(m | 26);
            return self.w.writeInt(u32, @intCast(n), .big);
        }
        try self.w.writeByte(m | 27);
        try self.w.writeInt(u64, n, .big);
    }

    pub fn nil(self: *Encoder) WriteError!void {
        try self.w.writeByte(0xf6);
    }

    pub fn boolean(self: *Encoder, v: bool) WriteError!void {
        try self.w.writeByte(if (v) 0xf5 else 0xf4);
    }

    pub fn int(self: *Encoder, v: anytype) WriteError!void {
        if (v >= 0) return self.head(0, std.math.cast(u64, v) orelse return error.UnsupportedValue);
        // CBOR stores -1 - n, which reaches down to -2^64.
        try self.head(1, std.math.cast(u64, -1 - @as(i129, v)) orelse return error.UnsupportedValue);
    }

    pub fn float(self: *Encoder, v: anytype) WriteError!void {
        if (std.math.isNan(v)) return self.w.writeAll(&.{ 0xf9, 0x7e, 0x00 });
        const wide: f64 = @floatCast(v);
        if (wide != v) return error.UnsupportedValue;
        const half: f16 = @floatCast(wide);
        if (half == wide) {
            try self.w.writeByte(0xf9);
            return self.w.writeInt(u16, @bitCast(half), .big);
        }
        const single: f32 = @floatCast(wide);
        if (single == wide) {
            try self.w.writeByte(0xfa);
            return self.w.writeInt(u32, @bitCast(single), .big);
        }
        try self.w.writeByte(0xfb);
        try self.w.writeInt(u64, @bitCast(wide), .big);
    }

    pub fn string(self: *Encoder, s: []const u8) WriteError!void {
        try self.head(3, s.len);
        try self.w.writeAll(s);
    }

    pub fn symbol(self: *Encoder, s: []const u8) WriteError!void {
        try self.string(s);
    }

    pub fn bytes(self: *Encoder, s: []const u8) WriteError!void {
        try self.head(2, s.len);
        try self.w.writeAll(s);
    }

    pub fn seq(self: *Encoder, len: usize) WriteError!Frame {
        try self.head(4, len);
        return .{};
    }

    pub fn elem(_: *Encoder, _: *Frame) WriteError!void {}
    pub fn endSeq(_: *Encoder, _: *Frame) WriteError!void {}

    pub fn map(self: *Encoder, len: usize) WriteError!Frame {
        try self.head(5, len);
        return .{};
    }

    pub fn key(self: *Encoder, _: *Frame, name: []const u8) WriteError!void {
        try self.string(name);
    }

    pub fn endMap(_: *Encoder, _: *Frame) WriteError!void {}
};
