//! ZON (Zig Object Notation), as accepted by Zig 0.16.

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

pub const caps: types.Capabilities = .{ .name = "ZON" };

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

    /// Skips whitespace and comments. Returns null at the end of input.
    fn peek(self: *Decoder) ?u8 {
        while (self.pos < self.input.len) {
            switch (self.input[self.pos]) {
                ' ', '\t', '\n', '\r' => self.pos += 1,
                '/' => {
                    if (!std.mem.startsWith(u8, self.input[self.pos..], "//")) return '/';
                    self.pos = std.mem.indexOfScalarPos(u8, self.input, self.pos, '\n') orelse self.input.len;
                },
                else => |c| return c,
            }
        }
        return null;
    }

    fn need(self: *Decoder) Error!u8 {
        const c = self.peek() orelse {
            self.at = self.pos;
            return error.UnexpectedEnd;
        };
        self.at = self.pos;
        return c;
    }

    fn byteAt(self: *const Decoder, i: usize) u8 {
        return if (i < self.input.len) self.input[i] else 0;
    }

    pub fn finish(self: *Decoder) Error!void {
        if (self.peek() == null) return;
        self.at = self.pos;
        return error.TrailingData;
    }

    pub fn value(self: *Decoder) Error!Token {
        const c = try self.need();
        switch (c) {
            '.' => {
                if (self.byteAt(self.pos + 1) == '{') {
                    self.pos += 2;
                    return self.container();
                }
                self.pos += 1;
                return .{ .symbol = try self.identifier() };
            },
            '"' => return .{ .string = try self.string() },
            '\\' => return .{ .string = try self.multiline() },
            '\'' => return self.char(),
            '-', '0'...'9' => return self.number(),
            'a'...'z' => {
                const s = try self.identifier();
                const words = .{
                    .{ "true", Token{ .bool = true } },
                    .{ "false", Token{ .bool = false } },
                    .{ "null", Token.null },
                    .{ "nan", Token{ .float = std.math.nan(f64) } },
                    .{ "inf", Token{ .float = std.math.inf(f64) } },
                };
                inline for (words) |w| if (std.mem.eql(u8, s.raw, w[0])) return w[1];
                return error.SyntaxError;
            },
            else => return error.SyntaxError,
        }
    }

    fn container(self: *Decoder) Error!Token {
        const at = self.at;
        if (try self.need() == '}') {
            self.pos += 1;
            self.at = at;
            return .empty;
        }
        // `.name =` starts a record; anything else is a list element.
        var ahead = self.*;
        const is_map = ahead.input[ahead.pos] == '.' and ahead.byteAt(ahead.pos + 1) != '{' and is: {
            ahead.pos += 1;
            _ = ahead.identifier() catch break :is false;
            break :is ahead.peek() == '=';
        };
        self.at = at;
        return if (is_map) .{ .map = .{} } else .{ .seq = .{} };
    }

    fn identifier(self: *Decoder) Error!Str {
        if (self.byteAt(self.pos) == '@') {
            self.pos += 1;
            if (self.byteAt(self.pos) != '"') return error.SyntaxError;
            return self.string();
        }
        const start = self.pos;
        while (self.pos < self.input.len) : (self.pos += 1) {
            const c = self.input[self.pos];
            if (!std.ascii.isAlphanumeric(c) and c != '_') break;
        }
        if (self.pos == start or std.ascii.isDigit(self.input[start])) {
            self.at = start;
            return if (start >= self.input.len) error.UnexpectedEnd else error.SyntaxError;
        }
        return .{ .raw = self.input[start..self.pos] };
    }

    fn string(self: *Decoder) Error!Str {
        const start = self.pos + 1;
        var i = start;
        var escaped = false;
        while (true) {
            if (i >= self.input.len) return error.UnexpectedEnd;
            switch (self.input[i]) {
                '"' => break,
                '\\' => {
                    escaped = true;
                    if (i + 1 >= self.input.len) return error.UnexpectedEnd;
                    switch (std.zig.string_literal.parseEscapeSequence(self.input, &i)) {
                        .success => |cp| if (cp >= 0xd800 and cp < 0xe000) return error.SyntaxError,
                        .failure => return error.SyntaxError,
                    }
                },
                0...0x1f, 0x7f => {
                    self.at = i;
                    return error.SyntaxError;
                },
                else => i += 1,
            }
        }
        const raw = self.input[start..i];
        self.pos = i + 1;
        if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
        return .{ .raw = raw, .esc = if (escaped) .zon else .none };
    }

    fn multiline(self: *Decoder) Error!Str {
        const start = self.pos;
        var end = start;
        while (true) {
            // Only indentation may separate consecutive `\\` lines.
            var i = self.pos;
            while (i < self.input.len and (self.input[i] == ' ' or self.input[i] == '\t')) i += 1;
            if (!std.mem.startsWith(u8, self.input[i..], "\\\\")) break;
            end = std.mem.indexOfScalarPos(u8, self.input, i, '\n') orelse self.input.len;
            self.pos = @min(end + 1, self.input.len);
            if (end == self.input.len) break;
        }
        if (end == start) return error.SyntaxError;
        self.pos = end;
        const raw = self.input[start..end];
        for (raw) |c| if ((c < 0x20 and c != '\n' and c != '\t' and c != '\r') or c == 0x7f) return error.SyntaxError;
        if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
        return .{ .raw = raw, .esc = .zon_multiline };
    }

    fn char(self: *Decoder) Error!Token {
        var end = self.pos + 1;
        while (end < self.input.len and self.input[end] != '\'') : (end += 1) {
            if (self.input[end] == '\\') end += 1;
            if (end < self.input.len and self.input[end] == '\n') return error.SyntaxError;
        }
        if (end >= self.input.len) return error.UnexpectedEnd;
        const literal = self.input[self.pos .. end + 1];
        if (literal.len < 3) return error.SyntaxError;
        if (literal[1] != '\\') {
            const body = literal[1 .. literal.len - 1];
            // utf8Decode asserts that the slice is exactly one sequence long.
            const len = std.unicode.utf8ByteSequenceLength(body[0]) catch return error.SyntaxError;
            if (len != body.len) return error.SyntaxError;
            const cp = std.unicode.utf8Decode(body) catch return error.SyntaxError;
            if (cp < 0x20 or cp == 0x7f) return error.SyntaxError;
            self.pos = end + 1;
            return .{ .int = cp };
        }
        var i: usize = 1;
        const cp = switch (std.zig.string_literal.parseEscapeSequence(literal, &i)) {
            .success => |cp| cp,
            .failure => return error.SyntaxError,
        };
        if (i != literal.len - 1) return error.SyntaxError;
        self.pos = end + 1;
        return .{ .int = cp };
    }

    fn number(self: *Decoder) Error!Token {
        const start = self.pos;
        const negative = self.input[start] == '-';
        if (negative) self.pos += 1;
        const body = self.pos;
        if (negative and std.mem.startsWith(u8, self.input[body..], "inf")) {
            self.pos += 3;
            if (std.ascii.isAlphanumeric(self.byteAt(self.pos))) return error.SyntaxError;
            return .{ .float = -std.math.inf(f64) };
        }
        // parseNumberLiteral underflows on input such as `e.`, so check the first digit here.
        if (!std.ascii.isDigit(self.byteAt(body))) return error.SyntaxError;
        while (self.pos < self.input.len) : (self.pos += 1) {
            const c = self.input[self.pos];
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.') continue;
            if ((c == '+' or c == '-') and self.pos > body) {
                const prev = self.input[self.pos - 1] | 0x20;
                const hex = std.mem.startsWith(u8, self.input[body..], "0x");
                if (prev == 'p' or (prev == 'e' and !hex)) continue;
            }
            break;
        }
        switch (std.zig.parseNumberLiteral(self.input[body..self.pos])) {
            .failure => return error.SyntaxError,
            else => return .{ .number = self.input[start..self.pos] },
        }
    }

    /// Moves to the next element. Returns false after consuming the closing brace.
    fn advance(self: *Decoder, frame: *Frame) Error!bool {
        var c = try self.need();
        if (!frame.first) {
            if (c == '}') {
                self.pos += 1;
                return false;
            }
            if (c != ',') return error.SyntaxError;
            self.pos += 1;
            c = try self.need();
            if (c == '}') {
                self.pos += 1;
                return false;
            }
        }
        frame.first = false;
        return true;
    }

    pub fn elem(self: *Decoder, frame: *Frame) Error!?Token {
        return if (try self.advance(frame)) try self.value() else null;
    }

    pub fn entry(self: *Decoder, frame: *Frame) Error!?Token {
        if (!try self.advance(frame)) return null;
        const at = self.pos;
        if (self.input[self.pos] != '.') return error.SyntaxError;
        self.pos += 1;
        const name = try self.identifier();
        if (try self.need() != '=') return error.SyntaxError;
        self.pos += 1;
        self.at = at;
        return .{ .string = name };
    }

    pub fn unescape(s: Str, w: *Writer) Writer.Error!void {
        const raw = s.raw;
        if (s.esc == .zon_multiline) {
            var lines = std.mem.splitScalar(u8, raw, '\n');
            var first = true;
            while (lines.next()) |line| {
                if (!first) try w.writeByte('\n');
                first = false;
                const start = std.mem.indexOf(u8, line, "\\\\").? + 2;
                try w.writeAll(std.mem.trimEnd(u8, line[start..], "\r"));
            }
            return;
        }
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, raw, i, '\\')) |slash| {
            try w.writeAll(raw[i..slash]);
            i = slash;
            const cp = std.zig.string_literal.parseEscapeSequence(raw, &i).success;
            // `\xNN` is a byte; `\u{...}` is a code point.
            if (raw[slash + 1] == 'x') try w.writeByte(@intCast(cp)) else try types.writeCodepoint(w, cp);
        }
        try w.writeAll(raw[i..]);
    }
};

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
        if (std.math.isNan(v)) return self.w.writeAll("nan");
        if (std.math.isInf(v)) return self.w.writeAll(if (v < 0) "-inf" else "inf");
        try types.writeFloatText(self.w, v);
    }

    pub fn string(self: *Encoder, s: []const u8) WriteError!void {
        try self.w.writeByte('"');
        var start: usize = 0;
        for (s, 0..) |c, i| {
            if (c >= 0x20 and c != 0x7f and c != '"' and c != '\\') continue;
            try self.w.writeAll(s[start..i]);
            start = i + 1;
            switch (c) {
                '"' => try self.w.writeAll("\\\""),
                '\\' => try self.w.writeAll("\\\\"),
                '\n' => try self.w.writeAll("\\n"),
                '\r' => try self.w.writeAll("\\r"),
                '\t' => try self.w.writeAll("\\t"),
                else => try self.w.print("\\x{x:0>2}", .{c}),
            }
        }
        try self.w.writeAll(s[start..]);
        try self.w.writeByte('"');
    }

    pub fn symbol(self: *Encoder, s: []const u8) WriteError!void {
        try self.w.writeByte('.');
        if (std.zig.isValidId(s) and !std.mem.eql(u8, s, "_")) return self.w.writeAll(s);
        try self.w.writeByte('@');
        try self.string(s);
    }

    pub fn encodedText(self: *Encoder, comptime enc: schema.BytesEncoding, s: []const u8) WriteError!void {
        try self.w.writeByte('"');
        try write.writeEncoded(self.w, enc, s);
        try self.w.writeByte('"');
    }

    pub fn seq(self: *Encoder, _: usize) WriteError!Frame {
        try self.w.writeAll(".{");
        self.depth += 1;
        return .{};
    }

    pub fn elem(self: *Encoder, frame: *Frame) WriteError!void {
        if (!frame.first) try self.w.writeByte(',');
        frame.first = false;
        try self.newline();
    }

    fn newline(self: *Encoder) WriteError!void {
        if (!self.pretty) return;
        try self.w.writeByte('\n');
        try self.w.splatByteAll(' ', self.depth * 4);
    }

    pub fn endSeq(self: *Encoder, frame: *Frame) WriteError!void {
        self.depth -= 1;
        if (!frame.first and self.pretty) {
            try self.w.writeByte(',');
            try self.newline();
        }
        try self.w.writeByte('}');
    }

    pub fn map(self: *Encoder, n: usize) WriteError!Frame {
        return self.seq(n);
    }

    pub fn key(self: *Encoder, frame: *Frame, name: []const u8) WriteError!void {
        try self.elem(frame);
        try self.symbol(name);
        try self.w.writeAll(if (self.pretty) " = " else "=");
    }

    pub fn endMap(self: *Encoder, frame: *Frame) WriteError!void {
        try self.endSeq(frame);
    }
};
