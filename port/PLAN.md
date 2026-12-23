# bradawl: the plan for finishing the Blood rewrite

bradawl is awl rewritten in [Blood](https://github.com/anomalyco/blood). This file is the handover:
where the work stands, how to continue it, and what "done" means. The GitHub issues of this
repository hold one task each; this file holds what they share.

## Where it stands

| | |
|---|---|
| Zig reference | `src/*.zig`, 43,886 lines, untouched. It is the source of truth until the last gate passes. |
| Blood tree | `package.blood`, `src/*.blood`: about 40,000 lines. `blood check` is clean and 191 tests pass. |
| Ported for real | `os` (libc binding), `sys`, `buf`, `err`, `app`, `hooks`, `zig` (std stand-ins), `fmt`, `utf8`, `width`, `js`, `jint`, `lex`, `redact`, `summary`, `look`, and Blood's TLS package copied into `src/xtls_*.blood`. |
| Skeleton only | every other module: its `State`, types and constants are real; its functions are stubs with final signatures. About 750 functions carry a `// STUB` mark and the Zig line range they port. |
| Binary | `scripts/build-blood.sh` builds a static musl binary at `blood-out/awl`. It answers `--version`, `-h` and argument errors exactly as the Zig one; everything else prints "port in progress" and exits 70. |
| Not started | function bodies of 68 units (39,209 Zig lines), the integration against the shell and Python suites, lint/CI/release for Blood, the rename. |

## Set-up on a new machine

    # Blood 0.0.19 (needs Clang 16+), Zig 0.16.0 for the reference, and the test tools
    curl -fsSLO https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh
    sh install.sh --version 0.0.19 && export PATH="$HOME/.blood/bin:$PATH"
    sudo apt-get install -y musl-dev musl-tools bubblewrap ripgrep fd-find poppler-utils openssl
    git clone --depth 1 https://github.com/anomalyco/blood ~/blood   # docs: skills/blood/, docs/guide/, std/, pkg/
    tests/push_check.sh --install        # AGENTS.md: once per clone, before the first commit
    zig build && cp zig-out/bin/awl /opt/awl-ref/awl   # the reference binary the notes mention
    sh scripts/blood-test.sh             # blood check + every Blood test
    sh scripts/build-blood.sh            # blood-out/awl

blood-lang.org may be blocked; everything needed is in the Blood repository.

## What to read, in this order

1. `port/CONVENTIONS.md`: binding for every line of the port. Naming, the App/State pattern, hooks,
   errors, effects, the portbox loop, the API of the foundation, 50 compiler traps with their fixes.
2. `port/units.json`: the 68 units. Each has its Blood file, its tests file, the Zig lines, the
   function list, the Zig tests it owns, and the skeleton owner's notes. `problems` in the same file
   is the list of doubts the skeleton owners reported: read the ones that name your module.
3. The spec of your module in `port/awl-core.md`, `awl-net.md`, `awl-agent.md`, `awl-ui.md` or
   `awl-sandbox-tests.md`, then the Zig itself.
4. `port/blood-lang.md`, `blood-sys.md`, `blood-net.md`, `blood-tty-build.md` when a language or OS
   question comes up. Everything in them was compiled and run unless marked UNVERIFIED.

## Decisions that are settled

- One package, one namespace per Zig file (`awl.tools`), split over several files where the unit
  list says so. Mechanical naming: `fooBar` becomes `foo_bar`.
- Blood has no mutable globals. Every file-level `var` is a field of the module's `State`, and all
  states hang off one `awl.app.App` passed as `mut a`.
- Stored callbacks are enum tags plus the dispatcher in `src/hooks.blood`.
- One error type, `awl.err.Err`, whose enum keeps the Zig error names (the suites grep for them).
- All text is bytes, never `str`.
- The binary is static musl. "No libc" cannot be kept: Blood always links one.
- TLS is Blood's `tls` package, copied by `scripts/xtls-vendor.sh` with three small patches. It is
  TLS 1.3 only and its authors call it unaudited. See the TLS issue.
- The program keeps the name `awl`, the `AWL_*` settings and its on-disk names until the suites
  pass, so that `tests/` judges the port unchanged. The rename to `bradawl` is the last step.
- Messages and formats are ported byte for byte. Algorithms are ported literally, not replaced by a
  Blood package whose output differs.

## How to port one unit

    sh scripts/portbox.sh LABEL          # a private copy of the tree with its own compiler store
    # in the box: replace the STUB bodies of your file, port the Zig tests the unit owns
    blood check && blood test src/YOUR_tests.blood
    sh scripts/portbox.sh --land LABEL src/YOUR.blood src/YOUR_tests.blood

`--land` merges the home tree into a staging copy, runs check and the whole suite there, and
copies only the named files back when both pass. One unparsable file blocks every check in a tree,
which is why nobody edits the home tree directly while others work.

Rules that the skeleton owners asked for:

- **Signatures are final.** If a body needs a different one, change it in your own module, fix the
  callers in the same landing, and say so in the issue.
- **Tests that need other units.** Many Zig tests go through `tools.run` or need a sibling unit.
  Land the body with the tests that pass alone. Put the others in the tests file under a
  `// PENDING: needs <unit>` comment, not compiled, and list them in the issue. The wave's
  integration issue turns them on.
- **Replace the skeleton smoke test** of your tests file (`skeleton: ...`). With real bodies it would
  fork and kill with nonsense arguments.
- **Differential tests.** Where output must match Zig exactly (formatting, rounding, UTF-8, JSON),
  get the expected bytes from Zig: `scripts/zigref.sh` and the `scripts/zigref-*.zig` programs.
- **Never edit** `src/*.zig` or `tests/`. A test that cannot pass for a stated reason is written up,
  not skipped or changed.
- A timing test in `src/redact_tests.blood` fails under heavy load. Rerun before blaming a change.

## Order

Units inside a wave can be ported in parallel; a wave needs the bodies of the one before it for
its tests to mean much. The issue labels carry the wave.

| Wave | Modules | Zig lines |
|---|---|---|
| 1 | dns, http, tls, auth, screen, wrap, fit, ledger, diff, owl, plan, session, skills, prompts, reads, image, agy | 6,400 |
| 2 | sandbox, docker, undo, llm, mcp, quota, selcopy, log, agents | 15,900 |
| 3 | tools, agent, ui | 10,800 |
| 4 | tui, dash, main | 5,900 |
| 5 | integration against the suites, then lint, CI, release, rename | |

After each wave: merge, `sh scripts/blood-test.sh`, build the binary, turn on the pending tests.

## Gates

The port is done when the Blood binary matches the Zig binary on the same machine, suite by suite.
The Zig binary's own results in the first container (root, no hyperfine) are the yardstick; a
machine set up as `docs/development.md` describes should pass everything.

| Suite | Command | Zig reference, first container |
|---|---|---|
| unit tests | `sh scripts/blood-test.sh` | all 375 Zig tests have a Blood counterpart that passes (Zig: 374 of 375) |
| end to end | `bash tests/e2e.sh blood-out/awl` | 377 passed, 9 failed, 1 skipped |
| sandbox | `bash tests/sandbox.sh blood-out/awl`, `tests/nosandbox.sh` | 264 passed, 1 failed, 1 skipped |
| embedding | `bash tests/embed.sh blood-out/awl` | 36 passed |
| budgets | `sh tests/check.sh blood-out/awl` | pass |

`port/baseline/` has the failing checks of the reference by name.

## Known gaps, each with an issue

- `tests/check.sh` wants a binary with no `GNU_EH_FRAME` header and `awl: panic: mmap` under
  `ulimit -v`; the Blood build has one such header and reports out-of-memory differently.
- Peak memory: one HTTPS request cost 13.6 MB in a probe, over the 8 MB budget of `tests/peak.sh`.
- aarch64: the static cross-build needs an arm64 musl sysroot (`BLOOD_MUSL_SYSROOT`); not built yet.
- `tests/lint.sh`, `tests/claims.txt`, CI and `scripts/release.sh` are written for Zig sources.
- A trap skips `defer`. The terminal is restored through `std.os.ExitCleanup`, but the full-screen
  transcript is not printed as the Zig panic path does.
- The sandbox watcher's shared memory is modelled as raw addresses and is unverified across a fork.
