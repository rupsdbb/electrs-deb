#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Build a native Debian package of electrs from the rupsdbb/electrs fork (romanz/electrs with
# Jason Sopko's Bitcoin Knots BLAKE2b support).
#
#   build-electrs-deb.sh [REF] [options]
#
# REF is a tag, branch or full commit hash of SOURCE_URL (default: the newest tag matching
# TAG_PATTERN in config.env). The package is for this machine's architecture (amd64 or arm64):
# build on each architecture you install on.
#
# Trust: the tag (or, for a branch or commit, the commit) must carry a valid signature by
# SIGNING_KEY. The key is read from upstream-reviewed/signing-key.asc (committed; fetched from
# https://github.com/<owner>.gpg on first use and checked against SIGNING_KEY). A tag not yet
# listed in upstream-reviewed/tags stops the build for review (exit 3), as does a change of
# electrs's licence or option list; a listed tag that now points elsewhere is refused.
#
# Toolchain: Debian's own cargo/rustc and clang (bindgen); RocksDB is Debian's librocksdb,
# linked dynamically (security fixes come with apt upgrade); crates from Cargo.lock
# (cargo --locked, checksummed by cargo).
#
# Options:
#   --workspace DIR   work directory (default: $ELECTRS_DEB_WORKSPACE, else WORKSPACE)
#   --revision N      Debian revision (default: automatic, see below)
#   --message TEXT    extra changelog bullet (repeatable)
#   --no-lintian      skip the Lintian check
#   --clean           rebuild instead of reusing this commit's cached build
#   --check           preflight only: resolve and verify the source, compare upstream files
#   --accept-upstream after reviewing, record this tag and the upstream files as reviewed
#   --prune N         afterwards keep only the N newest commits in the workspace
#
# Version: Cargo.toml's version, plus the tag's suffix for a tag v<version>-<suffix>
# (v0.11.1-blake2b.1 -> 0.11.1+blake2b.1); other commits get +git<UTC date>.<commit>
# appended to the newest tag reachable from them. Debian revision: 1 for a new upstream
# version; the previous one again if nothing that goes into the package changed; previous+1
# if the same commit is rebuilt with different inputs (packaging, kit or toolchain).
set -euo pipefail

KIT=$(cd "$(dirname "$0")" && pwd)
ORIG_ARGS=("$@")
usage() { awk 'NR > 2 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
for arg in "$@"; do case $arg in -h|--help) usage ;; esac; done
[ -f "$KIT/config.env" ] || { echo "missing $KIT/config.env: copy config.env.example to config.env and edit it" >&2; exit 2; }
# shellcheck source=config.env.example
. "$KIT/config.env"
case "${MAINTAINER:-}" in
  ""|*@example.org*) echo "set MAINTAINER in $KIT/config.env (it goes into the package)" >&2; exit 2 ;;
esac
# Debian control and changelog format: "Name <address>".
[[ $MAINTAINER =~ ^[^\<\>@]*[^[:space:]\<\>@][[:space:]]+\<[^[:space:]\<\>]+@[^[:space:]\<\>]+\>$ ]] \
  || { echo "MAINTAINER in $KIT/config.env must look like: Your Name <you@example.net> (got: $MAINTAINER)" >&2; exit 2; }
: "${SOURCE_URL:?set SOURCE_URL in config.env}"
TAG_PATTERN=${TAG_PATTERN:-v*-blake2b.*}
SIGNING_KEY=$(tr -d ' ' <<<"${SIGNING_KEY:-}" | tr a-f A-F)
[[ $SIGNING_KEY =~ ^[0-9A-F]{40}$ ]] || { echo "SIGNING_KEY in config.env must be a 40-digit fingerprint" >&2; exit 2; }

REF=""; REVISION=""; MESSAGES=(); LINTIAN=1; CLEAN=0; CHECK_ONLY=0; ACCEPT=0; PRUNE=0
WS=${ELECTRS_DEB_WORKSPACE:-${WORKSPACE:-$HOME/electrs-deb-build}}
while [ $# -gt 0 ]; do
  case $1 in
    --workspace) WS=$2; shift 2 ;;
    --revision) REVISION=$2; shift 2 ;;
    --message) MESSAGES+=("$2"); shift 2 ;;
    --no-lintian) LINTIAN=0; shift ;;
    --clean) CLEAN=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --accept-upstream) ACCEPT=1; shift ;;
    --prune) PRUNE=$2; shift 2 ;;
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage 2 ;;
    *) [ -z "$REF" ] || usage 2; REF=$1; shift ;;
  esac
done
[[ -z $REF || $REF =~ ^[A-Za-z0-9._/+-]+$ ]] || { echo "REF contains unsupported characters: $REF" >&2; exit 2; }
[[ -z $REVISION || $REVISION =~ ^[1-9][0-9]*$ ]] || { echo "--revision must be a positive integer" >&2; exit 2; }
[[ $PRUNE =~ ^[0-9]+$ ]] || { echo "--prune takes a number" >&2; exit 2; }

DEB_ARCH=$(dpkg --print-architecture)
case $DEB_ARCH in amd64|arm64) ;; *) echo "unsupported architecture $DEB_ARCH (amd64 and arm64 are supported)" >&2; exit 2 ;; esac
if [ -z "${DIST:-}" ]; then DIST=$(. /etc/os-release && echo "${VERSION_CODENAME:-}"); fi
[ -n "$DIST" ] || { echo "cannot tell the Debian release; set DIST in config.env" >&2; exit 2; }

NEED=(git curl ca-certificates gnupg cargo rustc clang libclang-dev cmake build-essential pkg-config librocksdb-dev
      binutils file python3 dpkg-dev lintian util-linux iproute2 help2man)
# --check resolves and verifies the source only: no compilers needed.
[ "$CHECK_ONLY" = 0 ] || NEED=(git curl ca-certificates gnupg python3 dpkg-dev util-linux)
missing_packages() {
  local p
  for p in "${NEED[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || echo "$p"
  done
}

# Re-run in a clean environment (no rustup, cargo or git settings of the caller's) and in a
# process group of our own. sudo, which may ask for a password, comes before that.
if [ -z "${ELECTRS_DEB_CLEAN_ENV:-}" ]; then
  mapfile -t missing < <(missing_packages)
  if [ ${#missing[@]} -gt 0 ]; then
    command -v sudo >/dev/null 2>&1 || { echo "missing build dependencies: ${missing[*]} (install them as root and re-run)" >&2; exit 1; }
    echo "installing build dependencies: ${missing[*]}"
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" || {
      echo "could not install build dependencies (stale package lists? run: sudo apt-get update)" >&2; exit 1; }
  fi
  unshare -rn true 2>/dev/null || { echo "unprivileged user namespaces are required (unshare -rn)" >&2; exit 1; }
  exec env -i ELECTRS_DEB_CLEAN_ENV=1 HOME="$HOME" USER="${USER:-$(id -un)}" LOGNAME="${LOGNAME:-$(id -un)}" \
    PATH=/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8 TERM="${TERM:-dumb}" \
    ${ELECTRS_DEB_WORKSPACE:+ELECTRS_DEB_WORKSPACE="$ELECTRS_DEB_WORKSPACE"} \
    setsid --wait bash "$KIT/$(basename "$0")" "${ORIG_ARGS[@]}"
fi
trap 'trap - INT TERM HUP; echo "interrupted; stopping all build processes" >&2; kill -TERM 0 2>/dev/null; exit 130' INT TERM HUP

mkdir -p "$WS"; WS=$(cd "$WS" && pwd -P)
mkdir -p "$WS"/{cache/cargo,src,build,stage,out,state/"$DEB_ARCH",logs,gnupg}
chmod 0700 "$WS/gnupg"
exec 9>"$WS/.lock"; flock -n 9 || { echo "another build is running in $WS" >&2; exit 1; }
export HOME=$WS/xdg/home XDG_CONFIG_HOME=$WS/xdg/config XDG_CACHE_HOME=$WS/xdg/cache \
       GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null CARGO_HOME=$WS/cache/cargo CARGO_TERM_COLOR=never \
       GNUPGHOME=$WS/gnupg CI=1
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME"
export TMPDIR=$WS/tmp; mkdir -p "$TMPDIR"; find "$TMPDIR" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} +
LOG=$WS/logs/build-$(date +%Y%m%d-%H%M%S).log
exec > >(tee -a "$LOG") 2>&1
T0=$(date +%s)
step() { printf '\n=== [%s +%ss] %s\n' "$(date +%T)" "$(( $(date +%s) - T0 ))" "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }
review() { printf 'STOPPED FOR REVIEW: %s\n' "$*" >&2; exit 3; }
retry() {
  local n=$1 i=1; shift
  until "$@"; do
    [ "$i" -ge "$n" ] && return 1
    echo "retry $i/$n in $((i * 10))s: $*" >&2; sleep $((i * 10)); i=$((i + 1))
  done
}
STATE=$WS/state/$DEB_ARCH
REVIEWED=$KIT/upstream-reviewed
PINS=$REVIEWED/tags

step "Host prerequisites"
mapfile -t missing < <(missing_packages)
[ ${#missing[@]} -eq 0 ] || die "build dependencies still missing: ${missing[*]}"
RUST_VERSION=$(rustc --version 2>/dev/null | awk '{print $2}' || true)
echo "building for $DEB_ARCH, $DIST; Rust ${RUST_VERSION:-(not needed for --check)}"

# ----------------------------------------------------------------------------- signing key
step "Signing key $SIGNING_KEY"
KEYFILE=$REVIEWED/signing-key.asc
key_fprs() { gpg --batch --with-colons --show-keys "$1" 2>/dev/null | awk -F: '$1 == "fpr" { print $10 }'; }
if [ ! -f "$KEYFILE" ]; then
  owner=$(sed -E 's#^(https://github\.com/|git@github\.com:)([^/]+)/.*#\2#' <<<"$SOURCE_URL")
  [ "$owner" != "$SOURCE_URL" ] || die "no $KEYFILE and SOURCE_URL is not on GitHub: put the signing key there yourself"
  retry 3 curl -fsSL -o "$TMPDIR/key.asc" "https://github.com/$owner.gpg" || die "cannot fetch https://github.com/$owner.gpg"
  key_fprs "$TMPDIR/key.asc" | grep -qx "$SIGNING_KEY" || die "https://github.com/$owner.gpg does not contain $SIGNING_KEY"
  # Keep only the signing key (the account may list others).
  rm -rf "$TMPDIR/kg"; mkdir -m 0700 "$TMPDIR/kg"
  gpg --homedir "$TMPDIR/kg" --batch --quiet --import "$TMPDIR/key.asc"
  gpg --homedir "$TMPDIR/kg" --batch --armor --export-options export-minimal --export "$SIGNING_KEY" > "$KEYFILE"
  rm -rf "$TMPDIR/kg" "$TMPDIR/key.asc"
  echo "fetched from https://github.com/$owner.gpg into $KEYFILE (commit it)"
fi
[ "$(key_fprs "$KEYFILE" | head -1)" = "$SIGNING_KEY" ] || die "$KEYFILE is not the key $SIGNING_KEY"
rm -rf "$GNUPGHOME"; mkdir -m 0700 "$GNUPGHOME"
gpg --batch --quiet --import "$KEYFILE" 2>/dev/null
echo "$SIGNING_KEY:6:" | gpg --batch --quiet --import-ownertrust
gpg --batch --with-colons --list-keys "$SIGNING_KEY" | awk -F: '$1 == "pub" { exit ($2 ~ /[rex]/) }' \
  || die "key $SIGNING_KEY is revoked or expired"

# ----------------------------------------------------------------------------- source
step "Source: ${REF:-newest tag $TAG_PATTERN} from $SOURCE_URL"
REMOTE=$(retry 3 git ls-remote "$SOURCE_URL") || die "cannot reach $SOURCE_URL (network?)"
if [ -z "$REF" ]; then
  REF=$(awk '{ print $2 }' <<<"$REMOTE" | grep '^refs/tags/' | grep -v '\^{}$' | sed 's#^refs/tags/##' \
        | while read -r t; do if [[ $t == $TAG_PATTERN ]]; then echo "$t"; fi; done | sort -V | tail -1)
  [ -n "$REF" ] || die "no tag matching $TAG_PATTERN at $SOURCE_URL"
fi
IS_TAG=0; TAG_OBJ=""
if [[ $REF =~ ^[0-9a-f]{40}$ ]]; then
  COMMIT=$REF
else
  COMMIT=$(awk -v r="$REF" '$2 == "refs/tags/" r "^{}" { p = $1 } $2 == "refs/tags/" r { t = $1 }
    $2 == "refs/heads/" r { h = $1 } END { print (p != "" ? p : (t != "" ? t : h)) }' <<<"$REMOTE")
  [ -n "$COMMIT" ] || die "$REF is neither a tag nor a branch of $SOURCE_URL"
  if awk -v r="refs/tags/$REF" '$2 == r { f = 1 } END { exit !f }' <<<"$REMOTE"; then
    IS_TAG=1; TAG_OBJ=$(awk -v r="refs/tags/$REF" '$2 == r { print $1 }' <<<"$REMOTE")
  fi
fi
SHORT=${COMMIT:0:7}
SRC=$WS/src/electrs-${COMMIT:0:12}
if [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC.part"; git init -q "$SRC.part"
  git -C "$SRC.part" remote add origin "$SOURCE_URL"
  # Enough history to find the tag a snapshot follows; tags for their signatures.
  retry 3 git -C "$SRC.part" fetch -q --filter=blob:none --tags origin "$COMMIT" || die "cannot fetch commit $COMMIT"
  git -C "$SRC.part" checkout -q --detach "$COMMIT"
  mv "$SRC.part" "$SRC"
fi
[ "$(git -C "$SRC" rev-parse HEAD)" = "$COMMIT" ] || die "checkout $SRC is not at $COMMIT"
touch "$SRC"
if [ "$IS_TAG" = 1 ]; then
  [ "$(git -C "$SRC" rev-parse "refs/tags/$REF")" = "$TAG_OBJ" ] || retry 3 git -C "$SRC" fetch -q -f origin "refs/tags/$REF:refs/tags/$REF" \
    || die "cannot fetch tag $REF from $SOURCE_URL"
  [ "$(git -C "$SRC" cat-file -t "refs/tags/$REF")" = tag ] || die "$REF is a lightweight tag: it cannot carry a signature"
  out=$(git -C "$SRC" verify-tag --raw "refs/tags/$REF" 2>&1) || { echo "$out"; die "tag $REF has no valid signature by $SIGNING_KEY"; }
  grep -q "VALIDSIG $SIGNING_KEY " <<<"$out" || { echo "$out"; die "tag $REF is not signed by $SIGNING_KEY"; }
  echo "tag $REF: good signature by $SIGNING_KEY"
else
  out=$(git -C "$SRC" verify-commit --raw "$COMMIT" 2>&1) || { echo "$out"; die "commit $COMMIT has no valid signature by $SIGNING_KEY"; }
  grep -q "VALIDSIG $SIGNING_KEY " <<<"$out" || { echo "$out"; die "commit $COMMIT is not signed by $SIGNING_KEY"; }
  echo "commit $SHORT: good signature by $SIGNING_KEY"
fi

CARGO_VERSION=$(sed -n '/^\[package\]/,/^\[/ s/^version *= *"\(.*\)"/\1/p' "$SRC/Cargo.toml" | head -1)
[[ $CARGO_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Cargo.toml has an unusable version '$CARGO_VERSION'"
deb_of_tag() {  # v0.11.1-blake2b.1 -> 0.11.1+blake2b.1; v0.11.1 -> 0.11.1
  local t=${1#v}
  if [ "$t" = "$CARGO_VERSION" ]; then echo "$CARGO_VERSION"; return 0; fi
  [[ $t == "$CARGO_VERSION"-?* ]] || return 1    # v0.11.10-x must not match 0.11.1
  echo "$CARGO_VERSION+${t#"$CARGO_VERSION"-}"
}
SUBJECT=$(git -C "$SRC" log -1 --format=%s)
if [ "$IS_TAG" = 1 ]; then
  UPSTREAM=$(deb_of_tag "$REF") || die "tag $REF does not match Cargo.toml's version $CARGO_VERSION"
else
  base=$(git -C "$SRC" describe --tags --abbrev=0 --match "$TAG_PATTERN" 2>/dev/null || true)
  b=""; [ -z "$base" ] || b=$(deb_of_tag "$base" || true)
  DATE_C=$(TZ=UTC git -C "$SRC" log -1 --format=%cd --date=format-local:%Y%m%d.%H%M%S)
  UPSTREAM=${b:-$CARGO_VERSION}+git$DATE_C.$SHORT
fi
ROCKSDB_VERSION=$(dpkg-query -W -f='${Version}' librocksdb-dev 2>/dev/null | sed 's/-[^-]*$//' || true)
grep -q '^name = "rust-librocksdb-sys"' "$SRC/Cargo.lock" \
  || die "Cargo.lock has no rust-librocksdb-sys: this kit links Debian's librocksdb (electrs 0.11 or later)"
HOMEPAGE=$(sed -E 's#^git@github.com:#https://github.com/#; s#\.git$##' <<<"$SOURCE_URL")
echo "$REF = $COMMIT ($SUBJECT)"
echo "electrs $CARGO_VERSION, package upstream version $UPSTREAM, RocksDB ${ROCKSDB_VERSION:-?}"

# ----------------------------------------------------------------------------- review gate
step "Review gate"
newest_pin() { awk '{ print $1 }' "$PINS" 2>/dev/null | sort -V | tail -n 1; }
pinned=""
[ "$IS_TAG" = 0 ] || pinned=$(awk -v t="$REF" '$1 == t { print $2 }' "$PINS" 2>/dev/null || true)
# A recorded tag that now points elsewhere is refused before anything is written.
[ -z "$pinned" ] || [ "$pinned" = "$COMMIT" ] \
  || die "tag $REF was reviewed as $pinned but now points to $COMMIT (re-tagged upstream): refusing"
if [ "$ACCEPT" = 1 ]; then
  if [ "$IS_TAG" = 1 ]; then
    touch "$PINS"
    awk -v t="$REF" '$1 != t' "$PINS" > "$PINS.new"; echo "$REF $COMMIT" >> "$PINS.new"
    sort -V "$PINS.new" > "$PINS"; rm -f "$PINS.new"
    pinned=$COMMIT
  fi
  # The snapshot of the licence and option list belongs to the newest accepted tag (or to the
  # branch or commit accepted): accepting an older tag records only its pin.
  if [ "$IS_TAG" = 0 ] || [ "$(newest_pin)" = "$REF" ]; then
    bash "$KIT/lib/drift.sh" snapshot "$SRC" "$REVIEWED"
    echo "recorded $([ "$IS_TAG" = 1 ] && echo "tag $REF and ")the upstream files of $SHORT as reviewed in $REVIEWED (commit it)"
  else
    echo "recorded tag $REF as reviewed; the snapshot of the upstream files stays that of $(newest_pin) (commit upstream-reviewed/)"
  fi
fi
# The licence and option list are compared for a branch or commit, a tag not yet reviewed, and
# the newest reviewed tag; an older reviewed tag was compared when it was accepted.
drift=0
if [ "$IS_TAG" = 0 ] || [ -z "$pinned" ] || [ "$(newest_pin)" = "$REF" ]; then
  bash "$KIT/lib/drift.sh" compare "$REVIEWED" "$SRC" > "$WS/logs/upstream-drift.diff" || drift=1
fi
if [ "$IS_TAG" = 1 ] && [ -z "$pinned" ]; then
  [ "$drift" = 0 ] || cat "$WS/logs/upstream-drift.diff"
  review "tag $REF ($COMMIT) is not yet reviewed. Read what changed:
  $HOMEPAGE/compare/$(newest_pin | grep . || echo "v$CARGO_VERSION")...$REF
$([ "$drift" = 0 ] || echo "  electrs's licence or option list changed as well (diff above, also in $WS/logs/upstream-drift.diff):
  check packaging/config.toml and the unit against it.")
then run: build-electrs-deb.sh $REF --accept-upstream   and commit upstream-reviewed/"
fi
if [ "$IS_TAG" = 1 ]; then echo "tag $REF reviewed ($COMMIT)"; else echo "not a tag: building commit $SHORT on its signature alone"; fi
if [ "$drift" = 1 ]; then
  cat "$WS/logs/upstream-drift.diff"
  review "electrs's licence or option list changed since the last review (diff above, also in
  $WS/logs/upstream-drift.diff). Check packaging/config.toml and the unit against it, then
  re-run with --accept-upstream and commit upstream-reviewed/."
fi
if [ -f "$WS/logs/upstream-drift.diff" ] && [ "$drift" = 0 ] && { [ "$IS_TAG" = 0 ] || [ "$(newest_pin)" = "$REF" ]; }; then
  echo "upstream licence and options match the reviewed copy"
else
  echo "older reviewed tag: its licence and options were compared when it was accepted"
fi
if [ "$CHECK_ONLY" = 1 ]; then step "Preflight passed (--check)"; exit 0; fi

# ----------------------------------------------------------------------------- build
BLD=$WS/build/${COMMIT:0:12}-$DEB_ARCH
# The cached binary is reused only if the build commands, Rust and the native inputs (RocksDB's
# headers and library, clang/libclang for the generated RocksDB bindings) are unchanged.
NATIVE=$(dpkg-query -W -f='${Package}=${Version}\n' librocksdb-dev clang libclang-dev 2>/dev/null | sort)
RECIPE=$(sed -n '/^# >>> build/,/^# <<< build/p' "$KIT/build-electrs-deb.sh" | grep -v '^[[:space:]]*#' | { cat; echo "$RUST_VERSION"; echo "$NATIVE"; } | sha256sum | cut -c1-16)
if [ "$CLEAN" = 1 ] || { [ -e "$BLD/.done" ] && [ "$(cat "$BLD/.done")" != "$RECIPE" ]; }; then rm -rf "$BLD"; fi
if [ ! -e "$BLD/.done" ]; then
# >>> build
  step "cargo build (5-15 minutes)"
  rm -rf "$BLD"; mkdir -p "$BLD"
  git -C "$SRC" checkout -q -- . && git -C "$SRC" clean -qfdx
  (
    set -e
    cd "$SRC"
    retry 3 cargo fetch --locked
    export CARGO_TARGET_DIR=$WS/build/target-$DEB_ARCH SOURCE_DATE_EPOCH=$(git log -1 --format=%ct)
    export RUSTFLAGS="-C relro-level=full --remap-path-prefix=$SRC=/build/electrs --remap-path-prefix=$CARGO_HOME=/cargo --remap-path-prefix=$CARGO_TARGET_DIR=/target"
    # Debian's librocksdb instead of the bundled copy (rust-librocksdb-sys honours these).
    export ROCKSDB_INCLUDE_DIR=/usr/include ROCKSDB_LIB_DIR=/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH)
    export CFLAGS="-O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2" CXXFLAGS="-O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2"
    cargo build --locked --offline --release
    install -m 0755 "$CARGO_TARGET_DIR/release/electrs" "$BLD/electrs"
    cargo metadata --locked --offline --format-version 1 \
      | python3 -I -c 'import json,sys
d = json.load(sys.stdin)
for p in sorted(d["packages"], key=lambda p: (p["name"], p["version"])):
    print("\t".join([p["name"], p["version"], p.get("license") or "UNSPECIFIED", p.get("repository") or "-"]))' > "$BLD/licenses.tsv"
  ) || die "the build failed (see above)"
  git -C "$SRC" diff --quiet -- Cargo.lock || die "the build changed Cargo.lock (out of date upstream)"
  ldd "$BLD/electrs" | grep -q 'librocksdb\.so' || die "electrs is not linked to Debian's librocksdb"
  strip --remove-section=.comment --remove-section=.note --strip-unneeded "$BLD/electrs"
  echo "$RECIPE" > "$BLD/.done"
# <<< build
else
  step "Build: cached ($BLD)"
fi
file -b "$BLD/electrs" | grep -q "ELF 64-bit.*$( [ "$DEB_ARCH" = amd64 ] && echo x86-64 || echo aarch64 )" || die "electrs is not a $DEB_ARCH binary"

# Library dependencies of the binary (they go into Depends, so they count as an input below).
TD=$(mktemp -d); mkdir "$TD/debian"; printf 'Source: electrs\n\nPackage: electrs\nArchitecture: %s\n' "$DEB_ARCH" > "$TD/debian/control"
SHLIBS=$(cd "$TD" && dpkg-shlibdeps -O "$BLD/electrs" 2>"$WS/logs/shlibdeps.log" | sed -n 's/^shlibs:Depends=//p')
rm -rf "$TD"
[ -n "$SHLIBS" ] || die "dpkg-shlibdeps produced no dependencies (see $WS/logs/shlibdeps.log)"

# ----------------------------------------------------------------------------- revision & changelog
step "Version and changelog"
FPR=$( { echo "$COMMIT $DEB_ARCH $DIST $RUST_VERSION $SIGNING_KEY"; echo "librocksdb-dev ${ROCKSDB_VERSION:-}"; echo "depends $SHLIBS"; sha256sum < "$BLD/electrs";
         printf '%s\n' "MAINTAINER=$MAINTAINER" "COPYRIGHT_YEARS=${COPYRIGHT_YEARS:-}" "SOURCE_URL=$SOURCE_URL" "REF=$REF"
         grep -v '^[[:space:]]*#' "$KIT/build-electrs-deb.sh"
         cd "$KIT" && find packaging lib/smoke-test.sh -type f -print0 | sort -z | xargs -0 sha256sum; } | sha256sum | cut -c1-16)
LAST_UPSTREAM=""; LAST_REVISION=""; LAST_FPR=""; LAST_RUST=""
[ -f "$STATE/last.env" ] && . "$STATE/last.env"
if [ -n "$REVISION" ]; then :
elif [ -z "$LAST_UPSTREAM" ] || [ "$UPSTREAM" != "$LAST_UPSTREAM" ]; then REVISION=1
elif [ "$FPR" = "$LAST_FPR" ]; then REVISION=$LAST_REVISION
else REVISION=$((LAST_REVISION + 1)); fi
DEB_VERSION=$UPSTREAM-$REVISION
if [ -n "$LAST_UPSTREAM" ] && dpkg --compare-versions "$DEB_VERSION" lt "$LAST_UPSTREAM-$LAST_REVISION"; then
  die "$DEB_VERSION is older than the last build $LAST_UPSTREAM-$LAST_REVISION in this workspace"
fi
if [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ] && [ "$FPR" != "$LAST_FPR" ]; then
  die "the inputs changed since $DEB_VERSION was built; use --revision $((LAST_REVISION + 1)) or leave --revision out"
fi
if [ ${#MESSAGES[@]} -gt 0 ] && [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ]; then
  die "--message needs a new changelog entry, but nothing changed since $DEB_VERSION; add --revision $((REVISION + 1))"
fi
echo "package version $DEB_VERSION (inputs $FPR; last build ${LAST_UPSTREAM:-none}${LAST_REVISION:+-$LAST_REVISION})"

bullet() { printf '%s\n' "$*" | fold -s -w 74 | sed -e 's/ *$//' -e '1s/^/  * /' -e '2,$s/^/    /'; }
# The entry's date (and so every timestamp in the package) is the source commit's time, or one
# second after the previous entry when that is later: two empty workspaces give the same package.
ENTRY_EPOCH=$(git -C "$SRC" log -1 --format=%ct)
if [ -f "$STATE/changelog" ]; then
  prev=$(dpkg-parsechangelog -l "$STATE/changelog" -S Timestamp)
  [ "$ENTRY_EPOCH" -gt "$prev" ] || ENTRY_EPOCH=$((prev + 1))
fi
CHANGELOG=$(mktemp)
if [ "$DEB_VERSION" = "$LAST_UPSTREAM-$LAST_REVISION" ]; then
  cp "$STATE/changelog" "$CHANGELOG"
else
  {
    echo "electrs ($DEB_VERSION) $DIST; urgency=medium"; echo
    if [ -z "$LAST_UPSTREAM" ]; then
      bullet "Initial package of electrs $CARGO_VERSION, BLAKE2b fork ($REF, commit $SHORT: $SUBJECT)."
    elif [ "$UPSTREAM" != "$LAST_UPSTREAM" ]; then
      bullet "New upstream: $REF at $SHORT ($SUBJECT)."
    else
      bullet "Rebuild of $SHORT with updated packaging or toolchain."
    fi
    [ -z "$LAST_RUST" ] || [ "$LAST_RUST" = "$RUST_VERSION" ] || bullet "Rust: $LAST_RUST -> $RUST_VERSION."
    for m in "${MESSAGES[@]}"; do bullet "$m"; done
    echo; echo " -- $MAINTAINER  $(LC_ALL=C TZ=UTC date -R -d "@$ENTRY_EPOCH")"
    if [ -f "$STATE/changelog" ]; then echo; cat "$STATE/changelog"; fi
  } > "$CHANGELOG"
fi
dpkg-parsechangelog -l "$CHANGELOG" -S Version | grep -qx "$DEB_VERSION" || die "changelog does not parse"
long=$(sed -n '1,/^ -- /p' "$CHANGELOG" | awk '!/^ -- / && length > 80 { print NR ": " $0 }')
[ -z "$long" ] || die "changelog lines longer than 80 characters (Lintian rejects them):
$long"
sed -n '1,/^ -- /p' "$CHANGELOG"
# Every timestamp in the package (man pages included) comes from this changelog entry.
SOURCE_DATE_EPOCH=$(dpkg-parsechangelog -l "$CHANGELOG" -S Timestamp); export SOURCE_DATE_EPOCH

subst() {  # template -> stdout, failing on unresolved @PLACEHOLDERS@
  python3 -I - "$1" <<'PYEOF'
import os, re, sys
s = open(sys.argv[1]).read()
s = re.sub(r"@([A-Z][A-Z0-9_]*)@", lambda m: os.environ.get("TPL_" + m.group(1), m.group(0)), s)
left = sorted(set(re.findall(r"@[A-Z][A-Z0-9_]*@", s)))
if left:
    sys.exit(f"{sys.argv[1]}: unresolved {left}")
sys.stdout.write(s)
PYEOF
}
if [ "$REF" = "$COMMIT" ]; then SOURCE_DESC="commit $SHORT"; else SOURCE_DESC="$REF at commit $SHORT"; fi
for v in DEB_VERSION DEB_ARCH MAINTAINER HOMEPAGE SOURCE_URL COMMIT SOURCE_DESC SIGNING_KEY COPYRIGHT_YEARS RUST_VERSION ROCKSDB_VERSION; do
  export "TPL_$v=${!v:-}"
done
export TPL_SOURCE_REF=$REF TPL_ELECTRS_VERSION=$CARGO_VERSION
TPL_MIT_LICENSE=$(sed -e 's/^[[:space:]]*$/./' -e 's/^/ /' "$SRC/LICENSE"); export TPL_MIT_LICENSE

# ----------------------------------------------------------------------------- stage
step "Assembling the package"
ST=$WS/stage/electrs
rm -rf "$ST"; mkdir -p "$ST/DEBIAN"
install -D -m 0755 "$BLD/electrs" "$ST/usr/bin/electrs"
install -D -m 0644 "$KIT/packaging/electrs.service" "$ST/usr/lib/systemd/system/electrs.service"
install -D -m 0644 "$KIT/packaging/config.toml" "$ST/usr/share/electrs/config.toml"
# The nginx TLS proxy helper (electrs-nginx), its settings template and renewal timer.
install -D -m 0644 "$KIT/packaging/nginx.env" "$ST/usr/share/electrs/nginx.env"
install -D -m 0644 "$KIT/packaging/nginx-stream.conf.in" "$ST/usr/share/electrs/nginx-stream.conf.in"
install -D -m 0755 "$KIT/packaging/electrs-nginx" "$ST/usr/sbin/electrs-nginx"
bash -n "$ST/usr/sbin/electrs-nginx" || die "electrs-nginx has a syntax error"
install -m 0644 "$KIT/packaging/electrs-tls-renew.service" "$KIT/packaging/electrs-tls-renew.timer" "$ST/usr/lib/systemd/system/"
install -m 0755 "$KIT"/packaging/DEBIAN/{postinst,prerm,postrm} "$ST/DEBIAN/"
D=$ST/usr/share/doc/electrs
install -d -m 0755 "$D" "$ST/usr/share/lintian/overrides"
subst "$KIT/packaging/doc/copyright.in" > "$D/copyright"
subst "$KIT/packaging/doc/README.Debian.in" > "$D/README.Debian"
gzip -9n -c "$CHANGELOG" > "$D/changelog.Debian.gz"
gzip -9n -c "$SRC/internal/config_specification.toml" > "$D/config_specification.toml.gz"
install -m 0644 "$BLD/licenses.tsv" "$D/third-party-licenses.tsv"
install -m 0644 "$KIT/packaging/doc/lintian-overrides" "$ST/usr/share/lintian/overrides/electrs"
# Manual pages from --help/--version (help2man runs the staged programs on this machine).
# electrs reads /etc/electrs/config.toml even for --help when it exists: a wrapper named
# electrs skips it, so the page does not depend on the build machine.
install -d -m 0755 "$ST/usr/share/man/man1" "$ST/usr/share/man/man8" "$TMPDIR/h2m"
printf '#!/bin/sh\nexec %s --skip-default-conf-files "$@"\n' "$ST/usr/bin/electrs" > "$TMPDIR/h2m/electrs"
chmod 0755 "$TMPDIR/h2m/electrs"
help2man --no-info --version-string="$CARGO_VERSION" -n "Electrum server in Rust (Bitcoin Knots BLAKE2b fork)" \
    "$TMPDIR/h2m/electrs" | gzip -9n > "$ST/usr/share/man/man1/electrs.1.gz" || die "help2man failed for electrs"
help2man --no-info --no-discard-stderr --version-string="$DEB_VERSION" -s 8 -n "manage the nginx TLS proxy and certificate of electrs" \
    "$ST/usr/sbin/electrs-nginx" | gzip -9n > "$ST/usr/share/man/man8/electrs-nginx.8.gz" || die "help2man failed for electrs-nginx"
rm -rf "$TMPDIR/h2m"
zcat "$ST/usr/share/man/man1/electrs.1.gz" | grep -q 'electrum\\-rpc\\-addr' || die "manual page of electrs lacks its options"
zcat "$ST/usr/share/man/man8/electrs-nginx.8.gz" | grep -qF 'setup\-tls' || die "manual page of electrs-nginx lacks setup-tls"
want_month=$(LC_ALL=C date -u -d "@$SOURCE_DATE_EPOCH" '+%B %Y')
for m in "$ST"/usr/share/man/man*/*.gz; do
  zcat "$m" | grep -q "^\.TH .*\"$want_month\"" || die "${m##*/} is not dated $want_month (the changelog entry)"
done
find "$ST" -type d -exec chmod 0755 {} +
find "$ST" -type f ! -path "$ST/usr/bin/*" ! -path "$ST/usr/sbin/*" ! -path "$ST/DEBIAN/*" -exec chmod 0644 {} +

export TPL_SHLIBS=$SHLIBS TPL_INSTALLED_SIZE
TPL_INSTALLED_SIZE=$(find "$ST" -path "$ST/DEBIAN" -prune -o \( -type f -printf '%s\n' -o -printf '1\n' \) | awk '{ s += int(($1 + 1023) / 1024) } END { print s }')
subst "$KIT/packaging/control.in" > "$ST/DEBIAN/control"
# md5sums of every shipped file (dpkg --verify, debsums)
(cd "$ST" && find . -path ./DEBIAN -prune -o -type f -printf '%P\0' | LC_ALL=C sort -z | xargs -0 md5sum) > "$ST/DEBIAN/md5sums"
grep -E '^(Version|Installed-Size|Depends):' "$ST/DEBIAN/control"
# The unit files checked against this machine's systemd (a staging root alone lacks the system
# units they need, e.g. sysinit.target). Expected here, as the package is not installed yet:
# its programs and man pages are missing. Anything else is shown; it does not stop the build.
if command -v systemd-analyze >/dev/null; then
  ua=$(systemd-analyze verify "$ST"/usr/lib/systemd/system/electrs.service \
         "$ST"/usr/lib/systemd/system/electrs-tls-renew.service "$ST"/usr/lib/systemd/system/electrs-tls-renew.timer 2>&1 \
       | grep -v -E -e ': Command /usr/s?bin/electrs(-nginx)? is not executable: No such file or directory$' \
                     -e ": Command 'man electrs(-nginx)?\\([0-9]\\)' failed with code [0-9]+$" || true)
  if [ -n "$ua" ]; then echo "systemd-analyze verify (not fatal):"; sed 's/^/  /' <<<"$ua"; else echo "systemd-analyze verify: units OK"; fi
fi

step "Smoke test"
bash "$KIT/lib/smoke-test.sh" "$ST" "$CARGO_VERSION" || die "smoke test failed"

# ----------------------------------------------------------------------------- package
step "Building the package"
INC=$WS/out/.incoming
rm -rf "$INC"; mkdir -p "$INC"
DEB=electrs_${DEB_VERSION}_$DEB_ARCH.deb
find "$ST" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
dpkg-deb --root-owner-group -Zxz --build "$ST" "$INC/$DEB" >/dev/null
dpkg-deb --fsys-tarfile "$INC/$DEB" >/dev/null || die "$DEB does not read back completely"
{ echo "electrs $DEB_VERSION"; echo "source $SOURCE_URL $REF $COMMIT"; [ -z "$TAG_OBJ" ] || echo "tag_object $TAG_OBJ"
  echo "signed_by $SIGNING_KEY"; echo "inputs $FPR"; echo "rust $RUST_VERSION"; echo "rocksdb ${ROCKSDB_VERSION:-?}"
  echo "binary_sha256 $(sha256sum < "$BLD/electrs" | cut -d' ' -f1)"; echo "built $(date -R) on $DIST"; } > "$INC/$DEB.buildinfo"
if [ "$LINTIAN" = 1 ]; then
  step "Lintian"
  # Info and pedantic tags are reported too; errors and warnings stop the build.
  rc=0; lintian -I --pedantic --tag-display-limit 0 "$INC/$DEB" > "$INC/$DEB.lintian" 2>&1 || rc=$?
  if [ "$rc" -gt 1 ] && ! grep -qE '^[EWIPXCO]: ' "$INC/$DEB.lintian"; then
    tail -5 "$INC/$DEB.lintian"; die "Lintian did not run (exit $rc); the package stays in $INC"
  fi
  if grep -qE '^[EW]: ' "$INC/$DEB.lintian"; then
    grep -E '^[EW]: ' "$INC/$DEB.lintian"
    cp "$INC/$DEB.lintian" "$WS/out/"; rm -rf "$INC"
    die "Lintian reported errors/warnings (see $WS/out/$DEB.lintian); package removed, state not updated"
  fi
  if grep -qE '^[IP]: ' "$INC/$DEB.lintian"; then echo "Lintian: no errors or warnings; info/pedantic:"
    grep -E '^[IP]: ' "$INC/$DEB.lintian" | sed 's/^\(I: electrs: unused-override initial-upload-closes-no-bugs.*\)$/\1  (expected after revision 1)/' 
  else echo "Lintian: clean (-I --pedantic)"; fi
fi
(cd "$INC" && sha256sum "$DEB") > "$INC/$DEB.sha256"
mv -f "$INC/$DEB".* "$INC/$DEB" "$WS/out/"
rmdir "$INC"

# ----------------------------------------------------------------------------- state
cp "$CHANGELOG" "$STATE/changelog"; rm -f "$CHANGELOG"
printf 'LAST_UPSTREAM=%s\nLAST_REVISION=%s\nLAST_FPR=%s\nLAST_COMMIT=%s\nLAST_REF=%s\nLAST_RUST=%s\n' \
  "$UPSTREAM" "$REVISION" "$FPR" "$COMMIT" "$REF" "$RUST_VERSION" > "$STATE/last.env"
rm -rf "$ST"
if [ "$PRUNE" -gt 0 ]; then
  step "Pruning to the $PRUNE newest commits"
  mapfile -t OLD < <(ls -1dt "$WS"/src/electrs-* 2>/dev/null | tail -n +$((PRUNE + 1)))
  for s in "${OLD[@]}"; do
    c=${s##*/electrs-}; echo "removing $c"
    rm -rf "$s" "$WS"/build/"$c"-*
  done
  mapfile -t OLDDEB < <(ls -1t "$WS"/out/electrs_*_"$DEB_ARCH".deb 2>/dev/null | tail -n +$((PRUNE + 1)))
  for d in "${OLDDEB[@]}"; do rm -f "$d" "$d".*; done
fi
step "Done"
echo "  $WS/out/$DEB"
