# Developing awl

## Setup

    mise install                     # Zig 0.16.0, hyperfine, shellcheck, ruff, actionlint (mise.toml)
    tests/push_check.sh --install    # once per clone: the hooks, and no agent as author
    zig build                        # zig-out/bin/awl, ReleaseSafe

The tests also need `python3`, `git`, `curl`, `ip`, `openssl`, `file`, `tmux`, `npx`, poppler (`pdftotext`,
`pdftoppm`), `/usr/bin/rg`, `/usr/bin/fd` and `/usr/bin/bwrap` (bubblewrap; on Ubuntu 24.04 awl can start it
only as `/usr/local/bin/awl`, with the profile of [ubuntu.md](ubuntu.md): install your build there and give the suites that path).
None of them needs a model or a GPU: every suite talks to `tests/fake_sse.py`, a scripted
OpenAI-compatible server on a local port.

## Running the tests

    zig build lint && zig build test    # what the pre-push hook runs
    tests/verify.sh                     # the suites for what your branch changed over main
    tests/verify.sh --all               # every suite but tests/docker.sh, and the lint self-test

While you work, from the fastest:

    zig build types                                   # compile errors only
    zig build test -Dtest-filter='redact.test.'       # the unit tests with that in "file.test.name"
    python3 tests/tui_run.py zig-out/bin/awl pastes   # one section of tests/tui.py; --list all names them

When the tests themselves changed:

    zig build test-report             # each unit test's cost, and those that depend on their order or time zone
    python3 tests/mutate.py src/quota.zig   # plants mistakes in a file and prints those that no test notices

One suite alone, against any binary:

    bash tests/e2e.sh zig-out/bin/awl            # everything; with core or tui after it, that part
    python3 tests/tui_run.py zig-out/bin/awl            # the TUI alone; with sections of tests/tui.py after it, those
    bash tests/sandbox.sh zig-out/bin/awl
    python3 tests/context.py zig-out/bin/awl 128K   # only the checks with 128K in their name

Run them one at a time, as `verify.sh` does: several check how fast Ctrl-C and startup are, and fail on a
loaded machine. The sandbox suite fails without bubblewrap, `rg` or `fd`; elsewhere a check whose tool is
missing prints a `skip` line, which `e2e` counts as a failure under `CI=true`. `e2e` also skips "host-name URL" unless `/etc/hosts` has the name:

    echo "127.0.0.1 awl-e2e.test" | sudo tee -a /etc/hosts

## The changelog

What a user notices goes in a file of its own, `changelog/NAME.md` ([changelog/README.md](../changelog/README.md)).

## Writing a test

A behavior is tested in `src/NAME_test.zig`, through what `src/NAME.zig` exports, with
`src/fake.zig` in place of the network, commands and the clock (`src/quota_test.zig` shows how).
`tests/runner.zig` and lint refuse the rest and name what to use. One case of it goes end to end.

Two exceptions, where a fake would prove nothing:

- What only shows in the whole program, such as a signal, the terminal or the sandbox, may have an end-to-end
  check and no unit test.
- A unit test of a system call itself, such as a socket, a child process or a file it writes, may use the system. Add its
  name to `tests/system_tests.txt`, kept sorted (`LC_ALL=C sort -u`); lint prints the names a branch adds, for the review.

For an end-to-end check:

- A check prints `ok   name` or `FAIL name: detail`; the suite exits 1 if any failed.
- Start the fake server with `serve SCRIPT.json` from `tests/lib.sh`. The script is a JSON list
  of the replies the model gives in order; `$LOG` then holds every request awl sent, one JSON
  object per line. Assert on those requests and on files, not on awl's progress output.
- Assert a literal result. For "X did not happen", also assert something that proves the code
  ran (the sandbox suite's `INSIDE-` controls): a check that passes when awl does nothing is
  not a check.
- A check added to `tests/e2e.sh` goes before the line `fi # core`.
- A sandbox promise in [safety.md](safety.md) gets a line in `tests/claims.txt` naming the
  check that proves it.
- A check that caught a real mistake in awl gets a line in `tests/good.txt`. Lint fails when a
  check named there is gone.

Measuring a change on real tasks: [benchmarks.md](benchmarks.md). Releases: [releasing.md](releasing.md).
