# Releasing awl

A release is a `vX.Y.Z` tag on a `main` commit that passed CI. The Release workflow
(`.github/workflows/release.yml`) refuses anything else.

## Rebuilding a release

Releases (tags `vX.Y.Z`) attach `awl-linux-x86_64`, `awl-linux-aarch64` and `SHA256SUMS`
(`sha256sum` format). These names and that format stay as they are. The bytes depend only on the
source and the Zig version, so you can rebuild a release and compare:

    git checkout v0.1.0
    scripts/release.sh    # fetches Zig 0.16.0 from ziglang.org, checks its sha256, runs `zig build release`
    cat zig-out/release/SHA256SUMS

`zig build release` builds both binaries with Zig 0.16.0, ReleaseSmall, `-Dcpu=baseline`, static
with no libc. That gives the same bytes as `zig build -Dtarget=<arch>-linux -Dcpu=baseline` and as
a cross build from any host. A plain `zig build` targets your own CPU, so its bytes differ.
`awl --version` prints the version and commit (`awl 0.1.0 (8d7c9ae)`); without git the build has
`(unknown)` in place of the commit, so build from a git checkout of the tag to match. The Release
workflow builds on x86_64 and arm64 runners and publishes only if all four builds are identical.

## Checks

| Command | What it checks | Where it runs |
|---|---|---|
| `zig build lint` | `zig fmt`, the `== {}` and test-import rules, the Zig version matches in its four places, no arena/LOG.md promise older than two weeks, every src commit over main names a size/RSS/startup figure, shellcheck, ruff (pyflakes), actionlint | CI `lint` job; locally, `mise install` gives the pinned tools |
| `zig build test` | unit tests in Debug (overflow, bounds and `unreachable` checks on) | CI on x86_64 and aarch64 |
| `zig build check` | static binary, startup under 3 ms, peak RSS under 8 MB; reports size and idle RSS | CI, numbers in each run's summary |
| `zig build e2e`, `zig build sandbox` | end-to-end, TUI, embedder contract, sandbox escapes, sandbox off or unable to start, against `tests/fake_sse.py`. A check that cannot run fails under `CI=true` instead of skipping. | CI on Ubuntu 24.04 (x86_64, aarch64) and 22.04, for the host build and for the release binary (needs Linux and bubblewrap) |
| CI `platforms` job | the sandbox suite as root, on Fedora and on Debian; commands refused on a stock Ubuntu 24.04, in an unprivileged container, and without bubblewrap | CI; `arch` runs the sandbox suite on Arch Linux |

Every push to `main` also uploads `awl-<commit>` (both binaries and `SHA256SUMS`) as a
workflow artifact, kept 14 days. A weekly scheduled run catches runner image changes.

## Cutting a release

1. In a PR, set `.version` in `build.zig.zon` to the new version (semver; before 1.0 a
   minor bump may break things). Merge it once CI is green.
2. Wait for CI on that `main` commit to finish green (`gh run list -b main -L 1`).
3. Tag that commit and push the tag:

       git checkout main && git pull --ff-only
       git tag -a v0.1.0 -m "awl v0.1.0"
       git push origin v0.1.0

4. The Release workflow checks the tag against `build.zig.zon`, checks the commit is on
   `main` and that `lint` and both `test` jobs passed on it, builds both binaries on two
   runners, runs the unit tests (a Debug build of the same source) and, against the native
   release binary on each, the end-to-end, embedder-contract and sandbox suites
   (`tests/e2e.sh`, `embed.sh`, `sandbox.sh`, `nosandbox.sh`), and publishes only if all four builds are byte-identical.
   Release notes are the tag's section of `CHANGELOG.md` (write it in the version PR), the
   checksums, and GitHub's generated list of merged PRs.

If the gate fails because CI was still running, re-run the workflow from the Actions tab
once CI is green. A bad tag: delete the release and the tag, fix on `main`, and use the
next patch version; never move a published tag.

To check reproducibility without publishing, run the Release workflow by hand
(workflow_dispatch) on any branch.

## Changing the Zig version

Update all four: `mise.toml`, `build.zig.zon` (`minimum_zig_version`), `scripts/release.sh`
(`version=` and the four sha256 lines from https://ziglang.org/download/index.json) and the
path in `release.yml`. `zig build lint` fails until they agree.

## Repository settings

These live on GitHub, not in the repo:

- Ruleset for `main`: require a pull request, require the `lint`, `test (ubuntu-24.04)` and
  `test (ubuntu-24.04-arm)` checks, block force-pushes and deletion.
- Ruleset for tags `v*`: block deletion and updates, so a published tag cannot move.
