# electrs-deb

[![CI](https://github.com/rupsdbb/electrs-deb/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/rupsdbb/electrs-deb/actions/workflows/ci.yml)

Build and publish a native Debian package of [electrs](https://github.com/romanz/electrs)
from [rupsdbb/electrs](https://github.com/rupsdbb/electrs) (releases are tagged on `main`): romanz/electrs
0.11 with Jason Sopko's support for Bitcoin Knots' BLAKE2b chain (164-byte header v2 blocks,
from [jasonsopko/electrs](https://github.com/jasonsopko/electrs)), for your own APT repository.
Built from source with Debian's own Rust and RocksDB; every build verifies the release
signature.

```sh
cp config.env.example config.env && $EDITOR config.env      # once: set MAINTAINER
./build-electrs-deb.sh --check                              # preflight: newest tag, signature, review gate
./build-electrs-deb.sh                                      # build the newest v*-blake2b.* tag (this machine's architecture)
./publish-electrs-deb.sh --init --url file:///srv/apt/electrs \
    ~/electrs-deb-build/out/electrs_*.deb                   # first time: creates the repository
sudo cp /srv/apt/electrs/electrs.sources /etc/apt/sources.list.d/   # this machine as a client
sudo apt update && sudo apt install electrs
```

Other machines use the repository over HTTP: see "Clients on other machines" below.

| Package | Architecture | Contents |
|---|---|---|
| `electrs` | amd64 / arm64 (the build machine's) | `/usr/bin/electrs` (uses Debian's `librocksdb`); `electrs.service` (user `electrs`, hardened); settings `/etc/electrs/config.toml`; index `/var/lib/electrs`; Electrum on 127.0.0.1:50001, metrics 127.0.0.1:4224; `electrs-nginx` for a TLS proxy (nginx stream, port 50002) with a certificate from your CA; manual pages |

## Requirements

- Debian 13 (trixie) on **amd64 or arm64**; build on each architecture you install on, and on
  the oldest Debian release your clients run (the package depends on its glibc).
- About 2 GB free for the workspace and 2 GB of memory (the LTO link); a build takes 5–15
  minutes. Later builds of the same commit come from the cache.
- A user with working `sudo` (missing build tools — `cargo`, `rustc`, `clang`, `libclang-dev`,
  `cmake`, `librocksdb-dev`, `help2man`, `lintian`… — are installed with `apt-get`; publishing writes with `sudo install`).
- Unprivileged user namespaces (`unshare -rn`): the smoke test runs electrs without network.
- Network access to github.com and crates.io.

## config.env

| Setting | Meaning |
|---|---|
| `MAINTAINER` | name and address in the package's control file, changelog and copyright file (required) |
| `DIST` | Debian release named in the changelog and indexed by the repository; empty: the build machine's |
| `COPYRIGHT_YEARS` | year(s) for the packaging files' copyright |
| `SOURCE_URL` | the electrs source repository (`https://github.com/rupsdbb/electrs.git`) |
| `TAG_PATTERN` | release tags to consider (`v*-blake2b.*`); the newest is built when no `REF` is given |
| `SIGNING_KEY` | fingerprint every built tag or commit must be signed with |
| `WORKSPACE` | build workspace (default `~/electrs-deb-build`; `ELECTRS_DEB_WORKSPACE` or `--workspace` override it) |
| `WATCH_NOTIFY` | command that receives the release watcher's report on standard input |
| `REPO_KEY` | fingerprint of the repository's signing key (written by `publish-electrs-deb.sh --init`) |

## build-electrs-deb.sh

`build-electrs-deb.sh [REF] [--check] [--revision N] [--message TEXT] [--workspace DIR]
[--no-lintian] [--clean] [--accept-upstream] [--prune N]`

`REF` defaults to the newest tag matching `TAG_PATTERN` (`v*-blake2b.*`); a branch or a full
commit hash works too (a snapshot, see Versions).

| What | From | Verified by |
|---|---|---|
| the tag or commit | `SOURCE_URL` | GPG signature by `SIGNING_KEY` (`2426 BD3C … D68D E8F2`, rupsdbb's release key); the key is kept in `upstream-reviewed/signing-key.asc` (fetched once from github.com/rupsdbb.gpg, fingerprint checked) |
| tag → commit | `upstream-reviewed/tags` | one line per accepted tag; must match on every build |
| `LICENSE`, `internal/config_specification.toml` | the source | compared with `upstream-reviewed/` (the package's default config and docs follow the option list) |
| Rust crates | `Cargo.lock` | `cargo --locked` (crates.io checksums); the build must not change the lock file |

**Review gate.** A tag not yet in `upstream-reviewed/tags` stops the build (exit 3) with a
compare link, and with the diff when the licence or the option list changed as well. Read the
changes, then `build-electrs-deb.sh <tag> --accept-upstream` and commit `upstream-reviewed/`.
A change of the licence or the option list stops a reviewed tag the same way. A recorded tag
that now points to another commit (re-tagged) is refused outright, also with
`--accept-upstream`, before anything is written. The snapshot of the licence and option list
belongs to the newest accepted tag: accepting or rebuilding an older tag leaves it alone. A
branch or commit is built on its commit signature alone.

**Checks before packaging:** binary for this architecture and linked to Debian's
`librocksdb`; `dpkg-shlibdeps` dependencies; `electrs-nginx` syntax;
manual pages `electrs(1)` and `electrs-nginx(8)` generated (help2man), complete and dated from
the changelog entry; `md5sums`;
smoke test (libraries resolve, `--version` matches, the package's default config parses,
electrs creates its RocksDB index and then stops at the missing bitcoind — in a network
namespace); Lintian with `-I --pedantic` (errors and warnings stop the build; info and
pedantic tags are shown). Two overrides: `hardening-no-fortify-functions` (Rust does not use the
C library's fortified functions) and `initial-upload-closes-no-bugs` (a private package closes
no Debian bug; Lintian raises it for revision 1 only and reports the override as unused, at
info level, for later revisions). `systemd-analyze verify` checks the three unit files against the build machine's systemd;
apart from the package's own programs and man pages not being installed there yet, anything
it reports is shown, but does not stop the build.

**Output:** `out/electrs_<version>-<rev>_<arch>.deb` with `.sha256` (written only after every
check passed; the publish script requires it) and `.buildinfo` (commit, tag object, signing
key, Rust and RocksDB versions, binary checksum). Timestamps come from the changelog entry,
whose date is the source commit's time (a new revision of the same commit: one second after
the previous entry), so two empty workspaces build the same package.

**Versions:** tag `v0.11.1-blake2b.1` → `0.11.1+blake2b.1-1`; a commit after it →
`0.11.1+blake2b.1+git<UTC date>.<commit>-1`, which sorts above the tag and below the next one.
Debian revision: 1 for a new upstream version, the same again if nothing changed, +1 for a
rebuild with different inputs (packaging, kit, Rust). Changelog and state per architecture in
`state/<arch>/` of the workspace.

## publish-electrs-deb.sh

Adds checked `.deb` files to `/srv/apt/electrs` (`--repo`), signs and verifies the indexes,
never replaces a pool file with different content (unless `--replace`), and `--prune-pool N`
keeps N versions per architecture (see Pruning). `--init` creates the layout and signing key (recorded as
`REPO_KEY`; back it up with `gpg --export-secret-keys --armor <fpr>`) and puts
`electrs.sources` and the public key in the repository root. See
`./publish-electrs-deb.sh --help`.

## Releasing a new version

```sh
./watch-electrs-releases.sh --check           # or: wait for the timer's report
./build-electrs-deb.sh v0.11.1-blake2b.3     # stops for review: read the compare link
./build-electrs-deb.sh v0.11.1-blake2b.3 --accept-upstream
git add upstream-reviewed && git commit -m "Accept electrs v0.11.1-blake2b.3"
./publish-electrs-deb.sh --prune-pool 2 ~/electrs-deb-build/out/electrs_0.11.1+blake2b.3-1_*.deb
```

On the arm64 machine: sync the kit (with the committed `upstream-reviewed/`), build, publish.
Revisions are counted per architecture (`state/<arch>/`), so one tag may be `-3` on amd64 and
`-1` on arm64; apt compares versions per architecture, so that is fine.

`watch-electrs-releases.sh` lists the fork's tags (it has no GitHub releases), builds a new
one and never publishes; since every new tag stops for review, its usual report is "stopped for
review" with the command to run. `--notify CMD` (or `WATCH_NOTIFY`) sends the report on. A
daily systemd user timer is in `systemd/`:

```sh
cp systemd/electrs-deb-watch.* ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now electrs-deb-watch.timer
sudo loginctl enable-linger "$USER"    # run without a login session
```

## Pruning

**Build workspace** (`~/electrs-deb-build`): `build-electrs-deb.sh … --prune N` keeps, after a
successful build, the sources (`src/electrs-<commit>`) and cached builds (`build/<commit>-<arch>`)
of the N most recently used commits, and the N newest packages of this architecture in `out/`
(with their `.sha256`, `.buildinfo` and `.lintian`). It runs only together with a build. The
release watcher passes `--prune 2` unless given other build options.

Not pruned, and safe to delete by hand at any time (the next build fetches or rebuilds them):
`cache/` (downloaded crates), `build/target-<arch>` (Rust's build directory) and
`logs/build-*.log`. **Keep `state/`:** it holds the last version and changelog of each
architecture. Without it, a rebuild of a version already published starts again at revision 1:
the repository already has that file name with other content, so publishing refuses it.

```sh
./build-electrs-deb.sh --prune 2                               # build the newest tag, keep two
rm -rf ~/electrs-deb-build/cache ~/electrs-deb-build/build/target-*   # reclaim space between builds
find ~/electrs-deb-build/logs -name 'build-*.log' -mtime +90 -delete
```

**Repository** (`/srv/apt/electrs`): `publish-electrs-deb.sh … --prune-pool N` keeps the N
newest versions of each package and architecture in the pool (N is at least 2, so the previous
version stays for a rollback); packages added by the same run always stay. Old files are
deleted only after the new indexes are signed and published, so no published index points to
a missing file.

```sh
./publish-electrs-deb.sh --prune-pool 2 ~/electrs-deb-build/out/electrs_<version>_*.deb
```

## Clients on other machines

Serve the repository's parent directory (`/srv/apt`) over HTTP, run
`publish-electrs-deb.sh --init --url http://<host>/electrs` once more (it prints these steps),
then on each client:

```sh
curl -fsSL http://<host>/electrs/electrs.sources | sudo tee /etc/apt/sources.list.d/electrs.sources >/dev/null
K=$(sed -n 's/^Signed-By: *//p' /etc/apt/sources.list.d/electrs.sources)   # where apt expects the key
sudo install -d "$(dirname "$K")"
curl -fsSL "http://<host>/electrs/$(basename "$K")" | sudo tee "$K" >/dev/null
sudo apt update && sudo apt install electrs
```

The key goes where `electrs.sources` says (`Signed-By:`): `/etc/apt/keyrings/electrs-archive-keyring.gpg`
unless the repository was set up with `--keyring`.

## Upgrades and rollback

`sudo apt update && sudo apt upgrade` installs a newly published version; the service is
restarted if it is enabled, and an enabled TLS proxy is re-rendered. `config.toml` and
`nginx.env` are never changed by upgrades. To go back to the previous version (kept in the
pool by `--prune-pool 2`):

```sh
apt list -a electrs                          # versions the repository has
sudo apt install electrs=<previous version>
```

Before going back across a release, check electrs's release notes for index format changes:
electrs 0.10 cannot read the index of 0.11, for example. After such a step back, delete the
index (`db_dir`); electrs rebuilds it.

## On the client

`/etc/electrs/config.toml` is written once and never touched by upgrades (not a conffile); the
service reads only that file. Set `cookie_file` or `auth`, and `db_dir`:

- Cookie: the `electrs` user must be able to read it: `adduser electrs bitcoin`,
  `rpccookieperms=group` in `bitcoin.conf`, and the node's data directory (for mainnet, the
  directory with `.cookie`) mode 0750 — bitcoind creates a missing network directory 0700.
- A `db_dir` outside `/var/lib/electrs` needs a `ReadWritePaths=` drop-in (`systemctl edit electrs`).
- Until a node is reachable the service retries every 30 s and gives up after 10 tries
  (`systemctl reset-failed electrs`).
- The unit does not wait for the network (default configuration: only 127.0.0.1). With a node
  on another machine, or `electrum_rpc_addr` on a LAN address, add a drop-in
  (`systemctl edit electrs`) with `Wants=network-online.target` and
  `After=network-online.target` under `[Unit]`, so electrs starts once the network is up.
- electrs 0.11 reads `/etc/electrs/config.toml` even for `--version` and `--help`; as a user
  without access to it, add `--skip-default-conf-files`.
- `auth` and `cookie_file` must not both be set: electrs stops with "ambiguous configuration".
- Slow replies on a small machine (wallet calls taking long while the mempool is synced): raise
  `jsonrpc_timeout_secs` (default 15) in `config.toml`, or set `ignore_mempool = true` if
  unconfirmed transactions are not needed. Both are electrs's own settings.

electrs speaks plain TCP only: for wallets on other machines use `electrs-nginx` (below).
Details: `/usr/share/doc/electrs/README.Debian`, `man electrs`, `man electrs-nginx`. What
remove and purge do: "Removing electrs".

## TLS for wallets: electrs-nginx

`electrs-nginx` puts nginx in front of electrs as an nginx `stream` server (TLS on 50002,
plain TCP to `electrum_rpc_addr`), with a certificate from your own CA:

```sh
sudo apt install nginx libnginx-mod-stream openssl
sudo electrs-nginx setup-tls --name electrs.home --listen 192.168.1.2:50002 \
    --ca "$(mkcert -CAROOT)/rootCA.pem" --ca-key "$(mkcert -CAROOT)/rootCA-key.pem" \
    [--allow 192.168.1.0/24] [--timer]
sudo electrs-nginx status            # enable / disable / renew; settings kept in /etc/electrs/nginx.env
```

The name, listen address, allowed networks and stream directory are set with options and saved
in `nginx.env`; `--timer` enables automatic renewal (otherwise `sudo electrs-nginx renew`
before expiry; the timer needs the CA and its key to stay readable where they are, and not
under `/tmp` or `/var/tmp`, which it cannot see). `sudo electrs-nginx status` shows the timer's
last renewal check and warns if it failed; a failed run also appears in `systemctl --failed`.
Two settings are edited in `nginx.env` itself, followed by
`sudo electrs-nginx enable`: `TLS_CERT`/`TLS_KEY` to use a certificate of your own instead of
one from `setup-tls`, and `TIMEOUT` (idle connections, default `10m`). nginx allows one
`stream {}` block, and `electrs-nginx` deals with that itself: it puts `electrs.conf` into the
directory an existing block includes, or keeps its own block
(`/etc/nginx/modules-enabled/90-electrs-stream.conf`) when nginx has none, and hands over to
a block that appears later. It never touches files it did not write; purge removes the ones
it did. See `electrs-nginx(8)`.

## Removing electrs

```sh
sudo electrs-nginx disable     # first, if the TLS proxy is enabled (electrs-nginx goes with the package)
sudo apt remove electrs        # stops and removes the program; settings, certificate and index stay
sudo apt purge electrs         # also removes config.toml, nginx.env, nginx.state, the certificate
                               # setup-tls issued and the nginx files electrs-nginx wrote
```

Purge keeps what may still be wanted; remove it yourself if not:

```sh
sudo rm -rf /var/lib/electrs                     # the index (or your db_dir)
sudo deluser --system electrs                    # the electrs user and group
sudo rm -rf /etc/systemd/system/electrs.service.d && sudo systemctl daemon-reload   # your drop-ins
sudo rm /etc/apt/sources.list.d/electrs.sources /etc/apt/keyrings/electrs-archive-keyring.gpg
sudo apt update                                  # the repository is gone for this machine
```

## Tests

CI (`.github/workflows/ci.yml`) runs on every push to `main`, on pull requests, weekly and on
demand. Every job runs for amd64 and arm64, each in a `debian:13` container: lint (`bash -n`,
`sh -n`, shellcheck: errors fail, warnings are shown), `watch-test.sh`, `publish-test.sh` (with
a throw-away key), the build of the newest reviewed tag (built again in an empty workspace and compared byte
for byte; the packages are kept as artifacts for 7 days) and `knots-regtest.sh` with the pinned,
signature-checked Bitcoin Knots release binaries. CI publishes nothing. `package-test.sh` needs
a booted systemd and is not part of CI: run it on a Debian 13 test machine before a release.


- `tests/watch-test.sh`: the release watcher, offline (a local git repository with tags and a
  stand-in build; no sudo, no network).
- `tests/knots-regtest.sh <electrs> <bitcoind> [bitcoin-cli]`: electrs against a Bitcoin Knots regtest node
  across the BLAKE2b fork: v2 headers served byte for byte, a payment in a v2 block, restart,
  reorg (as the calling user, in a scratch directory).
- `tests/publish-test.sh`: the publish script against a throw-away repository and apt keyring
  (sudo; signs with `REPO_KEY`, so run `publish-electrs-deb.sh --init` first; the second key it
  needs is made in a temporary GPG home).
- `tests/package-test.sh <deb> [bitcoind]`: install, service, sandbox, config, upgrade, the
  nginx TLS proxy (an existing stream block, none, and one appearing later — a block in
  `nginx.conf` itself cannot be moved aside, so then only the first case runs; certificates,
  renewal by hand and through `electrs-tls-renew.service`, a wallet request over TLS),
  remove and purge; with a Knots `bitcoind` binary also a regtest node that electrs indexes and serves.
  **Test machine only.**

## Licence

The kit: GPL-3.0-or-later. electrs: MIT (`upstream-reviewed/LICENSE`); the crates linked in are
listed with their licences in `/usr/share/doc/electrs/third-party-licenses.tsv`.
