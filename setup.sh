#!/bin/bash
# mac-scratch-volume: put coding-agent temp files on their own APFS volume, so
# Time Machine's FSEvents replay of the Data volume stays small. See README.md.
#
# One file on purpose: download it, read it, run it. Safe to run again, it only
# changes what is missing. Works with the macOS system bash (3.2).
set -euo pipefail
# System tools only: Homebrew's GNU stat or find take different flags.
PATH=/usr/bin:/bin:/usr/sbin:/sbin

VOLUME_NAME=${VOLUME_NAME:-Scratch}
KEEP_DAYS=${KEEP_DAYS:-7}
ROOT=/Volumes/$VOLUME_NAME
TMP_DIR=$ROOT/tmp/
CLAUDE_DIR=$ROOT/claude
LABEL=local.mac-scratch-clean
AGENT_PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
CLEANER=$HOME/.local/libexec/mac-scratch-clean.sh
LOG_FILE=$HOME/Library/Logs/mac-scratch-clean.log
CLAUDE_SETTINGS=$HOME/.claude/settings.json
CODEX_CONFIG=$HOME/.codex/config.toml
MARK_BEGIN='# >>> mac-scratch-volume >>>'
MARK_END='# <<< mac-scratch-volume <<<'

mode=install do_claude=1 do_codex=1 pending=0 warned=0
stamp=$(date +%Y%m%d-%H%M%S)

usage() {
  cat <<'EOF'
Usage: bash setup.sh [--check | --uninstall] [--no-claude] [--no-codex]

  (no flag)    create the Scratch volume and wire Claude Code, Codex and the
               cleanup job to it; asks for sudo once, for two root-only steps
  --check      show each step as ok or todo, change nothing (alias --dry-run)
  --uninstall  stop the cleanup job and remove the config lines this script
               added; the volume and its files stay
  --no-claude  leave ~/.claude/settings.json alone
  --no-codex   leave ~/.codex/config.toml alone

Environment: VOLUME_NAME (default Scratch), KEEP_DAYS (default 7).
EOF
}

say()  { printf '%s\n' "$*"; }
ok()   { printf '  ok    %s\n' "$*"; }
did()  { printf '  done  %s\n' "$*"; }
todo() { printf '  todo  %s\n' "$*"; pending=$((pending + 1)); }
warn() { printf '  warn  %s\n' "$*"; warned=$((warned + 1)); }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# A mount point sits on a different device than its parent folder. Check the
# directory first and treat either stat failure as "not a mount" (fail closed).
is_mount() {
  local d pd
  [ -d "$1" ] || return 1
  d=$(stat -f %d "$1") || return 1
  pd=$(stat -f %d "$1/..") || return 1
  [ "$d" != "$pd" ]
}
container_of() { diskutil info "$1" 2>/dev/null | awk -F': *' '/^ *APFS Container:/ {print $2; exit}'; }
# Prints a mode as octal digits (macOS stat prints 775 for 0775).
root_mode() {
  local v
  v=$(stat -f %Lp "$ROOT") || return 1
  case $v in '' | *[!0-7]*) return 1 ;; esac
  printf '%s\n' "$v"
}

# A root that group or others can write makes the 0700 tmp folder below it fail
# tools that check every parent. Every mounted volume must be owned by root or
# by the caller. A volume added by this run is narrowed with chmod go-w when the
# caller owns it; any other group/other-writable root is reported and stops.
check_root_mode() {
  local owner perm me orig
  owner=$(stat -f %u "$ROOT") || die "could not read the owner of $ROOT"
  me=$(id -u)
  if [ "$owner" != 0 ] && [ "$owner" != "$me" ]; then
    die "$ROOT is owned by uid $owner, not by root and not by you; review who owns this volume before using it"
  fi
  perm=$(root_mode) || die "could not read the mode of $ROOT"
  [ $(( 8#$perm & 8#0022 )) -eq 0 ] && return 0
  if [ "$1" != created ]; then
    die "$ROOT is writable by group or others (mode $perm), which breaks the 0700 tmp folder; review who owns $ROOT and, only if it is a dedicated volume, run: chmod go-w $ROOT"
  fi
  if [ "$owner" != "$me" ]; then
    die "new volume $ROOT is writable by group or others (mode $perm) but is owned by root, not by you; fix its owner or mode, then rerun"
  fi
  orig=$perm
  chmod go-w "$ROOT" || die "could not remove group and other write access from $ROOT"
  perm=$(root_mode) || die "could not read the mode of $ROOT after chmod"
  [ $(( 8#$perm & 8#0022 )) -eq 0 ] || die "$ROOT is still writable by group or others after chmod (mode $perm)"
  did "restricted $ROOT from mode $orig to $perm so the 0700 tmp folder works"
}

tm_excluded() { case $(tmutil isexcluded "$1" 2>/dev/null) in '[Excluded]'*) return 0 ;; esac; return 1; }
spotlight_off() { case $(mdutil -s "$1" 2>/dev/null) in *'Indexing disabled'*) return 0 ;; esac; return 1; }

preflight() {
  [ "$(uname -s)" = Darwin ] || die "this script is for macOS"
  [ "$(id -u)" != 0 ] || die "run it as your own user, not with sudo; it asks for sudo when it needs it"
  case $VOLUME_NAME in '' | *[!A-Za-z0-9._-]*) die "VOLUME_NAME may use letters, digits, dot, dash and underscore only" ;; esac
  case $KEEP_DAYS in '' | *[!0-9]*) die "KEEP_DAYS must be a whole number of days" ;; esac
  case $VOLUME_NAME in . | ..) die "VOLUME_NAME must not be . or .." ;; esac
  case $HOME in *[\&\<\>]*) die "your home path contains &, < or >, which the launchd plist cannot hold as written" ;; esac
}

# 1. The volume: in the same APFS container as the Data volume, so it shares free
#    space and mounts at login without a password.
step_volume() {
  local data_ct ct created=0
  data_ct=$(container_of /System/Volumes/Data)
  [ -n "$data_ct" ] || die "could not find the APFS container of the Data volume"
  [ ! -L "$ROOT" ] || die "$ROOT is a symlink, not a mounted volume; pick another VOLUME_NAME"
  if ! is_mount "$ROOT"; then
    [ ! -e "$ROOT" ] || die "$ROOT exists but is not a mounted volume; move it away or pick another VOLUME_NAME"
    if [ "$mode" = check ]; then
      todo "create APFS volume $VOLUME_NAME in $data_ct (or mount it, if it exists)"
      return
    fi
    if diskutil mount "$VOLUME_NAME" >/dev/null 2>&1; then
      did "mounted the existing volume $VOLUME_NAME"
    else
      diskutil apfs addVolume "$data_ct" APFS "$VOLUME_NAME" >/dev/null || die "diskutil apfs addVolume failed"
      created=1
      did "created APFS volume $VOLUME_NAME in $data_ct"
    fi
    [ ! -L "$ROOT" ] || die "$ROOT is a symlink, not a mounted volume; pick another VOLUME_NAME"
    is_mount "$ROOT" || die "$ROOT did not mount"
  fi
  [ -d "$ROOT" ] || die "$ROOT is not a directory; pick another VOLUME_NAME"
  ct=$(container_of "$ROOT")
  [ "$ct" = "$data_ct" ] || die "$ROOT is in ${ct:-no APFS container}, not in the startup container $data_ct; pick another VOLUME_NAME"
  ok "$ROOT is an APFS volume in $data_ct"
  if [ "$created" = 1 ]; then check_root_mode created; else check_root_mode existing; fi
}

# 2. The two temp folders, each with a Time Machine exclusion that needs no root.
step_folders() {
  local d perm
  for d in "$TMP_DIR" "$CLAUDE_DIR"; do
    d=${d%/}
    if [ -d "$d" ] && tm_excluded "$d"; then
      ok "$d exists and Time Machine skips it"
    elif [ "$mode" = check ]; then
      todo "create $d and exclude it from Time Machine"
    else
      perm=755
      [ "$d" = "${TMP_DIR%/}" ] && perm=700
      mkdir -p "$d"
      chmod "$perm" "$d"
      tmutil addexclusion "$d"
      did "created $d and excluded it from Time Machine"
    fi
  done
}

# 3. Root-only: exclude the whole volume from Time Machine (the only supported way
#    to exclude a volume) and stop Spotlight from indexing temp files.
step_root() {
  if ! is_mount "$ROOT"; then
    todo "exclude $ROOT from Time Machine and turn off Spotlight on it (sudo)"
    return
  fi
  if tm_excluded "$ROOT"; then
    ok "Time Machine skips the whole volume"
  elif [ "$mode" = check ]; then
    todo "sudo tmutil addexclusion -v $ROOT"
  else
    say "  sudo  excluding $ROOT from Time Machine"
    if sudo tmutil addexclusion -v "$ROOT" && tm_excluded "$ROOT"; then
      did "Time Machine skips the whole volume"
    else
      warn "run this yourself: sudo tmutil addexclusion -v $ROOT"
    fi
  fi
  if spotlight_off "$ROOT"; then
    ok "Spotlight indexing is off on $ROOT"
  elif [ "$mode" = check ]; then
    todo "sudo mdutil -i off $ROOT"
  else
    say "  sudo  turning off Spotlight indexing on $ROOT"
    if sudo mdutil -i off "$ROOT" >/dev/null && spotlight_off "$ROOT"; then
      did "Spotlight indexing is off on $ROOT"
    else
      warn "run this yourself: sudo mdutil -i off $ROOT"
    fi
  fi
}

# 4. Claude Code reads env from ~/.claude/settings.json. JavaScript for Automation
#    ships with macOS and keeps the file's key order. Prints change lines, then
#    a line with @@, then the new file.
JXA_SETTINGS='
ObjC.import("Foundation");
function run(argv) {
  var file = argv[0], mode = argv[1];
  var want = { CLAUDE_CODE_TMPDIR: argv[2], TMPDIR: argv[3] };
  var obj = {};
  if ($.NSFileManager.defaultManager.fileExistsAtPath(file)) {
    var s = $.NSString.stringWithContentsOfFileEncodingError(file, $.NSUTF8StringEncoding, null);
    if (s.isNil()) throw new Error("cannot read " + file);
    if (s.js.trim() !== "") obj = JSON.parse(s.js);
  }
  if (obj === null || typeof obj !== "object" || Array.isArray(obj)) throw new Error("not a JSON object");
  var env = obj.env;
  if (env !== undefined && (env === null || typeof env !== "object" || Array.isArray(env))) throw new Error("env is not an object");
  var changes = [];
  Object.keys(want).forEach(function (k) {
    var cur = env ? env[k] : undefined;
    if (mode === "remove") {
      if (cur === want[k]) { delete env[k]; changes.push("remove env." + k); }
    } else if (cur !== want[k]) {
      if (!env) env = obj.env = {};
      env[k] = want[k];
      changes.push("set env." + k + " = " + want[k] + (cur === undefined ? "" : " (was " + cur + ")"));
    }
  });
  if (mode === "remove" && env && Object.keys(env).length === 0) delete obj.env;
  return changes.join("\n") + "\n@@\n" + JSON.stringify(obj, null, 2);
}'

step_claude() {
  local how=$1 out changes body tmp
  [ "$do_claude" = 1 ] || return 0
  if [ ! -d "$HOME/.claude" ]; then
    ok "Claude Code not found (no ~/.claude), skipped"
    return
  fi
  out=$(osascript -l JavaScript -e "$JXA_SETTINGS" "$CLAUDE_SETTINGS" "$how" "$CLAUDE_DIR" "$TMP_DIR") ||
    die "could not read $CLAUDE_SETTINGS as JSON; fix it, or rerun with --no-claude"
  changes=${out%%$'\n@@\n'*}
  body=${out#*$'\n@@\n'}
  if [ -z "$changes" ]; then
    if [ "$how" = add ]; then ok "Claude Code temp settings in place"; else ok "Claude Code: nothing to remove"; fi
    return
  fi
  if [ "$mode" = check ]; then
    while IFS= read -r line; do todo "Claude Code: $line"; done <<<"$changes"
    return
  fi
  [ ! -f "$CLAUDE_SETTINGS" ] || cp -p "$CLAUDE_SETTINGS" "$CLAUDE_SETTINGS.bak-$stamp"
  tmp=$(mktemp -t mac-scratch)
  printf '%s\n' "$body" >"$tmp"
  # cat keeps the file's mode, owner and any symlink in place.
  cat "$tmp" >"$CLAUDE_SETTINGS"
  rm -f "$tmp"
  while IFS= read -r line; do did "Claude Code: $line"; done <<<"$changes"
  [ ! -f "$CLAUDE_SETTINGS.bak-$stamp" ] || say "        backup: $CLAUDE_SETTINGS.bak-$stamp"
}

# 5. Codex passes [shell_environment_policy] set to the commands it runs. A table
#    may appear once per TOML file, so an existing one is left to you.
step_codex() {
  [ "$do_codex" = 1 ] || return 0
  if [ ! -d "$HOME/.codex" ]; then
    ok "Codex not found (no ~/.codex), skipped"
    return
  fi
  if [ -f "$CODEX_CONFIG" ] && grep -Eq "TMPDIR[[:space:]]*=[[:space:]]*\"${TMP_DIR//./\\.}\"" "$CODEX_CONFIG"; then
    ok "Codex TMPDIR in place"
    return
  fi
  if [ -f "$CODEX_CONFIG" ] && grep -q 'shell_environment_policy' "$CODEX_CONFIG"; then
    warn "Codex: $CODEX_CONFIG already configures shell_environment_policy; add TMPDIR = \"$TMP_DIR\" to its set table by hand"
    return
  fi
  if [ "$mode" = check ]; then
    todo "Codex: add a [shell_environment_policy] table that sets TMPDIR"
    return
  fi
  if [ -f "$CODEX_CONFIG" ]; then
    cp -p "$CODEX_CONFIG" "$CODEX_CONFIG.bak-$stamp"
    [ ! -s "$CODEX_CONFIG" ] || [ -z "$(tail -c 1 "$CODEX_CONFIG")" ] || printf '\n' >>"$CODEX_CONFIG"
  fi
  printf '\n%s\n[shell_environment_policy]\nset = { TMPDIR = "%s" }\n%s\n' \
    "$MARK_BEGIN" "$TMP_DIR" "$MARK_END" >>"$CODEX_CONFIG"
  did "Codex: TMPDIR set in $CODEX_CONFIG"
}

codex_remove() {
  local tmp
  if [ ! -f "$CODEX_CONFIG" ] || ! grep -qF "$MARK_BEGIN" "$CODEX_CONFIG"; then
    ok "Codex: nothing to remove"
    return
  fi
  cp -p "$CODEX_CONFIG" "$CODEX_CONFIG.bak-$stamp"
  tmp=$(mktemp -t mac-scratch)
  awk -v b="$MARK_BEGIN" -v e="$MARK_END" '$0 == b {skip = 1; next} $0 == e {skip = 0; next} !skip' "$CODEX_CONFIG" >"$tmp"
  cat "$tmp" >"$CODEX_CONFIG"
  rm -f "$tmp"
  did "Codex: removed the TMPDIR table"
}

# 6. The cleanup job. launchd runs it daily at 04:30, or at the next wake.
cleaner_text() {
  cat <<'CLEANER'
#!/bin/bash
# Installed by mac-scratch-volume setup.sh. Deletes files on the Scratch volume
# that nobody has modified for KEEP_DAYS days, then empty folders of that age.
# Exit codes: 0 done, 1 some deletes failed, 2 Scratch not mounted,
# 3 the Scratch path exists but is not its own volume (refuses to delete).
set -euo pipefail
PATH=/usr/bin:/bin:/usr/sbin:/sbin

root=${SCRATCH_ROOT:-/Volumes/Scratch}
keep_days=${KEEP_DAYS:-7}

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*"; }

if [ ! -d "$root" ]; then
  log "skip: $root is not mounted"
  exit 2
fi
# If the volume is ever unmounted and something recreates the path as a plain
# folder, this check keeps the job from deleting anything on the startup disk.
if [ "$(stat -f %d "$root")" = "$(stat -f %d "$root/..")" ]; then
  log "refuse: $root is not a mount point"
  exit 3
fi

failed=0
clean() {
  # $1 folder, $2 minimum depth for empty folders (2 keeps claude/claude-<uid>)
  local dir=$1 dir_depth=$2 files dirs rc=0
  [ -d "$dir" ] || return 0
  files=$(find -x "$dir" -mindepth 1 \( -type f -o -type l \) -mtime +"$keep_days" -print -delete 2>/dev/null | wc -l) || rc=$?
  dirs=$(find -x "$dir" -mindepth "$dir_depth" -type d -empty -mtime +"$keep_days" -print -delete 2>/dev/null | wc -l) || rc=$?
  log "$dir: deleted $((files)) files, $((dirs)) empty folders (find rc=$rc)"
  [ "$rc" -eq 0 ] || failed=1
}

clean "$root/tmp" 1
clean "$root/claude" 2

free_gb=$(df -g "$root" | awk 'NR == 2 {print $4}')
used_gb=$({ du -sg "$root/tmp" "$root/claude" 2>/dev/null || true; } | awk '{s += $1} END {print s + 0}')
log "done: Scratch holds about ${used_gb} GB, the container has ${free_gb} GB free"
exit "$failed"
CLEANER
}

plist_text() {
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$CLEANER</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>SCRATCH_ROOT</key>
    <string>$ROOT</string>
    <key>KEEP_DAYS</key>
    <string>$KEEP_DAYS</string>
  </dict>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key>
    <integer>4</integer>
    <key>Minute</key>
    <integer>30</integer>
  </dict>
  <key>LowPriorityIO</key>
  <true/>
  <key>Nice</key>
  <integer>10</integer>
  <key>StandardOutPath</key>
  <string>$LOG_FILE</string>
  <key>StandardErrorPath</key>
  <string>$LOG_FILE</string>
</dict>
</plist>
PLIST
}

step_agent() {
  local domain want_cleaner want_plist try
  domain=gui/$(id -u)
  want_cleaner=$(cleaner_text)
  want_plist=$(plist_text)
  if [ -f "$CLEANER" ] && [ "$(cat "$CLEANER")" = "$want_cleaner" ] &&
    [ -f "$AGENT_PLIST" ] && [ "$(cat "$AGENT_PLIST")" = "$want_plist" ] &&
    launchctl print "$domain/$LABEL" >/dev/null 2>&1; then
    ok "cleanup job $LABEL loaded (daily 04:30, keeps $KEEP_DAYS days)"
    return
  fi
  if [ "$mode" = check ]; then
    todo "install and load the cleanup job $LABEL"
    return
  fi
  mkdir -p "$(dirname "$CLEANER")" "$(dirname "$AGENT_PLIST")" "$(dirname "$LOG_FILE")"
  printf '%s\n' "$want_cleaner" >"$CLEANER"
  chmod 755 "$CLEANER"
  printf '%s\n' "$want_plist" >"$AGENT_PLIST"
  chmod 644 "$AGENT_PLIST"
  plutil -lint -s "$AGENT_PLIST" || die "the generated plist does not parse: $AGENT_PLIST"
  launchctl bootout "$domain/$LABEL" 2>/dev/null || true
  # bootstrap right after bootout sometimes fails while the old job unloads.
  for try in 1 2 3; do
    launchctl bootstrap "$domain" "$AGENT_PLIST" 2>/dev/null && break
    [ "$try" = 3 ] && die "launchctl bootstrap failed for $AGENT_PLIST"
    sleep 1
  done
  did "cleanup job $LABEL loaded (daily 04:30, keeps $KEEP_DAYS days)"
}

uninstall() {
  say "mac-scratch-volume: removing the cleanup job and config lines"
  if launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null; then
    did "stopped $LABEL"
  else
    ok "$LABEL was not loaded"
  fi
  rm -f "$AGENT_PLIST" "$CLEANER"
  did "removed $AGENT_PLIST and $CLEANER"
  step_claude remove
  [ "$do_codex" = 1 ] && [ -d "$HOME/.codex" ] && codex_remove
  say ""
  say "The volume and its files stay. Restart Claude Code and Codex to go back to the system temp folder."
  say "To delete the volume and everything on it: diskutil apfs deleteVolume $VOLUME_NAME"
}

main() {
  while [ $# -gt 0 ]; do
    case $1 in
      --check | --dry-run) mode=check ;;
      --uninstall) mode=uninstall ;;
      --no-claude) do_claude=0 ;;
      --no-codex) do_codex=0 ;;
      -h | --help) usage; exit 0 ;;
      *) usage >&2; exit 64 ;;
    esac
    shift
  done
  preflight
  if [ "$mode" = uninstall ]; then
    uninstall
    return
  fi
  if [ "$mode" = check ]; then say "mac-scratch-volume: checking $ROOT"; else say "mac-scratch-volume: setting up $ROOT"; fi
  step_volume
  step_folders
  step_root
  step_claude add
  step_codex
  step_agent
  say ""
  if [ "$mode" = check ]; then
    if [ "$pending" -eq 0 ] && [ "$warned" -eq 0 ]; then say "All in place."; return 0; fi
    say "$pending step(s) to do, $warned warning(s). Run: bash setup.sh"
    return 1
  fi
  say "Restart your Claude Code and Codex sessions. Running ones keep their old temp folder."
  say "Check any time with: bash setup.sh --check"
  [ "$warned" -eq 0 ] || return 1
}

# Run main unless this file is sourced (the tests source it).
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  main "$@"
fi
