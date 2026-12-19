#!/usr/bin/env bash
#
# run_checks.sh
#
# Runs all check suites through the release ChecksRunner executable. SwiftPM
# compiles DumptruckCore once, and the runner executes every Check enum under
# Sources/Dumptruck/Checks/ in order. A suite that is declared but never
# registered in DumptruckChecks.runAll fails the run.
#
# Usage: ./run_checks.sh
# Exits nonzero on the first suite that fails to compile or fails at runtime.
# Clears the ChecksRunner preferences domain before and after, so one run's
# leftovers never change the next.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Checks write presets and reports. Keep them out of the operator's real
# Application Support folder. Not under /var or /tmp: those reach /private
# through a symlink, and the journal's report-path check refuses them.
mkdir -p "$HOME/Library/Caches"
DUMPTRUCK_HOME="$(mktemp -d "$HOME/Library/Caches/dumptruck-checks.XXXXXX")"
export DUMPTRUCK_HOME
export DUMPTRUCK_JOB_JOURNAL="$DUMPTRUCK_HOME/jobs.json"
trap 'rm -rf "$DUMPTRUCK_HOME"; defaults delete ChecksRunner 2>/dev/null || true' EXIT
defaults delete ChecksRunner 2>/dev/null || true
out="$(mktemp "$DUMPTRUCK_HOME/runner.XXXXXX")"
swift run -c release ChecksRunner 2>&1 | tee "$out"
# Unique names: a suite may also print its own PASS line.
passed=$( (grep -E '^[A-Za-z]+Check: PASS$' "$out" || true) | sort -u | wc -l | tr -d ' ')
declared=$(grep -hE '^(package |public )?enum [A-Za-z]+Check( |:|\{)' Sources/Dumptruck/Checks/*.swift | wc -l | tr -d ' ')
if [ "$passed" != "$declared" ]; then
  echo "run_checks.sh: $declared Check suites declared but $passed reported PASS. Register the new suite in DumptruckChecks.runAll." >&2
  exit 1
fi
echo "All $passed check suites passed."
