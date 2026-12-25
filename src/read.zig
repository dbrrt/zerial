//! Format-independent reading. `Core(D)` turns the token stream of decoder `D` into Zig values.
//!
//! A decoder provides:
//!   at: usize                       start offset of the most recent token
//!   untyped, positional: bool       CSV-style cells; records without keys
//!   value() !Token                  the next value; containers return their `Frame`
//!   elem(*Frame) !?Token            the next list element, or null after consuming the end
//!   entry(*Frame) !?Token           the next map key, or null after consuming the end
//!   finish() !void                  checks that nothing follows
//!   cursor() usize                  monotonic position, used to account for re-reading
//!   unescape(Str, *Writer) !void    writes the text of a `Str` it produced
//! Decoders are plain values: copying one saves its position.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const schema = @import("schema.zig");
const validate = @import("validate.zig");
const diagnostics = @import("diagnostics.zig");

const Token = types.Token;
const Str = types.Str;
const Frame = types.Frame;
const Path = diagnostics.Path;
const Error = types.ReadError;
const has = schema.has;

/// Semantic errors leave the decoder in a known state, so reading can continue after them.
fn isRecoverable(err: Error) bool {
    return switch (err) {
        error.TypeMismatch,
        error.OutOfRange,
        error.MissingField,
        error.UnknownField,
        error.DuplicateField,
        error.UnknownVariant,
        error.LengthMismatch,
        error.CapacityExceeded,
        error.ValidationFailed,
        => true,
        else => false,
    };
}

pub fn Core(comptime D: type) type {
    return struct {
        d: D,
        /// An arena on the allocating path, or a bump region over caller storage.
        alloc: Allocator,
        /// Set on the fixed path so failed attempts can give storage back.
        fba: ?*std.heap.FixedBufferAllocator = null,
        opts: *const types.ReadOptions,
        borrow: bool,
        depth: usize = 0,
        replayed: usize = 0,
        /// Non-zero while trying union variants; failures are then expected.
        quiet: usize = 0,
        reported: bool = false,

        const Self = @This();

        pub fn document(self: *Self, comptime T: type) Error!T {
            const root: Path = .{};
            return self.documentAt(T, &root) catch |err| {
                // Syntax and resource errors come from below the path-aware code.
                if (!self.reported) self.report(&root, err, diagnostics.describe(err), self.d.at);
                return err;
            };
        }

        fn documentAt(self: *Self, comptime T: type, root: *const Path) Error!T {
            const tok = try self.d.value();
            const v = self.value(T, .{}, tok, root) catch |err| {
                return err;
            };
            try self.d.finish();
            return v;
        }

        fn report(self: *Self, path: *const Path, err: Error, message: []const u8, offset: usize) void {
            if (self.quiet > 0) return;
            self.reported = true;
            if (self.opts.diagnostics) |d| d.add(path, err, message, offset);
        }

        fn fail(self: *Self, path: *const Path, err: Error, message: []const u8, offset: usize) Error {
            self.report(path, err, message, offset);
            return err;
        }

        fn mismatch(self: *Self, path: *const Path, comptime expected: []const u8) Error {
            return self.fail(path, error.TypeMismatch, "expected " ++ expected, self.d.at);
        }

        fn enter(self: *Self) Error!void {
            if (self.depth >= self.opts.limits.max_depth) return error.DepthExceeded;
            self.depth += 1;
        }

        const Mark = struct { d: D, depth: usize, storage: usize };

        fn mark(self: *Self) Mark {
            return .{ .d = self.d, .depth = self.depth, .storage = if (self.fba) |f| f.end_index else 0 };
        }

        fn rewind(self: *Self, m: Mark) Error!void {
            self.replayed += self.d.cursor() - m.d.cursor();
            if (self.replayed > self.opts.limits.max_replay_bytes) return error.LimitExceeded;
            self.d = m.d;
            self.depth = m.depth;
        }

        fn releaseStorage(self: *Self, m: Mark) void {
            if (self.fba) |f| f.end_index = m.storage;
        }

        /// Consumes the rest of a value whose first token was already read.
        fn skip(self: *Self, tok: Token) Error!void {
            switch (tok) {
                .seq => |f| {
                    try self.enter();
                    var frame = f;
                    while (try self.d.elem(&frame)) |t| try self.skip(t);
                    self.depth -= 1;
                },
                .map => |f| {
                    try self.enter();
                    var frame = f;
                    while (try self.d.entry(&frame)) |k| {
                        try self.skip(k);
                        try self.skip(try self.d.value());
                    }
                    self.depth -= 1;
                },
                else => {},
            }
        }

        /// In collect-all mode, decides whether to continue after `err` and repositions the decoder.
        fn recover(self: *Self, err: Error, m: Mark, tok: Token) Error!void {
            if (!self.opts.collect_all or self.quiet > 0 or !isRecoverable(err)) return err;
            switch (tok) {
                .seq, .map => {
                    try self.rewind(m);
                    try self.skip(tok);
                },
                else => {},
            }
        }

        fn value(self: *Self, comptime T: type, comptime o: anytype, tok: Token, path: *const Path) Error!T {
            const k = comptime schema.kind(T);
            if (k == .optional) {
                if (tok == .null) return null;
                if (D.untyped and tok == .scalar and tok.scalar.raw.len == 0) return null;
                return try self.value(k.optional, o, tok, path);
            }
            const at = self.d.at;
            const v: T = v: {
                if (comptime schema.codec(T, o)) |C| {
                    const repr = try self.value(C.Repr, .{}, tok, path);
                    const result = C.read(repr);
                    break :v if (@typeInfo(@TypeOf(result)) == .error_union)
                        result catch |err| return self.fail(path, error.ValidationFailed, @errorName(err), at)
                    else
                        result;
                }
                break :v switch (k) {
                    .bool => try self.boolean(tok, path),
                    .int => try self.int(T, tok, path),
                    .float => try self.float(T, tok, path),
                    .@"enum" => try self.enumeration(T, tok, path),
                    .text => if (comptime has(o, "bytes"))
                        try self.bytes(T, o.bytes, tok, path)
                    else
                        try self.text(T, tok, path),
                    .array => |C| try self.array(T, C, o, tok, path),
                    .slice => |C| try self.slice(T, C, o, tok, path),
                    .bounded => |C| try self.bounded(T, C, o, tok, path),
                    .map, .hash_map => |C| try self.mapping(T, C, o, tok, path),
                    .pointer => |C| p: {
                        const p = try self.alloc.create(C);
                        p.* = try self.value(C, .{}, tok, path);
                        break :p p;
                    },
                    .tuple => try self.tuple(T, tok, path),
                    .record => try self.record(T, tok, path, null),
                    .@"union" => try self.unionValue(T, tok, path),
                    .optional, .unsupported => comptime unreachable,
                };
            };
            if (self.opts.validate) {
                if (validate.check(T, o, &v)) |message|
                    return self.fail(path, error.ValidationFailed, message, at);
                if (k == .@"union") {
                    if (validate.checkRule(T, &v)) |message|
                        return self.fail(path, error.ValidationFailed, message, at);
                }
            }
            return v;
        }

        // Scalars

        /// Cell text in untyped formats, including quoted cells.
        fn cell(tok: Token) ?[]const u8 {
            if (!D.untyped) return null;
            return switch (tok) {
                .scalar, .string => |s| s.raw,
                else => null,
            };
        }

        fn boolean(self: *Self, tok: Token, path: *const Path) Error!bool {
            if (tok == .bool) return tok.bool;
            if (cell(tok)) |s| {
                if (std.mem.eql(u8, s, "true")) return true;
                if (std.mem.eql(u8, s, "false")) return false;
            }
            return self.mismatch(path, "a boolean");
        }

        fn int(self: *Self, comptime T: type, tok: Token, path: *const Path) Error!T {
            const raw = switch (tok) {
                .int => |i| return std.math.cast(T, i) orelse self.outOfRange(T, path),
                .number => |raw| raw,
                else => r: {
                    if (cell(tok)) |s| if (types.decimalKind(s) == .int) break :r s;
                    return self.mismatch(path, "an integer");
                },
            };
            if (!isIntText(raw)) return self.mismatch(path, "an integer");
            return parseInt(T, raw) orelse self.outOfRange(T, path);
        }

        fn outOfRange(self: *Self, comptime T: type, path: *const Path) Error {
            return self.fail(path, error.OutOfRange, "number does not fit " ++ @typeName(T), self.d.at);
        }

        fn float(self: *Self, comptime T: type, tok: Token, path: *const Path) Error!T {
            const raw = switch (tok) {
                .float => |f| {
                    const v: T = @floatCast(f);
                    if (std.math.isInf(v) and !std.math.isInf(f)) return self.outOfRange(T, path);
                    return v;
                },
                .int => |i| return @floatFromInt(i),
                .number => |raw| raw,
                else => r: {
                    if (cell(tok)) |s| if (types.decimalKind(s) != .none) break :r s;
                    return self.mismatch(path, "a number");
                },
            };
            const v: T = v: {
                if (isIntText(raw)) {
                    if (hasRadix(raw)) {
                        const i = std.fmt.parseInt(i128, raw, 0) catch return self.outOfRange(T, path);
                        break :v @floatFromInt(i);
                    }
                }
                break :v std.fmt.parseFloat(T, raw) catch return self.mismatch(path, "a number");
            };
            if (std.math.isInf(v)) return self.outOfRange(T, path);
            return v;
        }

        fn nameOf(tok: Token) ?Str {
            return switch (tok) {
                .string, .symbol, .scalar => |s| s,
                else => null,
            };
        }

        fn enumeration(self: *Self, comptime T: type, tok: Token, path: *const Path) Error!T {
            const s = nameOf(tok) orelse return self.mismatch(path, "a name");
            const tags = comptime names(T);
            if (matchName(tags, s)) |i| {
                inline for (@typeInfo(T).@"enum".fields, 0..) |f, j| {
                    if (i == j) return @field(T, f.name);
                }
            }
            return self.fail(path, error.UnknownVariant, comptime "expected one of: " ++ joinNames(tags), self.d.at);
        }

        // Text and bytes

        fn text(self: *Self, comptime T: type, tok: Token, path: *const Path) Error!T {
            const s = switch (tok) {
                .string, .scalar => |s| s,
                else => return self.mismatch(path, "text"),
            };
            return self.fill(T, s, path);
        }

        fn fill(self: *Self, comptime T: type, s: Str, path: *const Path) Error!T {
            if (comptime schema.isBounded(T)) {
                var out: T = .{};
                var w: std.Io.Writer = .fixed(&out.buffer);
                self.writeText(s, &w) catch
                    return self.fail(path, error.CapacityExceeded, comptime tooLong(T.capacity), self.d.at);
                out.len = w.end;
                try self.checkDecoded(s, out.slice(), path);
                return out;
            }
            if (@typeInfo(T) == .array) {
                var out: T = undefined;
                var w: std.Io.Writer = .fixed(&out);
                const ok = if (self.writeText(s, &w)) |_| w.end == out.len else |_| false;
                if (!ok) return self.fail(path, error.LengthMismatch, comptime exactly(out.len, "bytes"), self.d.at);
                try self.checkDecoded(s, &out, path);
                return out;
            }
            const info = @typeInfo(T).pointer;
            if (s.esc == .none and info.is_const and info.sentinel() == null) {
                return if (self.borrow) s.raw else try self.alloc.dupe(u8, s.raw);
            }
            const n = decodedLen(s);
            const out = if (comptime info.sentinel()) |z|
                try self.alloc.allocSentinel(u8, n, z)
            else
                try self.alloc.alloc(u8, n);
            var w: std.Io.Writer = .fixed(out);
            self.writeText(s, &w) catch unreachable; // sized above
            try self.checkDecoded(s, out, path);
            return out;
        }

        fn writeText(_: *Self, s: Str, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (s.esc == .none) return w.writeAll(s.raw);
            return D.unescape(s, w);
        }

        fn decodedLen(s: Str) usize {
            if (s.esc == .none) return s.raw.len;
            var buf: [64]u8 = undefined;
            var w: std.Io.Writer.Discarding = .init(&buf);
            D.unescape(s, &w.writer) catch unreachable; // a discarding writer cannot fail
            return @intCast(w.fullCount());
        }

        /// ZON byte escapes are the one way decoded text can stop being UTF-8.
        fn checkDecoded(self: *Self, s: Str, decoded: []const u8, path: *const Path) Error!void {
            if (s.esc == .zon and !std.unicode.utf8ValidateSlice(decoded))
                return self.fail(path, error.InvalidUtf8, "text is not valid UTF-8", self.d.at);
        }

        fn bytes(self: *Self, comptime T: type, comptime enc: schema.BytesEncoding, tok: Token, path: *const Path) Error!T {
            const s = switch (tok) {
                .bytes => |s| return self.fill(T, s, path),
                .string, .scalar => |s| s,
                else => return self.mismatch(path, "bytes"),
            };
            if (enc == .native) return self.mismatch(path, "bytes");
            const source = if (s.esc == .none) s.raw else try self.fill([]const u8, s, path);
            const n = switch (enc) {
                .native => unreachable,
                .hex => if (source.len % 2 == 0) source.len / 2 else return self.mismatch(path, "hex text"),
                .base64 => std.base64.standard.Decoder.calcSizeForSlice(source) catch
                    return self.mismatch(path, "base64 text"),
            };
            var out: T = undefined;
            const dest: []u8 = d: {
                if (comptime schema.isBounded(T)) {
                    if (n > T.capacity)
                        return self.fail(path, error.CapacityExceeded, comptime tooLong(T.capacity), self.d.at);
                    out.len = n;
                    break :d out.buffer[0..n];
                }
                switch (@typeInfo(T)) {
                    .array => {
                        if (n != out.len)
                            return self.fail(path, error.LengthMismatch, comptime exactly(out.len, "bytes"), self.d.at);
                        break :d &out;
                    },
                    .pointer => |info| {
                        const mem = if (comptime info.sentinel()) |z|
                            try self.alloc.allocSentinel(u8, n, z)
                        else
                            try self.alloc.alloc(u8, n);
                        out = mem;
                        break :d mem;
                    },
                    else => comptime unreachable,
                }
            };
            switch (enc) {
                .native => unreachable,
                .hex => _ = std.fmt.hexToBytes(dest, source) catch return self.mismatch(path, "hex text"),
                .base64 => std.base64.standard.Decoder.decode(dest, source) catch
                    return self.mismatch(path, "base64 text"),
            }
            return out;
        }

        // Lists

        fn openSeq(self: *Self, tok: Token, path: *const Path) Error!?Frame {
            switch (tok) {
                .empty => return null,
                .seq => |f| {
                    try self.enter();
                    return f;
                },
                else => return self.mismatch(path, "a list"),
            }
        }

        fn item(self: *Self, comptime C: type, comptime o: anytype, tok: Token, path: *const Path, first_err: *?Error) Error!?C {
            const m = self.mark();
            return self.value(C, comptime schema.itemOptions(o), tok, path) catch |err| {
                try self.recover(err, m, tok);
                if (first_err.* == null) first_err.* = err;
                return null;
            };
        }

        fn array(self: *Self, comptime T: type, comptime C: type, comptime o: anytype, tok: Token, path: *const Path) Error!T {
            const len = @typeInfo(T).array.len;
            const at = self.d.at;
            var out: T = undefined;
            var n: usize = 0;
            var first_err: ?Error = null;
            if (try self.openSeq(tok, path)) |f| {
                var frame = f;
                while (try self.d.elem(&frame)) |t| : (n += 1) {
                    if (n >= len) return self.fail(path, error.LengthMismatch, comptime exactly(len, "elements"), at);
                    if (try self.item(C, o, t, &path.at(n), &first_err)) |v| {
                        if (len > 0) out[n] = v;
                    }
                }
                self.depth -= 1;
            }
            if (first_err) |err| return err;
            if (n != len) return self.fail(path, error.LengthMismatch, comptime exactly(len, "elements"), at);
            return out;
        }

        fn bounded(self: *Self, comptime T: type, comptime C: type, comptime o: anytype, tok: Token, path: *const Path) Error!T {
            const at = self.d.at;
            var out: T = .{};
            var n: usize = 0;
            var first_err: ?Error = null;
            const f = try self.openSeq(tok, path) orelse return out;
            var frame = f;
            while (try self.d.elem(&frame)) |t| : (n += 1) {
                if (n >= T.capacity)
                    return self.fail(path, error.CapacityExceeded, comptime tooMany(T.capacity), at);
                if (try self.item(C, o, t, &path.at(n), &first_err)) |v| out.append(v) catch unreachable;
            }
            self.depth -= 1;
            return first_err orelse out;
        }

        /// Number of elements left in a container, found by reading ahead.
        /// Lets the fixed path reserve exactly the storage it needs.
        fn countAhead(self: *Self, f: Frame, comptime is_map: bool) Error!usize {
            const m = self.mark();
            var frame = f;
            var n: usize = 0;
            while (try if (is_map) self.d.entry(&frame) else self.d.elem(&frame)) |t| : (n += 1) {
                try self.skip(t);
                if (is_map) try self.skip(try self.d.value());
            }
            try self.rewind(m);
            return n;
        }

        fn reserve(self: *Self, list: anytype, f: Frame, comptime is_map: bool) Error!void {
            if (self.fba == null) return;
            // Every element occupies input, so a declared count was already checked by the decoder.
            const n = if (f.remaining) |r| std.math.cast(usize, r) orelse return error.OutOfMemory else try self.countAhead(f, is_map);
            try list.ensureTotalCapacityPrecise(self.alloc, n);
        }

        fn slice(self: *Self, comptime T: type, comptime C: type, comptime o: anytype, tok: Token, path: *const Path) Error!T {
            const sentinel = comptime @typeInfo(T).pointer.sentinel();
            var list: std.ArrayList(C) = .empty;
            var first_err: ?Error = null;
            if (try self.openSeq(tok, path)) |f| {
                var frame = f;
                if (self.fba != null) {
                    const n = if (f.remaining) |r|
                        std.math.cast(usize, r) orelse return error.OutOfMemory
                    else
                        try self.countAhead(f, false);
                    try list.ensureTotalCapacityPrecise(self.alloc, n + @intFromBool(sentinel != null));
                }
                var n: usize = 0;
                while (try self.d.elem(&frame)) |t| : (n += 1) {
                    if (try self.item(C, o, t, &path.at(n), &first_err)) |v| try list.append(self.alloc, v);
                }
                self.depth -= 1;
            }
            if (first_err) |err| return err;
            if (sentinel) |z| {
                try list.append(self.alloc, z);
                return list.items[0 .. list.items.len - 1 :z];
            }
            return list.items;
        }

        fn tuple(self: *Self, comptime T: type, tok: Token, path: *const Path) Error!T {
            const fields = @typeInfo(T).@"struct".fields;
            const at = self.d.at;
            var out: T = undefined;
            var first_err: ?Error = null;
            const short = comptime exactly(fields.len, "elements");
            if (try self.openSeq(tok, path)) |f| {
                var frame = f;
                inline for (fields, 0..) |field, i| {
                    const t = try self.d.elem(&frame) orelse
                        return self.fail(path, error.LengthMismatch, short, at);
                    if (try self.item(field.type, .{}, t, &path.at(i), &first_err)) |v| @field(out, field.name) = v;
                }
                if (try self.d.elem(&frame) != null) return self.fail(path, error.LengthMismatch, short, at);
                self.depth -= 1;
            } else if (fields.len != 0) return self.fail(path, error.LengthMismatch, short, at);
            return first_err orelse out;
        }

        // Maps and records

        fn openMap(self: *Self, tok: Token, path: *const Path, comptime what: []const u8) Error!?Frame {
            switch (tok) {
                .empty => return null,
                .map => |f| {
                    try self.enter();
                    return f;
                },
                else => return self.mismatch(path, what),
            }
        }

        /// Reads the next key as text. YAML keys such as `1` or `true` keep their spelling.
        fn nextKey(self: *Self, frame: *Frame, path: *const Path) Error!?Str {
            const tok = try self.d.entry(frame) orelse return null;
            return switch (tok) {
                .string, .symbol, .scalar => |s| s,
                .number => |raw| .{ .raw = raw },
                .bool => |b| .{ .raw = if (b) "true" else "false" },
                else => self.mismatch(path, "a text key"),
            };
        }

        fn mapping(self: *Self, comptime T: type, comptime C: type, comptime o: anytype, tok: Token, path: *const Path) Error!T {
            const is_hash = comptime schema.kind(T) == .hash_map;
            const Entry = if (is_hash) void else T.Entry;
            var hash: if (is_hash) T else void = if (is_hash) .empty else {};
            var list: std.ArrayList(Entry) = .empty;
            var first_err: ?Error = null;
            const at = self.d.at;

            if (try self.openMap(tok, path, "a map")) |f| {
                var frame = f;
                if (!is_hash) try self.reserve(&list, f, true);
                while (try self.nextKey(&frame, path)) |k| {
                    const key = try self.fill([]const u8, k, path);
                    const child = path.field(key);
                    const key_at = self.d.at;
                    const t = try self.d.value();
                    const v = try self.item(C, o, t, &child, &first_err) orelse continue;
                    if (is_hash) {
                        const slot = try hash.getOrPut(self.alloc, key);
                        if (slot.found_existing and self.opts.duplicate_keys == .reject) {
                            const err = self.fail(&child, error.DuplicateField, "duplicate key", key_at);
                            if (!self.opts.collect_all) return err;
                            first_err = first_err orelse err;
                        }
                        slot.value_ptr.* = v;
                    } else {
                        try list.append(self.alloc, .{ .key = key, .value = v });
                    }
                }
                self.depth -= 1;
            }
            if (first_err) |err| return err;
            if (is_hash) return hash;
            return .{ .entries = try self.unique(Entry, list.items, path, at) };
        }

        /// Applies the duplicate-key policy to map entries in O(n log n).
        fn unique(self: *Self, comptime Entry: type, entries: []Entry, path: *const Path, at: usize) Error![]Entry {
            if (entries.len < 2) return entries;
            const order = try self.alloc.alloc(usize, entries.len);
            defer self.alloc.free(order);
            for (order, 0..) |*slot, i| slot.* = i;
            const byKey = struct {
                fn less(all: []Entry, a: usize, b: usize) bool {
                    return switch (std.mem.order(u8, all[a].key, all[b].key)) {
                        .lt => true,
                        .gt => false,
                        .eq => a < b,
                    };
                }
            }.less;
            std.mem.sortUnstable(usize, order, entries, byKey);
            var dropped: usize = 0;
            for (order[0 .. order.len - 1], order[1..]) |*a, b| {
                if (!std.mem.eql(u8, entries[a.*].key, entries[b].key)) continue;
                if (self.opts.duplicate_keys == .reject)
                    return self.fail(&path.field(entries[b].key), error.DuplicateField, "duplicate key", at);
                a.* = std.math.maxInt(usize) - a.*; // superseded by a later entry
                dropped += 1;
            }
            if (dropped == 0) return entries;
            // Restore input order among the survivors.
            std.mem.sortUnstable(usize, order, {}, std.sort.asc(usize));
            const kept = order[0 .. order.len - dropped];
            for (kept, 0..) |from, to| entries[to] = entries[from];
            return entries[0..kept.len];
        }

        /// Reads a struct. `ignored` names a key that belongs to an enclosing tagged union.
        pub fn record(self: *Self, comptime T: type, tok: Token, path: *const Path, comptime ignored: ?[]const u8) Error!T {
            const leaves = comptime schema.leaves(T);
            const at = self.d.at;
            var out: T = undefined;
            var seen: [leaves.len]bool = @splat(false);
            var first_err: ?Error = null;

            if (D.positional and tok == .seq) {
                try self.enter();
                var frame = tok.seq;
                inline for (leaves, 0..) |leaf, i| {
                    const t = try self.d.elem(&frame) orelse
                        return self.fail(path, error.LengthMismatch, "record has too few columns", at);
                    try self.leafValue(T, leaf, &out, t, path, &first_err);
                    seen[i] = true;
                }
                if (try self.d.elem(&frame) != null)
                    return self.fail(path, error.LengthMismatch, "record has too many columns", at);
                self.depth -= 1;
            } else if (try self.openMap(tok, path, "a record")) |f| {
                var frame = f;
                var guess: usize = 0;
                while (try self.nextKey(&frame, path)) |k| {
                    const key_at = self.d.at;
                    const index = matchLeaf(leaves, k, &guess);
                    const t = try self.d.value();
                    if (index) |i| {
                        inline for (leaves, 0..) |leaf, j| if (i == j) {
                            if (seen[j] and self.opts.duplicate_keys == .reject) {
                                const err = self.fail(&path.field(leaf.key), error.DuplicateField, "duplicate key", key_at);
                                if (!self.opts.collect_all) return err;
                                first_err = first_err orelse err;
                                try self.skip(t);
                            } else {
                                seen[j] = true;
                                try self.leafValue(T, leaf, &out, t, path, &first_err);
                            }
                            break;
                        };
                        continue;
                    }
                    const is_tag = if (ignored) |name| matchName(&.{name}, k) != null else false;
                    if (!is_tag and self.rejectsUnknown(T)) {
                        const err = self.fail(&path.field(k.raw), error.UnknownField, "unknown field", key_at);
                        if (!self.opts.collect_all) return err;
                        first_err = first_err orelse err;
                    }
                    try self.skip(t);
                }
                self.depth -= 1;
            }

            inline for (leaves, 0..) |leaf, i| if (!seen[i]) {
                if (comptime leaf.default()) |d| {
                    leaf.set(&out, d);
                } else {
                    const err = self.fail(&path.field(leaf.key), error.MissingField, "missing required field", at);
                    if (!self.opts.collect_all) return err;
                    first_err = first_err orelse err;
                }
            };
            inline for (comptime schema.skippedLeaves(T)) |leaf| leaf.set(&out, comptime leaf.default().?);

            if (first_err) |err| return err;
            if (self.opts.validate) try self.rules(T, &out, path, at);
            return out;
        }

        fn rejectsUnknown(self: *const Self, comptime T: type) bool {
            const s = comptime schema.of(T);
            if (comptime has(s, "unknown_fields")) return s.unknown_fields == .reject;
            return self.opts.unknown_fields == .reject;
        }

        fn leafValue(self: *Self, comptime T: type, comptime leaf: schema.Leaf, out: *T, tok: Token, path: *const Path, first_err: *?Error) Error!void {
            const m = self.mark();
            const child = path.field(leaf.key);
            const v = self.value(leaf.T, comptime leaf.options(), tok, &child) catch |err| {
                try self.recover(err, m, tok);
                if (first_err.* == null) first_err.* = err;
                return;
            };
            leaf.set(out, v);
        }

        /// Record rules, innermost flattened struct first.
        fn rules(self: *Self, comptime T: type, v: *const T, path: *const Path, at: usize) Error!void {
            inline for (@typeInfo(T).@"struct".fields) |f| {
                const o = comptime schema.fieldOptions(T, f.name);
                if (comptime has(o, "flatten") and o.flatten) try self.rules(f.type, &@field(v, f.name), path, at);
            }
            if (validate.checkRule(T, v)) |message| return self.fail(path, error.ValidationFailed, message, at);
        }

        // Unions

        fn unionValue(self: *Self, comptime U: type, tok: Token, path: *const Path) Error!U {
            return switch (comptime schema.tagging(U)) {
                .external => self.externalUnion(U, tok, path),
                .untagged => self.untaggedUnion(U, tok, path),
                .internal => |name| self.internalUnion(U, name, tok, path),
                .adjacent => |a| self.adjacentUnion(U, a.tag, a.content, tok, path),
            };
        }

        fn variantIndex(self: *Self, comptime U: type, s: Str, path: *const Path) Error!usize {
            const all = comptime names(U);
            return matchName(all, s) orelse
                self.fail(path, error.UnknownVariant, comptime "expected one of: " ++ joinNames(all), self.d.at);
        }

        fn externalUnion(self: *Self, comptime U: type, tok: Token, path: *const Path) Error!U {
            const fields = @typeInfo(U).@"union".fields;
            if (nameOf(tok)) |s| {
                const index = try self.variantIndex(U, s, path);
                inline for (fields, 0..) |f, i| if (i == index) {
                    if (f.type == void) return @unionInit(U, f.name, {});
                    return self.fail(path, error.TypeMismatch, "this variant needs a value", self.d.at);
                };
                unreachable;
            }
            const at = self.d.at;
            const f = try self.openMap(tok, path, "a union") orelse
                return self.fail(path, error.TypeMismatch, "expected exactly one variant", at);
            var frame = f;
            const key = try self.nextKey(&frame, path) orelse
                return self.fail(path, error.TypeMismatch, "expected exactly one variant", at);
            const index = try self.variantIndex(U, key, path);
            const t = try self.d.value();
            const v: U = v: {
                inline for (fields, 0..) |field, i| if (i == index) {
                    const child = path.field(comptime schema.keyOf(U, field.name));
                    break :v @unionInit(U, field.name, try self.payload(U, field, t, &child));
                };
                unreachable;
            };
            if (try self.d.entry(&frame) != null)
                return self.fail(path, error.TypeMismatch, "expected exactly one variant", at);
            self.depth -= 1;
            return v;
        }

        fn payload(self: *Self, comptime U: type, comptime field: std.builtin.Type.UnionField, tok: Token, path: *const Path) Error!field.type {
            if (field.type == void) {
                if (tok == .null or tok == .empty) return;
                return self.mismatch(path, "null");
            }
            return self.value(field.type, comptime schema.fieldOptions(U, field.name), tok, path);
        }

        fn untaggedUnion(self: *Self, comptime U: type, tok: Token, path: *const Path) Error!U {
            const m = self.mark();
            inline for (@typeInfo(U).@"union".fields) |field| {
                self.quiet += 1;
                const attempt = self.payload(U, field, tok, path);
                self.quiet -= 1;
                if (attempt) |v| {
                    return @unionInit(U, field.name, v);
                } else |err| {
                    if (!isRecoverable(err)) return err;
                    try self.rewind(m);
                    self.releaseStorage(m);
                }
            }
            return self.fail(path, error.UnknownVariant, "no variant matches this value", self.d.at);
        }

        /// Looks ahead for the tag, wherever it appears, and returns the variant index.
        fn findTag(self: *Self, comptime U: type, comptime name: []const u8, f: Frame, path: *const Path) Error!usize {
            const m = self.mark();
            const at = self.d.at;
            var frame = f;
            const child = path.field(name);
            while (try self.d.entry(&frame)) |k| {
                const is_tag = if (nameOf(k)) |s| matchName(&.{name}, s) != null else false;
                if (!is_tag) {
                    try self.skip(k);
                    try self.skip(try self.d.value());
                    continue;
                }
                const s = nameOf(try self.d.value()) orelse return self.mismatch(&child, "a name");
                const index = try self.variantIndex(U, s, &child);
                try self.rewind(m);
                return index;
            }
            return self.fail(&child, error.MissingField, "missing required field", at);
        }

        fn internalUnion(self: *Self, comptime U: type, comptime name: []const u8, tok: Token, path: *const Path) Error!U {
            if (tok != .map) return self.mismatch(path, "a tagged record");
            const index = try self.findTag(U, name, tok.map, path);
            inline for (@typeInfo(U).@"union".fields, 0..) |f, i| if (i == index) {
                const P = if (f.type == void) struct {} else f.type;
                const v = try self.record(P, tok, path, name);
                return @unionInit(U, f.name, if (f.type == void) {} else v);
            };
            unreachable;
        }

        fn adjacentUnion(self: *Self, comptime U: type, comptime tag: []const u8, comptime content: []const u8, tok: Token, path: *const Path) Error!U {
            if (tok != .map) return self.mismatch(path, "a tagged record");
            const at = self.d.at;
            const index = try self.findTag(U, tag, tok.map, path);
            try self.enter();
            var frame = tok.map;
            var out: ?U = null;
            const child = path.field(content);
            var tags: usize = 0;
            while (try self.nextKey(&frame, path)) |k| {
                const t = try self.d.value();
                const which = matchName(&.{ tag, content }, k);
                if (which == null) {
                    if (self.rejectsUnknown(U))
                        return self.fail(&path.field(k.raw), error.UnknownField, "unknown field", self.d.at);
                    try self.skip(t);
                    continue;
                }
                const repeated = if (which.? == 0) tags > 0 else out != null;
                if (repeated and self.opts.duplicate_keys == .reject)
                    return self.fail(path, error.DuplicateField, "duplicate key", self.d.at);
                if (which.? == 0) {
                    tags += 1;
                    continue;
                }
                inline for (@typeInfo(U).@"union".fields, 0..) |f, i| if (i == index) {
                    out = @unionInit(U, f.name, try self.payload(U, f, t, &child));
                };
            }
            self.depth -= 1;
            if (out) |v| return v;
            inline for (@typeInfo(U).@"union".fields, 0..) |f, i| {
                if (i == index and f.type == void) return @unionInit(U, f.name, {});
            }
            return self.fail(&child, error.MissingField, "missing required field", at);
        }

        // Names

        fn matchLeaf(comptime leaves: []const schema.Leaf, k: Str, guess: *usize) ?usize {
            if (leaves.len == 0) return null;
            const keys = comptime blk: {
                var all: [leaves.len][]const u8 = undefined;
                for (leaves, 0..) |leaf, i| all[i] = leaf.key;
                const final = all;
                break :blk final;
            };
            // Documents usually list fields in declaration order.
            if (k.esc == .none and guess.* < keys.len and std.mem.eql(u8, k.raw, keys[guess.*])) {
                defer guess.* += 1;
                return guess.*;
            }
            const found = matchName(&keys, k) orelse a: {
                inline for (leaves, 0..) |leaf, i| {
                    if (leaf.aliases.len > 0 and matchName(leaf.aliases, k) != null) break :a i;
                }
                return null;
            };
            guess.* = found + 1;
            return found;
        }

        fn matchName(comptime all: []const []const u8, s: Str) ?usize {
            if (s.esc == .none) return indexOfName(all, s.raw);
            const longest = comptime blk: {
                var n: usize = 0;
                for (all) |name| n = @max(n, name.len);
                break :blk n;
            };
            var buf: [longest]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            D.unescape(s, &w) catch return null; // longer than every candidate
            return indexOfName(all, w.buffered());
        }
    };
}

fn indexOfName(comptime all: []const []const u8, name: []const u8) ?usize {
    inline for (all, 0..) |candidate, i| {
        if (name.len == candidate.len and std.mem.eql(u8, name, candidate)) return i;
    }
    return null;
}

/// External names of enum tags or union variants, in declaration order.
fn names(comptime T: type) []const []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: []const []const u8 = &.{};
        for (std.meta.fields(T)) |f| out = out ++ [_][]const u8{schema.keyOf(T, f.name)};
        return out;
    }
}

fn joinNames(comptime all: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (all, 0..) |name, i| {
            if (i == 12) return out ++ ", ...";
            out = out ++ (if (i == 0) "" else ", ") ++ name;
        }
        return out;
    }
}

fn exactly(comptime n: usize, comptime what: []const u8) []const u8 {
    return std.fmt.comptimePrint("expected exactly {d} {s}", .{ n, what });
}

fn tooLong(comptime n: usize) []const u8 {
    return std.fmt.comptimePrint("longer than {d} bytes", .{n});
}

fn tooMany(comptime n: usize) []const u8 {
    return std.fmt.comptimePrint("more than {d} elements", .{n});
}

fn hasRadix(raw: []const u8) bool {
    const s = if (raw.len > 0 and (raw[0] == '-' or raw[0] == '+')) raw[1..] else raw;
    return s.len > 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'o' or s[1] == 'b');
}

fn isIntText(raw: []const u8) bool {
    if (hasRadix(raw)) return std.mem.indexOfAny(u8, raw, ".pP") == null;
    for (raw) |c| if (c == '.' or c == 'e' or c == 'E') return false;
    return true;
}

fn parseInt(comptime T: type, raw: []const u8) ?T {
    // Short plain decimals are by far the most common case.
    if (raw.len <= 18 and @typeInfo(T).int.bits <= 64) fast: {
        const negative = raw[0] == '-';
        const start: usize = @intFromBool(negative);
        if (raw.len == start) break :fast;
        var v: i64 = 0;
        for (raw[start..]) |c| {
            if (c < '0' or c > '9') break :fast;
            v = v * 10 + (c - '0');
        }
        return std.math.cast(T, if (negative) -v else v);
    }
    return std.fmt.parseInt(T, raw, 0) catch null;
}
