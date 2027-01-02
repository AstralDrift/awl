# Releasing awl

A release is a `vX.Y.Z` tag on a `main` commit that passed CI. The Release workflow
(`.github/workflows/release.yml`) refuses anything else.

## Verifying a download

Every release carries a signed statement (a GitHub artifact attestation) that the
Release workflow built its binaries from the release's tag. Check yours with the
[GitHub CLI](https://cli.github.com), logged in (`gh auth login`), with the version and file you
downloaded:

    sha256sum -c SHA256SUMS --ignore-missing
    gh attestation verify awl-linux-x86_64 --repo AstralDrift/awl \
      --signer-workflow AstralDrift/awl/.github/workflows/release.yml \
      --source-ref refs/tags/vX.Y.Z

The second command exits 0 only if this repository's `release.yml` built that exact file from that
tag.

## Rebuilding a release

Releases (tags `vX.Y.Z`) attach `awl-linux-x86_64`, `awl-linux-aarch64` and `SHA256SUMS`
(`sha256sum` format). These names and that format stay as they are. The bytes depend only on the
source and the Zig version, so you can rebuild a release and compare:

    git checkout v0.13.0
    scripts/release.sh    # fetches Zig 0.16.0 from ziglang.org, checks its sha256, runs `zig build release`
    cat zig-out/release/SHA256SUMS

`zig build release` builds both binaries with Zig 0.16.0, ReleaseSafe, `-Dcpu=baseline`, static
with no libc. That gives the same bytes as `zig build -Dtarget=<arch>-linux -Dcpu=baseline` and as
a cross build from any host. A plain `zig build` targets your own CPU, so its bytes differ.
`awl --version` prints the version and commit (`awl X.Y.Z (COMMIT)`); without git the build has
`(unknown)` in place of the commit, so build from a git checkout of the tag to match. The Release
workflow builds on x86_64 and arm64 runners and publishes only if all four builds are identical.

Each binary also has `awl-linux-<arch>.debug` beside it: the same link before
`scripts/strip.zig` cut it to its loaded bytes, with the symbol table, DWARF and `.debug_frame`.
The binary has no symbols and no unwind tables, so gdb unwinds a core from it only with this
file: `gdb awl-linux-x86_64.debug core` (names, lines and arguments). It holds build
paths, so its bytes differ between machines and it is not in `SHA256SUMS`; the attestation
covers it. Both files carry the same GNU build-id, the first 16 bytes of the SHA-256 of the
binary with the id zeroed, so it is the same on every machine: `readelf -n` prints it, and gdb warns that the core
may not match when the `.debug` is from another build. In the Release workflow's build job,
`tests/check.sh` checks on each runner, before upload, that the binary is the `.debug` file's
first bytes and that its build-id is that hash.

## Runtime checks

awl is built with Zig's runtime checks on (ReleaseSafe). When a number overflows or an index lies outside its buffer, awl stops with the
line `awl: panic: …`, after which a note or two can follow, and exit code 134; without the checks it would go on with a wrong number or with memory that is not
its own. The conversation is in its session file as far as it came: `awl -c` in the same
folder goes on with it.

A failed check inside the TLS client of Zig's standard library, which reads what a server sends before awl knows who the
server is, ends that connection and not awl (`src/contain.zig`). During the handshake it is a TLS error, as a wrong
certificate is: `awl -p` says so and ends, fetch fails and the session goes on. After the handshake the connection counts as closed by the
server, and awl tries again as after any lost connection. A damaged certificate in a CA file is passed over. A check that
fails in awl's own code while it waits for that server, or in a signal handler, still stops awl. Only failed checks are
caught, not a crash of another kind.

Measured on 2026-12-28 on one x86_64 machine, the same source built both ways:

| | with the checks | without (ReleaseSmall) |
|---|---:|---:|
| Program, a plain `zig build` | 3,749,536 bytes | 1,972,368 bytes |
| Start, all but the network | 1.7 ms | 1.2 ms |
| Memory, idle | 2.7 MB | 1.8 MB |
| Memory, peak over 50 turns | 4.5 MB | 3.1 MB |
| Between model calls, with two commands in the sandbox | 6.3 ms | 6.2 ms |
| CPU time of a turn that reads a small file | 0.23 ms | 0.18 ms |

Zig fills a `var x: [N]u8 = undefined` when the checks are on. Where that takes time, `sys.unfilled(N)` leaves the
buffer as it is; its bounds are checked all the same.

## Checks

| Command | What it checks | Where it runs |
|---|---|---|
| `zig build lint` | `zig fmt`, the `== {}` and test-import rules, the Zig version matches in its four places, shellcheck, ruff (pyflakes), actionlint | CI `lint` job; locally, `mise install` gives the pinned tools |
| `zig build test` | unit tests in Debug (overflow, bounds and `unreachable` checks on) | CI on x86_64; on aarch64 nightly and by hand |
| `zig build check` | static binary, startup under 3 ms, peak RSS under 8 MB; a release binary with runtime checks and no unwind tables, and with its `.debug` file from the same link and a build-id from its bytes; reports size and idle RSS (size is not a gate) | CI, numbers in each run's summary; the Release workflow, on the binaries it publishes |
| `zig build e2e`, `zig build sandbox` | end-to-end, TUI, embedder contract, sandbox escapes, sandbox off or unable to start, against `tests/fake_sse.py`. A check that cannot run fails under `CI=true` instead of skipping. | CI on Ubuntu 24.04 (x86_64; on aarch64 the sandbox on every change, the rest nightly and by hand) for the host build; the same suites on the release binary on `main`, nightly, and by hand. Nightly also 26.04. Needs Linux and bubblewrap. WSL and macOS are not in CI. |
| CI `platforms` job | the sandbox suite as root; commands refused on a stock Ubuntu 24.04, in an unprivileged container, and without bubblewrap | CI, nightly and by hand |
| `tests/arch.sh core`, `tui`, `sandbox` | every suite in an Arch Linux container (needs Docker) | CI `arch` jobs, on every change; not required for a merge or a release |

Every push to `main` also uploads `awl-<commit>` (both binaries, their `.debug` files and `SHA256SUMS`) as a
workflow artifact, kept 14 days. A nightly scheduled run adds the rest of the suite on aarch64 and the slow and network-heavy jobs
(Ubuntu 26.04, every release build, containers) and catches runner image changes.

## Cutting a release

1. In a PR, set `.version` in `build.zig.zon` to the new version (semver; before 1.0 a
   minor bump may break things), and run `python3 scripts/changelog.py vX.Y.Z`: it moves the entries
   that wait into that version's section of `CHANGELOG.md`. Merge the PR once CI is green.
2. Run the whole CI on that `main` commit, as a push there tests only the sandbox on aarch64
   (`gh workflow run ci.yml --ref main`), and wait for it to finish green
   (`gh run list -w ci.yml -b main -e workflow_dispatch -L 1`).
3. On GitHub: Actions, "Cut release", "Run workflow" (`gh workflow run cut-release.yml`). It tags the newest commit of
   `main`, or the one you name, with the version in its `build.zig.zon`, and starts the Release workflow on the tag.
   It makes no tag when the version is out already, when CI has not passed, or when the commit holds changes that are
   not in the version's section of `CHANGELOG.md`: name the version PR's commit then, or put them in with another PR.

   By hand, which does the same without those checks, on the commit that CI passed:

       git checkout main && git pull --ff-only
       git tag -a vX.Y.Z -m "awl vX.Y.Z"
       git push origin vX.Y.Z

   Not with "Draft a new release" on GitHub: the Release workflow makes the release, and fails when there is one.

4. The Release workflow checks the tag against `build.zig.zon`, checks the commit is on
   `main` and that `lint`, both `test` and `sandbox` jobs and each part of the suite passed on it, builds both binaries on two
   runners, runs the unit tests (a Debug build of the same source) and, against the native
   release binary on each, the end-to-end, embedder-contract and sandbox suites
   (`tests/e2e.sh`, `embed.sh`, `sandbox.sh`, `nosandbox.sh`), and publishes only if all four builds are byte-identical
   and the attestation it just made for both binaries verifies.
   Release notes are the tag's section of `CHANGELOG.md` (the version PR makes it), the
   checksums, and GitHub's generated list of merged PRs.
5. [Sign the checksums](#signing-updates) and attach `SHA256SUMS.sig` to the release. Until then,
   awl refuses to install it through the updater.

If the gate fails because CI was still running, re-run the workflow from the Actions tab
once CI is green. CI runs on the last commit of each push to `main`, and a queued run is
cancelled when a newer push arrives, so a commit can be on `main` with no CI result, and one that only a push tested has none for the suite on aarch64: run CI on
the tag (`gh workflow run ci.yml --ref vX.Y.Z`), then re-run the Release workflow.

A bad tag: delete the release and the tag, fix on `main`, and use the next patch version; never
move a published tag.

To check reproducibility without publishing, run the Release workflow by hand
(workflow_dispatch) on a branch. Run by hand on a tag, it publishes.

## Signing updates

**Before the first release, replace both temporary public keys in `release_keys` in
`src/update.zig`.** The temporary private keys were discarded. Generate two independent Ed25519
keys offline and keep the second in reserve. Keep both private keys off GitHub, including Actions,
its secrets and artifacts. With OpenSSL 3, run these commands on the offline machine, once for
each key with a different file name. Copy only the 64 hex digits for each public key into the source.

    umask 077
    openssl genpkey -algorithm Ed25519 -aes-256-cbc -out release.pem
    openssl pkey -in release.pem -pubout -out release.pub
    openssl pkey -pubin -in release.pub -outform DER | tail -c 32 | od -An -v -tx1 | tr -d ' \n'
    echo

For each release, [rebuild the reviewed tag](#rebuilding-a-release) on a trusted machine. From
the checkout, compare the published checksums byte for byte with the ones you built. Replace
`vX.Y.Z` with the tag. Stop if the files differ.

    gh release download vX.Y.Z -R AstralDrift/awl -p SHA256SUMS
    cmp zig-out/release/SHA256SUMS SHA256SUMS

Take the matching `SHA256SUMS` to the offline machine. Sign the file exactly as it is, including
the last newline. The detached signature is 64 raw bytes. Verify it with the public key you
checked against the one in awl.

    openssl pkeyutl -sign -rawin -inkey release.pem -in SHA256SUMS -out SHA256SUMS.sig
    openssl pkeyutl -verify -rawin -pubin -inkey release.pub -in SHA256SUMS -sigfile SHA256SUMS.sig

Bring only the signature back. Upload it to the same tag.

    gh release upload vX.Y.Z SHA256SUMS.sig -R AstralDrift/awl

To rotate keys, sign with the reserve key that installed copies already trust. In the next build
keep that public key and replace the retired one with a new reserve. Older builds still trust the
retired key. If a key leaks, tell users to [verify](#verifying-a-download) and install a build
without that key by hand.

## Changing the Zig version

Update all four: `mise.toml`, `build.zig.zon` (`minimum_zig_version`), `scripts/release.sh`
(`version=` and the two sha256 values from https://ziglang.org/download/index.json) and the
three places in `release.yml`. `zig build lint` fails until they agree.

## Repository settings

These live on GitHub, not in the repo:

- Ruleset for `main`: require a pull request, require the `lint`, `test (ubuntu-24.04)` and
  `test (ubuntu-24.04-arm)` checks, block force-pushes and deletion. On a pull request `test (ubuntu-24.04-arm)`
  says that `sandbox (ubuntu-24.04-arm)` ran and passed, not that the end-to-end suite did: that runs on aarch64
  nightly and by hand. GitHub takes a required check that was skipped for a passed one, so neither `test` job
  may ever be skipped. `sandbox (ubuntu-24.04)` and `ubuntu` are not required for a merge, so look at
  them before one; the Release workflow's gate does require `sandbox`, on both architectures.
- Ruleset for tags `v*`: block deletion and updates, so a published tag cannot move.
- Private vulnerability reporting: on. [SECURITY.md](../SECURITY.md) sends people there.
- Secret scanning and push protection: on.
