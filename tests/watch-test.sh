#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Offline test of watch-electrs-releases.sh: a copy of the kit whose build script is a
# stand-in, and a local git repository with tags in place of the fork. No network, no sudo.
set -u
KIT=$(cd "$(dirname "$0")/.." && pwd)
P=0 F=0
ok() { if [ "$1" = "$2" ]; then echo "PASS: $3"; P=$((P + 1)); else echo "FAIL: $3 (got '$1', want '$2')"; F=$((F + 1)); fi; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/kit"; cp "$KIT/watch-electrs-releases.sh" "$T/kit/"
cat > "$T/kit/config.env" <<EOT
SOURCE_URL=$T/repo
TAG_PATTERN="v*-blake2b.*"
WORKSPACE=$T/ws
WATCH_NOTIFY="cat >> $T/notified"
EOT
# Stand-in build: the result comes from $T/result; records its arguments; writes state as the
# real build does on success.
cat > "$T/kit/build-electrs-deb.sh" <<'EOT'
#!/bin/bash
echo "$@" >> "$T_DIR/calls"
r=$(cat "$T_DIR/result")
case $r in
  ok) a=$(dpkg --print-architecture); mkdir -p "$T_DIR/ws/state/$a"
      v=${1#v}; [[ $v != *-* ]] || v=${v%%-*}+${v#*-}
      printf 'LAST_REF=%s\nLAST_UPSTREAM=%s\n' "$1" "$v" > "$T_DIR/ws/state/$a/last.env"
      echo "  /out/electrs_x_$a.deb"; exit 0 ;;
  review) echo "STOPPED FOR REVIEW: tag $1 is not yet reviewed"; exit 3 ;;
  *) echo "boom"; exit 1 ;;
esac
EOT
chmod +x "$T/kit/build-electrs-deb.sh"; export T_DIR=$T
git init -q "$T/repo"; git -C "$T/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 1
tag() { git -C "$T/repo" tag "$1"; }
W() { "$T/kit/watch-electrs-releases.sh" "$@" >"$T/out" 2>&1; echo $?; }
calls() { wc -l < "$T/calls" 2>/dev/null | tr -d ' ' || echo 0; }

ok "$(W)" 1 "no matching tag: lookup fails"
tag v0.10.10; tag v0.10.10-blake2b.2; tag v0.10.10-blake2b.10
ok "$(W --check)" 4 "--check reports a new tag"
grep -q 'new electrs tag: v0.10.10-blake2b.10 ' "$T/out"; ok $? 0 "newest by version sort (.10 > .2), plain v0.10.10 ignored"
echo review > "$T/result"
ok "$(W)" 3 "new tag stops for review"
grep -q 'accept-upstream' "$T/notified"; ok $? 0 "review report sent to the notify command"
ok "$(sed -n 1p "$T/calls")" "v0.10.10-blake2b.10 --prune 2" "build called with the tag and --prune 2"
ok "$(W)" 0 "not retried automatically"; ok "$(calls)" 1 "  (no second build)"
echo ok > "$T/result"
ok "$(W --retry)" 0 "--retry builds it"
ok "$(W)" 0 "built tag: nothing to do"; ok "$(calls)" 2 "  (no further build)"
tag v0.10.10-blake2b.11; echo fail > "$T/result"
ok "$(W -- --no-lintian)" 1 "failed build reported"
ok "$(sed -n 3p "$T/calls")" "v0.10.10-blake2b.11 --no-lintian" "build options after -- replace the default"
ok "$(W -- --accept-upstream)" 2 "--accept-upstream refused for unattended builds"
tag v0.10.10-blake2b.12
ok "$(W --min-age 1)" 0 "--min-age waits for a newly seen tag"; ok "$(calls)" 3 "  (no build yet)"
# after a manual build of a branch or commit (LAST_REF is not a tag): compared as versions
a=$(dpkg --print-architecture)
printf 'LAST_REF=blake2b-0.11\nLAST_UPSTREAM=0.10.10+blake2b.12+git20270101.000000.abcdef0\n' > "$T/ws/state/$a/last.env"
ok "$(W --check)" 0 "a newer snapshot build: the tag is not newer, nothing to do"
printf 'LAST_REF=0123456789abcdef0123456789abcdef01234567\nLAST_UPSTREAM=0.10.10+blake2b.11+git20270101.000000.abcdef0\n' > "$T/ws/state/$a/last.env"
ok "$(W --check)" 4 "an older snapshot build: the tag is newer"
printf '\n%s passed, %s failed\n' "$P" "$F"; [ "$F" = 0 ]
