//! JSON, RFC 8259. Strict: no comments, trailing commas, or lone surrogate escapes.

const std = @import("std");
const types = @import("../types.zig");
const schema = @import("../schema.zig");
const write = @import("../write.zig");
const Token = types.Token;
const Str = types.Str;
const Frame = types.Frame;
const Error = types.ReadError;
const WriteError = types.WriteError;
const Writer = std.Io.Writer;

pub const caps: types.Capabilities = .{ .name = "JSON" };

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

    fn peek(self: *Decoder) Error!u8 {
        while (self.pos < self.input.len) : (self.pos += 1) {
            switch (self.input[self.pos]) {
                ' ', '\t', '\n', '\r' => {},
                else => |c| return c,
            }
        }
        self.at = self.pos;
        return error.UnexpectedEnd;
    }

    pub fn finish(self: *Decoder) Error!void {
        _ = self.peek() catch return;
        self.at = self.pos;
        return error.TrailingData;
    }

    pub fn value(self: *Decoder) Error!Token {
        const c = try self.peek();
        self.at = self.pos;
        switch (c) {
            '"' => return .{ .string = try self.string() },
            '{' => {
                self.pos += 1;
                return .{ .map = .{} };
            },
            '[' => {
                self.pos += 1;
                return .{ .seq = .{} };
            },
            '-', '0'...'9' => return .{ .number = try self.number() },
            't' => return self.word("true", .{ .bool = true }),
            'f' => return self.word("false", .{ .bool = false }),
            'n' => return self.word("null", .null),
            else => return error.SyntaxError,
        }
    }

    fn word(self: *Decoder, comptime text: []const u8, tok: Token) Error!Token {
        const rest = self.input[self.pos..];
        if (!std.mem.startsWith(u8, rest, text))
            return if (std.mem.startsWith(u8, text, rest)) error.UnexpectedEnd else error.SyntaxError;
        self.pos += text.len;
        return tok;
    }

    fn digits(self: *Decoder) Error!void {
        const start = self.pos;
        while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) self.pos += 1;
        if (self.pos == start) return if (start == self.input.len) error.UnexpectedEnd else error.SyntaxError;
    }

    fn number(self: *Decoder) Error![]const u8 {
        const start = self.pos;
        if (self.input[self.pos] == '-') self.pos += 1;
        if (self.pos < self.input.len and self.input[self.pos] == '0') self.pos += 1 else try self.digits();
        if (self.pos < self.input.len and self.input[self.pos] == '.') {
            self.pos += 1;
            try self.digits();
        }
        if (self.pos < self.input.len and (self.input[self.pos] | 0x20) == 'e') {
            self.pos += 1;
            if (self.pos < self.input.len and (self.input[self.pos] == '+' or self.input[self.pos] == '-')) self.pos += 1;
            try self.digits();
        }
        return self.input[start..self.pos];
    }

    /// Scans and fully validates a string, so `unescape` cannot fail later.
    fn string(self: *Decoder) Error!Str {
        const start = self.pos + 1;
        const input = self.input;
        var i = start;
        var escaped = false;
        var ascii = true;
        const Block = @Vector(16, u8);
        while (true) {
            while (i + 16 <= input.len) {
                const block: Block = input[i..][0..16].*;
                const stop = (block == @as(Block, @splat('"'))) | (block == @as(Block, @splat('\\'))) |
                    (block < @as(Block, @splat(0x20)));
                if (@reduce(.Or, block >= @as(Block, @splat(0x80)))) ascii = false;
                if (@reduce(.Or, stop)) {
                    i += @ctz(@as(u16, @bitCast(stop)));
                    break;
                }
                i += 16;
            }
            if (i >= input.len) return error.UnexpectedEnd;
            switch (input[i]) {
                '"' => break,
                '\\' => {
                    escaped = true;
                    i = try checkEscape(input, i);
                },
                0...0x1f => {
                    self.at = i;
                    return error.SyntaxError;
                },
                0x80...0xff => {
                    ascii = false;
                    i += 1;
                },
                else => i += 1,
            }
        }
        const raw = input[start..i];
        self.pos = i + 1;
        if (!ascii and !std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
        return .{ .raw = raw, .esc = if (escaped) .json else .none };
    }

    pub fn elem(self: *Decoder, frame: *Frame) Error!?Token {
        if (!try self.advance(frame, ']')) return null;
        return try self.value();
    }

    pub fn entry(self: *Decoder, frame: *Frame) Error!?Token {
        if (!try self.advance(frame, '}')) return null;
        if (try self.peek() != '"') {
            self.at = self.pos;
            return error.SyntaxError;
        }
        self.at = self.pos;
        const key = try self.string();
        if (try self.peek() != ':') {
            self.at = self.pos;
            return error.SyntaxError;
        }
        self.pos += 1;
        return .{ .string = key };
    }

    /// Moves past the separator. Returns false after consuming `close`.
    fn advance(self: *Decoder, frame: *Frame, close: u8) Error!bool {
        const c = try self.peek();
        if (c == close) {
            self.pos += 1;
            return false;
        }
        if (frame.first) {
            frame.first = false;
            return true;
        }
        if (c != ',') {
            self.at = self.pos;
            return error.SyntaxError;
        }
        self.pos += 1;
        return true;
    }

    pub fn unescape(s: Str, w: *Writer) Writer.Error!void {
        const raw = s.raw;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, raw, i, '\\')) |slash| {
            try w.writeAll(raw[i..slash]);
            i = slash + 2;
            switch (raw[slash + 1]) {
                'n' => try w.writeByte('\n'),
                't' => try w.writeByte('\t'),
                'r' => try w.writeByte('\r'),
                'b' => try w.writeByte(0x08),
                'f' => try w.writeByte(0x0c),
                'u' => {
                    var cp: u21 = hex4(raw[i..]).?;
                    i += 4;
                    if (cp >= 0xd800 and cp < 0xdc00) {
                        const low: u21 = hex4(raw[i + 2 ..]).?;
                        cp = 0x10000 + ((cp - 0xd800) << 10) + (low - 0xdc00);
                        i += 6;
                    }
                    try types.writeCodepoint(w, cp);
                },
                else => |c| try w.writeByte(c),
            }
        }
        try w.writeAll(raw[i..]);
    }
};

/// Validates the escape at `i` and returns the position after it.
pub fn checkEscape(input: []const u8, i: usize) Error!usize {
    if (i + 1 >= input.len) return error.UnexpectedEnd;
    switch (input[i + 1]) {
        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => return i + 2,
        'u' => {
            if (i + 6 > input.len) return error.UnexpectedEnd;
            const cp = hex4(input[i + 2 ..]) orelse return error.SyntaxError;
            if (cp >= 0xdc00 and cp < 0xe000) return error.SyntaxError;
            if (cp < 0xd800 or cp >= 0xe000) return i + 6;
            if (i + 12 > input.len) return error.UnexpectedEnd;
            if (input[i + 6] != '\\' or input[i + 7] != 'u') return error.SyntaxError;
            const low = hex4(input[i + 8 ..]) orelse return error.SyntaxError;
            if (low < 0xdc00 or low >= 0xe000) return error.SyntaxError;
            return i + 12;
        },
        else => return error.SyntaxError,
    }
}

fn hex4(s: []const u8) ?u16 {
    if (s.len < 4) return null;
    var v: u16 = 0;
    for (s[0..4]) |c| v = (v << 4) | (std.fmt.charToDigit(c, 16) catch return null);
    return v;
}

pub const Encoder = struct {
    w: *Writer,
    pretty: bool,
    depth: usize = 0,

    pub const native_bytes = false;

    pub fn init(w: *Writer, opts: *const types.WriteOptions) Encoder {
        return .{ .w = w, .pretty = opts.pretty };
    }

    pub fn finish(_: *Encoder) WriteError!void {}

    pub fn nil(self: *Encoder) WriteError!void {
        try self.w.writeAll("null");
    }

    pub fn boolean(self: *Encoder, v: bool) WriteError!void {
        try self.w.writeAll(if (v) "true" else "false");
    }

    pub fn int(self: *Encoder, v: anytype) WriteError!void {
        try self.w.print("{d}", .{v});
    }

    pub fn float(self: *Encoder, v: anytype) WriteError!void {
        if (!std.math.isFinite(v)) return error.UnsupportedValue;
        try types.writeFloatText(self.w, v);
    }

    pub fn string(self: *Encoder, s: []const u8) WriteError!void {
        try writeQuoted(self.w, s);
    }

    pub fn symbol(self: *Encoder, s: []const u8) WriteError!void {
        try writeQuoted(self.w, s);
    }

    pub fn encodedText(self: *Encoder, comptime enc: schema.BytesEncoding, s: []const u8) WriteError!void {
        try self.w.writeByte('"');
        try write.writeEncoded(self.w, enc, s);
        try self.w.writeByte('"');
    }

    fn open(self: *Encoder, c: u8) WriteError!Frame {
        try self.w.writeByte(c);
        self.depth += 1;
        return .{};
    }

    fn close(self: *Encoder, frame: *Frame, c: u8) WriteError!void {
        self.depth -= 1;
        if (!frame.first) try self.newline();
        try self.w.writeByte(c);
    }

    fn newline(self: *Encoder) WriteError!void {
        if (!self.pretty) return;
        try self.w.writeByte('\n');
        try self.w.splatByteAll(' ', self.depth * 2);
    }

    pub fn seq(self: *Encoder, _: usize) WriteError!Frame {
        return self.open('[');
    }

    pub fn elem(self: *Encoder, frame: *Frame) WriteError!void {
        if (!frame.first) try self.w.writeByte(',');
        frame.first = false;
        try self.newline();
    }

    pub fn endSeq(self: *Encoder, frame: *Frame) WriteError!void {
        try self.close(frame, ']');
    }

    pub fn map(self: *Encoder, _: usize) WriteError!Frame {
        return self.open('{');
    }

    pub fn key(self: *Encoder, frame: *Frame, name: []const u8) WriteError!void {
        try self.elem(frame);
        try writeQuoted(self.w, name);
        try self.w.writeAll(if (self.pretty) ": " else ":");
    }

    pub fn endMap(self: *Encoder, frame: *Frame) WriteError!void {
        try self.close(frame, '}');
    }
};

fn writeQuoted(w: *Writer, s: []const u8) WriteError!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        try w.writeAll(s[start..i]);
        start = i + 1;
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => try w.print("\\u{x:0>4}", .{c}),
        }
    }
    try w.writeAll(s[start..]);
    try w.writeByte('"');
}
