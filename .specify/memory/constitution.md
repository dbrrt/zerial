# Zerial Constitution

## Core Principles

### I. One API, Every Format

A user type MUST be described once and work with every supported format. Moving between formats
MUST NOT require changes to the type. Behaviour that a format cannot express MUST be rejected with
a clear error, at compile time whenever the type alone reveals it, and never silently approximated.

### II. Allocation Is Explicit

No function may allocate unless it accepts an allocator. The zero-allocation path MUST NOT accept
one, MUST NOT use hidden global or thread-local heaps, and MUST document who owns every returned
slice. Every allocating path MUST be leak-free on success and on every error path.

### III. Standard Interfaces, Idiomatic Zig

Byte input and output MUST go through `std.Io.Reader` and `std.Io.Writer`. Type mapping uses
comptime reflection on plain Zig types: no code generation, no runtime type registry. Error sets
MUST be explicit in the public API; `anyerror` is forbidden there.

### IV. Untrusted Input Is the Default

Decoders MUST NOT panic, overflow, recurse without bound, or reach undefined behaviour on any input.
Nesting depth and allocation driven by input-declared lengths MUST be bounded by configurable limits.

### V. Test-First and Conformance-Driven (NON-NEGOTIABLE)

Tests MUST be written before the behaviour they cover and be seen to fail. Each format MUST have
round-trip tests, malformed-input tests, a fuzz target where it has its own decoder, and tests
against a published conformance corpus where one exists. Allocating code MUST be tested with
injected allocation failures.

### VI. Dependencies Stay Optional

The core and its built-in formats MUST depend only on the Zig standard library. An integration that
needs an external package or executable, such as Pkl, MUST be opt-in and MUST impose no build or
runtime cost on users who do not enable it.

## Technical Constraints

- The minimum compiler is Zig 0.16.0, recorded in `build.zig.zon`.
- External packages MUST be pinned by content hash.
- Every format MUST document its supported specification version and any unsupported features.
- Performance claims MUST be backed by a reproducible benchmark in the repository.

## Development Workflow

- Work follows Spec Kit: specify, plan, tasks, implement. Files in `specs/` are local and not
  committed, so lasting decisions MUST also be recorded in committed documentation.
- A change is complete only when formatting checks and the full test suite pass.
- A new format MUST pass the shared cross-format test suite before it is documented as supported.

## Governance

This constitution takes precedence over other project practices. Amendments are made by editing this
file with a stated reason and a version bump: MAJOR for removing or redefining a principle, MINOR for
adding or materially expanding one, PATCH for clarifications. Every plan MUST include a constitution
check, and every review MUST verify compliance. Violations MUST be justified in the plan's Complexity
Tracking section or removed.

**Version**: 1.0.0 | **Ratified**: 2026-12-25 | **Last Amended**: 2026-12-25
