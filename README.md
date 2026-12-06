# electrs-deb

Build and publish a native Debian package of [electrs](https://github.com/romanz/electrs)
from [rupsdbb/rs-electrum-server](https://github.com/rupsdbb/rs-electrum-server): romanz/electrs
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
compare link. Read the changes, then `build-electrs-deb.sh <tag> --accept-upstream` and commit
`upstream-reviewed/`. A change of the licence or the option list stops it the same way. A
recorded tag that now points to another commit (re-tagged) is refused outright, also with
`--accept-upstream`. A branch or commit is built on its commit signature alone.

**Checks before packaging:** binary for this architecture and linked to Debian's
`librocksdb`; `dpkg-shlibdeps` dependencies; `systemd-analyze verify`; `electrs-nginx` syntax;
manual pages `electrs(1)` and `electrs-nginx(8)` generated (help2man) and complete; `md5sums`;
smoke test (libraries resolve, `--version` matches, the package's default config parses,
electrs creates its RocksDB index and then stops at the missing bitcoind — in a network
namespace); Lintian (`-I --pedantic` clean; one override, `hardening-no-fortify-functions`:
Rust does not use the C library's fortified functions).

**Output:** `out/electrs_<version>-<rev>_<arch>.deb` with `.sha256` (written only after every
check passed; the publish script requires it) and `.buildinfo` (commit, tag object, signing
key, Rust and RocksDB versions, binary checksum). Timestamps come from the changelog entry.

**Versions:** tag `v0.11.1-blake2b.1` → `0.11.1+blake2b.1-1`; a commit after it →
`0.11.1+blake2b.1+git<UTC date>.<commit>-1`, which sorts above the tag and below the next one.
Debian revision: 1 for a new upstream version, the same again if nothing changed, +1 for a
rebuild with different inputs (packaging, kit, Rust). Changelog and state per architecture in
`state/<arch>/` of the workspace.

## publish-electrs-deb.sh

Adds checked `.deb` files to `/srv/apt/electrs` (`--repo`), signs and verifies the indexes,
never replaces a pool file with different content (unless `--replace`), and `--prune-pool N`
keeps N versions per architecture. `--init` creates the layout and signing key (recorded as
`REPO_KEY`; back it up with `gpg --export-secret-keys --armor <fpr>`) and puts
`electrs.sources` and the public key in the repository root. See
`./publish-electrs-deb.sh --help`.

## Releasing a new version

```sh
./watch-electrs-releases.sh --check           # or: wait for the timer's report
./build-electrs-deb.sh v0.11.1-blake2b.2     # stops for review: read the compare link
./build-electrs-deb.sh v0.11.1-blake2b.2 --accept-upstream
git add upstream-reviewed && git commit -m "Accept electrs v0.11.1-blake2b.2"
./publish-electrs-deb.sh --prune-pool 2 ~/electrs-deb-build/out/electrs_0.11.1+blake2b.2-1_*.deb
```

On the arm64 machine: sync the kit (with the committed `upstream-reviewed/`), build, publish.

`watch-electrs-releases.sh` lists the fork's tags (it has no GitHub releases), builds a new
one and never publishes; since every new tag stops for review, its usual report is "stopped for
review" with the command to run. `--notify CMD` (or `WATCH_NOTIFY`) sends the report on. A
daily systemd user timer is in `systemd/`:

```sh
cp systemd/electrs-deb-watch.* ~/.config/systemd/user/
systemctl --user daemon-reload && systemctl --user enable --now electrs-deb-watch.timer
sudo loginctl enable-linger "$USER"    # run without a login session
```

## On the client

`/etc/electrs/config.toml` is written once and never touched by upgrades (not a conffile); the
service reads only that file. Set `cookie_file` or `auth`, and `db_dir`:

- Cookie: the `electrs` user must be able to read it: `adduser electrs bitcoin`,
  `rpccookieperms=group` in `bitcoin.conf`, and the node's data directory (for mainnet, the
  directory with `.cookie`) mode 0750 — bitcoind creates a missing network directory 0700.
- A `db_dir` outside `/var/lib/electrs` needs a `ReadWritePaths=` drop-in (`systemctl edit electrs`).
- Until a node is reachable the service retries every 30 s and gives up after 10 tries
  (`systemctl reset-failed electrs`).
- electrs 0.11 reads `/etc/electrs/config.toml` even for `--version` and `--help`; as a user
  without access to it, add `--skip-default-conf-files`.

electrs speaks plain TCP only: for wallets on other machines use `electrs-nginx` (below).
Details: `/usr/share/doc/electrs/README.Debian`, `man electrs`, `man electrs-nginx`. Purge
removes `config.toml`, `nginx.env`, the certificate `setup-tls` issued and the nginx files
`electrs-nginx` wrote; never the index or the `electrs` user.

## TLS for wallets: electrs-nginx

`electrs-nginx` puts nginx in front of electrs as an nginx `stream` server (TLS on 50002,
plain TCP to `electrum_rpc_addr`), with a certificate from your own CA:

```sh
sudo apt install nginx libnginx-mod-stream openssl
sudo electrs-nginx setup-tls --name electrs.home --listen 192.168.1.2:50002 \
    --ca rootCA.pem --ca-key rootCA-key.pem [--allow 192.168.1.0/24] [--timer]
sudo electrs-nginx status            # enable / disable / renew; settings kept in /etc/electrs/nginx.env
```

Everything goes through the helper's options; nothing else needs editing. nginx allows one
`stream {}` block, and `electrs-nginx` deals with that itself: it puts `electrs.conf` into the
directory an existing block includes, or keeps its own block
(`/etc/nginx/modules-enabled/90-electrs-stream.conf`) when nginx has none, and hands over to
a block that appears later. It never touches files it did not write; purge removes the ones
it did. See `electrs-nginx(8)`.

## Tests

- `tests/watch-test.sh`: the release watcher, offline (a local git repository with tags and a
  stand-in build; no sudo, no network).
- `tests/knots-regtest.sh <electrs> <bitcoind>`: electrs against a Bitcoin Knots regtest node
  across the BLAKE2b fork: v2 headers served byte for byte, a payment in a v2 block, restart,
  reorg (as the calling user, in a scratch directory).
- `tests/publish-test.sh`: the publish script against a throw-away repository (sudo; needs
  `REPO_KEY`).
- `tests/package-test.sh <deb> [bitcoind]`: install, service, sandbox, config, upgrade, the
  nginx TLS proxy (both stream-block cases, certificates, renewal, a wallet request over TLS),
  remove and purge; with a Knots `bitcoind` binary also a regtest node that electrs indexes and serves.
  **Test machine only.**

## Licence

The kit: GPL-3.0-or-later. electrs: MIT (`upstream-reviewed/LICENSE`); the crates linked in are
listed with their licences in `/usr/share/doc/electrs/third-party-licenses.tsv`.
