//! YAML 1.2, core schema, one document per input.
//!
//! The text is parsed to a token tape, since a mapping can only be recognised by looking past its
//! first key. Not supported: custom tags, `%TAG`, containers as keys, multiple documents, and, on
//! the zero-allocation path, aliases.

const std = @import("std");
const types = @import("../types.zig");
const schema = @import("../schema.zig");
const write = @import("../write.zig");
const tape = @import("../tape.zig");
const Str = types.Str;
const Frame = types.Frame;
const Error = types.ReadError;
const WriteError = types.WriteError;
const Writer = std.Io.Writer;
const Item = tape.Item;

pub const caps: types.Capabilities = .{ .name = "YAML" };

pub const Decoder = struct {
    tape: tape.Decoder,
    at: usize = 0,

    pub const untyped = false;
    pub const positional = false;
    const Token = types.Token;

    pub fn init(input: []const u8, ctx: types.DecoderContext) Error!Decoder {
        var p: Parser = .{
            .in = input,
            .alloc = ctx.alloc,
            .expand = ctx.expand_aliases,
            .max_depth = ctx.opts.limits.max_depth +| 1,
            .alias_budget = ctx.opts.limits.max_replay_bytes / @sizeOf(Item),
        };
        errdefer ctx.error_offset.* = @min(p.pos, input.len);
        try p.document();
        // Return unused capacity, which matters when `alloc` is a fixed buffer.
        p.out.shrinkAndFree(p.alloc, p.out.items.len);
        return .{ .tape = .{ .items = p.out.items } };
    }

    pub fn cursor(self: *const Decoder) usize {
        return self.tape.pos;
    }

    pub fn finish(_: *Decoder) Error!void {}

    pub fn value(self: *Decoder) Error!Token {
        defer self.at = self.tape.at;
        return self.tape.value();
    }

    pub fn elem(self: *Decoder, frame: *Frame) Error!?Token {
        defer self.at = self.tape.at;
        return self.tape.elem(frame);
    }

    pub fn entry(self: *Decoder, frame: *Frame) Error!?Token {
        return self.elem(frame);
    }

    pub const unescape = @import("yaml.zig").unescape;
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isBreak(c: u8) bool {
    return c == '\n' or c == '\r';
}

fn isFlow(c: u8) bool {
    return switch (c) {
        ',', '[', ']', '{', '}' => true,
        else => false,
    };
}

/// Position after the line break at `i`.
fn afterBreak(s: []const u8, i: usize) usize {
    return if (s[i] == '\r' and i + 1 < s.len and s[i + 1] == '\n') i + 2 else i + 1;
}

const Parser = struct {
    in: []const u8,
    pos: usize = 0,
    line_start: usize = 0,
    /// The whitespace before the current position contains a tab, which cannot indent blocks.
    tab: bool = false,
    alloc: std.mem.Allocator,
    out: std.ArrayList(Item) = .empty,
    anchors: std.StringHashMapUnmanaged(Range) = .empty,
    expand: bool,
    depth: usize = 0,
    max_depth: usize,
    alias_budget: usize,
    /// Set during key lookahead, which must not define or resolve anchors.
    looking: bool = false,

    const Range = struct { start: usize, end: usize };
    const Tag = enum { none, str, other };
    const Props = struct { anchor: ?[]const u8 = null, tag: Tag = .none, any: bool = false };
    const Place = struct {
        /// Smallest column at which content on a new line still belongs to this node.
        min: usize,
        /// A block collection may start on the current line, as after `- `.
        compact: bool = false,
        /// A sequence may sit at this column although it is below `min`, as under a mapping key.
        seq_at: ?usize = null,
    };

    fn push(p: *Parser, tok: @FieldType(Item, "tok"), at: usize) Error!void {
        const item: Item = .{ .tok = tok, .at = at };
        p.out.append(p.alloc, item) catch {
            // A fixed buffer may lack room for geometric growth but still fit one more item.
            try p.out.ensureTotalCapacityPrecise(p.alloc, p.out.items.len + 1);
            p.out.appendAssumeCapacity(item);
        };
    }

    fn enter(p: *Parser) Error!void {
        if (p.depth >= p.max_depth) return error.DepthExceeded;
        p.depth += 1;
    }

    // Character access

    fn eof(p: *const Parser) bool {
        return p.pos >= p.in.len;
    }

    fn peek(p: *const Parser, ahead: usize) ?u8 {
        return if (p.pos + ahead < p.in.len) p.in[p.pos + ahead] else null;
    }

    fn blankAt(p: *const Parser, ahead: usize) bool {
        const c = p.peek(ahead) orelse return true;
        return isSpace(c) or isBreak(c);
    }

    fn column(p: *const Parser) usize {
        return p.pos - p.line_start;
    }

    /// Only indentation precedes the current position on its line.
    fn atLineStart(p: *const Parser) bool {
        for (p.in[p.line_start..p.pos]) |c| if (!isSpace(c)) return false;
        return true;
    }

    fn isIndicator(p: *const Parser, c: u8) bool {
        return p.peek(0) == c and p.blankAt(1);
    }

    fn atMarker(p: *const Parser, comptime marker: []const u8) bool {
        return p.pos == p.line_start and std.mem.startsWith(u8, p.in[p.pos..], marker) and p.blankAt(3);
    }

    fn atDocumentMarker(p: *const Parser) bool {
        return p.atMarker("---") or p.atMarker("...");
    }

    fn newline(p: *Parser) void {
        p.pos = afterBreak(p.in, p.pos);
        p.line_start = p.pos;
        p.tab = false;
    }

    fn skipSpaces(p: *Parser) void {
        while (p.peek(0)) |c| : (p.pos += 1) {
            if (!isSpace(c)) break;
        }
    }

    /// Skips whitespace, comments and line breaks. Returns whether a line break was crossed.
    fn layout(p: *Parser) bool {
        var crossed = false;
        p.tab = false;
        while (p.peek(0)) |c| {
            switch (c) {
                ' ' => p.pos += 1,
                '\t' => {
                    p.tab = true;
                    p.pos += 1;
                },
                '\n', '\r' => {
                    p.newline();
                    crossed = true;
                },
                '#' => {
                    if (p.pos > p.line_start and !isSpace(p.in[p.pos - 1])) break;
                    while (p.peek(0)) |d| : (p.pos += 1) if (isBreak(d)) break;
                },
                else => break,
            }
        }
        return crossed;
    }

    /// After a value in block context only a comment may follow on the same line.
    fn lineEnd(p: *Parser) Error!void {
        const start = p.pos;
        p.skipSpaces();
        const c = p.peek(0) orelse return;
        if (isBreak(c)) return;
        if (c == '#' and p.pos > start) return;
        return error.SyntaxError;
    }

    // Document

    fn document(p: *Parser) Error!void {
        if (!std.unicode.utf8ValidateSlice(p.in)) return error.InvalidUtf8;
        for (p.in, 0..) |c, i| {
            if ((c < 0x20 and c != '\t' and !isBreak(c)) or c == 0x7f) {
                p.pos = i;
                return error.SyntaxError;
            }
        }
        if (std.mem.startsWith(u8, p.in, "\xef\xbb\xbf")) {
            p.pos = 3;
            p.line_start = 3;
        }
        _ = p.layout();
        var directives = false;
        while (p.peek(0) == '%' and p.column() == 0) {
            const rest = p.in[p.pos..];
            if (std.mem.startsWith(u8, rest, "%TAG")) return error.UnsupportedFeature;
            if (std.mem.startsWith(u8, rest, "%YAML")) {
                if (directives) return error.SyntaxError;
                directives = true;
                p.pos += 5;
                p.skipSpaces();
                if (!std.mem.startsWith(u8, p.in[p.pos..], "1.")) return error.UnsupportedFeature;
                p.pos += 2;
                while (p.peek(0)) |c| : (p.pos += 1) if (!std.ascii.isDigit(c)) break;
                try p.lineEnd();
            } else {
                // Reserved directives are ignored, as the specification asks.
                while (p.peek(0)) |c| : (p.pos += 1) if (isBreak(c)) break;
            }
            _ = p.layout();
            if (!p.atMarker("---") and p.peek(0) != '%') return error.SyntaxError;
        }
        if (p.atMarker("---")) p.pos += 3 else {
            // Let the root node see its own indentation.
            p.pos = p.line_start;
        }
        try p.blockNode(.{ .min = 0 });
        _ = p.layout();
        var ended = false;
        while (p.atMarker("...")) {
            ended = true;
            p.pos += 3;
            try p.lineEnd();
            _ = p.layout();
        }
        if (p.eof()) return;
        if (ended or p.atMarker("---")) return error.UnsupportedFeature; // more than one document
        return error.SyntaxError;
    }

    // Block context

    /// No content for a node placed at `place`: the end, a marker, or a dedent.
    fn absent(p: *const Parser, crossed: bool, place: Place) bool {
        if (p.eof() or p.atDocumentMarker()) return true;
        if (!crossed or p.column() >= place.min) return false;
        return !(place.seq_at == p.column() and p.isIndicator('-'));
    }

    fn blockNode(p: *Parser, place: Place) Error!void {
        try p.enter();
        defer p.depth -= 1;
        const before = p.pos;
        const at_start = p.pos == p.line_start;
        const crossed = p.layout() or at_start;
        const start = p.out.items.len;
        if (p.absent(crossed, place)) return p.push(.null, before);

        var props: Props = .{};
        var block_ok = crossed or place.compact;
        while (true) {
            if (block_ok) {
                if (p.isIndicator('-')) {
                    try p.blockSeq(p.column());
                    break;
                }
                if (p.isIndicator('?') or try p.isImplicitKey()) {
                    try p.blockMap(p.column());
                    break;
                }
            }
            const at = p.pos;
            const c = p.in[p.pos];
            if (c == '&' or c == '!') {
                try p.property(&props, false);
                if (p.layout()) {
                    block_ok = true;
                    if (p.absent(true, place)) {
                        try p.emptyNode(props, at);
                        break;
                    }
                } else {
                    block_ok = false;
                    if (p.eof()) {
                        try p.emptyNode(props, at);
                        break;
                    }
                }
                continue;
            }
            switch (c) {
                '|', '>' => try p.blockScalar(place.min),
                '"', '\'' => {
                    try p.push(.{ .string = try p.quoted(place.min) }, at);
                    try p.lineEnd();
                },
                '[', '{' => {
                    try p.flowCollection(place.min);
                    try p.lineEnd();
                },
                '*' => {
                    if (props.any) return error.SyntaxError;
                    try p.alias();
                    try p.lineEnd();
                },
                else => {
                    const s = try p.plain(place.min, false, false);
                    try p.scalar(s, props.tag, at);
                    try p.lineEnd();
                },
            }
            break;
        }
        try p.define(props, start);
    }

    fn emptyNode(p: *Parser, props: Props, at: usize) Error!void {
        if (props.tag == .str) return p.push(.{ .string = .{ .raw = "" } }, at);
        try p.push(.null, at);
    }

    fn blockSeq(p: *Parser, col: usize) Error!void {
        if (p.tab) return error.SyntaxError;
        try p.push(.seq, p.pos);
        while (true) {
            p.pos += 1;
            try p.blockNode(.{ .min = col + 1, .compact = true });
            if (!try p.sibling(col) or !p.isIndicator('-')) break;
        }
        try p.push(.end, p.pos);
    }

    /// Moves to the next line of a block collection. Returns false when the collection ended.
    fn sibling(p: *Parser, col: usize) Error!bool {
        _ = p.layout();
        if (p.eof() or p.atDocumentMarker()) return false;
        if (!p.atLineStart()) return error.SyntaxError;
        if (p.column() < col) return false;
        if (p.column() > col or p.tab) return error.SyntaxError;
        return true;
    }

    fn blockMap(p: *Parser, col: usize) Error!void {
        if (p.tab) return error.SyntaxError;
        try p.push(.map, p.pos);
        while (true) {
            if (p.isIndicator('?')) {
                p.pos += 1;
                try p.blockNode(.{ .min = col + 1, .compact = true, .seq_at = col });
                const more = try p.sibling(col);
                if (more and p.isIndicator(':')) {
                    p.pos += 1;
                    try p.blockNode(.{ .min = col + 1, .compact = true, .seq_at = col });
                } else {
                    try p.push(.null, p.pos);
                    if (!more) break;
                    continue;
                }
            } else {
                if (!try p.isImplicitKey()) return error.SyntaxError;
                try p.implicitKey();
                p.skipSpaces();
                p.pos += 1; // the ':' that isImplicitKey saw
                try p.blockNode(.{ .min = col + 1, .seq_at = col });
            }
            if (!try p.sibling(col)) break;
        }
        try p.push(.end, p.pos);
    }

    /// Looks ahead for a single-line key followed by `: `.
    fn isImplicitKey(p: *Parser) Error!bool {
        const saved = .{ p.pos, p.line_start, p.tab, p.out.items.len, p.depth, p.looking };
        p.looking = true;
        defer {
            p.looking = saved[5];
            p.pos = saved[0];
            p.line_start = saved[1];
            p.tab = saved[2];
            p.out.shrinkRetainingCapacity(saved[3]);
            p.depth = saved[4];
        }
        p.implicitKey() catch |err| switch (err) {
            error.OutOfMemory, error.LimitExceeded, error.DepthExceeded => return err,
            // The construct is parsed again as a value, which reports the problem.
            else => return false,
        };
        if (p.line_start != saved[1]) return false;
        p.skipSpaces();
        return p.isIndicator(':');
    }

    fn implicitKey(p: *Parser) Error!void {
        const start = p.out.items.len;
        var props: Props = .{};
        while (p.peek(0)) |c| {
            if (c != '&' and c != '!') break;
            try p.property(&props, false);
            p.skipSpaces();
        }
        const at = p.pos;
        if (p.eof() or p.isIndicator(':')) {
            try p.emptyNode(props, at);
        } else switch (p.in[p.pos]) {
            '"', '\'' => try p.push(.{ .string = try p.quoted(0) }, at),
            '[', '{' => try p.flowCollection(0),
            '*' => {
                if (props.any) return error.SyntaxError;
                try p.alias();
            },
            else => try p.scalar(try p.plain(0, false, true), props.tag, at),
        }
        try p.define(props, start);
    }

    // Properties and aliases

    fn property(p: *Parser, props: *Props, flow: bool) Error!void {
        props.any = true;
        const start = p.pos;
        while (p.peek(0)) |c| : (p.pos += 1) {
            if (isSpace(c) or isBreak(c)) break;
            if (isFlow(c) and !(p.in[start] == '!' and p.peek(0) == ',' and std.mem.startsWith(u8, p.in[start..], "!<"))) {
                if (flow or p.in[start] == '&') break;
                return error.SyntaxError;
            }
        }
        const text = p.in[start..p.pos];
        if (text[0] == '&') {
            if (props.anchor != null or text.len == 1) return error.SyntaxError;
            props.anchor = text[1..];
            return;
        }
        if (props.tag != .none) return error.SyntaxError;
        const standard = "tag:yaml.org,2002:";
        const name = if (text.len == 1)
            "str" // `!` forces text
        else if (std.mem.startsWith(u8, text, "!!"))
            text[2..]
        else if (std.mem.startsWith(u8, text, "!<" ++ standard) and text[text.len - 1] == '>')
            text[2 + standard.len .. text.len - 1]
        else {
            p.pos = start;
            return error.UnsupportedFeature;
        };
        const known = [_][]const u8{ "str", "int", "float", "bool", "null", "seq", "map" };
        for (known, 0..) |k, i| {
            if (std.mem.eql(u8, name, k)) {
                props.tag = if (i == 0) .str else .other;
                return;
            }
        }
        p.pos = start;
        return error.UnsupportedFeature;
    }

    fn define(p: *Parser, props: Props, start: usize) Error!void {
        const name = props.anchor orelse return;
        if (!p.expand or p.looking) return;
        try p.anchors.put(p.alloc, name, .{ .start = start, .end = p.out.items.len });
    }

    fn alias(p: *Parser) Error!void {
        const start = p.pos;
        p.pos += 1;
        while (p.peek(0)) |c| : (p.pos += 1) {
            if (isSpace(c) or isBreak(c) or isFlow(c)) break;
        }
        const name = p.in[start + 1 .. p.pos];
        if (name.len == 0) return error.SyntaxError;
        if (p.looking) return p.push(.null, start);
        if (!p.expand) {
            p.pos = start;
            return error.UnsupportedFeature;
        }
        const range = p.anchors.get(name) orelse {
            p.pos = start;
            return error.SyntaxError;
        };
        const n = range.end - range.start;
        if (n > p.alias_budget) return error.LimitExceeded;
        p.alias_budget -= n;
        try p.out.ensureUnusedCapacity(p.alloc, n);
        p.out.appendSliceAssumeCapacity(p.out.items[range.start..range.end]);
    }

    // Scalars

    fn scalar(p: *Parser, s: Str, tag: Tag, at: usize) Error!void {
        if (tag == .str or s.esc != .none) return p.push(.{ .string = s }, at);
        const raw = s.raw;
        const words = [_]struct { []const u8, @FieldType(Item, "tok") }{
            .{ "null", .null },               .{ "Null", .null },               .{ "NULL", .null },
            .{ "~", .null },                  .{ "true", .{ .bool = true } },   .{ "True", .{ .bool = true } },
            .{ "TRUE", .{ .bool = true } },   .{ "false", .{ .bool = false } }, .{ "False", .{ .bool = false } },
            .{ "FALSE", .{ .bool = false } },
        };
        for (words) |w| if (std.mem.eql(u8, raw, w[0])) return p.push(w[1], at);
        if (isNumber(raw)) return p.push(.{ .number = raw }, at);
        if (specialFloat(raw)) |f| return p.push(.{ .float = f }, at);
        try p.push(.{ .string = s }, at);
    }

    /// Finds the end of plain text on the current line, without trailing whitespace.
    fn plainLine(p: *Parser, flow: bool) usize {
        var end = p.pos;
        while (p.peek(0)) |c| : (p.pos += 1) {
            if (isBreak(c)) break;
            if (isSpace(c)) continue;
            if (c == '#' and p.pos > 0 and isSpace(p.in[p.pos - 1])) break;
            if (flow and isFlow(c)) break;
            if (c == ':') {
                if (p.blankAt(1)) break;
                if (flow and isFlow(p.peek(1).?)) break;
            }
            end = p.pos + 1;
        }
        p.pos = end;
        return end;
    }

    fn plain(p: *Parser, min: usize, flow: bool, single_line: bool) Error!Str {
        const start = p.pos;
        switch (p.in[start]) {
            '-', '?', ':' => {
                if (p.blankAt(1)) return error.SyntaxError;
                if (flow and isFlow(p.peek(1).?)) return error.SyntaxError;
            },
            ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`' => return error.SyntaxError,
            else => {},
        }
        var end = p.plainLine(flow);
        var folded = false;
        while (!single_line) {
            const saved = .{ p.pos, p.line_start, p.tab };
            p.skipSpaces();
            const continues = next: {
                if (p.eof() or !isBreak(p.in[p.pos])) break :next false;
                while (p.peek(0)) |c| {
                    if (isBreak(c)) p.newline() else if (isSpace(c)) p.pos += 1 else break;
                }
                if (p.eof() or p.atDocumentMarker() or p.in[p.pos] == '#') break :next false;
                if (p.indentation() < min) break :next false;
                const from = p.pos;
                const to = p.plainLine(flow);
                if (to == from) break :next false;
                end = to;
                break :next true;
            };
            if (!continues) {
                p.pos = saved[0];
                p.line_start = saved[1];
                p.tab = saved[2];
                break;
            }
            folded = true;
        }
        return .{ .raw = p.in[start..end], .esc = if (folded) .yaml_plain else .none };
    }

    /// Leading spaces of the current line. Tabs do not count as indentation.
    fn indentation(p: *const Parser) usize {
        var n: usize = 0;
        for (p.in[p.line_start..]) |c| {
            if (c != ' ') break;
            n += 1;
        }
        return n;
    }

    fn quoted(p: *Parser, min: usize) Error!Str {
        const quote = p.in[p.pos];
        p.pos += 1;
        const start = p.pos;
        var special = false;
        while (true) {
            const c = p.peek(0) orelse return error.UnexpectedEnd;
            if (c == quote) {
                if (quote == '\'' and p.peek(1) == '\'') {
                    special = true;
                    p.pos += 2;
                    continue;
                }
                break;
            }
            if (isBreak(c)) {
                special = true;
                p.newline();
                if (p.atDocumentMarker()) return error.SyntaxError;
                const indent = p.indentation();
                p.skipSpaces();
                const d = p.peek(0) orelse return error.UnexpectedEnd;
                if (!isBreak(d) and indent < min) return error.SyntaxError;
                continue;
            }
            if (c == '\\' and quote == '"') {
                special = true;
                try p.escape();
                continue;
            }
            p.pos += 1;
        }
        const raw = p.in[start..p.pos];
        p.pos += 1;
        if (!special) return .{ .raw = raw };
        return .{ .raw = raw, .esc = if (quote == '"') .yaml_double else .yaml_single };
    }

    fn escape(p: *Parser) Error!void {
        const c = p.peek(1) orelse return error.UnexpectedEnd;
        if (isBreak(c)) {
            p.pos += 1; // the break itself is handled by the caller
            return;
        }
        const digits: usize = switch (c) {
            '0', 'a', 'b', 't', '\t', 'n', 'v', 'f', 'r', 'e', ' ', '"', '/', '\\', 'N', '_', 'L', 'P' => 0,
            'x' => 2,
            'u' => 4,
            'U' => 8,
            else => return error.SyntaxError,
        };
        if (p.pos + 2 + digits > p.in.len) return error.UnexpectedEnd;
        if (digits > 0) {
            const cp = std.fmt.parseInt(u32, p.in[p.pos + 2 ..][0..digits], 16) catch return error.SyntaxError;
            if (std.mem.indexOfAny(u8, p.in[p.pos + 2 ..][0..digits], "_+-") != null) return error.SyntaxError;
            if (cp > 0x10ffff or (cp >= 0xd800 and cp < 0xe000)) return error.SyntaxError;
        }
        p.pos += 2 + digits;
    }

    fn blockScalar(p: *Parser, min: usize) Error!void {
        const at = p.pos;
        const folded = p.in[p.pos] == '>';
        p.pos += 1;
        var explicit: ?usize = null;
        var s: Str = .{ .raw = "", .esc = if (folded) .yaml_folded else .yaml_literal };
        var chomped = false;
        while (p.peek(0)) |c| : (p.pos += 1) switch (c) {
            '1'...'9' => {
                if (explicit != null) return error.SyntaxError;
                explicit = c - '0';
            },
            '+', '-' => {
                if (chomped) return error.SyntaxError;
                chomped = true;
                s.chomp = if (c == '+') .keep else .strip;
            },
            else => break,
        };
        try p.lineEnd();
        while (p.peek(0)) |c| : (p.pos += 1) if (isBreak(c)) break;
        if (!p.eof()) p.newline();

        const start = p.pos;
        const indent = if (explicit) |n| (min -| 1) + n else try p.detectIndent(min);
        while (!p.eof()) {
            if (p.atDocumentMarker()) break;
            const spaces = p.indentation();
            const next = p.peek(spaces);
            const blank = next == null or isBreak(next.?);
            if (!blank and spaces < indent) break;
            while (p.peek(0)) |c| : (p.pos += 1) if (isBreak(c)) break;
            if (p.eof()) break;
            p.newline();
        }
        // A tab cannot stand in for the missing indentation of the first line.
        if (p.pos == start and p.peek(p.indentation()) == '\t') return error.SyntaxError;
        s.raw = p.in[start..p.pos];
        s.indent = std.math.cast(u32, indent) orelse return error.LimitExceeded;
        try p.push(.{ .string = s }, at);
        if (p.eof()) p.line_start = p.pos;
    }

    /// The first non-blank line sets the indentation of a block scalar.
    fn detectIndent(p: *Parser, min: usize) Error!usize {
        var i = p.pos;
        var widest: usize = 0;
        while (i < p.in.len) {
            const line = i;
            while (i < p.in.len and p.in[i] == ' ') i += 1;
            const spaces = i - line;
            if (i == p.in.len) {
                widest = @max(widest, spaces);
                break;
            }
            if (isBreak(p.in[i])) {
                widest = @max(widest, spaces);
                i = afterBreak(p.in, i);
                continue;
            }
            if (spaces < min) break;
            if (widest > spaces) return error.SyntaxError;
            return spaces;
        }
        return @max(min, widest);
    }

    // Flow context

    fn flowLayout(p: *Parser, min: usize) Error!void {
        const crossed = p.layout();
        if (p.eof()) return error.UnexpectedEnd;
        if (!crossed) return;
        if (p.atDocumentMarker()) return error.SyntaxError;
        if (p.indentation() < min) return error.SyntaxError;
    }

    fn flowCollection(p: *Parser, min: usize) Error!void {
        try p.enter();
        defer p.depth -= 1;
        if (p.in[p.pos] == '[') try p.flowSeq(min) else try p.flowMap(min);
    }

    fn flowNode(p: *Parser, min: usize) Error!void {
        try p.flowLayout(min);
        const start = p.out.items.len;
        var props: Props = .{};
        while (p.in[p.pos] == '&' or p.in[p.pos] == '!') {
            try p.property(&props, true);
            try p.flowLayout(min);
        }
        const at = p.pos;
        const c = p.in[p.pos];
        const empty = c == ',' or c == ']' or c == '}' or
            (c == ':' and (p.blankAt(1) or isFlow(p.peek(1).?)));
        if (empty) {
            try p.emptyNode(props, at);
        } else switch (c) {
            '[', '{' => try p.flowCollection(min),
            '"', '\'' => try p.push(.{ .string = try p.quoted(min) }, at),
            '*' => {
                if (props.any) return error.SyntaxError;
                try p.alias();
            },
            else => try p.scalar(try p.plain(min, true, false), props.tag, at),
        }
        try p.define(props, start);
    }

    /// Consumes `,` between elements. Returns false after consuming `close`.
    fn flowNext(p: *Parser, min: usize, close: u8) Error!bool {
        try p.flowLayout(min);
        const c = p.in[p.pos];
        if (c != ',' and c != close) return error.SyntaxError;
        p.pos += 1;
        return c == ',';
    }

    fn flowSeq(p: *Parser, min: usize) Error!void {
        try p.push(.seq, p.pos);
        p.pos += 1;
        while (true) {
            try p.flowLayout(min);
            if (p.in[p.pos] == ']') {
                p.pos += 1;
                break;
            }
            if (p.in[p.pos] == ',') return error.SyntaxError;
            const at = p.pos;
            if (p.isIndicator('?')) {
                try p.push(.map, at);
                p.pos += 1;
                try p.flowPair(min);
                try p.push(.end, p.pos);
            } else {
                const index = p.out.items.len;
                const line = p.line_start;
                try p.flowNode(min);
                const same_line = p.line_start == line;
                try p.flowLayout(min);
                if (p.in[p.pos] == ':') {
                    // `[a: b]` is a list holding a one-entry map. Such keys are short by definition.
                    if (!same_line or p.line_start != line or p.pos - at > 1024) return error.SyntaxError;
                    try p.wrapInMap(index, at);
                    p.pos += 1;
                    try p.flowNode(min);
                    try p.push(.end, p.pos);
                }
            }
            if (!try p.flowNext(min, ']')) break;
        }
        try p.push(.end, p.pos);
    }

    fn wrapInMap(p: *Parser, index: usize, at: usize) Error!void {
        try p.push(.null, at);
        const items = p.out.items;
        std.mem.copyBackwards(Item, items[index + 1 ..], items[index .. items.len - 1]);
        items[index] = .{ .tok = .map, .at = at };
        var it = p.anchors.valueIterator();
        while (it.next()) |range| if (range.start >= index) {
            range.start += 1;
            range.end += 1;
        };
    }

    /// `key`, `key: value` or `: value`.
    fn flowPair(p: *Parser, min: usize) Error!void {
        try p.flowNode(min);
        try p.flowLayout(min);
        if (p.in[p.pos] == ':') {
            p.pos += 1;
            try p.flowNode(min);
        } else try p.push(.null, p.pos);
    }

    fn flowMap(p: *Parser, min: usize) Error!void {
        try p.push(.map, p.pos);
        p.pos += 1;
        while (true) {
            try p.flowLayout(min);
            if (p.in[p.pos] == '}') {
                p.pos += 1;
                break;
            }
            if (p.in[p.pos] == ',') return error.SyntaxError;
            if (p.isIndicator('?')) p.pos += 1;
            try p.flowPair(min);
            if (!try p.flowNext(min, '}')) break;
        }
        try p.push(.end, p.pos);
    }
};

/// Numbers of the core schema.
fn isNumber(s: []const u8) bool {
    if (s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'o')) {
        for (s[2..]) |c| {
            const ok = if (s[1] == 'x') std.ascii.isHex(c) else c >= '0' and c <= '7';
            if (!ok) return false;
        }
        return true;
    }
    return types.decimalKind(s) != .none;
}

fn specialFloat(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    const signed = s[0] == '-' or s[0] == '+';
    const body = if (signed) s[1..] else s;
    for ([_][]const u8{ ".inf", ".Inf", ".INF" }) |w| {
        if (std.mem.eql(u8, body, w)) return if (s[0] == '-') -std.math.inf(f64) else std.math.inf(f64);
    }
    if (!signed) for ([_][]const u8{ ".nan", ".NaN", ".NAN" }) |w| {
        if (std.mem.eql(u8, body, w)) return std.math.nan(f64);
    };
    return null;
}

pub fn unescape(s: Str, w: *Writer) Writer.Error!void {
    switch (s.esc) {
        .yaml_double, .yaml_single, .yaml_plain => try foldLines(s, w),
        .yaml_literal, .yaml_folded => try blockText(s, w),
        else => try w.writeAll(s.raw),
    }
}

fn skipBlanks(raw: []const u8, from: usize) usize {
    var i = from;
    while (i < raw.len and isSpace(raw[i])) i += 1;
    return i;
}

/// Line folding for plain and quoted text: one break becomes a space, further breaks are kept.
fn foldLines(s: Str, w: *Writer) Writer.Error!void {
    const raw = s.raw;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (isSpace(c)) {
            const end = skipBlanks(raw, i);
            if (end == raw.len or !isBreak(raw[end])) try w.writeAll(raw[i..end]);
            i = end;
        } else if (isBreak(c)) {
            i = skipBlanks(raw, afterBreak(raw, i));
            var extra: usize = 0;
            while (i < raw.len and isBreak(raw[i])) : (extra += 1) i = skipBlanks(raw, afterBreak(raw, i));
            if (extra == 0) try w.writeByte(' ') else try w.splatByteAll('\n', extra);
        } else if (c == '\'' and s.esc == .yaml_single) {
            try w.writeByte('\'');
            i += 2;
        } else if (c == '\\' and s.esc == .yaml_double) {
            i = try writeEscape(raw, i, w);
        } else {
            const start = i;
            while (i < raw.len and !isSpace(raw[i]) and !isBreak(raw[i]) and raw[i] != '\\' and raw[i] != '\'') i += 1;
            if (i == start) i += 1; // a quote or backslash without special meaning here
            try w.writeAll(raw[start..i]);
        }
    }
}

fn writeEscape(raw: []const u8, at: usize, w: *Writer) Writer.Error!usize {
    const c = raw[at + 1];
    if (isBreak(c)) {
        // An escaped break joins lines; blank lines after it are kept.
        var i = skipBlanks(raw, afterBreak(raw, at + 1));
        while (i < raw.len and isBreak(raw[i])) {
            try w.writeByte('\n');
            i = skipBlanks(raw, afterBreak(raw, i));
        }
        return i;
    }
    const digits: usize = switch (c) {
        'x' => 2,
        'u' => 4,
        'U' => 8,
        else => 0,
    };
    const cp: u21 = switch (c) {
        '0' => 0,
        'a' => 0x07,
        'b' => 0x08,
        't', '\t' => '\t',
        'n' => '\n',
        'v' => 0x0b,
        'f' => 0x0c,
        'r' => '\r',
        'e' => 0x1b,
        'N' => 0x85,
        '_' => 0xa0,
        'L' => 0x2028,
        'P' => 0x2029,
        'x', 'u', 'U' => std.fmt.parseInt(u21, raw[at + 2 ..][0..digits], 16) catch unreachable, // checked by the parser
        else => c,
    };
    try types.writeCodepoint(w, cp);
    return at + 2 + digits;
}

fn blockText(s: Str, w: *Writer) Writer.Error!void {
    const raw = s.raw;
    var i: usize = 0;
    // Line breaks seen since the last content line.
    var breaks: usize = 0;
    var any = false;
    var prev_spaced = false;
    while (i < raw.len) {
        var end = i;
        while (end < raw.len and !isBreak(raw[end])) end += 1;
        const line = raw[i..end];
        var spaces: usize = 0;
        while (spaces < line.len and spaces < s.indent and line[spaces] == ' ') spaces += 1;
        const text = line[spaces..];
        if (text.len > 0) {
            const spaced = isSpace(text[0]);
            if (s.esc == .yaml_folded and any and !spaced and !prev_spaced) {
                if (breaks == 1) try w.writeByte(' ') else try w.splatByteAll('\n', breaks - 1);
            } else try w.splatByteAll('\n', breaks);
            try w.writeAll(text);
            any = true;
            prev_spaced = spaced;
            breaks = 0;
        }
        // The end of input also ends a line that has anything on it.
        if (end < raw.len or line.len > 0) breaks += 1;
        if (end == raw.len) break;
        i = afterBreak(raw, end);
    }
    switch (s.chomp) {
        .strip => {},
        .clip => if (any and breaks > 0) try w.writeByte('\n'),
        .keep => try w.splatByteAll('\n', breaks),
    }
}

/// Block style with two-space indentation. Text is quoted whenever a reader could mistake it.
pub const Encoder = struct {
    w: *Writer,
    depth: usize = 0,
    pending: enum { start, after_dash, after_key } = .start,

    pub const native_bytes = false;

    pub fn init(w: *Writer, _: *const types.WriteOptions) Encoder {
        return .{ .w = w };
    }

    pub fn finish(self: *Encoder) WriteError!void {
        try self.w.writeByte('\n');
    }

    fn gap(self: *Encoder) WriteError!void {
        if (self.pending == .after_key) try self.w.writeByte(' ');
    }

    pub fn nil(self: *Encoder) WriteError!void {
        try self.gap();
        try self.w.writeAll("null");
    }

    pub fn boolean(self: *Encoder, v: bool) WriteError!void {
        try self.gap();
        try self.w.writeAll(if (v) "true" else "false");
    }

    pub fn int(self: *Encoder, v: anytype) WriteError!void {
        try self.gap();
        try self.w.print("{d}", .{v});
    }

    pub fn float(self: *Encoder, v: anytype) WriteError!void {
        try self.gap();
        if (std.math.isNan(v)) return self.w.writeAll(".nan");
        if (std.math.isInf(v)) return self.w.writeAll(if (v < 0) "-.inf" else ".inf");
        try types.writeFloatText(self.w, v);
    }

    pub fn string(self: *Encoder, s: []const u8) WriteError!void {
        try self.gap();
        try writeText(self.w, s);
    }

    pub fn symbol(self: *Encoder, s: []const u8) WriteError!void {
        try self.string(s);
    }

    pub fn encodedText(self: *Encoder, comptime enc: schema.BytesEncoding, s: []const u8) WriteError!void {
        try self.gap();
        try self.w.writeByte('"');
        try write.writeEncoded(self.w, enc, s);
        try self.w.writeByte('"');
    }

    fn open(self: *Encoder, len: usize, comptime empty: []const u8) WriteError!Frame {
        if (len == 0) {
            try self.gap();
            try self.w.writeAll(empty);
        }
        self.depth += 1;
        return .{};
    }

    /// Starts an element. The first one of a nested sequence shares the line with its dash.
    fn begin(self: *Encoder, frame: *Frame) WriteError!void {
        const share = frame.first and self.pending != .after_key;
        frame.first = false;
        if (share) return;
        try self.w.writeByte('\n');
        try self.w.splatByteAll(' ', (self.depth - 1) * 2);
    }

    pub fn seq(self: *Encoder, len: usize) WriteError!Frame {
        return self.open(len, "[]");
    }

    pub fn elem(self: *Encoder, frame: *Frame) WriteError!void {
        try self.begin(frame);
        try self.w.writeAll("- ");
        self.pending = .after_dash;
    }

    pub fn endSeq(self: *Encoder, _: *Frame) WriteError!void {
        self.depth -= 1;
    }

    pub fn map(self: *Encoder, len: usize) WriteError!Frame {
        return self.open(len, "{}");
    }

    pub fn key(self: *Encoder, frame: *Frame, name: []const u8) WriteError!void {
        try self.begin(frame);
        try writeText(self.w, name);
        try self.w.writeByte(':');
        self.pending = .after_key;
    }

    pub fn endMap(self: *Encoder, _: *Frame) WriteError!void {
        self.depth -= 1;
    }
};

fn isPlainSafe(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_' and s[0] != '/') return false;
    if (s[s.len - 1] == ' ') return false;
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/', ' ', '+', '@' => {},
        else => return false,
    };
    // Includes the YAML 1.1 booleans, which many other readers still accept.
    for ([_][]const u8{ "null", "true", "false", "yes", "no", "on", "off", "y", "n" }) |word| {
        if (std.ascii.eqlIgnoreCase(s, word)) return false;
    }
    return true;
}

fn writeText(w: *Writer, s: []const u8) WriteError!void {
    if (isPlainSafe(s)) return w.writeAll(s);
    try w.writeByte('"');
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch return error.InvalidUtf8;
        switch (cp) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...8, 0x0b, 0x0c, 0x0e...0x1f, 0x7f...0x9f => try w.print("\\x{x:0>2}", .{cp}),
            0x2028, 0x2029, 0xfeff => try w.print("\\u{x:0>4}", .{cp}),
            else => try w.writeAll(slice),
        }
    }
    try w.writeByte('"');
}
