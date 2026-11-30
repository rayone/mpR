#!/usr/bin/env bash
# Checks strict dependency direction between source folders (zero layer exceptions).
# Each layer is type-checked with only the layers below it, so any upward import fails here.
# Allowed dependencies, lowest first:
#   Core              nothing
#   Library           Core
#   Analysis          Core, Library
#   Planner           Core, Library
#   Playback, Visual, Output, Plugins
#                     Core
#   Export            Core, Library
#   Storage           Core, Library, Analysis
#   App               Everything
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/mpr-clang-cache}"
T=(swiftc -disable-sandbox -typecheck -parse-as-library -target arm64-apple-macos26.0)
fail=0
check() {
  local name=$1; shift
  local out
  out=$("${T[@]}" "$@" 2>&1 | grep "error:" | head -5 || true)
  if [ -n "$out" ]; then echo "FAIL $name"; echo "$out"; fail=1; else echo "ok   $name"; fi
}
S=Sources
library_model=(
  "$S"/Library/Asset.swift
  "$S"/Library/Cleanup.swift
  "$S"/Library/CoverChoice.swift
  "$S"/Library/Indexer.swift
  "$S"/Library/Library.swift
  "$S"/Library/PlayCounter.swift
  "$S"/Library/Trash.swift
  "$S"/Library/WrittenFile.swift
)
library_query=(
  "$S"/Library/BuiltinGroupings.swift
  "$S"/Library/ColumnFilter.swift
  "$S"/Library/ColumnValues+Analysis.swift
  "$S"/Library/ColumnValues.swift
  "$S"/Library/DateFilter.swift
  "$S"/Library/GroupBucketer.swift
  "$S"/Library/Grouping.swift
  "$S"/Library/KeyFilter.swift
  "$S"/Library/LibraryQuery.swift
)
check Core         "$S"/Core/*.swift
check Library      "$S"/Core/*.swift "${library_model[@]}"
check Analysis     "$S"/Core/*.swift "$S"/Analysis/*.swift "${library_model[@]}"
check Planner      "$S"/Core/*.swift "$S"/Planner/*.swift "${library_model[@]}"
check LibraryUI    "$S"/Core/*.swift "${library_model[@]}" "${library_query[@]}" "$S"/Planner/Genre.swift "$S"/Planner/TrackMeta.swift "$S"/Planner/Transitions.swift
check Playback     "$S"/Core/*.swift "$S"/Playback/*.swift
check Visual       "$S"/Core/*.swift "$S"/Visual/*.swift
check Output       "$S"/Core/*.swift "$S"/Output/*.swift
check Export       "$S"/Core/*.swift "$S"/Export/*.swift "$S"/Library/Asset.swift "$S"/Library/Indexer.swift "$S"/Library/WrittenFile.swift
check Storage      "$S"/Core/*.swift "$S"/Storage/*.swift "${library_model[@]}" "$S"/Analysis/*.swift
check Plugins      "$S"/Core/*.swift "$S"/Plugins/*.swift
all_swift=()
while IFS= read -r file; do all_swift+=("$file"); done < <(find "$S" -name '*.swift' | sort)
check Everything "${all_swift[@]}"
exit "$fail"
