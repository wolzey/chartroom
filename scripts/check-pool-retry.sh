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
nscripts=1
status=1
retry_pool >"$tmp/out"
[[ "$status" == 0 ]] || fail "a passing retry left status $status"
grep -F -x '::warning title=Flaky test::flake-once.sh failed then passed on retry' "$tmp/out" >/dev/null \
  || fail "passing retry did not emit the warning"
grep -F -x -- '- flake-once.sh failed then passed on retry' "$summary" >/dev/null \
  || fail "passing retry did not list the file in the summary"
echo "ok flake warning"
# A leading :: is a workflow command. Indent it so the log still shows the
# text and this step does not record a Flaky test annotation.
sed 's/^::/  ::/' "$tmp/out" >"$tmp/shown"
if grep -q '^::' "$tmp/shown"; then
  fail "shown log still starts a workflow command"
fi
grep -F -x '  ::warning title=Flaky test::flake-once.sh failed then passed on retry' "$tmp/shown" >/dev/null \
  || fail "shown log hid the warning text"
cat "$tmp/shown"

# The same file fails again. The shard stays red and emits no warning.
tmp=$work/twice
mkdir -p "$tmp"
write_script "$tmp/fail-twice.sh" 1
joblog_for "$tmp/joblog" "$tmp/fail-twice.sh"
summary=$work/twice-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
nscripts=1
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
nscripts=2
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

# A script that would pass must not clear a pool that died before every
# script ran. Three pool scripts, one failed row, exit 137.
tmp=$work/short
mkdir -p "$tmp"
marker=$tmp/ran
printf '#!/bin/bash\ntouch %q\nexit 0\n' "$marker" >"$tmp/would-pass.sh"
chmod +x "$tmp/would-pass.sh"
joblog_for "$tmp/joblog" "$tmp/would-pass.sh"
summary=$work/short-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
nscripts=3
status=137
retry_pool >"$tmp/out"
[[ "$status" == 137 ]] || fail "a short log left status $status"
[[ ! -e "$marker" ]] || fail "a short log ran the script"
if grep -F '::warning' "$tmp/out" >/dev/null; then
  fail "a short log emitted a warning"
fi
grep -F 'not retrying' "$tmp/out" >/dev/null \
  || fail "a short log did not keep the failure"
echo "ok short log stays red"

# A complete log whose exit is not the failed-row count is not retried.
tmp=$work/mismatch
mkdir -p "$tmp"
marker=$tmp/ran
printf '#!/bin/bash\ntouch %q\nexit 0\n' "$marker" >"$tmp/would-pass.sh"
chmod +x "$tmp/would-pass.sh"
joblog_for "$tmp/joblog" "$tmp/would-pass.sh"
summary=$work/mismatch-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
nscripts=1
status=5
retry_pool >"$tmp/out"
[[ "$status" == 5 ]] || fail "a mismatched exit left status $status"
[[ ! -e "$marker" ]] || fail "a mismatched exit ran the script"
if grep -F '::warning' "$tmp/out" >/dev/null; then
  fail "a mismatched exit emitted a warning"
fi
echo "ok mismatched exit stays red"

# No job log keeps the pool exit.
tmp=$work/nolog
mkdir -p "$tmp"
nscripts=2
status=4
retry_pool >"$tmp/out"
[[ "$status" == 4 ]] || fail "a missing job log left status $status"
grep -F 'wrote no job log' "$tmp/out" >/dev/null \
  || fail "a missing job log was quiet"
echo "ok missing job log stays red"

# A row that names no script file stays a failure and emits no warning.
tmp=$work/unparsed
mkdir -p "$tmp"
{
  printf '%s\n' "$header"
  printf '1\t:\t1\t1\t0\t0\t1\t0\tnot-a-script\n'
} >"$tmp/joblog"
summary=$work/unparsed-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
nscripts=1
status=7
retry_pool >"$tmp/out"
[[ "$status" == 7 ]] || fail "an unparsed row left status $status"
grep -F 'names no script file' "$tmp/out" >/dev/null \
  || fail "an unparsed row was quiet"
if grep -F '::warning' "$tmp/out" >/dev/null; then
  fail "an unparsed row emitted a warning"
fi
if grep -F 'failed then passed on retry' "$summary" >/dev/null; then
  fail "an unparsed row was listed as a flake"
fi
echo "ok unparsed row stays red"

# Exit 137 is a killed pool, not a parallel failure count. A log with one
# failed row per script must still stay red, or those scripts could pass
# alone and hide the kill.
tmp=$work/killed
mkdir -p "$tmp"
killed_paths=()
for ((i = 1; i <= 137; i++)); do
  printf '#!/bin/bash\nexit 0\n' >"$tmp/k-$i.sh"
  chmod +x "$tmp/k-$i.sh"
  killed_paths+=("$tmp/k-$i.sh")
done
joblog_for "$tmp/joblog" "${killed_paths[@]}"
summary=$work/killed-summary.md
: >"$summary"
GITHUB_STEP_SUMMARY=$summary
nscripts=137
status=137
retry_pool >"$tmp/out"
[[ "$status" == 137 ]] || fail "a killed pool left status $status"
if grep -F 'POOL FLAKE' "$tmp/out" >/dev/null; then
  fail "a killed pool retried a script"
fi
if grep -F '::warning' "$tmp/out" >/dev/null; then
  fail "a killed pool emitted a warning"
fi
echo "ok killed pool stays red"
echo "ALL_CASES_PASSED"
