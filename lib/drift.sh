#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Upstream drift guard. The package's default configuration and systemd unit follow the
# options electrs understands (internal/config_specification.toml) and its licence; both are
# compared with a reviewed copy in upstream-reviewed/. Any change stops the build until the
# kit is checked against it.
#
#   drift.sh snapshot <source-dir> <reviewed-dir>   record the files as reviewed
#   drift.sh compare  <reviewed-dir> <source-dir>   exit 1 and print a diff if they differ
set -euo pipefail

FILES=(LICENSE internal/config_specification.toml)
name() { tr '/' '_' <<<"$1"; }

case ${1:-} in
  snapshot)
    for f in "${FILES[@]}"; do install -m 0644 "$2/$f" "$3/$(name "$f")"; done ;;
  compare)
    rc=0
    for f in "${FILES[@]}"; do
      r=$2/$(name "$f")
      if [ ! -f "$r" ]; then echo "--- not yet reviewed: $f"; rc=1
      elif [ ! -f "$3/$f" ]; then echo "--- missing upstream: $f"; rc=1
      elif ! diff -u --label "reviewed/$f" --label "upstream/$f" "$r" "$3/$f"; then rc=1; fi
    done
    exit $rc ;;
  *) echo "usage: drift.sh snapshot <source> <reviewed> | compare <reviewed> <source>" >&2; exit 2 ;;
esac
