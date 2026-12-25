//! Runs one public conformance suite: `conformance <json|yaml|cbor|msgpack> <directory>`.
//! Inputs using documented unsupported features are counted as excluded, never as passed.

const std = @import("std");
const z = @import("zerial");
const Io = std.Io;

const Any = @import("any.zig").Any;

/// Reads anything without interpreting it.
const Ignore = struct { zerial_conformance_unused: u8 = 0 };

const Tally = struct { passed: usize = 0, excluded: usize = 0, failed: usize = 0 };
var tally: Tally = .{};

fn pass() void {
    tally.passed += 1;
}

fn exclude(name: []const u8, why: []const u8) void {
    tally.excluded += 1;
    std.debug.print("  excluded {s}: {s}\n", .{ name, why });
}

fn fail(name: []const u8, why: []const u8) void {
    tally.failed += 1;
    std.debug.print("  FAILED {s}: {s}\n", .{ name, why });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const suite = args[1];
    const dir = try Io.Dir.cwd().openDir(init.io, args[2], .{ .iterate = true });
    if (std.mem.eql(u8, suite, "json")) try runJson(gpa, init.io, dir);
    if (std.mem.eql(u8, suite, "yaml")) try runYaml(gpa, init.io, dir);
    if (std.mem.eql(u8, suite, "cbor")) try runCbor(gpa, init.io, dir);
    if (std.mem.eql(u8, suite, "msgpack")) try runMsgpack(gpa, init.io, dir);
    std.debug.print("{s}: {d} passed, {d} excluded, {d} failed\n", .{ suite, tally.passed, tally.excluded, tally.failed });
    if (tally.failed > 0 or tally.passed == 0) std.process.exit(1);
}

fn readFile(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8) !?[]u8 {
    return dir.readFileAlloc(io, path, gpa, .limited(16 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn runJson(gpa: std.mem.Allocator, io: Io, root: Io.Dir) !void {
    const dir = try root.openDir(io, "test_parsing", .{ .iterate = true });
    var it = dir.iterate();
    while (try it.next(io)) |file| {
        if (!std.mem.endsWith(u8, file.name, ".json")) continue;
        const text = (try readFile(gpa, io, dir, file.name)).?;
        const result = z.fromSlice(z.json, Any, gpa, text, .{ .duplicate_keys = .use_last });
        switch (file.name[0]) {
            'y' => if (result) |_| pass() else |err| fail(file.name, @errorName(err)),
            'n' => if (result) |_| fail(file.name, "accepted") else |_| pass(),
            else => pass(), // either outcome is allowed; the point is not crashing
        }
    }
}

fn runYaml(gpa: std.mem.Allocator, io: Io, root: Io.Dir) !void {
    var walker = try root.walk(gpa);
    while (try walker.next(io)) |file| {
        if (!std.mem.eql(u8, file.basename, "in.yaml")) continue;
        const name = try gpa.dupe(u8, std.fs.path.dirname(file.path) orelse continue);
        // `name/` and `tags/` hold links to the same cases.
        if (std.mem.startsWith(u8, name, "name") or std.mem.startsWith(u8, name, "tags")) continue;
        const text = (try readFile(gpa, io, root, file.path)).?;
        const wants_error = try readFile(gpa, io, root, try std.fs.path.join(gpa, &.{ name, "error" })) != null;
        const json = try readFile(gpa, io, root, try std.fs.path.join(gpa, &.{ name, "in.json" }));
        const result = z.fromSlice(z.yaml, Any, gpa, text, .{ .duplicate_keys = .use_last });
        if (wants_error) {
            if (result) |_| fail(name, "accepted invalid input") else |_| pass();
            continue;
        }
        const value = result catch |err| {
            switch (err) {
                error.UnsupportedFeature => exclude(name, "custom tag, %TAG or several documents"),
                error.UnknownVariant => if (hasOddKey(gpa, text))
                    exclude(name, "null or container as a key")
                else
                    fail(name, @errorName(err)),
                else => fail(name, @errorName(err)),
            }
            continue;
        };
        const expected_text = json orelse {
            pass();
            continue;
        };
        if (std.mem.trim(u8, expected_text, " \n").len == 0) {
            if (value.value == .nil) pass() else fail(name, "expected an empty document");
            continue;
        }
        const expected = z.fromSlice(z.json, Any, gpa, expected_text, .{ .duplicate_keys = .use_last }) catch |err| {
            fail(name, @errorName(err));
            continue;
        };
        if (value.value.eql(expected.value)) pass() else fail(name, "different value");
    }
}

/// Whether a YAML document really has a key that is not text, a number or a boolean.
fn hasOddKey(gpa: std.mem.Allocator, text: []const u8) bool {
    var offset: usize = 0;
    const opts: z.ReadOptions = .{};
    const d = z.yaml.Decoder.init(text, .{ .alloc = gpa, .opts = &opts, .expand_aliases = true, .error_offset = &offset }) catch return false;
    var i: usize = 0;
    return oddKeyIn(d.tape.items, &i);
}

fn oddKeyIn(items: []const z.tape.Item, i: *usize) bool {
    const tok = items[i.*].tok;
    i.* += 1;
    if (tok != .seq and tok != .map) return false;
    var odd = false;
    var is_key = tok == .map;
    while (items[i.*].tok != .end) {
        if (is_key) switch (items[i.*].tok) {
            .null, .seq, .map, .float => odd = true,
            else => {},
        };
        if (oddKeyIn(items, i)) odd = true;
        if (tok == .map) is_key = !is_key;
    }
    i.* += 1;
    return odd;
}

fn wellFormed(comptime F: type, gpa: std.mem.Allocator, prefix: []const u8, bytes: []const u8) bool {
    const whole = std.mem.concat(gpa, u8, &.{ prefix, bytes }) catch return false;
    _ = z.fromSlice(F, Ignore, gpa, whole, .{}) catch return false;
    return true;
}

fn runCbor(gpa: std.mem.Allocator, io: Io, root: Io.Dir) !void {
    const Case = struct { hex: []const u8, decoded: ?Any = null, diagnostic: ?[]const u8 = null };
    const text = (try readFile(gpa, io, root, "appendix_a.json")).?;
    const cases = try z.fromSlice(z.json, []const Case, gpa, text, .{});
    for (cases.value) |case| {
        if (std.mem.eql(u8, case.hex, "f818")) {
            exclude(case.hex, "two-byte simple value below 32, forbidden since RFC 8949");
            continue;
        }
        const bytes = try std.fmt.hexToBytes(try gpa.alloc(u8, case.hex.len / 2), case.hex);
        // {"x": value}
        if (!wellFormed(z.cbor, gpa, "\xa1\x61x", bytes)) {
            fail(case.hex, "not accepted");
            continue;
        }
        const expected = case.decoded orelse {
            pass();
            continue;
        };
        const v = z.fromSlice(z.cbor, Any, gpa, bytes, .{}) catch |err| {
            if (err == error.UnknownVariant) exclude(case.hex, "non-text key or integer beyond i64") else fail(case.hex, @errorName(err));
            continue;
        };
        if (v.value.eql(expected)) pass() else fail(case.hex, "different value");
    }
}

fn runMsgpack(gpa: std.mem.Allocator, io: Io, root: Io.Dir) !void {
    const Case = struct {
        msgpack: []const []const u8,
        nil: ?Any = null,
        bool: ?Any = null,
        number: ?Any = null,
        string: ?Any = null,
        array: ?Any = null,
        map: ?Any = null,
    };
    const text = (try readFile(gpa, io, root, "dist/msgpack-test-suite.json")).?;
    const groups = try z.fromSlice(z.json, z.Map([]const Case), gpa, text, .{});
    for (groups.value.entries) |group| for (group.value) |case| for (case.msgpack) |dashed| {
        const hex = try std.mem.replaceOwned(u8, gpa, dashed, "-", "");
        const bytes = try std.fmt.hexToBytes(try gpa.alloc(u8, hex.len / 2), hex);
        if (!wellFormed(z.msgpack, gpa, "\x81\xa1x", bytes)) {
            fail(dashed, "not accepted");
            continue;
        }
        const expected = case.number orelse case.string orelse case.array orelse case.map orelse case.bool orelse {
            pass();
            continue;
        };
        const v = z.fromSlice(z.msgpack, Any, gpa, bytes, .{}) catch |err| {
            fail(dashed, @errorName(err));
            continue;
        };
        if (v.value.eql(expected)) pass() else fail(dashed, "different value");
    };
}
