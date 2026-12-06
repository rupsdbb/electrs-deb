#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Look for a new electrs release and build it. Never publishes.
#
#   watch-electrs-releases.sh [options] [-- build-options...]
#
# Lists the fork's tags matching TAG_PATTERN (config.env) and takes the newest.
# If it is newer than the last package built in the workspace, runs
#   build-electrs-deb.sh <version> [build-options...]
# and reports the outcome. Publishing stays a separate, manual step: a successful build
# leaves the package in out/ for you to test and publish with publish-electrs-deb.sh.
# Meant to run from a timer (see systemd/ and the README), but works by hand too.
#
# A release is tried once: after a failed build it is not retried automatically (that would
# repeat the same failure every day) until you pass --retry, build it yourself, or a newer
# release appears. A run that finds another build in progress (before or as it starts its
# own) is not counted as a try.
#
# Options:
#   --workspace DIR   build workspace (default: as build-electrs-deb.sh)
#   --check           only report whether a newer release exists; build nothing
#   --retry           build the latest release even if its last automatic try failed
#   --min-age HOURS   build a tag only once this watcher has seen it this long, so that a quick
#                     follow-up fix release can replace it (default 0)
#   --notify CMD      after every build it tried (built, failed or stopped for review), run
#                     CMD with the report as its standard input (default: WATCH_NOTIFY in
#                     config.env); for example 'mail -s electrs-deb you@example.org'
#   -- ...            options for build-electrs-deb.sh, replacing the default "--prune 2"
#                     (which keeps the two newest versions in the workspace, so that
#                     unattended builds do not fill the disk); a bare -- passes none
#
# Exit status: 0 nothing new, or the new release was built; 1 the build or the release
# lookup failed; 3 the build stopped for review: every new tag does, until it is
# recorded (read what changed: the compare link, then build-electrs-deb.sh <version>
# --accept-upstream and commit upstream-reviewed/), and so does a change of electrs's
# licence or option list; 4 a newer release exists (--check only).
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
usage() { awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
[ -f "$KIT/config.env" ] || { echo "missing $KIT/config.env: copy config.env.example to config.env and edit it" >&2; exit 2; }
# shellcheck source=config.env.example
. "$KIT/config.env"

WS=${ELECTRS_DEB_WORKSPACE:-${WORKSPACE:-$HOME/electrs-deb-build}}
CHECK=0; RETRY=0; MIN_AGE=0; NOTIFY=${WATCH_NOTIFY:-}; BUILD_ARGS=(--prune 2); WS_ARG=()
while [ $# -gt 0 ]; do
  case $1 in
    --workspace) WS=$2; WS_ARG=(--workspace "$2"); shift 2 ;;
    --check) CHECK=1; shift ;;
    --retry) RETRY=1; shift ;;
    --min-age) MIN_AGE=$2; shift 2 ;;
    --notify) NOTIFY=$2; shift 2 ;;
    --) shift; BUILD_ARGS=("$@"); break ;;
    -h|--help) usage ;;
    *) echo "unknown option $1" >&2; usage 2 ;;
  esac
done
[[ $MIN_AGE =~ ^[0-9]+$ ]] || { echo "--min-age takes a number of hours" >&2; exit 2; }
for a in "${BUILD_ARGS[@]}"; do
  case $a in
    --revision|--clean|--accept-upstream|--check)
      echo "$a is not for unattended builds: run build-electrs-deb.sh yourself for that" >&2; exit 2 ;;
    # The watcher's lock and state live in the workspace it builds in: it must be the same one.
    --workspace|--workspace=*)
      echo "give --workspace before --: the watcher passes it to the build itself" >&2; exit 2 ;;
  esac
done

STATE=$WS/state/watch.env
mkdir -p "$WS/state" "$WS/logs"
exec 7>"$WS/state/.watch.lock"
flock -n 7 || { echo "another watch-electrs-releases.sh is running for $WS"; exit 0; }

REPORT=""
say() { echo "$*"; REPORT+="$*"$'\n'; }
notify() {
  [ -n "$NOTIFY" ] || return 0
  printf '%s' "$REPORT" | sh -c "$NOTIFY" || echo "warning: the notify command failed" >&2
}

# ---------------------------------------------------------------- latest release
# The newest signed release tag of the fork (git tags; the fork has no GitHub releases).
# ELECTRS_SOURCE_URL replaces SOURCE_URL (tests point it at a local repository).
URL=${ELECTRS_SOURCE_URL:-$SOURCE_URL}
PATTERN=${TAG_PATTERN:-v*-blake2b.*}
refs=$(git ls-remote --tags "$URL" 2>/dev/null) || { say "could not list the tags of $URL"; exit 1; }
LATEST=$(awk '{ print $2 }' <<<"$refs" | grep -v '\^{}$' | sed 's#^refs/tags/##' \
         | while read -r t; do if [[ $t == $PATTERN ]]; then echo "$t"; fi; done | sort -V | tail -1)
[ -n "$LATEST" ] || { say "no tag matching $PATTERN at $URL"; exit 1; }

ARCH=$(dpkg --print-architecture)
# Compared as package versions, as build-electrs-deb.sh makes them (v0.11.1-blake2b.2 ->
# 0.11.1+blake2b.2), so that a build of a branch or commit in between (0.11.1+blake2b.1+git...)
# is judged correctly.
LAST_REF=""; LAST_UPSTREAM=""
if [ -f "$WS/state/$ARCH/last.env" ]; then
  LAST_REF=$(sed -n 's/^LAST_REF=//p' "$WS/state/$ARCH/last.env")
  LAST_UPSTREAM=$(sed -n 's/^LAST_UPSTREAM=//p' "$WS/state/$ARCH/last.env")
fi
TAG_VERSION=${LATEST#v}; [[ $TAG_VERSION != *-* ]] || TAG_VERSION=${TAG_VERSION%%-*}+${TAG_VERSION#*-}
TRIED=""; TRIED_RESULT=""
if [ -f "$STATE" ]; then
  TRIED=$(sed -n 's/^TRIED=//p' "$STATE"); TRIED_RESULT=$(sed -n 's/^TRIED_RESULT=//p' "$STATE")
fi

if [ -n "$LAST_UPSTREAM" ] && ! dpkg --compare-versions "$TAG_VERSION" gt "$LAST_UPSTREAM"; then
  echo "$LATEST ($TAG_VERSION) is the newest tag; the workspace has built $LAST_UPSTREAM (${LAST_REF:-?}): nothing to do"
  exit 0
fi
say "new electrs tag: $LATEST ($TAG_VERSION; last built: ${LAST_UPSTREAM:-none}${LAST_REF:+ from $LAST_REF})"
say "  ${URL%.git}/releases/tag/$LATEST"

if [ "$CHECK" = 1 ]; then exit 4; fi

if [ "$MIN_AGE" -gt 0 ]; then
  seen=$WS/state/seen-$LATEST; [ -f "$seen" ] || touch "$seen"
  age_h=$(( ( $(date +%s) - $(stat -c %Y "$seen") ) / 3600 ))
  if [ "$age_h" -lt "$MIN_AGE" ]; then
    echo "first seen $age_h h ago; building once it is $MIN_AGE h old (--min-age)"
    exit 0
  fi
fi
if [ "$TRIED" = "$LATEST" ] && [ "$RETRY" = 0 ]; then
  echo "its automatic build already ran and ended '$TRIED_RESULT'; not trying again (--retry to force)"
  exit 0
fi
# Another build in this workspace (by hand, or a previous run still going): try next time.
# (Only a first look: a build can still start between this check and ours. The build's own
# lock catches that, and it is handled below as busy, not as a failed try.)
if ! flock -n "$WS/.lock" true 2>/dev/null; then
  echo "another build is running in $WS; trying again next time"
  exit 0
fi

# ---------------------------------------------------------------- build
LOG=$WS/logs/watch-$LATEST-$(date +%Y%m%d-%H%M%S).log
say "building: build-electrs-deb.sh $(printf '%s ' "$LATEST" "${WS_ARG[@]}" "${BUILD_ARGS[@]}")(log: $LOG)"
rc=0
"$KIT/build-electrs-deb.sh" "$LATEST" "${WS_ARG[@]}" "${BUILD_ARGS[@]}" </dev/null >"$LOG" 2>&1 || rc=$?

if [ "$rc" = 0 ]; then
  result=built
  deb=$(grep -E '^  /.*\.deb$' "$LOG" | sed 's/^ *//' | tail -1)
  say "built: ${deb:-see the log}"
  say "Not published. Test it, then publish it with:"
  say "  $KIT/publish-electrs-deb.sh ${deb:-<package>}"
  status=0
elif grep -q "^another build is running in " "$LOG"; then
  # Another build took the workspace after the check above: this release was not tried.
  echo "another build started in $WS in the meantime; trying again next time (log: $LOG)"
  exit 0
elif [ "$rc" = 3 ]; then
  result=needs-review
  say "stopped for review (a new tag, or a changed licence or option list):"
  while IFS= read -r line; do say "  $line"; done < <(sed -n '/^STOPPED FOR REVIEW/,$p' "$LOG" | head -n 20)
  say "After reviewing (the compare link; $WS/logs/upstream-drift.diff if the licence or options changed), run:"
  say "  $KIT/build-electrs-deb.sh $LATEST --accept-upstream"
  say "and commit upstream-reviewed/."
  status=3
else
  result=failed
  say "build FAILED (exit $rc). Last lines of $LOG:"
  while IFS= read -r line; do say "  $line"; done < <(tail -n 15 "$LOG")
  status=1
fi
printf 'TRIED=%s\nTRIED_RESULT=%s\n' "$LATEST" "$result" > "$STATE.new" && mv -f "$STATE.new" "$STATE"
notify
exit "$status"
