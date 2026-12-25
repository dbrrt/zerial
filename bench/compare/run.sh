#!/usr/bin/env bash
# Reads and validates the same JSON file with several frameworks, one at a time.
# Needs zig, cargo, go, node, npm and uv. Everything is built in bench/compare/.build.
set -euo pipefail
cd "$(dirname "$0")"
b="$PWD/.build"
mkdir -p "$b/node" "$b/bin"

zig build --build-file ../../build.zig compare --prefix "$b" &
(cd rust && CARGO_TARGET_DIR="$b/rust" cargo build --release --quiet) &
(cd go && go build -mod=mod -o "$b/bin/go-compare" .) &
(cp node/package.json node/bench.js "$b/node/" && cd "$b/node" && npm install --silent --no-audit --no-fund) &
(uv venv --quiet --allow-existing --python 3.13 "$b/python" && VIRTUAL_ENV="$b/python" uv pip install --quiet pydantic msgspec) &
for job in $(jobs -p); do wait "$job"; done

input="$b/input.json"
"$b/bin/compare" generate "$input"
size=$(stat -c %s "$input")

report() {
  local name=$1 ns
  shift
  ns=$("$@" 2>&1)
  awk -v n="$name" -v ns="$ns" -v s="$size" 'BEGIN { printf "%-34s %8.2f ms %8.0f MB/s\n", n, ns / 1e6, s / ns * 1000 }'
}

echo "$size bytes, 5000 records, median over 3 seconds"
report "zerial (Zig)" "$b/bin/compare" read "$input"
report "serde_json + validator (Rust)" "$b/rust/release/compare" "$input"
report "msgspec (Python)" "$b/python/bin/python" python/bench.py msgspec "$input"
report "pydantic (Python)" "$b/python/bin/python" python/bench.py pydantic "$input"
report "encoding/json + validator (Go)" "$b/bin/go-compare" "$input"
report "JSON.parse + zod (Node)" node "$b/node/bench.js" "$input"
