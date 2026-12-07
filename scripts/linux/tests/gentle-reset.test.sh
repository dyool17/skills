#!/usr/bin/env bash
# Sandboxed tests for gentle-reset's temp scratch sweep.
#
# Nothing real is read or written: HOME and the swept temp root live under one
# mktemp directory, GENTLE_RESET_TMP_ROOTS points the sweep at that root only,
# and PATH holds stub tools ahead of the system directories. The pgrep stub
# reports a live Claude Code so the agent scratchpads step never reaches the
# real /tmp.
#
# Usage: bash scripts/linux/tests/gentle-reset.test.sh
# Prints one ok/FAIL line per case and exits non-zero when any case failed.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESET="$HERE/../gentle-reset"

SANDBOX="$(mktemp -d)" || exit 1
BUSY_PID=""
PERM_DIRS=()
cleanup() {
  [ -n "$BUSY_PID" ] && kill "$BUSY_PID" 2>/dev/null
  if [ "${#PERM_DIRS[@]}" -gt 0 ]; then chmod u+rwx -- "${PERM_DIRS[@]}"; fi
  rm -rf "$SANDBOX"
}
trap cleanup EXIT

FAILS=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; FAILS=$((FAILS + 1)); }

# check <description> <command...> — the case passes when the command succeeds.
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}
check_not() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "$desc"; else pass "$desc"; fi
}

# --- sandbox -----------------------------------------------------------------

export HOME="$SANDBOX/home"
export STUB_LOG="$SANDBOX/stub.log"
ROOT="$SANDBOX/tmp-root"
export GENTLE_RESET_TMP_ROOTS="$ROOT"
unset HERDR_ENV

STUBS="$SANDBOX/stubs"
mkdir -p "$STUBS" "$HOME"

cat > "$SANDBOX/stub" <<'EOF'
#!/usr/bin/env bash
name="$(basename "$0")"
printf '%s %s\n' "$name" "$*" >> "$STUB_LOG"
# A live Claude Code keeps the agent scratchpads step away from the real /tmp.
[ "$name" = pgrep ] && printf '1\n'
exit 0
EOF
chmod +x "$SANDBOX/stub"
for tool in npm pnpm pgrep; do ln -s "$SANDBOX/stub" "$STUBS/$tool"; done
export PATH="$STUBS:/usr/bin:/bin"

# Rebuild the swept root: stale leftovers, plus everything that must survive.
seed() {
  [ -n "$BUSY_PID" ] && kill "$BUSY_PID" 2>/dev/null
  rm -rf "$ROOT"
  mkdir -p "$ROOT/stale-verify.abc/nested" "$ROOT/with-fifo" "$ROOT/busy" "$ROOT/.hidden"
  printf 'probe\n' > "$ROOT/stale-verify.abc/nested/probe.dll"
  : > "$ROOT/stale.log"
  mkfifo "$ROOT/with-fifo/agent.sock"
  ( cd "$ROOT/busy" && exec sleep 60 ) &
  BUSY_PID=$!
  # Wait for the child to enter its directory before the sweep looks at it.
  local tries=0
  while [ "$(readlink "/proc/$BUSY_PID/cwd" 2>/dev/null)" != "$ROOT/busy" ] && [ "$tries" -lt 50 ]; do
    sleep 0.1
    tries=$((tries + 1))
  done
  : > "$STUB_LOG"
}

# --- cases -------------------------------------------------------------------

seed
bash "$RESET" caches --dry-run > "$SANDBOX/out.log" 2>&1
STATUS=$?
check     "dry run exits 0"                          test "$STATUS" -eq 0
check     "dry run reports the entries it would remove" grep -Fxq '  would remove 2 entries (1 of them empty), kept 2 still in use' "$SANDBOX/out.log"
check     "dry run keeps a stale directory"          test -d "$ROOT/stale-verify.abc"
check     "dry run keeps a stale file"               test -f "$ROOT/stale.log"

seed
bash "$RESET" caches > "$SANDBOX/out.log" 2>&1
STATUS=$?
check     "caches exits 0"                           test "$STATUS" -eq 0
check_not "removes a stale directory"                test -e "$ROOT/stale-verify.abc"
check_not "removes a stale file"                     test -e "$ROOT/stale.log"
check     "keeps a directory holding a socket/fifo"  test -p "$ROOT/with-fifo/agent.sock"
check     "keeps a directory a live process is in"   test -d "$ROOT/busy"
check     "keeps hidden entries"                     test -d "$ROOT/.hidden"
check     "keeps the swept root itself"              test -d "$ROOT"
check     "lists a non-empty entry it reclaimed"     grep -q "stale-verify.abc" "$SANDBOX/out.log"
check     "only counts an empty entry"               grep -q "removed 2 entries (1 of them empty), kept 2 still in use" "$SANDBOX/out.log"
check     "still cleans the npm cache"               grep -qx "npm cache clean --force" "$STUB_LOG"
check     "still prunes the pnpm store"              grep -qx "pnpm store prune" "$STUB_LOG"

seed
bash "$RESET" state >/dev/null 2>&1
check     "other targets leave temp scratch alone"   test -d "$ROOT/stale-verify.abc"

# --- run log -----------------------------------------------------------------

LOGS="$HOME/.local/state/gentle-reset/logs"
latest_log() { readlink -f "$LOGS/latest.log"; }

seed
rm -rf "$LOGS"
bash "$RESET" caches > "$SANDBOX/out.log" 2>&1
check     "a run writes a log"                       test -s "$(latest_log)"
check     "the log holds the terminal output"        grep -q "stale-verify.abc" "$(latest_log)"
check     "the log records the command of a step"    grep -q "step 'pnpm store': reset_pnpm_store" "$(latest_log)"
check     "the log records a step's exit status"     grep -qE "step 'pnpm store' finished: exit 0 in [0-9]+s" "$(latest_log)"
check     "the log records how the run ended"        grep -qE 'finished: exit 0 after [0-9]+s' "$(latest_log)"
check_not "the log holds no color codes"             grep -q $'\033' "$(latest_log)"
check_not "a clean run does not print the log path"  grep -q 'run log:' "$SANDBOX/out.log"

# A failing npm makes the npm caches step fail.
seed
printf '#!/usr/bin/env bash\necho "npm ERR! cache is locked" >&2\nexit 7\n' > "$SANDBOX/npm-fail"
chmod +x "$SANDBOX/npm-fail"
ln -sf "$SANDBOX/npm-fail" "$STUBS/npm"
bash "$RESET" caches > "$SANDBOX/out.log" 2>&1
STATUS=$?
ln -sf "$SANDBOX/stub" "$STUBS/npm"
check     "a failed step still exits 1"              test "$STATUS" -eq 1
check     "a failed step reports its exit status"    grep -q "npm caches — failed (exit 1)" "$SANDBOX/out.log"
check     "a failed run prints the log path"         grep -qF "run log: $(latest_log)" "$SANDBOX/out.log"
check     "the log keeps a tool's error output"      grep -q "npm ERR! cache is locked" "$(latest_log)"
check     "the log records the failed step"          grep -qE "step 'npm caches' finished: exit 1" "$(latest_log)"

seed
rm -rf "$LOGS"
GENTLE_RESET_NO_LOG=1 bash "$RESET" state >/dev/null 2>&1
check_not "GENTLE_RESET_NO_LOG=1 writes no log"      test -e "$LOGS"

# --- temp scratch removal failures -------------------------------------------

# Only intercept the sweep's guarded rm call. Simulate an entry with one child
# already deleted and a descendant that rm cannot remove; no chmod or chown.
cat > "$STUBS/rm" <<'EOF'
#!/usr/bin/env bash
if [ "$#" -eq 4 ] && [ "$1" = -rf ] && [ "$2" = --one-file-system ] && [ "$3" = -- ]; then
  case "${4##*/}" in
    00-denied)
      /usr/bin/rm -f -- "$4/removable" || exit 1
      printf "rm: cannot remove '%s': Permission denied\n" "$4/holds" >&2
      exit 1
      ;;
    *-denied-empty)
      printf "rm: cannot remove '%s': Permission denied\n" "$4" >&2
      exit 1
      ;;
  esac
fi
exec /usr/bin/rm "$@"
EOF
chmod +x "$STUBS/rm"

OUT="$SANDBOX/scratch.stdout"
ERR="$SANDBOX/scratch.stderr"
ROOT_AFTER="$SANDBOX/next-root"
seed
mkdir -p "$ROOT/00-denied" "$ROOT_AFTER"
printf 'keep\n' > "$ROOT/00-denied/holds"
: > "$ROOT/00-denied/removable"
printf 'stale\n' > "$ROOT_AFTER/stale"
GENTLE_RESET_TMP_ROOTS="$ROOT:$ROOT_AFTER" bash "$RESET" caches > "$OUT" 2> "$ERR"
STATUS=$?
check     "mixed sweep exits 1"                    test "$STATUS" -eq 1
check     "mixed sweep reports the original rm diagnostic on stderr" grep -Fxq "rm: cannot remove '$ROOT/00-denied/holds': Permission denied" "$ERR"
check     "mixed sweep reports the failed step on stderr" grep -Fxq $'\033[33m!\033[0m temp scratch — failed (exit 1)' "$ERR"
check     "mixed sweep preserves the inaccessible descendant" test -f "$ROOT/00-denied/holds"
check_not "failed entry was partially removed"     test -e "$ROOT/00-denied/removable"
check_not "failed removal still deletes the later directory in the same root" test -e "$ROOT/stale-verify.abc"
check_not "failed removal still deletes the later empty file in the same root" test -e "$ROOT/stale.log"
check_not "failed removal still deletes an entry in the next root" test -e "$ROOT_AFTER/stale"
check     "mixed sweep keeps a directory holding a fifo" test -p "$ROOT/with-fifo/agent.sock"
check     "mixed sweep keeps a directory a live process is in" test -d "$ROOT/busy"
check     "mixed sweep keeps hidden entries"        test -d "$ROOT/.hidden"
check     "mixed sweep counts only completed removals as successful on stdout" grep -Fxq '  removed 3 entries (1 of them empty), kept 2 still in use, failed to remove 1' "$OUT"

ALL_FAILED_ROOT="$SANDBOX/all-failed"
mkdir -p "$ALL_FAILED_ROOT"
GENTLE_RESET_TMP_ROOTS="$ALL_FAILED_ROOT" bash "$RESET" caches > "$OUT" 2> "$ERR"
STATUS=$?
check     "nothing to remove still exits 0"        test "$STATUS" -eq 0
check     "nothing to remove still reports a skip on stderr" grep -Fxq $'\033[33m!\033[0m temp scratch — nothing left behind' "$ERR"

: > "$ALL_FAILED_ROOT/01-denied-empty"
: > "$ALL_FAILED_ROOT/02-denied-empty"
GENTLE_RESET_TMP_ROOTS="$ALL_FAILED_ROOT" bash "$RESET" caches > "$OUT" 2> "$ERR"
STATUS=$?
check     "all-failed sweep exits 1"               test "$STATUS" -eq 1
check     "all-failed sweep preserves the first failed entry" test -f "$ALL_FAILED_ROOT/01-denied-empty"
check     "all-failed sweep preserves the second failed entry" test -f "$ALL_FAILED_ROOT/02-denied-empty"
check     "all-failed sweep reports the first original rm diagnostic on stderr" grep -Fxq "rm: cannot remove '$ALL_FAILED_ROOT/01-denied-empty': Permission denied" "$ERR"
check     "all-failed sweep reports the second original rm diagnostic on stderr" grep -Fxq "rm: cannot remove '$ALL_FAILED_ROOT/02-denied-empty': Permission denied" "$ERR"
check     "all-failed sweep reports zero removals on stdout" grep -Fxq '  removed 0 entries (0 of them empty), kept 0 still in use, failed to remove 2' "$OUT"
check_not "all-failed sweep does not claim nothing was left behind" grep -Fq 'temp scratch — nothing left behind' "$OUT" "$ERR"

# --- failure diagnostics ------------------------------------------------------

DIAG_ROOT="$SANDBOX/diagnostics"
EMPTY="$DIAG_ROOT/00-denied-empty"
LINK="$DIAG_ROOT/01 odd [link]-denied-empty"
LATER="$DIAG_ROOT/02-later"
OUTSIDE="$SANDBOX/not-swept"
mkdir -p "$EMPTY" "$OUTSIDE"
: > "$OUTSIDE/holds"
: > "$LATER"
ln -s "$OUTSIDE" "$LINK"
PERM_DIRS+=("$EMPTY" "$OUTSIDE")
chmod 500 "$EMPTY" "$OUTSIDE"

cache_skips() {
  printf '\033[33m!\033[0m npx package cache — nothing at %s/.npm/_npx\n' "$HOME"
  printf '\033[33m!\033[0m agent scratchpads — Claude Code is still running (pids: 1); close it first\n'
}
check_stderr() {
  local description="$1"
  if diff -u "$2" "$ERR"; then pass "$description"; else fail "$description"; fi
}
GENTLE_RESET_NO_LOG=1 GENTLE_RESET_TMP_ROOTS="$DIAG_ROOT" bash "$RESET" caches --dry-run > "$OUT" 2> "$ERR"
STATUS=$?
check "diagnostic fixture dry run exits 0" test "$STATUS" -eq 0
check_stderr "diagnostic fixture dry run has only the existing stderr" <(cache_skips)
check "diagnostic fixture dry run counts all candidates" grep -Eq '^  would remove 3 entries \([0-3] of them empty\), kept 0 still in use$' "$OUT"
check_not "diagnostic fixture dry run emits no diagnostic on stdout" grep -Fq 'Temp scratch removal diagnostics' "$OUT"
check "diagnostic fixture dry run keeps all candidates" test -d "$EMPTY" -a -L "$LINK" -a -f "$LATER"

GENTLE_RESET_NO_LOG=1 GENTLE_RESET_TMP_ROOTS="$DIAG_ROOT" bash "$RESET" caches > "$OUT" 2> "$ERR"
STATUS=$?
check "unexplained removals exit 1" test "$STATUS" -eq 1
check "unexplained removals leave the failed directory and symlink" test -d "$EMPTY" -a -L "$LINK"
check "unexplained removals leave the symlink target alone" test -f "$OUTSIDE/holds"
check_not "unexplained removals still remove the later entry" test -e "$LATER"
check "unexplained removals preserve the aggregate" grep -Fxq '  removed 1 entries (1 of them empty), kept 0 still in use, failed to remove 2' "$OUT"
check_not "unexplained removals emit diagnostics only on stderr" grep -Fq 'Temp scratch removal diagnostics' "$OUT"
unexplained_stderr() {
  cache_skips
  printf "rm: cannot remove '%s': Permission denied\n" "$EMPTY" "$LINK"
  printf '  Temp scratch removal diagnostics (effective access):\n'
  printf '    %q: cause undetermined\n' "$EMPTY" "$LINK"
  printf '\033[33m!\033[0m temp scratch — failed (exit 1)\n'
}
check_stderr "unexplained stderr keeps rm errors and does not blame an empty directory or symlink target" <(unexplained_stderr)

# Use real rm for these paths (none match the stub). Two top-level failures
# share one parent, and two leftover children share the nested read-only state.
PERM_ROOT="$SANDBOX/permissions"
WRITE_BLOCKED="$PERM_ROOT/00-read-only-state/state with spaces"
TRAVERSE_BLOCKED="$PERM_ROOT/01-no-traversal/state"
UNLISTABLE="$PERM_ROOT/02-unlistable/state"
SHARED_PARENT="$SANDBOX/shared-parent"
PERM_LATER_ROOT="$SANDBOX/permissions-later"
mkdir -p "$WRITE_BLOCKED" "$TRAVERSE_BLOCKED" "$UNLISTABLE" "$SHARED_PARENT" "$PERM_LATER_ROOT"
: > "$WRITE_BLOCKED/holds"
: > "$WRITE_BLOCKED/holds-too"
: > "$TRAVERSE_BLOCKED/holds"
: > "$UNLISTABLE/holds"
: > "$SHARED_PARENT/first"
: > "$SHARED_PARENT/second"
: > "$PERM_LATER_ROOT/stale"
PERM_DIRS+=("$WRITE_BLOCKED" "$TRAVERSE_BLOCKED" "$UNLISTABLE" "$SHARED_PARENT")
chmod 500 "$WRITE_BLOCKED" "$SHARED_PARENT"
chmod 600 "$TRAVERSE_BLOCKED"
chmod 200 "$UNLISTABLE"
if [ "$EUID" -eq 0 ] || [ -w "$WRITE_BLOCKED" ] || [ -x "$TRAVERSE_BLOCKED" ] || [ -r "$UNLISTABLE" ] || [ -w "$SHARED_PARENT" ]; then
  printf 'skip real removal permissions: current user or filesystem bypasses fixture permissions\n'
else
  GENTLE_RESET_NO_LOG=1 GENTLE_RESET_TMP_ROOTS="$PERM_ROOT:$SHARED_PARENT:$PERM_LATER_ROOT" LC_ALL=C \
    bash "$RESET" caches > "$OUT" 2> "$ERR"
  STATUS=$?
  check "real permission failures exit 1" test "$STATUS" -eq 1
  check "real failures preserve the aggregate" grep -Fxq '  removed 1 entries (1 of them empty), kept 0 still in use, failed to remove 5' "$OUT"
  check_not "real permission failures still remove the later entry" test -e "$PERM_LATER_ROOT/stale"
  check "real failure keeps rm's error for holds" grep -Fxq "rm: cannot remove '$WRITE_BLOCKED/holds': Permission denied" "$ERR"
  check "real failure leaves both children of the read-only parent" test -f "$WRITE_BLOCKED/holds" -a -f "$WRITE_BLOCKED/holds-too"
  check "real failure leaves both children of the shared parent" test -f "$SHARED_PARENT/first" -a -f "$SHARED_PARENT/second"
  check_not "diagnostics did not grant write permission" test -w "$WRITE_BLOCKED"
  check_not "diagnostics did not grant traversal permission" test -x "$TRAVERSE_BLOCKED"
  check "read-only state is named once as missing write" test "$(grep -Fxc "$(printf '    %q: missing w (write)' "$WRITE_BLOCKED")" "$ERR")" -eq 1
  check "shared parent is named once across failures" test "$(grep -Fxc "$(printf '    %q: missing w (write)' "$SHARED_PARENT")" "$ERR")" -eq 1
  check "shared parent includes the first failed entry" grep -Fxq "$(printf '      failed entry: %q' "$SHARED_PARENT/first")" "$ERR"
  check "shared parent includes the second failed entry" grep -Fxq "$(printf '      failed entry: %q' "$SHARED_PARENT/second")" "$ERR"
  check "obstructing state is named as missing traversal" grep -Fxq "$(printf '    %q: missing x (traversal)' "$TRAVERSE_BLOCKED")" "$ERR"
  check "unlistable directory still reports observed missing traversal" grep -Fxq "$(printf '    %q: missing x (traversal)' "$UNLISTABLE")" "$ERR"
  check "unlistable directory reports the undetermined cause" grep -Fxq "$(printf '    %q: cause undetermined' "$PERM_ROOT/02-unlistable")" "$ERR"
  chmod u+rx "$TRAVERSE_BLOCKED" "$UNLISTABLE"
  check "blocked directories leave their children in place" test -f "$TRAVERSE_BLOCKED/holds" -a -f "$UNLISTABLE/holds"
fi

if [ "$FAILS" -gt 0 ]; then
  printf '\n%s case(s) failed\n' "$FAILS"
  exit 1
fi
printf '\nall cases passed\n'
