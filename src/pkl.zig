//! Loads Apple Pkl modules into Zig types, with the same schema and validation as other formats.
//!
//! Evaluation runs the `pkl` executable through pkl-zig, so this always allocates and cannot write
//! Pkl. A Pkl module can read files and environment variables: restrict `Options.evaluator`
//! before evaluating modules you do not trust.

const std = @import("std");
const zerial = @import("zerial");
const pkl = @import("pkl");
const Item = zerial.tape.Item;

pub const Duration = pkl.Duration;
pub const DataSize = pkl.DataSize;
pub const EvaluatorOptions = pkl.Options;

pub const Source = union(enum) {
    /// Pkl source code.
    text: []const u8,
    /// A file path, absolute or relative to the working directory.
    path: []const u8,
    /// Any module URI, such as `package://...`.
    uri: []const u8,
};

pub const Options = struct {
    read: zerial.ReadOptions = .{},
    evaluator: EvaluatorOptions = .{},
    /// Evaluate this expression inside the module instead of the whole module.
    expression: ?[]const u8 = null,
    /// Receives Pkl's own message when evaluation fails.
    evaluation_log: ?*std.Io.Writer = null,
};

pub const Error = zerial.ReadError || error{
    /// The `pkl` executable could not be started.
    EvaluatorUnavailable,
    /// Pkl rejected the module. See `Options.evaluation_log`.
    EvaluationFailed,
    /// Communication with the evaluator failed.
    EvaluatorFailed,
};

/// Evaluates a module and reads the result as `T`.
pub fn load(
    comptime T: type,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    source: Source,
    options: Options,
) Error!zerial.Owned(T) {
    // Everything pkl-zig allocates is temporary.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const temp = arena.allocator();

    var manager = pkl.Manager.open(temp, io, environ, options.evaluator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.EvaluatorUnavailable,
    };
    defer manager.deinit();
    var evaluator = manager.evaluator(options.evaluator) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.EvaluatorFailed,
    };
    defer evaluator.deinit();

    const module = switch (source) {
        .text => |code| pkl.textSource(code),
        .uri => |uri| pkl.uriSource(uri),
        .path => |path| pkl.uriSource(pkl.fileUri(temp, io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.EvaluatorFailed,
        }),
    };

    const decoded = (if (options.expression) |expression|
        evaluator.evaluateExpression(module, expression)
    else
        evaluator.evaluateModule(module)) catch |err| {
        if (options.evaluation_log) |log| log.writeAll(evaluator.diagnostic()) catch {};
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Evaluation => error.EvaluationFailed,
            error.Binding, error.Closed => error.EvaluatorFailed,
        };
    };

    var items: std.ArrayList(Item) = .empty;
    try record(temp, &items, decoded.value, options.read.limits.max_depth +| 1);
    // `decoded` is released with the arena, so text must be copied.
    var read = options.read;
    read.borrow_input = false;
    return zerial.fromTape(T, gpa, items.items, read);
}

fn record(gpa: std.mem.Allocator, out: *std.ArrayList(Item), v: pkl.Value, depth: usize) Error!void {
    if (depth == 0) return error.DepthExceeded;
    switch (v) {
        .null => try out.append(gpa, .{ .tok = .null }),
        .boolean => |b| try out.append(gpa, .{ .tok = .{ .bool = b } }),
        .int => |i| try out.append(gpa, .{ .tok = .{ .int = i } }),
        .float => |f| try out.append(gpa, .{ .tok = .{ .float = f } }),
        .string, .regex => |s| try text(gpa, out, s),
        .bytes => |s| try out.append(gpa, .{ .tok = .{ .bytes = s } }),
        .list, .set => |values| try list(gpa, out, values, depth),
        .pair => |pair| try list(gpa, out, &.{ pair.first, pair.second }, depth),
        .int_seq => |seq| {
            try out.append(gpa, .{ .tok = .seq });
            var it = seq.iterator();
            while (it.next()) |i| {
                // A short expression can describe billions of integers.
                if (out.items.len >= 1 << 24) return error.LimitExceeded;
                try out.append(gpa, .{ .tok = .{ .int = i } });
            }
            try out.append(gpa, .{ .tok = .end });
        },
        .map => |entries| {
            try out.append(gpa, .{ .tok = .map });
            for (entries) |entry| try pairOf(gpa, out, entry, depth);
            try out.append(gpa, .{ .tok = .end });
        },
        // Units keep durations and sizes from being mistaken for plain numbers.
        inline .duration, .data_size => |quantity| {
            try out.append(gpa, .{ .tok = .map });
            try text(gpa, out, "value");
            try out.append(gpa, .{ .tok = .{ .float = quantity.value } });
            try text(gpa, out, "unit");
            try text(gpa, out, @tagName(quantity.unit));
            try out.append(gpa, .{ .tok = .end });
        },
        .object => |object| {
            // A Listing arrives as an object with elements only.
            const is_list = object.elements.len > 0 and object.properties.count() == 0 and object.entries.len == 0;
            if (is_list) return list(gpa, out, object.elements, depth);
            if (object.elements.len > 0) return error.UnsupportedFeature; // properties mixed with elements
            const empty_listing = std.mem.eql(u8, object.class_name, "Listing");
            try out.append(gpa, .{ .tok = if (empty_listing) .seq else .map });
            var it = object.properties.iterator();
            while (it.next()) |entry| {
                try text(gpa, out, entry.key_ptr.*);
                try record(gpa, out, entry.value_ptr.*, depth - 1);
            }
            for (object.entries) |entry| try pairOf(gpa, out, entry, depth);
            try out.append(gpa, .{ .tok = .end });
        },
        .class_ref, .type_alias => try out.append(gpa, .{ .tok = .{ .other = "class reference" } }),
    }
}

fn text(gpa: std.mem.Allocator, out: *std.ArrayList(Item), s: []const u8) Error!void {
    try out.append(gpa, .{ .tok = .{ .string = .{ .raw = s } } });
}

fn list(gpa: std.mem.Allocator, out: *std.ArrayList(Item), values: []const pkl.Value, depth: usize) Error!void {
    try out.append(gpa, .{ .tok = .seq });
    for (values) |v| try record(gpa, out, v, depth - 1);
    try out.append(gpa, .{ .tok = .end });
}

fn pairOf(gpa: std.mem.Allocator, out: *std.ArrayList(Item), entry: pkl.Entry, depth: usize) Error!void {
    if (entry.key != .string) return error.UnsupportedFeature;
    try text(gpa, out, entry.key.string);
    try record(gpa, out, entry.value, depth - 1);
}
