#!/bin/bash
# Focused tests for the root-permission handling in setup.sh step_volume. Run:
#
#   TMPDIR=/some/private/dir /bin/bash tests/volume-permissions.sh
#
# Everything lives in one verified mktemp directory under TMPDIR. setup.sh is
# sourced; diskutil, is_mount, chmod and (for one case) id are stubbed here as
# shell functions, and real mkdir/stat/chmod touch only the fixture directory.
# No eval, no chmod -R. errexit stays on; expected step_volume/preflight
# failures are captured with "( cmd ) ... || rc=$?" so a broken fixture fails
# loudly instead of producing a false pass.
set -euo pipefail

# TMPDIR must be absolute, existing, owned by us, not a symlink, plain chars.
case ${TMPDIR:-} in
  /*) : ;;
  *) echo "TMPDIR must be an absolute path" >&2; exit 2 ;;
esac
[ -d "$TMPDIR" ] || { echo "TMPDIR is not a directory: $TMPDIR" >&2; exit 2; }
[ -O "$TMPDIR" ] || { echo "TMPDIR is not owned by you: $TMPDIR" >&2; exit 2; }
[ ! -L "$TMPDIR" ] || { echo "TMPDIR must not be a symlink: $TMPDIR" >&2; exit 2; }
case $TMPDIR/ in *[!A-Za-z0-9._/-]*) echo "TMPDIR must use plain path characters" >&2; exit 2 ;; esac

# Private default; mkdir -m below sets each fixture's mode exactly.
umask 077

# Source setup.sh; it must load (it sets -euo pipefail and its functions).
SRC=$(cd "$(dirname "$0")/.." && pwd)/setup.sh
# shellcheck source=../setup.sh
source "$SRC"

# Create and verify the private fixture directory before any trap or removal.
base=$(mktemp -d "${TMPDIR%/}/volume-permissions.XXXXXX")
[ -n "$base" ] || { echo "mktemp returned an empty path" >&2; exit 2; }
case $base in
  "${TMPDIR%/}"/volume-permissions.??????) : ;;
  *) echo "unexpected fixture path from mktemp: $base" >&2; exit 2 ;;
esac
[ -d "$base" ] || { echo "fixture directory missing: $base" >&2; exit 2; }
[ -O "$base" ] || { echo "fixture directory not owned by you: $base" >&2; exit 2; }
[ ! -L "$base" ] || { echo "fixture directory is a symlink: $base" >&2; exit 2; }
trap 'command rm -rf "$base"' EXIT

ROOT=$base/root
LOG=$base/calls
OUT=$base/out
RC=$base/rc

# Stubs. diskutil logs every call; flags under $base switch its behaviour.
#   foreign            ROOT reports APFS container disk9 instead of disk3
#   mount_fails        diskutil mount fails (fresh path uses addVolume next)
#   addvolume_fails    diskutil apfs addVolume fails (both mount and add fail)
#   mount_makes_symlink  diskutil mount leaves a dangling symlink instead
diskutil() {
  printf 'diskutil %s\n' "$*" >>"$LOG"
  case ${1:-} in
    info)
      if [ "${2:-}" = /System/Volumes/Data ]; then
        echo '   APFS Container: disk3'
      elif [ -f "$base/foreign" ]; then
        echo '   APFS Container: disk9'
      else
        echo '   APFS Container: disk3'
      fi ;;
    mount)
      [ ! -f "$base/mount_fails" ] || return 1
      if [ -f "$base/mount_makes_symlink" ]; then
        command ln -s "$base/nowhere" "$base/root" || return 1
      else
        command mkdir -m "${FAKE_MODE:-775}" "$base/root" || return 1
      fi
      : >"$base/mounted" ;;
    apfs)
      [ ! -f "$base/addvolume_fails" ] || return 1
      command mkdir -m "${FAKE_MODE:-775}" "$base/root" || return 1
      : >"$base/mounted" ;;
    *) return 1 ;;
  esac
}

# Mount detection stub: only the fixture root, only a real (non-symlink)
# directory, and only when marked a mount or mounted by diskutil above.
is_mount() {
  [ "${1:-}" = "$base/root" ] || return 1
  [ -d "$1" ] || return 1
  [ ! -L "$1" ] || return 1
  [ -f "$base/is_a_mount" ] || [ -f "$base/mounted" ]
}

# chmod stub logs each call, then delegates to the real chmod. Tests that need
# chmod to fail redefine it and restore it afterwards.
chmod() {
  printf 'chmod %s\n' "$*" >>"$LOG"
  command chmod "$@"
}

# Remove only the known fixture paths; a removal error aborts (errexit).
fresh() {
  command rm -rf "$base/root" "$base/calls" "$base/out" "$base/rc" \
    "$base/foreign" "$base/mount_fails" "$base/addvolume_fails" \
    "$base/mount_makes_symlink" "$base/is_a_mount" "$base/mounted" \
    "$base/realdir"
  : >"$LOG"
}

# mk MODE: a plain fixture directory at $base/root; -m sets the exact mode.
mk() { command mkdir -m "$1" "$base/root"; }
mode_of() { command stat -f %Lp "$base/root"; }
sp_of() { command stat -f %Sp "$base/root"; }
saw_diskutil() { grep -q "^diskutil $1 " "$LOG"; }
chmod_lines() { grep '^chmod ' "$LOG" || true; }
no_chmod() { [ -z "$(chmod_lines)" ]; }
only_go_w() { [ "$(chmod_lines)" = "chmod go-w $base/root" ]; }
says() { grep -Fq "$1" "$OUT"; }

# Run step_volume in a subshell and capture its exit code in $RC. The
# "( step_volume ) ... || rc=$?" form keeps errexit on without aborting.
run_step() {
  local m=${1:-install} rc=0
  # shellcheck disable=SC2034 # ROOT is read by step_volume in the subshell
  ROOT=$base/root
  # shellcheck disable=SC2034 # mode is read by step_volume in the subshell
  mode=$m
  ( step_volume ) >"$OUT" 2>&1 || rc=$?
  printf '%s\n' "$rc" >"$RC"
}

pass=0 fail=0
check() {
  local what=$1; shift
  if "$@"; then
    pass=$((pass + 1))
    printf 'ok   %s\n' "$what"
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n' "$what" >&2
    [ ! -s "$RC" ] || printf '     rc=%s\n' "$(cat "$RC")" >&2
    [ ! -s "$OUT" ] || sed 's/^/     | /' "$OUT" >&2
  fi
  return 0
}

# A fixture precondition: pass prints ok, failure aborts the whole test run.
require() {
  local what=$1; shift
  if "$@"; then
    printf 'ok   %s\n' "$what"
  else
    printf 'FIXTURE ERROR: %s\n' "$what" >&2
    exit 3
  fi
}

rc_is() {
  local op=${1:-} want=${2:-}
  case $op in
    -eq) [ "$(<"$RC")" -eq "$want" ] ;;
    -ne) [ "$(<"$RC")" -ne "$want" ] ;;
    *) return 1 ;;
  esac
}

echo "freshly added volume (mount fails, addVolume succeeds)"
fresh; : >"$base/mount_fails"; FAKE_MODE=775; run_step install
check "fresh 0775 succeeds" rc_is -eq 0
check "fresh 0775 becomes 0755" [ "$(mode_of)" = 755 ]
check "fresh 0775 narrowed with only: chmod go-w, not recursive" only_go_w

fresh; : >"$base/mount_fails"; FAKE_MODE=777; run_step install
check "fresh 0777 succeeds" rc_is -eq 0
check "fresh 0777 becomes 0755 (go-w only, never widened)" [ "$(mode_of)" = 755 ]
check "fresh 0777 narrowed with only: chmod go-w" only_go_w

fresh; : >"$base/mount_fails"; FAKE_MODE=700; run_step install
check "fresh 0700 succeeds and stays 0700" rc_is -eq 0
check "fresh 0700 preserved" [ "$(mode_of)" = 700 ]
check "fresh 0700 not chmodded" no_chmod

echo "existing volume (already mounted)"
fresh; mk 775; : >"$base/is_a_mount"; run_step install
check "existing 0775 rejected" rc_is -ne 0
check "existing 0775 untouched" [ "$(mode_of)" = 775 ]
check "existing 0775 not chmodded" no_chmod
check "existing 0775 advice names chmod go-w" says "chmod go-w $base/root"
check "existing 0775 advice says dedicated volume" says "dedicated volume"

fresh; mk 1777; : >"$base/is_a_mount"
before=$(sp_of)
run_step install
after=$(sp_of)
check "existing 1777 (sticky, world-writable) rejected" rc_is -ne 0
check "existing 1777 mode string unchanged" [ "$after" = "$before" ]
check "existing 1777 not chmodded" no_chmod

fresh; mk 700; : >"$base/is_a_mount"; run_step install
check "safe rerun on existing 0700 succeeds" rc_is -eq 0
check "safe rerun keeps 0700" [ "$(mode_of)" = 700 ]
check "safe rerun not chmodded" no_chmod

echo "remounted volume (mount succeeds, so it is preexisting)"
fresh; FAKE_MODE=775; run_step install
check "remounted 0775 rejected" rc_is -ne 0
check "remounted volume was mounted by diskutil" saw_diskutil mount
check "remounted 0775 untouched" [ "$(mode_of)" = 775 ]
check "remounted 0775 not chmodded" no_chmod

echo "check / dry-run (read-only)"
fresh; mk 775; : >"$base/is_a_mount"; run_step check
check "--check existing 0775 fails" rc_is -ne 0
check "--check existing 0775 untouched" [ "$(mode_of)" = 775 ]
check "--check no chmod" no_chmod
check "--check did not mount or add a volume" \
  [ "$(grep -cE '^diskutil (apfs|mount)' "$LOG" || true)" -eq 0 ]

fresh; run_step check
check "--check missing volume returns 0" rc_is -eq 0
check "--check missing says todo" says "todo"
check "--check missing created nothing" [ ! -e "$base/root" ]
check "--check missing did not mount or add a volume" \
  [ "$(grep -cE '^diskutil (apfs|mount)' "$LOG" || true)" -eq 0 ]

echo "rejected shapes"
fresh; mk 775; run_step install
check "plain directory rejected" rc_is -ne 0
check "plain directory untouched" [ "$(mode_of)" = 775 ]
check "plain directory not chmodded" no_chmod

fresh; mk 775; : >"$base/is_a_mount"; : >"$base/foreign"; run_step install
check "wrong APFS container rejected" rc_is -ne 0
check "wrong container untouched" [ "$(mode_of)" = 775 ]
check "wrong container not chmodded" no_chmod

fresh; command ln -s "$base/nowhere" "$base/root"
require "dangling symlink root is a symlink" [ -L "$base/root" ]
run_step install
check "dangling symlink rejected" rc_is -ne 0
check "dangling symlink not chmodded" no_chmod

fresh; command mkdir -m 775 "$base/realdir"; command ln -s "$base/realdir" "$base/root"
require "symlink root is a symlink" [ -L "$base/root" ]
require "symlink root points at a directory" [ -d "$base/root" ]
run_step install
check "symlink to a directory rejected" rc_is -ne 0
check "symlink to a directory not chmodded" no_chmod
check "symlink target unchanged" [ "$(command stat -f %Lp "$base/realdir")" = 775 ]

fresh; : >"$base/mount_makes_symlink"; run_step install
check "symlink left by diskutil mount rejected" rc_is -ne 0
check "mount symlink not chmodded" no_chmod

fresh; : >"$base/mount_fails"; : >"$base/addvolume_fails"; run_step install
check "mount and addVolume both failing stop" rc_is -ne 0
check "double failure not chmodded" no_chmod
check "double failure leaves no root" [ ! -e "$base/root" ]

echo "chmod failure and verification"
fresh; : >"$base/mount_fails"; FAKE_MODE=775
chmod() { printf 'chmod %s\n' "$*" >>"$LOG"; return 1; }
run_step install
check "failing chmod stops" rc_is -ne 0
check "failing chmod reported" says "could not remove group and other write"
check "failing chmod leaves 0775" [ "$(mode_of)" = 775 ]

fresh; : >"$base/mount_fails"; FAKE_MODE=775
chmod() { printf 'chmod-noop %s\n' "$*" >>"$LOG"; return 0; }
run_step install
check "ineffective chmod stops" rc_is -ne 0
check "ineffective chmod reported" says "still writable by group or others"
check "ineffective chmod leaves 0775" [ "$(mode_of)" = 775 ]
chmod() { printf 'chmod %s\n' "$*" >>"$LOG"; command chmod "$@"; }

echo "owner check (every mounted volume, even a safe mode)"
fresh; mk 700; : >"$base/is_a_mount"
id() { case ${1:-} in -u) echo 12345 ;; *) command id "$@" ;; esac; }
run_step install
unset -f id
check "foreign owner rejected even when mode is 0700" rc_is -ne 0
check "foreign owner untouched" [ "$(mode_of)" = 700 ]
check "foreign owner not chmodded" no_chmod

echo "preflight"
for bad in . ..; do
  # shellcheck disable=SC2034 # VOLUME_NAME is read by preflight in the subshell
  VOLUME_NAME=$bad
  rc=0
  ( preflight ) >"$OUT" 2>&1 || rc=$?
  check "VOLUME_NAME $bad is rejected" [ "$rc" -ne 0 ]
done

echo "passed $pass, failed $fail"
if [ "$fail" -eq 0 ]; then
  echo "all tests passed"
  exit 0
else
  echo "$fail test(s) failed" >&2
  exit 1
fi
