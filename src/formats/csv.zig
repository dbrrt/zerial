//! CSV, RFC 4180, for lists of flat records.
//!
//! An unquoted empty cell is null for optional fields; a quoted empty cell is empty text.
//! `RecordReader` and `RecordWriter` stream one record at a time in constant memory.

const std = @import("std");
const types = @import("../types.zig");
const schema = @import("../schema.zig");
const read = @import("../read.zig");
const write = @import("../write.zig");
const diagnostics = @import("../diagnostics.zig");
const Token = types.Token;
const Str = types.Str;
const Frame = types.Frame;
const Error = types.ReadError;
const WriteError = types.WriteError;
const Writer = std.Io.Writer;

pub const caps: types.Capabilities = .{ .name = "CSV", .tabular = true };

pub const Decoder = struct {
    input: []const u8,
    pos: usize = 0,
    at: usize = 0,
    separator: u8,
    /// The header line, empty when columns are positional.
    header: []const u8 = "",
    named: bool,
    columns: usize,
    /// Progress of the current record.
    header_pos: usize = 0,
    header_done: bool = false,
    row_done: bool = false,
    opened: bool = false,

    pub const untyped = true;
    pub const positional = true;

    pub fn init(input: []const u8, ctx: types.DecoderContext) Error!Decoder {
        const csv = ctx.opts.csv;
        if (csv.separator == '"' or csv.separator == '\n' or csv.separator == '\r') return error.UnsupportedFeature;
        var self: Decoder = .{
            .input = input,
            .separator = csv.separator,
            .named = csv.header,
            .columns = ctx.columns,
        };
        if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) self.pos = 3;
        if (csv.header and self.pos < input.len) {
            const start = self.pos;
            errdefer ctx.error_offset.* = self.at;
            try self.setHeader(input, start);
        }
        return self;
    }

    /// Reads the header line at `start` of `text`, leaving `pos` after it.
    fn setHeader(self: *Decoder, text: []const u8, start: usize) Error!void {
        self.columns = 0;
        var pos = start;
        var done = false;
        while (!done) : (self.columns += 1) _ = try self.cell(text, &pos, &done);
        self.header = text[start..pos];
        self.pos = pos;
    }

    pub fn cursor(self: *const Decoder) usize {
        return self.pos;
    }

    pub fn finish(_: *Decoder) Error!void {}

    /// Parses one cell, consuming the separator or line break after it.
    fn cell(self: *Decoder, text: []const u8, pos: *usize, done: *bool) Error!Token {
        self.at = pos.*;
        var i = pos.*;
        var tok: Token = undefined;
        if (i < text.len and text[i] == '"') {
            const start = i + 1;
            i = start;
            var doubled = false;
            while (true) {
                i = std.mem.indexOfScalarPos(u8, text, i, '"') orelse return error.UnexpectedEnd;
                if (i + 1 < text.len and text[i + 1] == '"') {
                    doubled = true;
                    i += 2;
                } else break;
            }
            tok = .{ .string = .{ .raw = text[start..i], .esc = if (doubled) .csv else .none } };
            i += 1;
        } else {
            const start = i;
            while (i < text.len) : (i += 1) {
                const c = text[i];
                if (c == self.separator or c == '\n' or c == '\r') break;
                if (c == '"') return error.SyntaxError;
            }
            tok = .{ .scalar = .{ .raw = text[start..i] } };
        }
        const raw = if (tok == .string) tok.string.raw else tok.scalar.raw;
        if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;

        done.* = true;
        if (i < text.len) {
            if (text[i] == self.separator) {
                done.* = false;
                i += 1;
            } else if (text[i] == '\n') {
                i += 1;
            } else if (text[i] == '\r') {
                i += if (i + 1 < text.len and text[i + 1] == '\n') 2 else 1;
            } else {
                self.at = i;
                return error.SyntaxError;
            }
        }
        pos.* = i;
        return tok;
    }

    fn startRow(self: *Decoder) Token {
        self.opened = true;
        self.header_pos = 0;
        self.header_done = false;
        self.row_done = false;
        const frame: Frame = .{ .kind = .row };
        return if (self.named) .{ .map = frame } else .{ .seq = frame };
    }

    /// The first call opens the document. Later calls read the cell for the last header name.
    pub fn value(self: *Decoder) Error!Token {
        if (!self.opened) {
            self.opened = true;
            return .{ .seq = .{ .kind = .document } };
        }
        return self.cell(self.input, &self.pos, &self.row_done);
    }

    pub fn elem(self: *Decoder, frame: *Frame) Error!?Token {
        if (frame.kind == .row) {
            if (self.row_done) return null;
            return try self.cell(self.input, &self.pos, &self.row_done);
        }
        // A blank line is only meaningful when a record has a single column.
        if (self.columns != 1) {
            while (self.pos < self.input.len and (self.input[self.pos] == '\n' or self.input[self.pos] == '\r')) self.pos += 1;
        }
        self.at = self.pos;
        if (self.pos >= self.input.len) return null;
        return self.startRow();
    }

    /// Pairs each cell with its header name.
    pub fn entry(self: *Decoder, _: *Frame) Error!?Token {
        if (self.row_done != self.header_done) return error.SyntaxError; // ragged record
        if (self.header_done) return null;
        const at = self.pos;
        const name = try self.cell(self.header, &self.header_pos, &self.header_done);
        self.at = at;
        return .{ .string = if (name == .string) name.string else name.scalar };
    }

    pub fn unescape(s: Str, w: *Writer) Writer.Error!void {
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, s.raw, i, '"')) |q| {
            try w.writeAll(s.raw[i .. q + 1]);
            i = q + 2;
        }
        try w.writeAll(s.raw[i..]);
    }
};

const CellEncoder = struct {
    w: *Writer,
    separator: u8,

    pub const native_bytes = false;

    pub fn nil(_: *CellEncoder) WriteError!void {}

    pub fn boolean(self: *CellEncoder, v: bool) WriteError!void {
        try self.w.writeAll(if (v) "true" else "false");
    }

    pub fn int(self: *CellEncoder, v: anytype) WriteError!void {
        try self.w.print("{d}", .{v});
    }

    pub fn float(self: *CellEncoder, v: anytype) WriteError!void {
        if (!std.math.isFinite(v)) return error.UnsupportedValue;
        try types.writeFloatText(self.w, v);
    }

    pub fn string(self: *CellEncoder, s: []const u8) WriteError!void {
        const plain = s.len > 0 and std.mem.indexOfAny(u8, s, &.{ self.separator, '"', '\n', '\r' }) == null;
        if (plain) return self.w.writeAll(s);
        try self.w.writeByte('"');
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, s, i, '"')) |q| {
            try self.w.writeAll(s[i .. q + 1]);
            try self.w.writeByte('"');
            i = q + 1;
        }
        try self.w.writeAll(s[i..]);
        try self.w.writeByte('"');
    }

    pub fn symbol(self: *CellEncoder, s: []const u8) WriteError!void {
        try self.string(s);
    }

    pub fn encodedText(self: *CellEncoder, comptime enc: schema.BytesEncoding, s: []const u8) WriteError!void {
        if (s.len == 0) return self.string(s);
        try write.writeEncoded(self.w, enc, s);
    }
};

/// Writes records one at a time. The header goes out before the first record.
pub fn RecordWriter(comptime Record: type) type {
    comptime if (schema.rowProblem(caps, Record, .write)) |message| @compileError("zerial: " ++ message);
    const leaves = schema.leaves(Record);
    return struct {
        w: *Writer,
        opts: types.CsvOptions,
        started: bool = false,

        const Self = @This();

        pub fn init(w: *Writer, opts: types.CsvOptions) Self {
            return .{ .w = w, .opts = opts };
        }

        /// Writes the header if it is still missing. Needed only for files without records.
        pub fn writeHeader(self: *Self) WriteError!void {
            if (self.started) return;
            const sep = self.opts.separator;
            if (sep == '"' or sep == '\n' or sep == '\r') return error.UnsupportedValue;
            self.started = true;
            if (!self.opts.header) return;
            var e: CellEncoder = .{ .w = self.w, .separator = sep };
            inline for (leaves, 0..) |leaf, i| {
                if (i > 0) try self.w.writeByte(sep);
                try e.string(leaf.key);
            }
            try self.w.writeByte('\n');
        }

        pub fn write(self: *Self, record: Record) WriteError!void {
            try self.writeHeader();
            var core: Cells = .{
                .e = .{ .w = self.w, .separator = self.opts.separator },
                .max_depth = 1,
            };
            inline for (leaves, 0..) |leaf, i| {
                if (i > 0) try self.w.writeByte(self.opts.separator);
                const v = leaf.get(&record);
                try core.value(leaf.T, comptime leaf.options(), &v);
            }
            try self.w.writeByte('\n');
        }
    };
}

const Cells = write.Core(CellEncoder);

/// Used by `zerial.write` for a complete document.
pub fn writeDocument(comptime T: type, v: *const T, w: *Writer, opts: *const types.WriteOptions) WriteError!void {
    const k = comptime schema.kind(T);
    const items = switch (k) {
        .slice => v.*,
        .array => v,
        .bounded => v.slice(),
        else => comptime unreachable,
    };
    const Record = switch (k) {
        .slice, .array, .bounded => |C| C,
        else => comptime unreachable,
    };
    var out: RecordWriter(Record) = .init(w, opts.csv);
    try out.writeHeader();
    for (items) |record| try out.write(record);
}

/// Reads records from a stream without allocating.
///
/// `storage` holds the header, the current record and its unescaped text. Each record is valid
/// until the next call. After a semantic error, such as a failed constraint, the next call moves on
/// to the following record.
pub fn RecordReader(comptime Record: type) type {
    comptime if (schema.rowProblem(caps, Record, .read_fixed)) |message| @compileError("zerial: " ++ message);
    return struct {
        r: *std.Io.Reader,
        storage: []u8,
        opts: types.ReadOptions,
        header: ?usize = null,
        /// Records returned or rejected so far, not counting the header.
        count: usize = 0,

        const Self = @This();
        pub const Error = types.FixedReadError || error{ReadFailed};

        pub fn init(r: *std.Io.Reader, storage: []u8, opts: types.ReadOptions) Self {
            return .{ .r = r, .storage = storage, .opts = opts };
        }

        pub fn next(self: *Self) Self.Error!?Record {
            if (self.header == null) {
                self.header = if (self.opts.csv.header)
                    (try self.line(0) orelse return null).len
                else
                    0;
            }
            const header_len = self.header.?;
            var probe: usize = 0;
            var decoder = Decoder.init(self.storage[0..header_len], .{
                .alloc = undefined,
                .opts = &self.opts,
                .expand_aliases = false,
                .columns = comptime schema.leaves(Record).len,
                .error_offset = &probe,
            }) catch |err| return fixedError(err);

            const text = while (true) {
                const text = try self.line(header_len) orelse return null;
                const blank = std.mem.trim(u8, text, "\r\n").len == 0;
                if (!blank or decoder.columns == 1) break text;
            };
            defer self.count += 1;
            decoder.input = text;
            decoder.pos = 0;

            var fba: std.heap.FixedBufferAllocator = .init(self.storage[header_len + text.len ..]);
            var core: read.Core(Decoder) = .{
                .d = decoder,
                .alloc = fba.allocator(),
                .fba = &fba,
                .opts = &self.opts,
                .borrow = true,
            };
            const root: diagnostics.Path = .{};
            const path = root.at(self.count);
            const tok = core.d.startRow();
            return core.record(Record, tok, &path, null) catch |err| {
                if (!core.reported) {
                    if (self.opts.diagnostics) |d| d.add(&path, err, diagnostics.describe(err), core.d.at);
                }
                return fixedError(err);
            };
        }

        /// Reads one line, including its break, keeping quoted line breaks together.
        fn line(self: *Self, start: usize) Self.Error!?[]u8 {
            var n = start;
            var quoted = false;
            while (true) {
                const c = self.r.takeByte() catch |err| switch (err) {
                    error.EndOfStream => return if (n == start) null else self.storage[start..n],
                    error.ReadFailed => return error.ReadFailed,
                };
                if (n == self.storage.len) return error.StorageTooSmall;
                self.storage[n] = c;
                n += 1;
                if (c == '"') quoted = !quoted;
                if (c == '\n' and !quoted) return self.storage[start..n];
            }
        }
    };
}

pub fn fixedError(err: Error) types.FixedReadError {
    return switch (err) {
        error.OutOfMemory => error.StorageTooSmall,
        else => |e| e,
    };
}
