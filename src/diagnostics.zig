//! Where and why reading or validation failed.

const std = @import("std");
const ReadError = @import("types.zig").ReadError;

/// One step from the document root to a value. Lives on the reader's stack.
pub const Path = struct {
    parent: ?*const Path = null,
    segment: union(enum) { root, field: []const u8, index: usize } = .root,

    pub fn field(parent: *const Path, name: []const u8) Path {
        return .{ .parent = parent, .segment = .{ .field = name } };
    }

    pub fn at(parent: *const Path, i: usize) Path {
        return .{ .parent = parent, .segment = .{ .index = i } };
    }

    fn write(self: *const Path, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const parent = self.parent orelse return;
        try parent.write(w);
        switch (self.segment) {
            .root => {},
            .field => |name| {
                if (parent.segment != .root) try w.writeByte('.');
                try w.writeAll(name);
            },
            .index => |i| try w.print("[{d}]", .{i}),
        }
    }
};

pub const Issue = struct {
    err: ReadError,
    /// Always a static string.
    message: []const u8,
    /// Byte offset in the input, when the source is text or bytes.
    offset: ?usize,
    path_buffer: [128]u8,
    path_len: u8,
    /// The path did not fit and was cut off.
    path_truncated: bool,

    /// Such as `users[2].email`. Empty for the document root.
    pub fn path(self: *const Issue) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    pub fn format(self: Issue, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const p = self.path();
        try w.print("{s}{s}: {s}", .{
            if (p.len == 0) "(root)" else p,
            if (self.path_truncated) "..." else "",
            self.message,
        });
        if (self.offset) |o| try w.print(" (offset {d})", .{o});
    }
};

/// Collects issues into caller-provided storage. Never allocates.
pub const Diagnostics = struct {
    storage: []Issue,
    /// Number of issues found, including those that did not fit in `storage`.
    total: usize = 0,

    pub fn init(storage: []Issue) Diagnostics {
        return .{ .storage = storage };
    }

    pub fn issues(self: *const Diagnostics) []const Issue {
        return self.storage[0..@min(self.total, self.storage.len)];
    }

    pub fn clear(self: *Diagnostics) void {
        self.total = 0;
    }

    pub fn add(self: *Diagnostics, p: *const Path, err: ReadError, message: []const u8, offset: ?usize) void {
        defer self.total += 1;
        if (self.total >= self.storage.len) return;
        const issue = &self.storage[self.total];
        issue.* = .{
            .err = err,
            .message = message,
            .offset = offset,
            .path_buffer = undefined,
            .path_len = 0,
            .path_truncated = false,
        };
        var w: std.Io.Writer = .fixed(&issue.path_buffer);
        p.write(&w) catch {
            issue.path_truncated = true;
        };
        issue.path_len = @intCast(w.end);
    }
};

/// Fallback text for failures that carry no specific message.
pub fn describe(err: ReadError) []const u8 {
    return switch (err) {
        error.SyntaxError => "invalid syntax",
        error.UnexpectedEnd => "unexpected end of input",
        error.TrailingData => "unexpected data after the value",
        error.InvalidUtf8 => "text is not valid UTF-8",
        error.UnsupportedFeature => "unsupported format feature",
        error.TypeMismatch => "wrong kind of value",
        error.OutOfRange => "number out of range for the type",
        error.MissingField => "missing required field",
        error.UnknownField => "unknown field",
        error.DuplicateField => "duplicate key",
        error.UnknownVariant => "unknown name",
        error.LengthMismatch => "wrong number of elements",
        error.CapacityExceeded => "too many elements for the bounded container",
        error.ValidationFailed => "validation failed",
        error.DepthExceeded => "nesting too deep",
        error.LimitExceeded => "resource limit exceeded",
        error.OutOfMemory => "out of memory",
    };
}
