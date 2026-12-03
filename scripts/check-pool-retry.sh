#!/usr/bin/env bash
# Prove the pool retry names a flake and still fails a second time.
# The function under test is the one in .github/workflows/ci.yml.
# A stub that exits 0 stands in for a file that failed in the pool and
# passed alone. A stub that exits 1 is a real second failure.
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

awk '
  /^          retry_pool\(\) \{$/ { grab=1 }
  grab {
    line=$0
    sub(/^          /, "", line)
    print line
    if ($0 ~ /^          \}$/) exit
  }
  END { if (!grab) exit 2 }
' .github/workflows/ci.yml >"$work/retry.sh"
[[ "$(tail -n 1 "$work/retry.sh")" == "}" ]] || {
  echo "check-pool-retry: could not extract retry_pool" >&2
  exit 1
}
# shellcheck disable=SC1091
source "$work/retry.sh"

header=$'Seq\tHost\tStarttime\tJobRuntime\tSend\tReceive\tExitval\tSignal\tCommand'

write_script() {
  local path=$1 code=$2
  printf '#!/bin/bash\nexit %s\n' "$code" >"$path"
  chmod +x "$path"
}

joblog_for() {
  local dest=$1
  shift
  {
    printf '%s\n' "$header"
    local path
    for path in "$@"; do
      printf '1\t:\t1\t1\t0\t0\t1\t0\tbash %s\n' "$path"
    done
  } >"$dest"
}

fail() {
  echo "check-pool-retry: $*" >&2
  exit 1
}

# One file fails in the pool and passes alone.
tmp=$work/flake
mkdir -p "$tmp"
write_script "$tmp/flake-once.sh" 0
joblog_for "$tmp/joblog" "$tmp/flake-once.sh"
summary=$work/flake-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
status=1
retry_pool >"$tmp/out"
[[ "$status" == 0 ]] || fail "a passing retry left status $status"
grep -F -x '::warning title=Flaky test::flake-once.sh failed then passed on retry' "$tmp/out" >/dev/null \
  || fail "passing retry did not emit the warning"
grep -F -x -- '- flake-once.sh failed then passed on retry' "$summary" >/dev/null \
  || fail "passing retry did not list the file in the summary"
echo "ok flake warning"
cat "$tmp/out"

# The same file fails again. The shard stays red and emits no warning.
tmp=$work/twice
mkdir -p "$tmp"
write_script "$tmp/fail-twice.sh" 1
joblog_for "$tmp/joblog" "$tmp/fail-twice.sh"
summary=$work/twice-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
status=1
retry_pool >"$tmp/out"
[[ "$status" == 1 ]] || fail "a second failure left status $status"
if grep -F '::warning' "$tmp/out" >/dev/null; then
  fail "a second failure emitted a warning"
fi
if grep -F 'failed then passed on retry' "$summary" >/dev/null; then
  fail "a second failure was listed as a flake"
fi
grep -F 'POOL FAIL: fail-twice.sh failed in the pool and failed again' "$tmp/out" >/dev/null \
  || fail "a second failure was not named"
echo "ok second failure stays red"

# Two flakes each get a warning and a summary line, and the shard stays green.
tmp=$work/two
mkdir -p "$tmp"
write_script "$tmp/flake-a.sh" 0
write_script "$tmp/flake-b.sh" 0
joblog_for "$tmp/joblog" "$tmp/flake-a.sh" "$tmp/flake-b.sh"
summary=$work/two-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
status=2
retry_pool >"$tmp/out"
[[ "$status" == 0 ]] || fail "two passing retries left status $status"
grep -F -x '::warning title=Flaky test::flake-a.sh failed then passed on retry' "$tmp/out" >/dev/null \
  || fail "missing warning for flake-a"
grep -F -x '::warning title=Flaky test::flake-b.sh failed then passed on retry' "$tmp/out" >/dev/null \
  || fail "missing warning for flake-b"
grep -F -x -- '- flake-a.sh failed then passed on retry' "$summary" >/dev/null \
  || fail "summary missed flake-a"
grep -F -x -- '- flake-b.sh failed then passed on retry' "$summary" >/dev/null \
  || fail "summary missed flake-b"
grep -c -F '### Flaky tests' "$summary" | grep -q -x 1 \
  || fail "summary heading was not written once"
echo "ok two flakes"
echo "ALL_CASES_PASSED"
