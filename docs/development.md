# Developing awl

## Setup

    mise install                  # Zig 0.16.0, hyperfine, shellcheck, ruff, actionlint (mise.toml)
    tests/attribution.sh --install   # once per clone: the commit-msg and pre-push hooks
    zig build                     # zig-out/bin/awl, ReleaseSmall

The tests also need `python3`, `bubblewrap` (`/usr/bin/bwrap`), `git`, `openssl` and `file`.
None of them needs a model or a GPU: every suite talks to `tests/fake_sse.py`, a scripted
OpenAI-compatible server on a local port.

## Running the tests

    zig build lint && zig build test    # before every push: about 5 s
    tests/verify.sh                     # the suites for what your branch changed over main
    tests/verify.sh --all               # everything below and the lint self-test: about 4 minutes

`tests/verify.sh` prints one line per suite and every check that was skipped. Run the suites one at
a time, as it does: several check how fast Ctrl-C and startup are, and fail on a loaded machine.

| Command | What it covers | Time here | Needs |
|---|---|---|---|
| `zig build lint` | `zig fmt`; project rules (`tests/lint.sh`): every `AWL_*` setting is in [settings.md](settings.md) and `awl -h`, [safety.md](safety.md) and `tests/claims.txt` change together, commit messages, no credentials tracked; shellcheck, ruff, actionlint | 2 s | the mise tools (a missing one is skipped, and fails under `CI=true`) |
| `zig build test` | the unit tests in `src/*.zig`, built in Debug so overflow and bounds checks are on | 3 s | |
| `zig build check` | the binary is static, starts in under 3 ms and peaks under 8 MB over a scripted 50-turn session; a release (stripped) binary has no unwind tables and panics with one `awl: panic:` line and exit 134, and `zig build release`'s has its `.debug` file (the same link, for gdb) beside it and a build-id hashed from its bytes; reports size and idle memory (size is not a gate) | 1 s | `hyperfine` (startup is skipped without it), `readelf` |
| `zig build e2e` | `tests/e2e.sh`: `awl -p` against the fake server (streaming, https, the tool loop, retries, Ctrl-C, sessions, context trimming, redaction), then `tests/context.py`: bursts of tool results at 80% of a 32K, 128K and 512K window, against a server that counts each request and refuses one over its window (15 s), then `tests/tui.py`: the TUI driven through a pseudo-terminal (57 s of it); then `tests/embed.sh`: the contract in [embedding.md](embedding.md) (68 s) | 141 s | `openssl`; one check needs the `/etc/hosts` line below |
| `zig build sandbox` | `tests/sandbox.sh`: a fake model tries each way out of the sandbox through awl's real tools; `tests/nosandbox.sh`: `AWL_SANDBOX=off`, and a sandbox that cannot start | 6 s | bubblewrap that can start (not stock Ubuntu 24.04, see [safety.md](safety.md)) |
| `python3 arena/test_proxy.py zig-out/bin/awl` | the benchmark proxy, offline | 3 s | |
| `python3 arena/test_stats.py` | the arena reports' statistics: Wilson intervals, the noise line, the sign test, failure classes | under 1 s | |
| `python3 arena/test_evolve.py` | `arena/evolve.py`'s adopt rule for each objective (wall time, tokens), its per-state settings, and `--k` with a fake proposer | under 1 s | |
| `python3 arena/test_frontier.py` | the frontier score: Pareto lift of passes against tokens or wall, after TinkerBench | under 1 s | |
| `python3 arena/test_mine.py` | `arena/mine.py` detectors on fixture sessions | under 1 s | |
| `python3 arena/test_paths.py` | `arena/paths.py`: duplicate-tool bash, repeated command shapes, refusal workarounds, on fixture sessions | under 1 s | |
| `python3 arena/test_guard.py` | evolve evidence scan, task canaries, per-run isolation, TB trial egress overlay | under 1 s (plus a Docker probe when an image is present) | Docker optional |
| `python3 arena/test_atif.py` | `arena/atif.py`: session to ATIF, edge cases (missing results, invalid arguments, repeated call ids, rewinds) | under 1 s | Harbor, for the ATIF validator (CI installs it) |

One suite alone, against any binary:

    bash tests/e2e.sh zig-out/bin/awl
    python3 tests/tui.py zig-out/bin/awl
    bash tests/sandbox.sh zig-out/bin/awl
    python3 tests/context.py zig-out/bin/awl 128K   # only the checks with 128K in their name

### The one check that skips

`e2e` skips "host-name URL" unless `awl-e2e.test` resolves, because awl reads `/etc/hosts` itself
and the test must not depend on outside DNS. To run it:

    echo "127.0.0.1 awl-e2e.test" | sudo tee -a /etc/hosts

CI adds that line, and under `CI=true` any skipped check is a failure.

CI runs on native Linux (x86_64 and aarch64). WSL and macOS are not maintained: there is no
macOS job, and the WSL workflow is gone. `tests/wsl.sh` still exists for a hand run on a WSL
machine.

## Writing a test

- A check prints `ok   name` or `FAIL name: detail`; the suite exits 1 if any failed.
- Start the fake server with `serve SCRIPT.json` from `tests/lib.sh`. The script is a JSON list
  of the replies the model gives in order; `$LOG` then holds every request awl sent, one JSON
  object per line. Assert on those requests and on files, not on awl's progress output.
- Assert a literal result. For "X did not happen", also assert something that proves the code
  ran (the sandbox suite's `INSIDE-` controls): a check that passes when awl does nothing is
  not a check.
- A sandbox promise in [safety.md](safety.md) gets a line in `tests/claims.txt` naming the
  check that proves it.

## Token estimates

awl counts new tool results before the server does, on top of the server's last count (`Tally` in `src/agent.zig`: a
count, the size of the conversation it covers, and an estimate of what came since). Until a
server has counted a request, everything is bytes / 4, and a refusal is the safety net. The server's count is taken as
it is, unless it falls under half of the last one taken although the conversation only grew (`takeCount`, the one place
that decides, live and for a resumed session). Thinking does not count as a fall, since a chat template may drop it, and
after a fresh context, `/rewind`, `/model` or a resume the comparison starts over. A server that leaves cached tokens out
can still look nearly empty: it refuses a request, awl takes that prompt for a window full, makes room and goes on.
A count holds for the model that made it: with `-c` and another model awl estimates until the new one has counted, and
after `/model` the rate of the old model's last count stands until then, so that a smaller window is not overfilled. After
a fresh context, what is kept counts at the rate of the last count.

The estimate for new text counts words, not bytes (`Words`), since that is how a tokenizer cuts: up to 8 letters, a digit,
3 bytes past ASCII, two signs, or a run of blanks or of one sign (one for every 32) is a word, and one blank is none. A
word takes what the words of the last request took, 0.8 to 3 tokens. Before, every byte had a weight, and each kind of
text that was too sparse for it brought a new weight. No weight fits: o200k takes 1.3 bytes a token in base64 and 11 in
deeply indented JSON, 3 for `ABC` in a table and 1 in a key, and what separates them is where the words end.

Measured with o200k and Tekken (Mistral) on 15 kinds of text, the rate taken from code: 0.8 to 1.3 times the tokens for
code, prose, JSON (compact, indented, deep), logs, padded logs, `sqlite3` tables, Chinese and words in capitals; 0.65 to
0.9 for hexdumps and base64, where a burst can pass the window: the server refuses that one request and awl
makes room, as it does for any refusal. For columns of numbers it is 0.95 with Tekken, which gives each digit a token,
and 1.6 with o200k, which gives three digits one: there a burst of them starts a fresh context early, from about two
thirds of the window. A digit counts as one all the same, since many open models (Mistral, Qwen) take it so. `max_tokens` leaves
room for a quarter more than the estimate of what is new.

## Small and light

Small and light is a guide, not a limit. Performance, features, experience, polish, maintainability,
clean code and reliability come before file size. `zig build check` prints the size and never fails for
it. Spend bytes on what earns them; do not waste them.

## Commits

- One identity: commits carry the repository's configured author and no co-author,
  generated-by or session line (`tests/attribution.sh`, in lint and two hooks).

Measuring a change on real tasks: [benchmarks.md](benchmarks.md). Releases: [releasing.md](releasing.md).
