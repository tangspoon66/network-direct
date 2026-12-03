#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TASK_TMP="$(mktemp -d)"
trap 'rm -r "$TASK_TMP"' EXIT
sed '/^final class AppDelegate:/,$d' "$ROOT/Sources/main.swift" > "$TASK_TMP/main.swift"
cat "$ROOT/Tests/relay_checks.swift" >> "$TASK_TMP/main.swift"
xcrun swiftc -O -framework AppKit "$TASK_TMP/main.swift" -o "$TASK_TMP/checks"
"$TASK_TMP/checks"
