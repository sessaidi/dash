#!/bin/sh
# Benchmarks the knowledge engine on a real graph: a refresh with nothing or a little changed, the
# first refresh after an update, search, linking and a cold index (time and memory). It works on a
# snapshot of the knowledge database (taken with SQLite's backup, safe while Dash runs); the
# repositories it names are only read.
#
#   scripts/knowledge-bench.sh [knowledge.sqlite] [runs]
#
# Results are printed and kept in build/knowledge-bench/results.md.
set -eu
cd "$(dirname "$0")/.."
db="${1:-$HOME/Library/Application Support/Dash/knowledge.sqlite}"
runs="${2:-3}"
out=build/knowledge-bench
mkdir -p "$out"
[ -f "$db" ] || { echo "No knowledge database at $db" >&2; exit 1; }
# One run at a time: two would share the build folder and the results file.
mkdir "$out/running" 2>/dev/null || { echo "A benchmark is already running (remove $out/running if it isn't)." >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"; rmdir "$out/running"' EXIT
rm -f "$out/results.md"
sqlite3 -readonly "$db" ".backup '$work/snapshot.sqlite'"

xcodegen generate --quiet
TEST_RUNNER_DASH_KNOWLEDGE_BENCH_DB="$work/snapshot.sqlite" \
TEST_RUNNER_DASH_KNOWLEDGE_BENCH_RUNS="$runs" \
TEST_RUNNER_DASH_KNOWLEDGE_BENCH_OUT="$PWD/$out/results.md" \
  xcodebuild -project Dash.xcodeproj -scheme Dash -configuration Release -derivedDataPath build/bench \
    ENABLE_TESTABILITY=YES -only-testing:DashTests/KnowledgeBenchmarks test 2>&1 \
  | grep -E "^BENCH|TEST (SUCCEEDED|FAILED)|error:" || true
[ -f "$out/results.md" ] && cat "$out/results.md"
