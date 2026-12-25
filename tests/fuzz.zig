//! Mutation fuzzing. The test suite runs a short pass; `zig build fuzz -- <seconds>` runs longer,
//! with one process per format. (The fuzzer built into Zig 0.16.0 does not compile.)

const std = @import("std");
const z = @import("zerial");
const Any = @import("any.zig").Any;

const Typed = struct {
    a: ?u8 = null,
    b: []const u8 = "",
    c: []const f32 = &.{},
    d: z.Map(i64) = .{},
    e: union(enum) { x: u8, y } = .y,
    f: z.Bounded(u8, 4) = .{},
};

const Row = struct { a: ?u8, b: []const u8, c: f32 = 0 };

const samples = [_]Any{
    .nil,
    .{ .list = &.{ .{ .int = -129 }, .{ .float = 1.5e-9 }, .{ .boolean = true }, .{ .text = "é\n\"\\ x: # -" }, .{ .list = &.{} } } },
    .{ .object = .{ .entries = &.{
        .{ .key = "a", .value = .{ .int = 7 } },
        .{ .key = "b", .value = .{ .text = "hello" } },
        .{ .key = "c", .value = .{ .list = &.{ .{ .float = 1.5 }, .{ .int = 70000 } } } },
        .{ .key = "d", .value = .{ .object = .{ .entries = &.{.{ .key = "k", .value = .{ .int = 1 } }} } } },
        .{ .key = "e", .value = .{ .object = .{ .entries = &.{.{ .key = "x", .value = .{ .int = 3 } }} } } },
        .{ .key = "f", .value = .{ .text = "\t\u{2028}" } },
    } } },
};

/// Fragments that matter to at least one grammar.
const fragments = [_][]const u8{
    "{",     "}",    "[",       "]",            ",",    ":",     ": ",     "\"",                   "'",            "\\",       "\\u12",         "\\ud800", "\n",
    "\r\n",  "\t",   "  ",      "- ",           "? ",   "#",     " #",     "|\n",                  ">-\n",         "|+2\n",    "&a ",           "*a",      "!!str ",
    "---\n", "...",  "%YAML 1", ".{",           ".",    ".a = ", "@\"a\"", "\\\\x\n",              "0x",           "1e9",      "-",             "nan",     ".inf",
    "null",  "true", "\xff",    "\x9f",         "\xbf", "\x7f",  "\xc7",   "\xdf\xff\xff\xff\xff", "\xdb\x00\x00", "\xc2\x41", "\x5f\x41a\xff", "\"\"",    "\u{feff}",
    "'a': ", "<<: ", "\x00",    "\xe2\x80\xa8",
};

fn mutate(random: std.Random, buf: []u8, len: usize) usize {
    var n = len;
    for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
        const at = random.uintAtMost(usize, n);
        switch (random.uintLessThan(u8, 6)) {
            0 => if (at < n) {
                buf[at] = random.int(u8);
            },
            1 => if (at < n) {
                buf[at] ^= @as(u8, 1) << random.int(u3);
            },
            2 => { // delete a run
                const count = @min(random.uintAtMost(usize, 8), n - at);
                std.mem.copyForwards(u8, buf[at .. n - count], buf[at + count .. n]);
                n -= count;
            },
            3 => { // repeat a run
                const count = @min(random.uintAtMost(usize, 24), n - at, buf.len - n);
                std.mem.copyBackwards(u8, buf[at + count .. n + count], buf[at..n]);
                n += count;
            },
            else => {
                const piece = fragments[random.uintLessThan(usize, fragments.len)];
                if (n + piece.len > buf.len) continue;
                std.mem.copyBackwards(u8, buf[at + piece.len .. n + piece.len], buf[at..n]);
                @memcpy(buf[at..][0..piece.len], piece);
                n += piece.len;
            },
        }
    }
    return n;
}

fn check(comptime F: type, gpa: std.mem.Allocator, input: []const u8) !void {
    var storage: [8192]u8 align(16) = undefined;
    if (z.fromSlice(F, Typed, gpa, input, .{ .collect_all = true })) |v| {
        defer v.deinit();
        // Both paths must agree on what they accept.
        const fixed = z.fromSliceFixed(F, Typed, input, &storage, .{}) catch |err| switch (err) {
            error.StorageTooSmall, error.UnsupportedFeature => return,
            else => return err,
        };
        if (!std.mem.eql(u8, fixed.b, v.value.b)) return error.PathsDisagree;
    } else |_| {}
    if (z.fromSlice(F, Any, gpa, input, .{})) |v| {
        defer v.deinit();
        // Whatever was accepted must survive its own format unchanged.
        const text = z.toOwnedSlice(F, gpa, v.value, .{ .max_depth = 256 }) catch |err| switch (err) {
            error.UnsupportedValue => return,
            else => return err,
        };
        defer gpa.free(text);
        const again = try z.fromSlice(F, Any, gpa, text, .{});
        defer again.deinit();
        if (!v.value.eql(again.value)) return error.RoundTripChanged;
    } else |_| {}
    _ = z.fromSliceFixed(F, Any, input, &storage, .{}) catch {};
}

fn checkCsv(gpa: std.mem.Allocator, input: []const u8) !void {
    for ([_]bool{ true, false }) |header| {
        const opts: z.ReadOptions = .{ .csv = .{ .header = header } };
        const whole: ?z.Owned([]const Row) = z.fromSlice(z.csv, []const Row, gpa, input, opts) catch null;
        defer if (whole) |v| v.deinit();
        if (whole) |v| {
            const text = try z.toOwnedSlice(z.csv, gpa, v.value, .{});
            defer gpa.free(text);
            const again = try z.fromSlice(z.csv, []const Row, gpa, text, .{});
            defer again.deinit();
            if (again.value.len != v.value.len) return error.RoundTripChanged;
        }
        var source: std.Io.Reader = .fixed(input);
        var storage: [2048]u8 = undefined;
        var records: z.csv.RecordReader(Row) = .init(&source, &storage, opts);
        for (0..4096) |_| _ = (records.next() catch continue) orelse break;
    }
}

const Corpus = struct { items: [samples.len + 1][1024]u8 = undefined, lens: [samples.len + 1]usize = undefined, n: usize = 0 };

fn corpus(comptime F: type) !Corpus {
    var c: Corpus = .{};
    if (F == z.csv) {
        for ([_][]const u8{ "a,b,c\n1,x,1.5\n,\"q\"\"\n\",2\n", "1;2\n", "b,a\nx,\n" }) |text| {
            @memcpy(c.items[c.n][0..text.len], text);
            c.lens[c.n] = text.len;
            c.n += 1;
        }
        return c;
    }
    for (samples) |sample| {
        var w: std.Io.Writer = .fixed(&c.items[c.n]);
        try z.write(F, sample, &w, .{});
        c.lens[c.n] = w.end;
        c.n += 1;
    }
    if (F == z.yaml) {
        const text = "%YAML 1.2\n---\na: &x 1\nb: |-\n  l1\n   l2\n\nc:\n- 1.0\n- *x\nd: {k: 1, \"q\": 2}\ne: !!map\n  x: 3\nf: 'a\n  b'\n? g\n: [a: b, c]\n";
        @memcpy(c.items[c.n][0..text.len], text);
        c.lens[c.n] = text.len;
        c.n += 1;
    }
    return c;
}

/// Runs `count` mutated inputs starting at `seed`. Each input depends only on its own seed.
pub fn run(comptime F: type, gpa: std.mem.Allocator, seed: u64, count: usize) !void {
    const seeds = try corpus(F);
    for (seed..seed + count) |s| {
        var prng: std.Random.DefaultPrng = .init(s);
        const random = prng.random();
        var buf: [1024]u8 = undefined;
        const pick = random.uintLessThan(usize, seeds.n);
        const base = seeds.items[pick][0..seeds.lens[pick]];
        @memcpy(buf[0..base.len], base);
        const input = buf[0..mutate(random, &buf, base.len)];
        const result = if (F == z.csv) checkCsv(gpa, input) else check(F, gpa, input);
        result catch |err| {
            std.debug.print("{s} seed {d}: {s}\ninput: \"{f}\"\n", .{ F.caps.name, s, @errorName(err), std.zig.fmtString(input) });
            return err;
        };
    }
}

test "mutated inputs" {
    inline for (.{ z.json, z.msgpack, z.cbor, z.zon, z.yaml, z.csv }) |F| {
        try run(F, std.testing.allocator, 0, 1500);
    }
}

/// `fuzz <format> <seconds> [seed]`
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = try std.fmt.parseInt(i64, args[2], 10);
    var seed: u64 = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else 1 << 32;
    var debug: std.heap.DebugAllocator(.{}) = .init;
    const start = std.Io.Clock.awake.now(init.io);
    var total: usize = 0;
    inline for (.{ z.json, z.msgpack, z.cbor, z.zon, z.yaml, z.csv }) |F| {
        if (std.ascii.eqlIgnoreCase(args[1], F.caps.name)) {
            while (start.durationTo(std.Io.Clock.awake.now(init.io)).nanoseconds < seconds * std.time.ns_per_s) {
                try run(F, debug.allocator(), seed, 2000);
                seed += 2000;
                total += 2000;
            }
        }
    }
    if (debug.deinit() == .leak) return error.Leak;
    std.debug.print("{s}: {d} inputs, no failures\n", .{ args[1], total });
}
