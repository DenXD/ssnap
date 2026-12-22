#!/usr/bin/env bash
# Builds the tests once, then runs the test classes side by side. Needs Xcode. Usage: scripts/test.sh [Class or Class/test …]
set -uo pipefail
cd "$(dirname "$0")/.."
swift build --build-tests 2>&1 | grep -E "error:|warning: (var|unused|init)" ; [[ ${PIPESTATUS[0]} == 0 ]] || exit 1
# The name of the bundle depends on the Swift version.
BUNDLE="$(ls -dt "$(swift build --show-bin-path)"/*.xctest | head -1)"
[[ $# -gt 0 ]] || set -- $(sed -n 's/^final class \([A-Za-z]*\): XCTestCase.*/\1/p' Tests/SSnapTests/*.swift)
LOGS="$(mktemp -d)"
trap 'rm -rf "$LOGS"' EXIT
pids=()
for name in "$@"; do
    xcrun xctest -XCTest "SSnapTests.$name" "$BUNDLE" > "$LOGS/${name//\//.}" 2>&1 &
    pids+=($!)
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
for log in "$LOGS"/*; do
    # CoreData's complaints come from Vision looking for names in Contacts.
    grep -E "error: -|Fatal|crashed" "$log" | grep -v CoreData
    echo "$(basename "$log"): $(grep -E "Executed" "$log" | tail -1 | sed 's/^[[:space:]]*//')"
done
exit $failed
