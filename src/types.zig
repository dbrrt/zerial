//! Shared vocabulary: errors, options, limits, tokens and helper containers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostics = @import("diagnostics.zig").Diagnostics;

/// Errors any format can report while reading.
pub const ReadError = error{
    /// The input violates the format's grammar.
    SyntaxError,
    /// The input stops in the middle of a value.
    UnexpectedEnd,
    /// Something follows the first complete value.
    TrailingData,
    InvalidUtf8,
    /// The input is valid but uses a feature zerial does not support.
    UnsupportedFeature,
    /// The input holds a different kind of value than the type needs.
    TypeMismatch,
    /// A number does not fit the target type.
    OutOfRange,
    MissingField,
    UnknownField,
    DuplicateField,
    /// An enum or union name is not one of the declared ones.
    UnknownVariant,
    /// A fixed-length array received a different number of elements.
    LengthMismatch,
    /// A `Bounded` container is full.
    CapacityExceeded,
    ValidationFailed,
    DepthExceeded,
    /// One of `Limits` was hit.
    LimitExceeded,
    OutOfMemory,
};

/// Errors of the zero-allocation path: storage exhaustion replaces `OutOfMemory`.
pub const FixedReadError = error{
    SyntaxError,
    UnexpectedEnd,
    TrailingData,
    InvalidUtf8,
    UnsupportedFeature,
    TypeMismatch,
    OutOfRange,
    MissingField,
    UnknownField,
    DuplicateField,
    UnknownVariant,
    LengthMismatch,
    CapacityExceeded,
    ValidationFailed,
    DepthExceeded,
    LimitExceeded,
    /// The caller-provided storage is too small for this input.
    StorageTooSmall,
};

pub const WriteError = error{
    WriteFailed,
    /// The format cannot represent this value, such as NaN in JSON.
    UnsupportedValue,
    /// A text value is not valid UTF-8.
    InvalidUtf8,
    DepthExceeded,
};

/// Bounds that keep hostile input from exhausting resources.
pub const Limits = struct {
    max_depth: usize = 128,
    max_input_bytes: usize = 64 << 20,
    /// Total bytes requested while reading on the allocating path.
    max_alloc_bytes: usize = 256 << 20,
    /// Total input re-read for union lookahead, error recovery and alias expansion.
    max_replay_bytes: usize = 64 << 20,
};

pub const CsvOptions = struct {
    separator: u8 = ',',
    /// Whether the first record names the columns. Without it, columns follow field order.
    header: bool = true,
};

pub const ReadOptions = struct {
    diagnostics: ?*Diagnostics = null,
    /// Keep going after a semantic error so `diagnostics` lists every problem.
    collect_all: bool = false,
    unknown_fields: enum { ignore, reject } = .ignore,
    duplicate_keys: enum { reject, use_last } = .reject,
    validate: bool = true,
    /// On the allocating path, let text refer to the input slice instead of copying it.
    /// The input must then outlive the result. The fixed path always borrows.
    borrow_input: bool = false,
    limits: Limits = .{},
    csv: CsvOptions = .{},
};

pub const WriteOptions = struct {
    /// Multi-line output for JSON and ZON. Other formats ignore it.
    pretty: bool = false,
    max_depth: usize = 128,
    csv: CsvOptions = .{},
};

/// What a format can express. Used to reject types at compile time.
pub const Capabilities = struct {
    name: []const u8,
    native_bytes: bool = false,
    /// Only a flat list of records.
    tabular: bool = false,
};

/// How a `Str` must be transformed to obtain its text.
pub const Escape = enum(u8) {
    none,
    json,
    zon,
    zon_multiline,
    csv,
    cbor_chunks,
    yaml_double,
    yaml_single,
    yaml_plain,
    yaml_literal,
    yaml_folded,
};

/// Text as it appears in the input. Decoded only when it is needed.
pub const Str = struct {
    raw: []const u8,
    esc: Escape = .none,
    /// YAML block scalars: content indentation.
    indent: u32 = 0,
    /// YAML block scalars: trailing line break handling.
    chomp: enum(u8) { clip, strip, keep } = .clip,
};

/// Progress through one container, kept on the caller's stack.
pub const Frame = struct {
    /// Elements or entries left, when the format declares a count.
    remaining: ?u64 = null,
    first: bool = true,
    kind: enum { normal, document, row } = .normal,
};

pub const Token = union(enum) {
    null,
    bool: bool,
    int: i128,
    float: f64,
    /// A syntactically valid number in Zig-compatible notation.
    number: []const u8,
    string: Str,
    bytes: Str,
    /// A bare name such as a ZON enum literal.
    symbol: Str,
    /// Text without type information (CSV).
    scalar: Str,
    seq: Frame,
    map: Frame,
    /// An empty container that may be a list or a record (ZON `.{}`).
    empty,
    /// A value with no counterpart in the data model. It can only be skipped.
    other: []const u8,
};

/// A list with inline storage. Never allocates. `Bounded(u8, N)` is treated as text.
pub fn Bounded(comptime Item: type, comptime max: usize) type {
    return struct {
        buffer: [max]Item = undefined,
        len: usize = 0,

        const Self = @This();
        pub const zerial_bounded_item = Item;
        pub const capacity = max;

        pub fn from(items: []const Item) error{CapacityExceeded}!Self {
            if (items.len > max) return error.CapacityExceeded;
            var self: Self = .{ .len = items.len };
            @memcpy(self.buffer[0..items.len], items);
            return self;
        }

        pub fn append(self: *Self, item: Item) error{CapacityExceeded}!void {
            if (self.len == max) return error.CapacityExceeded;
            self.buffer[self.len] = item;
            self.len += 1;
        }

        pub fn slice(self: *const Self) []const Item {
            return self.buffer[0..self.len];
        }
    };
}

/// String-keyed entries in input order. Works on both the allocating and the fixed path.
/// Prefer `std.array_hash_map.String(V)` for large maps with many lookups.
pub fn Map(comptime V: type) type {
    return struct {
        entries: []const Entry = &.{},

        pub const zerial_map_value = V;
        pub const Entry = struct { key: []const u8, value: V };

        pub fn get(self: @This(), key: []const u8) ?V {
            for (self.entries) |entry| {
                if (std.mem.eql(u8, entry.key, key)) return entry.value;
            }
            return null;
        }
    };
}

/// A value and the memory behind it. `deinit` releases everything.
pub fn Owned(comptime T: type) type {
    return struct {
        value: T,
        arena: *std.heap.ArenaAllocator,

        pub fn deinit(self: @This()) void {
            const gpa = self.arena.child_allocator;
            self.arena.deinit();
            gpa.destroy(self.arena);
        }
    };
}

/// Fails once more than `left` bytes have been requested.
pub const LimitedAllocator = struct {
    child: Allocator,
    left: usize,
    hit: bool = false,

    pub fn allocator(self: *LimitedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn take(self: *LimitedAllocator, n: usize) bool {
        if (n > self.left) {
            self.hit = true;
            return false;
        }
        self.left -= n;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (!self.take(len)) return null;
        return self.child.rawAlloc(len, a, ra);
    }

    fn resize(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        const extra = len -| mem.len;
        if (extra > self.left) return false;
        if (!self.child.rawResize(mem, a, len, ra)) return false;
        self.left -= extra;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        const extra = len -| mem.len;
        if (extra > self.left) return null;
        const p = self.child.rawRemap(mem, a, len, ra) orelse return null;
        self.left -= extra;
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, a, ra);
    }
};

/// Classifies plain decimal notation, as used by CSV cells and YAML scalars.
pub fn decimalKind(s: []const u8) enum { none, int, float } {
    var i: usize = 0;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    const int_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    const int_digits = i - int_start;
    if (i == s.len) return if (int_digits > 0) .int else .none;
    var frac_digits: usize = 0;
    if (s[i] == '.') {
        i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        frac_digits = i - start;
    }
    if (int_digits + frac_digits == 0) return .none;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == start) return .none;
    }
    return if (i == s.len) .float else .none;
}

/// Shortest text that reads back as the same float and still looks like a float.
pub fn writeFloatText(w: *std.Io.Writer, v: anytype) std.Io.Writer.Error!void {
    const magnitude = @abs(v);
    if (magnitude != 0 and (magnitude < 1e-5 or magnitude >= 1e16)) return w.print("{e}", .{v});
    try w.print("{d}", .{v});
    if (@trunc(v) == v) try w.writeAll(".0");
}

pub fn writeCodepoint(w: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return error.WriteFailed;
    try w.writeAll(buf[0..n]);
}

/// What a decoder may use while starting up.
pub const DecoderContext = struct {
    alloc: Allocator,
    opts: *const ReadOptions,
    /// False on the zero-allocation path, where YAML aliases are rejected.
    expand_aliases: bool,
    /// Number of columns the target record has. Only CSV looks at it.
    columns: usize = 0,
    /// Set by decoders that fail during `init`.
    error_offset: *usize,
};
