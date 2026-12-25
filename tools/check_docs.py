#!/usr/bin/env python3
"""Compiles and runs every ```zig block in docs/ and README.md.

Blocks with `pub fn main` are built as programs. On each page, the remaining blocks form one test
file: blocks that start with a declaration stay at the top level, others become test bodies.
"""

import concurrent.futures
import pathlib
import re
import subprocess
import sys
import textwrap

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / ".zig-cache" / "docs"
PRELUDE = 'const std = @import("std");\nconst zerial = @import("zerial");\nconst gpa = std.testing.allocator;\n'


def files(page):
    blocks = [textwrap.dedent(b) for b in re.findall(r"^[ ]*```zig\n(.*?)^[ ]*```", page.read_text(), re.S | re.M)]
    name = str(page.relative_to(ROOT)).replace("/", "_").rsplit(".", 1)[0]
    rest = PRELUDE
    for i, block in enumerate(blocks):
        if "pub fn main" in block:
            yield f"{name}_{i}.zig", block, "build-exe"
        elif re.match(r"const \w+ = (struct|union|enum)\b", block):
            rest += block + "\n"
        else:
            rest += f'test "{name} block {i}" {{\n{block}}}\n'
    if rest != PRELUDE:
        # Types that no example uses must still be valid schemas.
        for t in re.findall(r"^const (\w+) = (?:struct|union)\b", rest, re.M):
            rest += f'test "{t}" {{\n    comptime zerial.schema.assertUsable(zerial.msgpack.caps, {t}, .read_owned);\n}}\n'
        yield f"{name}.zig", rest, "test"


def check(job):
    name, source, mode = job
    path = OUT / name
    path.write_text(source)
    command = ["zig", mode, "--dep", "zerial", f"-Mroot={path}", f"-Mzerial={ROOT}/src/root.zig"]
    if mode == "build-exe":
        command.append(f"-femit-bin={path.with_suffix('')}")
    result = subprocess.run(command, cwd=OUT, capture_output=True, text=True)
    if result.returncode == 0 and mode == "build-exe":
        result = subprocess.run([str(path.with_suffix(""))], capture_output=True, text=True)
    return name, result


OUT.mkdir(parents=True, exist_ok=True)
pages = sorted((ROOT / "docs").rglob("*.mdx")) + [ROOT / "README.md"]
jobs = [job for page in pages for job in files(page)]
failed = 0
with concurrent.futures.ThreadPoolExecutor(4) as pool:
    for name, result in pool.map(check, jobs):
        print(("ok   " if result.returncode == 0 else "FAIL ") + name)
        if result.returncode != 0:
            failed += 1
            print(result.stderr)
        elif "-v" in sys.argv:
            print(result.stdout + result.stderr)
sys.exit(1 if failed else 0)
