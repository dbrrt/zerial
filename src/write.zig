//! Format-independent writing. `Core(E)` feeds Zig values to encoder `E`. Never allocates.
//!
//! An encoder provides: writer, nil(), boolean(bool), int(anytype), float(anytype),
//! string([]const u8), bytes([]const u8), symbol([]const u8), seq(len) !Frame, elem(*Frame),
//! endSeq(*Frame), map(len) !Frame, key(*Frame, []const u8), endMap(*Frame).
//! Text passed to string(), key() and symbol() is always valid UTF-8.

const std = @import("std");
const types = @import("types.zig");
const schema = @import("schema.zig");
const validate = @import("validate.zig");
const Error = types.WriteError;
const Frame = types.Frame;
const has = schema.has;

pub fn Core(comptime E: type) type {
    return struct {
        e: E,
        max_depth: usize,
        depth: usize = 0,

        const Self = @This();

        fn enter(self: *Self) Error!void {
            if (self.depth >= self.max_depth) return error.DepthExceeded;
            self.depth += 1;
        }

        fn string(self: *Self, s: []const u8) Error!void {
            if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
            try self.e.string(s);
        }

        pub fn value(self: *Self, comptime T: type, comptime o: anytype, v: *const T) Error!void {
            if (comptime schema.codec(T, o)) |C| {
                const result = C.write(v.*);
                const repr: C.Repr = if (@typeInfo(@TypeOf(result)) == .error_union)
                    result catch return error.UnsupportedValue
                else
                    result;
                return self.value(C.Repr, .{}, &repr);
            }
            const io = comptime schema.itemOptions(o);
            switch (comptime schema.kind(T)) {
                .bool => try self.e.boolean(v.*),
                .int => try self.e.int(v.*),
                .float => try self.e.float(v.*),
                .@"enum" => switch (v.*) {
                    inline else => |tag| {
                        // Non-exhaustive enums can hold values without a name.
                        if (comptime !@hasField(T, tagNameOrEmpty(T, tag))) return error.UnsupportedValue;
                        try self.e.symbol(comptime schema.keyOf(T, @tagName(tag)));
                    },
                },
                .optional => |C| if (v.*) |*p| try self.value(C, o, p) else try self.e.nil(),
                .text => {
                    const s = validate.textOf(T, v);
                    if (comptime has(o, "bytes")) try self.bytes(o.bytes, s) else try self.string(s);
                },
                .array => |C| try self.list(C, io, v),
                .slice => |C| try self.list(C, io, v.*),
                .bounded => |C| try self.list(C, io, v.slice()),
                .pointer => |C| {
                    // Pointer cycles would otherwise never end.
                    try self.enter();
                    try self.value(C, .{}, v.*);
                    self.depth -= 1;
                },
                .map => |C| {
                    try self.enter();
                    var f = try self.e.map(v.entries.len);
                    for (v.entries) |*entry| {
                        try self.key(&f, entry.key);
                        try self.value(C, io, &entry.value);
                    }
                    try self.e.endMap(&f);
                    self.depth -= 1;
                },
                .hash_map => |C| {
                    try self.enter();
                    var f = try self.e.map(v.count());
                    var it = v.iterator();
                    while (it.next()) |entry| {
                        try self.key(&f, entry.key_ptr.*);
                        try self.value(C, io, entry.value_ptr);
                    }
                    try self.e.endMap(&f);
                    self.depth -= 1;
                },
                .tuple => {
                    const fields = @typeInfo(T).@"struct".fields;
                    try self.enter();
                    var f = try self.e.seq(fields.len);
                    inline for (fields) |field| {
                        try self.e.elem(&f);
                        if (field.is_comptime) {
                            const constant: field.type = comptime field.defaultValue().?;
                            try self.value(field.type, .{}, &constant);
                        } else try self.value(field.type, .{}, &@field(v, field.name));
                    }
                    try self.e.endSeq(&f);
                    self.depth -= 1;
                },
                .record => try self.record(T, v, null),
                .@"union" => try self.unionValue(T, v),
                .unsupported => comptime unreachable,
            }
        }

        fn key(self: *Self, f: *Frame, name: []const u8) Error!void {
            if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidUtf8;
            try self.e.key(f, name);
        }

        fn list(self: *Self, comptime C: type, comptime o: anytype, items: []const C) Error!void {
            try self.enter();
            var f = try self.e.seq(items.len);
            for (items) |*item| {
                try self.e.elem(&f);
                try self.value(C, o, item);
            }
            try self.e.endSeq(&f);
            self.depth -= 1;
        }

        /// Native byte strings are the encoder's job; text encodings stream through a small buffer.
        fn bytes(self: *Self, comptime enc: schema.BytesEncoding, s: []const u8) Error!void {
            if (E.native_bytes) return self.e.bytes(s);
            switch (enc) {
                .native => comptime unreachable,
                inline .base64, .hex => |e| try self.e.encodedText(e, s),
            }
        }

        fn omitted(comptime leaf: schema.Leaf, v: *const leaf.T) bool {
            return leaf.omit_null and @typeInfo(leaf.T) == .optional and v.* == null;
        }

        fn record(self: *Self, comptime T: type, v: *const T, comptime tag: ?[2][]const u8) Error!void {
            const leaves = comptime schema.leaves(T);
            var n: usize = leaves.len + @intFromBool(tag != null);
            inline for (leaves) |leaf| if (leaf.omit_null) {
                const field = leaf.get(v);
                if (omitted(leaf, &field)) n -= 1;
            };
            try self.enter();
            var f = try self.e.map(n);
            if (tag) |t| {
                try self.e.key(&f, t[0]);
                try self.e.symbol(t[1]);
            }
            inline for (leaves) |leaf| {
                const field = leaf.get(v);
                if (!omitted(leaf, &field)) {
                    try self.e.key(&f, leaf.key);
                    try self.value(leaf.T, comptime leaf.options(), &field);
                }
            }
            try self.e.endMap(&f);
            self.depth -= 1;
        }

        fn unionValue(self: *Self, comptime U: type, v: *const U) Error!void {
            const tagging = comptime schema.tagging(U);
            switch (v.*) {
                inline else => |*payload, active| {
                    const P = @TypeOf(payload.*);
                    const name = comptime schema.keyOf(U, @tagName(active));
                    const o = comptime schema.fieldOptions(U, @tagName(active));
                    switch (tagging) {
                        .external => {
                            if (P == void) return self.e.symbol(name);
                            try self.enter();
                            var f = try self.e.map(1);
                            try self.e.key(&f, name);
                            try self.value(P, o, payload);
                            try self.e.endMap(&f);
                            self.depth -= 1;
                        },
                        .untagged => if (P == void) try self.e.nil() else try self.value(P, o, payload),
                        .internal => |tag| {
                            const pair = comptime [2][]const u8{ tag, name };
                            if (P == void) try self.record(struct {}, &.{}, pair) else try self.record(P, payload, pair);
                        },
                        .adjacent => |a| {
                            try self.enter();
                            var f = try self.e.map(if (P == void) 1 else 2);
                            try self.e.key(&f, a.tag);
                            try self.e.symbol(name);
                            if (P != void) {
                                try self.e.key(&f, a.content);
                                try self.value(P, o, payload);
                            }
                            try self.e.endMap(&f);
                            self.depth -= 1;
                        },
                    }
                },
            }
        }
    };
}

fn tagNameOrEmpty(comptime T: type, comptime tag: T) []const u8 {
    return std.enums.tagName(T, tag) orelse "";
}

/// Writes base64 or hex text in chunks.
pub fn writeEncoded(w: *std.Io.Writer, comptime enc: schema.BytesEncoding, s: []const u8) Error!void {
    switch (enc) {
        .native => comptime unreachable,
        .hex => try w.printHex(s, .lower),
        .base64 => {
            var i: usize = 0;
            while (i < s.len) {
                const chunk = s[i..@min(i + 48, s.len)];
                var buf: [64]u8 = undefined;
                try w.writeAll(std.base64.standard.Encoder.encode(&buf, chunk));
                i += chunk.len;
            }
        },
    }
}
