//! Compile-time view of user types: names, options and suitability for a format.
//!
//! A type customises its mapping with a `pub const zerial_schema = .{ ... }` declaration:
//!   rename_all      .camel_case, .pascal_case, .kebab_case, .screaming_snake_case
//!   unknown_fields  .ignore or .reject, overriding the read option
//!   tag             unions: .external, .untagged, .{ .internal = "type" },
//!                   .{ .adjacent = .{ .tag = "t", .content = "c" } }
//!   validate        fn (T) ?[]const u8, returning a message when the value is invalid
//!   with            a codec, see below
//!   fields          per-field options, see `field_options`
//!
//! A codec is a type with `Repr`, `read(Repr) !T` and `write(T) Repr`.

const std = @import("std");
const types = @import("types.zig");

pub const RenameRule = enum { none, camel_case, pascal_case, kebab_case, screaming_snake_case };
/// Text encoding for byte fields. Formats with native bytes ignore it.
pub const BytesEncoding = enum { native, base64, hex };
pub const TextFormat = enum { email, uuid, uri, hostname, ipv4, date, date_time };

const type_options = [_][]const u8{ "rename_all", "unknown_fields", "tag", "validate", "with", "fields" };
const constraint_options = [_][]const u8{ "min", "max", "min_len", "max_len", "one_of", "format", "items", "check" };
const field_options = [_][]const u8{ "rename", "aliases", "skip", "flatten", "omit_null", "bytes", "with" } ++ constraint_options;

pub fn has(comptime o: anytype, comptime name: []const u8) bool {
    return @hasField(@TypeOf(o), name);
}

fn hasSchema(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => @hasDecl(T, "zerial_schema"),
        else => false,
    };
}

/// The raw schema literal of `T`, or an empty one.
pub inline fn of(comptime T: type) if (hasSchema(T)) @TypeOf(T.zerial_schema) else @TypeOf(.{}) {
    return if (comptime hasSchema(T)) T.zerial_schema else .{};
}

fn FieldOptions(comptime T: type, comptime name: []const u8) type {
    if (hasSchema(T) and has(T.zerial_schema, "fields") and has(T.zerial_schema.fields, name))
        return @TypeOf(@field(T.zerial_schema.fields, name));
    return @TypeOf(.{});
}

/// The raw options literal of one field, or an empty one.
pub inline fn fieldOptions(comptime T: type, comptime name: []const u8) FieldOptions(T, name) {
    return comptime if (FieldOptions(T, name) == @TypeOf(.{})) .{} else @field(T.zerial_schema.fields, name);
}

fn ItemOptions(comptime o: anytype) type {
    return if (has(o, "items")) @TypeOf(o.items) else @TypeOf(.{});
}

/// Options applying to each element of a container.
pub inline fn itemOptions(comptime o: anytype) ItemOptions(o) {
    return comptime if (has(o, "items")) o.items else .{};
}

fn flag(comptime o: anytype, comptime name: []const u8) bool {
    return if (has(o, name)) @field(o, name) else false;
}

/// The codec for a value of type `T` with field options `o`, if any.
pub fn codec(comptime T: type, comptime o: anytype) ?type {
    if (has(o, "with")) return if (@typeInfo(T) == .optional) null else o.with;
    const s = of(T);
    return if (has(s, "with")) s.with else null;
}

/// The external name of a field, enum tag or union variant.
pub fn keyOf(comptime T: type, comptime name: []const u8) []const u8 {
    comptime {
        const o = fieldOptions(T, name);
        if (has(o, "rename")) return o.rename;
        const s = of(T);
        if (!has(s, "rename_all")) return name;
        return rename(s.rename_all, name);
    }
}

pub fn aliasesOf(comptime T: type, comptime name: []const u8) []const []const u8 {
    comptime {
        const o = fieldOptions(T, name);
        if (!has(o, "aliases")) return &.{};
        var out: []const []const u8 = &.{};
        for (o.aliases) |a| out = out ++ [_][]const u8{a};
        return out;
    }
}

fn rename(comptime rule: RenameRule, comptime name: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        var upper = rule == .pascal_case;
        for (name) |c| {
            switch (rule) {
                .none => out = out ++ [_]u8{c},
                .kebab_case => out = out ++ [_]u8{if (c == '_') '-' else c},
                .screaming_snake_case => out = out ++ [_]u8{std.ascii.toUpper(c)},
                .camel_case, .pascal_case => if (c == '_') {
                    upper = true;
                } else {
                    out = out ++ [_]u8{if (upper) std.ascii.toUpper(c) else c};
                    upper = false;
                },
            }
        }
        return out;
    }
}

/// A field as it appears in the document, after flattening.
pub const Leaf = struct {
    /// Field names leading from the outer struct to this field.
    path: []const []const u8,
    key: []const u8,
    aliases: []const []const u8,
    Owner: type,
    name: []const u8,
    T: type,
    omit_null: bool,

    pub inline fn options(comptime self: Leaf) FieldOptions(self.Owner, self.name) {
        return comptime fieldOptions(self.Owner, self.name);
    }

    pub fn default(comptime self: Leaf) ?self.T {
        return comptime defaultOf(self.Owner, self.name);
    }

    pub fn get(comptime self: Leaf, root: anytype) self.T {
        return getPath(self.T, self.path, root);
    }

    pub fn set(comptime self: Leaf, root: anytype, v: self.T) void {
        setPath(self.path, root, v);
    }
};

fn getPath(comptime V: type, comptime path: []const []const u8, root: anytype) V {
    if (path.len == 1) return @field(root, path[0]);
    return getPath(V, path[1..], @field(root, path[0]));
}

fn setPath(comptime path: []const []const u8, root: anytype, v: anytype) void {
    if (path.len == 1) {
        @field(root, path[0]) = v;
    } else {
        setPath(path[1..], &@field(root, path[0]), v);
    }
}

fn defaultOf(comptime T: type, comptime name: []const u8) ?@FieldType(T, name) {
    for (@typeInfo(T).@"struct".fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.defaultValue();
    }
    unreachable;
}

fn collect(comptime T: type, comptime prefix: []const []const u8, comptime skipped: bool) []const Leaf {
    comptime {
        var out: []const Leaf = &.{};
        for (@typeInfo(T).@"struct".fields) |f| {
            const o = fieldOptions(T, f.name);
            const path = prefix ++ [_][]const u8{f.name};
            if (flag(o, "flatten")) {
                out = out ++ collect(f.type, path, skipped);
            } else if (flag(o, "skip") == skipped) {
                out = out ++ [_]Leaf{.{
                    .path = path,
                    .key = keyOf(T, f.name),
                    .aliases = aliasesOf(T, f.name),
                    .Owner = T,
                    .name = f.name,
                    .T = f.type,
                    .omit_null = flag(o, "omit_null"),
                }};
            }
        }
        return out;
    }
}

/// Fields present in the document, with flattened structs expanded.
pub fn leaves(comptime T: type) []const Leaf {
    @setEvalBranchQuota(1_000_000);
    return collect(T, &.{}, false);
}

/// Fields marked `skip`, which always take their default when reading.
pub fn skippedLeaves(comptime T: type) []const Leaf {
    @setEvalBranchQuota(1_000_000);
    return collect(T, &.{}, true);
}

pub const Tagging = union(enum) {
    external,
    untagged,
    internal: []const u8,
    adjacent: struct { tag: []const u8, content: []const u8 },
};

pub fn tagging(comptime U: type) Tagging {
    comptime {
        const s = of(U);
        if (!has(s, "tag")) return .external;
        if (@TypeOf(s.tag) == @TypeOf(.enum_literal)) return s.tag;
        if (has(s.tag, "internal")) return .{ .internal = s.tag.internal };
        return .{ .adjacent = .{ .tag = s.tag.adjacent.tag, .content = s.tag.adjacent.content } };
    }
}

/// How the core treats a type, independent of any format.
pub const Kind = union(enum) {
    bool,
    int,
    float,
    @"enum",
    optional: type,
    /// `[]const u8` and friends, `[N]u8`, `Bounded(u8, N)`.
    text,
    array: type,
    slice: type,
    bounded: type,
    pointer: type,
    /// `zerial.Map(V)`
    map: type,
    /// A standard library string hash map.
    hash_map: type,
    tuple,
    record,
    @"union",
    unsupported: []const u8,
};

fn isStdStringMap(comptime T: type) bool {
    if (!@hasDecl(T, "KV")) return false;
    if (@FieldType(T.KV, "key") != []const u8) return false;
    const V = @FieldType(T.KV, "value");
    return T == std.array_hash_map.String(V) or T == std.StringHashMapUnmanaged(V);
}

pub fn kind(comptime T: type) Kind {
    comptime {
        return switch (@typeInfo(T)) {
            .bool => .bool,
            .int => .int,
            .float => .float,
            .@"enum" => .@"enum",
            .optional => |i| .{ .optional = i.child },
            .array => |i| if (i.child == u8) .text else .{ .array = i.child },
            .pointer => |i| switch (i.size) {
                .slice => if (i.child == u8) .text else .{ .slice = i.child },
                .one => .{ .pointer = i.child },
                else => .{ .unsupported = "many-item and C pointers have no known length" },
            },
            .@"struct" => |i| b: {
                if (i.is_tuple) break :b .tuple;
                if (@hasDecl(T, "zerial_bounded_item"))
                    break :b if (T.zerial_bounded_item == u8) .text else .{ .bounded = T.zerial_bounded_item };
                if (@hasDecl(T, "zerial_map_value")) break :b .{ .map = T.zerial_map_value };
                if (isStdStringMap(T)) break :b .{ .hash_map = @FieldType(T.KV, "value") };
                break :b .record;
            },
            .@"union" => |i| if (i.tag_type == null)
                .{ .unsupported = "untagged Zig unions do not record which field is active; use union(enum)" }
            else
                .@"union",
            else => .{ .unsupported = "this kind of type cannot be serialized" },
        };
    }
}

pub fn isBounded(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "zerial_bounded_item");
}

pub const Use = enum { read_owned, read_fixed, write };

/// Rejects `T` with a compile error if `format` cannot carry it for this use.
pub fn assertUsable(comptime caps: types.Capabilities, comptime T: type, comptime use: Use) void {
    comptime {
        if (problem(caps, T, use)) |message| @compileError("zerial: " ++ message);
    }
}

/// Explains why `T` cannot be used, or returns null. Separate from `assertUsable` for testing.
pub fn problem(comptime caps: types.Capabilities, comptime T: type, comptime use: Use) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        if (caps.tabular) return tableProblem(caps, T, use);
        var visited: []const type = &.{};
        return walk(caps, T, .{}, use, @typeName(T), &visited);
    }
}

fn tableProblem(comptime caps: types.Capabilities, comptime T: type, comptime use: Use) ?[]const u8 {
    const Row = switch (kind(T)) {
        .slice, .array, .bounded => |C| C,
        else => return @typeName(T) ++ ": " ++ caps.name ++ " holds a list of records, such as []const Record",
    };
    return rowProblem(caps, Row, use);
}

/// Same as `problem` for a single CSV record type.
pub fn rowProblem(comptime caps: types.Capabilities, comptime Row: type, comptime use: Use) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(10_000_000);
        if (kind(Row) != .record) return @typeName(Row) ++ ": " ++ caps.name ++ " records must be structs";
        var visited: []const type = &.{};
        if (walk(caps, Row, .{}, use, @typeName(Row), &visited)) |p| return p;
        if (leaves(Row).len == 0) return @typeName(Row) ++ ": " ++ caps.name ++ " records need at least one column";
        for (leaves(Row)) |leaf| {
            if (!isCell(leaf.T, leaf.options()))
                return @typeName(Row) ++ "." ++ leaf.name ++ ": " ++ caps.name ++ " cannot hold nested values";
        }
        return null;
    }
}

fn isCell(comptime T: type, comptime o: anytype) bool {
    if (codec(T, o)) |C| return isCell(C.Repr, .{});
    return switch (kind(T)) {
        .bool, .int, .float, .@"enum", .text => true,
        .optional => |C| kind(C) != .optional and isCell(C, o),
        else => false,
    };
}

fn contains(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn walk(
    comptime caps: types.Capabilities,
    comptime T: type,
    comptime o: anytype,
    comptime use: Use,
    comptime where: []const u8,
    comptime visited: *[]const type,
) ?[]const u8 {
    if (optionProblem(caps, T, o, where)) |p| return p;
    if (codec(T, o)) |C| {
        for (.{ "Repr", "read", "write" }) |d| {
            if (!@hasDecl(C, d)) return where ++ ": codec " ++ @typeName(C) ++ " must declare " ++ d;
        }
        return walk(caps, C.Repr, .{}, use, where, visited);
    }
    switch (kind(T)) {
        .unsupported => |why| return where ++ ": " ++ @typeName(T) ++ ": " ++ why,
        .bool, .int, .float, .text => return null,
        .optional => |C| {
            if (@typeInfo(C) == .optional) return where ++ ": nested optionals are ambiguous";
            return walk(caps, C, o, use, where, visited);
        },
        .array, .slice, .bounded => |C| return walk(caps, C, itemOptions(o), use, where ++ "[]", visited),
        .pointer => |C| return walk(caps, C, o, use, where, visited),
        .map => |C| return walk(caps, C, itemOptions(o), use, where ++ "[]", visited),
        .hash_map => |C| {
            if (use == .read_fixed)
                return where ++ ": hash maps need an allocator; use zerial.Map on the fixed path";
            return walk(caps, C, itemOptions(o), use, where ++ "[]", visited);
        },
        .@"enum", .tuple, .record, .@"union" => {},
    }

    for (visited.*) |V| {
        if (V == T) return null;
    }
    visited.* = visited.* ++ [_]type{T};

    const s = of(T);
    for (@typeInfo(@TypeOf(s)).@"struct".fields) |f| {
        if (!contains(&type_options, f.name))
            return @typeName(T) ++ ": unknown zerial_schema option '" ++ f.name ++ "'";
    }
    if (has(s, "fields")) {
        for (@typeInfo(@TypeOf(s.fields)).@"struct".fields) |f| {
            if (!@hasField(T, f.name))
                return @typeName(T) ++ ": zerial_schema.fields names unknown field '" ++ f.name ++ "'";
            for (@typeInfo(f.type).@"struct".fields) |opt| {
                if (!contains(&field_options, opt.name))
                    return @typeName(T) ++ "." ++ f.name ++ ": unknown option '" ++ opt.name ++ "'";
            }
        }
    }

    switch (@typeInfo(T)) {
        .@"enum" => {},
        .@"struct" => |info| {
            for (info.fields) |f| {
                const fo = fieldOptions(T, f.name);
                const here = where ++ "." ++ f.name;
                if (f.is_comptime and use != .write) return here ++ ": comptime fields cannot be read";
                if (flag(fo, "skip")) {
                    if (use != .write and f.defaultValue() == null) return here ++ ": skipped fields need a default value";
                    continue;
                }
                if (flag(fo, "omit_null")) {
                    if (@typeInfo(f.type) != .optional) return here ++ ": omit_null needs an optional";
                    if (use != .write and f.defaultValue() == null) return here ++ ": omit_null needs a default value";
                }
                if (flag(fo, "flatten")) {
                    if (kind(f.type) != .record or codec(f.type, fo) != null)
                        return here ++ ": only plain structs can be flattened";
                    if (contains_type(visited.*, f.type) and hasSelf(f.type, f.type))
                        return here ++ ": recursive types cannot be flattened";
                }
                if (walk(caps, f.type, fo, use, here, visited)) |p| return p;
            }
            if (!info.is_tuple) {
                const all = leaves(T);
                var names: []const []const u8 = &.{};
                for (all) |leaf| {
                    for ([_][]const u8{leaf.key} ++ leaf.aliases) |n| {
                        if (contains(names, n)) return where ++ ": two fields share the name '" ++ n ++ "'";
                        names = names ++ [_][]const u8{n};
                    }
                }
            }
        },
        .@"union" => |info| {
            for (info.fields) |f| {
                const here = where ++ "." ++ f.name;
                if (tagging(T) == .internal and f.type != void) {
                    if (kind(f.type) != .record or codec(f.type, fieldOptions(T, f.name)) != null)
                        return here ++ ": internally tagged variants must be structs or void";
                    for (leaves(f.type)) |leaf| {
                        if (std.mem.eql(u8, leaf.key, tagging(T).internal))
                            return here ++ ": field '" ++ leaf.key ++ "' collides with the union tag";
                    }
                }
                if (f.type == void) continue;
                if (walk(caps, f.type, fieldOptions(T, f.name), use, here, visited)) |p| return p;
            }
        },
        else => unreachable,
    }
    return null;
}

fn contains_type(comptime list: []const type, comptime T: type) bool {
    for (list) |V| {
        if (V == T) return true;
    }
    return false;
}

/// Whether flattening `T` would reach `Target` again.
fn hasSelf(comptime T: type, comptime Target: type) bool {
    for (@typeInfo(T).@"struct".fields) |f| {
        if (!flag(fieldOptions(T, f.name), "flatten")) continue;
        if (f.type == Target or hasSelf(f.type, Target)) return true;
    }
    return false;
}

fn Payload(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |i| Payload(i.child),
        else => T,
    };
}

fn optionProblem(comptime caps: types.Capabilities, comptime T: type, comptime o: anytype, comptime where: []const u8) ?[]const u8 {
    const P = Payload(T);
    const k = kind(P);
    const numeric = k == .int or k == .float;
    const sized = switch (k) {
        .text, .array, .slice, .bounded, .map, .hash_map => true,
        else => false,
    };
    for (@typeInfo(@TypeOf(o)).@"struct".fields) |f| {
        if (!contains(&field_options, f.name)) return where ++ ": unknown option '" ++ f.name ++ "'";
    }
    if ((has(o, "min") or has(o, "max")) and !numeric) return where ++ ": min and max apply to numbers";
    if ((has(o, "min_len") or has(o, "max_len")) and !sized) return where ++ ": min_len and max_len apply to text and containers";
    if (has(o, "items") and (!sized or k == .text)) return where ++ ": items applies to containers";
    if (has(o, "format") and (k != .text or has(o, "bytes"))) return where ++ ": format applies to text";
    if (has(o, "one_of") and !(numeric or k == .text or k == .@"enum")) return where ++ ": one_of applies to scalars";
    if (has(o, "bytes")) {
        if (k != .text) return where ++ ": bytes applies to []const u8, [N]u8 and Bounded(u8, N)";
        if (!caps.native_bytes and o.bytes == .native)
            return where ++ ": " ++ caps.name ++ " has no byte strings; choose .base64 or .hex";
    }
    return null;
}
