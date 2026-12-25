//! Zerial reads, writes and validates plain Zig types in several formats through one API.
//!
//! The format is always the first argument: `json`, `msgpack`, `cbor`, `zon`, `csv` or `yaml`.
//! See `schema.zig` for the options a type can declare.

const std = @import("std");
const Allocator = std.mem.Allocator;

const types = @import("types.zig");
const diagnostics = @import("diagnostics.zig");
const read_core = @import("read.zig");
const write_core = @import("write.zig");

pub const schema = @import("schema.zig");
pub const tape = @import("tape.zig");

pub const json = @import("formats/json.zig");
pub const msgpack = @import("formats/msgpack.zig");
pub const cbor = @import("formats/cbor.zig");
pub const zon = @import("formats/zon.zig");
pub const csv = @import("formats/csv.zig");
pub const yaml = @import("formats/yaml.zig");

pub const Bounded = types.Bounded;
pub const Map = types.Map;
pub const Owned = types.Owned;
pub const Limits = types.Limits;
pub const ReadOptions = types.ReadOptions;
pub const WriteOptions = types.WriteOptions;
pub const CsvOptions = types.CsvOptions;
pub const ReadError = types.ReadError;
pub const FixedReadError = types.FixedReadError;
pub const WriteError = types.WriteError;
pub const Capabilities = types.Capabilities;
pub const Diagnostics = diagnostics.Diagnostics;
pub const Issue = diagnostics.Issue;
pub const ValidateError = @import("validate.zig").Error;

/// Checks a value built in code against its constraints and rules, reporting every failure.
pub const validate = @import("validate.zig").validate;

/// Reads `T` from bytes. The result owns its memory unless `borrow_input` is set.
pub fn fromSlice(comptime F: type, comptime T: type, gpa: Allocator, input: []const u8, options: ReadOptions) ReadError!Owned(T) {
    comptime schema.assertUsable(F.caps, T, .read_owned);
    if (input.len > options.limits.max_input_bytes) {
        reportRoot(&options, error.LimitExceeded, null);
        return error.LimitExceeded;
    }
    var owned = try newOwned(T, gpa);
    errdefer owned.deinit();
    try ownedInto(F, T, &owned, input, &options, options.borrow_input);
    return owned;
}

/// Reads one document of type `T` from a stream, up to its end.
pub fn fromReader(comptime F: type, comptime T: type, gpa: Allocator, reader: *std.Io.Reader, options: ReadOptions) (ReadError || error{ReadFailed})!Owned(T) {
    comptime schema.assertUsable(F.caps, T, .read_owned);
    var owned = try newOwned(T, gpa);
    errdefer owned.deinit();
    // The limit is exclusive in allocRemaining, so ask for one more byte.
    const input = reader.allocRemaining(owned.arena.allocator(), .limited(options.limits.max_input_bytes +| 1)) catch |err| switch (err) {
        error.StreamTooLong => {
            reportRoot(&options, error.LimitExceeded, null);
            return error.LimitExceeded;
        },
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    // The input lives in the result's arena, so text can refer to it.
    try ownedInto(F, T, &owned, input, &options, true);
    return owned;
}

/// Reads `T` without heap allocation. Text refers to `input` where possible; everything else that
/// has no fixed size goes into `storage`. The result is valid while both are.
pub fn fromSliceFixed(comptime F: type, comptime T: type, input: []const u8, storage: []u8, options: ReadOptions) FixedReadError!T {
    comptime schema.assertUsable(F.caps, T, .read_fixed);
    if (input.len > options.limits.max_input_bytes) {
        reportRoot(&options, error.LimitExceeded, null);
        return error.LimitExceeded;
    }
    var fba: std.heap.FixedBufferAllocator = .init(storage);
    return run(F, T, input, fba.allocator(), &fba, &options, true) catch |err| csv.fixedError(err);
}

/// Like `fromSliceFixed` for a stream. `storage` also holds the document itself.
pub fn fromReaderFixed(comptime F: type, comptime T: type, reader: *std.Io.Reader, storage: []u8, options: ReadOptions) (FixedReadError || error{ReadFailed})!T {
    comptime schema.assertUsable(F.caps, T, .read_fixed);
    const n = try reader.readSliceShort(storage);
    if (n == storage.len) {
        if (reader.peekByte()) |_| return error.StorageTooSmall else |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => return error.ReadFailed,
        }
    }
    return fromSliceFixed(F, T, storage[0..n], storage[n..], options);
}

/// Writes `value` to a stream. Never allocates and does not flush.
pub fn write(comptime F: type, value: anytype, writer: *std.Io.Writer, options: WriteOptions) WriteError!void {
    const T = @TypeOf(value);
    comptime schema.assertUsable(F.caps, T, .write);
    if (comptime F.caps.tabular) return F.writeDocument(T, &value, writer, &options);
    var core: write_core.Core(F.Encoder) = .{
        .e = .init(writer, &options),
        .max_depth = options.max_depth,
    };
    try core.value(T, .{}, &value);
    try core.e.finish();
}

/// Writes `value` to new memory owned by the caller.
pub fn toOwnedSlice(comptime F: type, gpa: Allocator, value: anytype, options: WriteOptions) (WriteError || Allocator.Error)![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(F, value, &out.writer, options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return out.toOwnedSlice();
}

/// Reads `T` from recorded tokens. For integrations that bring their own parser.
/// Text in `items` must outlive the result unless it is copied by leaving `borrow_input` unset.
pub fn fromTape(comptime T: type, gpa: Allocator, items: []const tape.Item, options: ReadOptions) ReadError!Owned(T) {
    comptime schema.assertUsable(tape_caps, T, .read_owned);
    var owned = try newOwned(T, gpa);
    errdefer owned.deinit();
    var limited: types.LimitedAllocator = .{ .child = owned.arena.allocator(), .left = options.limits.max_alloc_bytes };
    var core: read_core.Core(tape.Decoder) = .{
        .d = .{ .items = items },
        .alloc = limited.allocator(),
        .opts = &options,
        .borrow = options.borrow_input,
    };
    owned.value = core.document(T) catch |err| return limitError(err, &limited);
    return owned;
}

const tape_caps: Capabilities = .{ .name = "tape", .native_bytes = true };

fn newOwned(comptime T: type, gpa: Allocator) Allocator.Error!Owned(T) {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    return .{ .arena = arena, .value = undefined };
}

fn ownedInto(comptime F: type, comptime T: type, owned: *Owned(T), input: []const u8, options: *const ReadOptions, borrow: bool) ReadError!void {
    var limited: types.LimitedAllocator = .{
        .child = owned.arena.allocator(),
        .left = options.limits.max_alloc_bytes,
    };
    owned.value = run(F, T, input, limited.allocator(), null, options, borrow) catch |err| return limitError(err, &limited);
}

fn limitError(err: ReadError, limited: *const types.LimitedAllocator) ReadError {
    return if (err == error.OutOfMemory and limited.hit) error.LimitExceeded else err;
}

fn reportRoot(options: *const ReadOptions, err: ReadError, offset: ?usize) void {
    if (options.diagnostics) |d| d.add(&.{}, err, diagnostics.describe(err), offset);
}

fn run(
    comptime F: type,
    comptime T: type,
    input: []const u8,
    alloc: Allocator,
    fba: ?*std.heap.FixedBufferAllocator,
    options: *const ReadOptions,
    borrow: bool,
) ReadError!T {
    var error_offset: usize = 0;
    const columns = comptime if (F.caps.tabular) switch (schema.kind(T)) {
        .slice, .array, .bounded => |C| schema.leaves(C).len,
        else => 0,
    } else 0;
    const decoder = F.Decoder.init(input, .{
        .alloc = alloc,
        .opts = options,
        .expand_aliases = fba == null,
        .columns = columns,
        .error_offset = &error_offset,
    }) catch |err| {
        reportRoot(options, err, error_offset);
        return err;
    };
    var core: read_core.Core(F.Decoder) = .{
        .d = decoder,
        .alloc = alloc,
        .fba = fba,
        .opts = options,
        .borrow = borrow,
    };
    return core.document(T);
}

test {
    _ = @import("validate.zig");
}
