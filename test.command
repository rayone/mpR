#!/usr/bin/env bash
# Runs one or all test suites. A suite is Tests/<Name>/ containing main.swift (assert-style,
# exits non-zero on failure) and SOURCES (one glob per line, relative to the repo root).
# Usage: ./test.command            all suites
#        ./test.command Planner    one suite
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"
export MPR_ROOT="$PWD"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/mpr-clang-cache}"
# A suite that hangs (for example inside Apple's Vision text recognition) is killed after this many seconds and reported as TIMEOUT.
limit="${MPR_TEST_TIMEOUT:-600}"
tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mpr-tests.XXXXXX")
trap 'rm -rf "$tmpdir"' EXIT

fail=0
summary=()
for dir in Tests/*/; do
  name=$(basename "$dir")
  [ -n "${1:-}" ] && [ "$1" != "$name" ] && continue
  srcs=()
  while IFS= read -r pattern; do
    [ -z "$pattern" ] && continue
    # Expand each glob line cleanly without word splitting.
    # shellcheck disable=SC2206
    expanded=($pattern)
    for item in "${expanded[@]}"; do
      [ -f "$item" ] && srcs+=("$item")
    done
  done < "$dir/SOURCES"
  dedup_srcs=()
  while IFS= read -r file; do
    [ -n "$file" ] && dedup_srcs+=("$file")
  done < <(printf '%s\n' "${srcs[@]}" | sort -u)

  out="$tmpdir/mpr-test-$name"
  compile_log="$tmpdir/mpr-test-$name.compile.log"
  run_log="$tmpdir/mpr-test-$name.out"
  echo "== $name"
  if swiftc -disable-sandbox -O -target arm64-apple-macos26.0 "${dedup_srcs[@]}" "$dir/main.swift" -o "$out" 2>"$compile_log"; then
    "$out" >"$run_log" 2>&1 &
    pid=$!
    ( for ((s = 0; s < limit; s++)); do kill -0 "$pid" 2>/dev/null || exit 0; sleep 1; done
      echo "TIMEOUT: $name ran longer than ${limit}s, killing it"; kill -9 "$pid" 2>/dev/null ) &
    watchdog=$!
    rc=0; wait "$pid" || rc=$?
    kill "$watchdog" 2>/dev/null || true; wait "$watchdog" 2>/dev/null || true
    cat "$run_log"
    if [ "$rc" -eq 0 ]; then
      if grep -q '^SKIP' "$run_log"; then echo "SKIP $name"; summary+=("SKIP $name"); else echo "PASS $name"; summary+=("PASS $name"); fi
    elif [ "$rc" -eq 137 ]; then echo "TIMEOUT $name"; summary+=("TIMEOUT $name"); fail=1
    else echo "FAIL $name"; summary+=("FAIL $name"); fail=1; fi
  else
    { grep "error:" "$compile_log" || true; } | head -20
    echo "BUILD FAIL $name"; summary+=("BUILD FAIL $name"); fail=1
  fi
done
echo
echo "== Summary"
if [ "${#summary[@]}" -gt 0 ]; then
  printf '%s\n' "${summary[@]}"
fi
exit "$fail"
