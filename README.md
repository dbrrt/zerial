<h1 align="center">zerial</h1>

<p align="center"><b>Read, write and validate plain Zig types in JSON, MessagePack, CBOR, ZON, CSV, YAML and Pkl.</b></p>

Declare a type once and pick the format where you call it:

```zig
const User = struct {
    name: []const u8,
    age: u8,
    tags: []const []const u8 = &.{},

    pub const zerial_schema = .{ .fields = .{
        .name = .{ .min_len = 1 },
        .age = .{ .min = 18 },
    } };
};
```

```zig
// With an allocator.
const user = try zerial.fromSlice(zerial.json, User, gpa, "{\"name\":\"Ada\",\"age\":36}", .{});
defer user.deinit();

// Without one. Text refers to the input, the rest goes into your storage.
var storage: [256]u8 = undefined;
const same = try zerial.fromSliceFixed(zerial.yaml, struct { age: u8 }, "age: 36", &storage, .{});
try std.testing.expectEqual(user.value.age, same.age);

// To any std.Io.Writer. Never allocates.
var buffer: [256]u8 = undefined;
var writer: std.Io.Writer = .fixed(&buffer);
try zerial.write(zerial.cbor, user.value, &writer, .{});
```

- **Validation** with field path, message and position, stopping at the first problem or collecting all.
- **Compile errors** for misspelled options and for types a format cannot hold.
- **Bounded** nesting, allocation and lookahead by default.
- **No dependencies.** Pkl support is a separate, optional module.

Zerial is at version 0.1.0 and needs Zig 0.16.0. The API can still change.

## Install

```bash
zig fetch --save git+https://github.com/dbrrt/zerial
```

```text
const zerial = b.dependency("zerial", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zerial", zerial.module("zerial"));
```

## Documentation

The documentation is in [`docs/`](docs) and is built with [OpenMint](https://github.com/dbrrt/openmint). Run `omint dev docs` to read it locally. Good places to start are the [quickstart](docs/quickstart.mdx), the [format list](docs/formats/overview.mdx) and the [comparison](docs/comparison.mdx) with serde, pydantic, msgspec, Go and Zod.

## Development

```bash
zig build test                      # unit, cross-format, malformed input, allocation failure
zig build conformance -Dcorpora     # public JSON, YAML, CBOR and MessagePack suites
zig build fuzz -- 60                # every decoder, 60 seconds each, in parallel
zig build bench                     # JSON against std.json
python3 tools/check_docs.py         # compile and run every example in the docs
bench/compare/run.sh                # JSON against other languages
```

## License

[Apache License 2.0](LICENSE).
