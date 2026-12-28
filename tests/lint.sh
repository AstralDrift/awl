#!/bin/sh
# Lint gate: zig fmt, project rules, Zig version pins, arena/LOG.md promises,
# then the shell, Python and workflow linters.
# Usage: tests/lint.sh [path/to/zig]   (zig build lint passes the running zig)
# Lint tools come from mise.toml. A missing one is skipped locally and fails under CI=true.
set -eu
cd "$(dirname "$0")/.."
ZIG=${1:-zig}
rc=0
parts=$(mktemp)
trap 'rm -f "$parts"' EXIT
fail() { echo "LINT FAIL: $*"; rc=1; }
ok() { echo "ok  $*"; }
# AWL_LINT_TEST leaves tests out (1: tests/lint_test.sh; rules: the other self-tests too). On CI that is for
# lint_test.sh alone, which marks the .git of its scratch copy.
if [ "${CI:-}" = true ] && [ -n "${AWL_LINT_TEST:-}" ] && [ ! -e "$(git rev-parse --git-dir)/lint-test-copy" ]; then
  fail "AWL_LINT_TEST is set on CI: it leaves tests out"
fi
# selftest SCRIPT WHAT: the test of a check below
selftest() {
  if [ "${AWL_LINT_TEST:-}" = rules ]; then echo "skip $1 (AWL_LINT_TEST=rules)"
  elif bash "$1" >/dev/null 2>&1; then ok "$2"
  else fail "$1 does not pass: run it"; fi
}
have() {
  command -v "$1" >/dev/null && return 0
  [ "${CI:-}" = true ] && fail "$1 not installed (mise.toml pins it)" || echo "skip $1 (not installed; mise install)"
  return 1
}

if "$ZIG" fmt --check src tests/runner.zig build.zig build.zig.zon; then ok "zig fmt"; else fail "zig fmt: run \`zig fmt src tests/runner.zig build.zig\`"; fi

# `return f() == {}` reads as "return after f" but returns true; in tui.command true
# means quit (it made /resume quit awl). Write the call, then `return false`.
if grep -n '== {}' src/*.zig; then fail "'== {}' in src (see tests/lint.sh)"; else ok "no '== {}'"; fi

# A pasted '/' is marked in the prompt's text, so that no name in a paste loads a skill (src/marked.zig).
# One byte written straight into that text took the mark off twice; only insertFrom, addDraft and marked.enter write there.
n='\b(text|draft_mem|line_b|bytes)\b'
if grep -nE "$n\\[[^]]*\\] = |items\\(\\)\\[[^]]*\\] = |= '/';|replaceScalar\\(u8, [^,]*$n|for \\(.*$n.*\\|\\*" src/tui.zig src/dash.zig src/prompts.zig |
  grep -vE '^src/dash\.zig:[0-9]+: +line_b\[line_n\] = c;$|prompts\.zig:[0-9]+: +text\[n\] = c;'; then
  fail "a byte written into the prompt's text past src/marked.zig (use insertFrom or marked.enter)"
else ok "the prompt's text is written only with its marks"; fi

# src/terminal.zig reads the keys in a signal handler, so that Ctrl-C works whatever awl waits for. A signal ends a
# bare poll or sleep early, and a second reader of the terminal would take keys, Ctrl-C too, out of the handler's sight.
if grep -nE 'linux\.(poll|ppoll|nanosleep|clock_nanosleep|epoll_wait|epoll_pwait)\(' src/*.zig | grep -v '^src/sys\.zig:'; then
  fail "a wait that a key cuts short (use sys.poll or sys.nap)"
elif grep -nE 'fd = sys\.stdin, \.events|(wait|waitFor)\(sys\.stdin|read\(sys\.stdin,' src/*.zig | grep -vE '^src/main\.zig:|^src/tui\.zig:[0-9]+: +const n = sys\.read\(sys\.stdin, &chunk\) catch 0;'; then
  fail "the terminal is read past src/terminal.zig (use terminal.read and terminal.wait)"
else ok "a key ends no wait early, and only src/terminal.zig reads the terminal"; fi

# A file's tests run only if main.zig's test block imports it (agent.zig's never ran).
t=0
for f in src/*.zig; do
  n=$(basename "$f")
  if grep -q '^test "' "$f" && ! grep -q "^ *_ = @import(\"$n\");" src/main.zig; then
    fail "$n has tests but main.zig's test block does not import it"
    t=1
  fi
done
[ $t = 1 ] || ok "every file with tests is in the test build"

# The Zig version is written in four places; Dependabot updates none of them.
want=$(sed -n 's/^zig = "\(.*\)"$/\1/p' mise.toml)
v=0
for got in \
  "$(sed -n 's/^ *\.minimum_zig_version = "\(.*\)",$/\1/p' build.zig.zon)" \
  "$(sed -n 's/^version=\(.*\)$/\1/p' scripts/release.sh)" \
  "$(sed -nE 's/.*(zig-\$arch-linux-|\(Zig )([0-9.]*[0-9]).*/\2/p' .github/workflows/release.yml | sort -u)"; do
  [ "$got" = "$want" ] || { fail "Zig version: mise.toml says $want, found '$got' (build.zig.zon, scripts/release.sh, release.yml)"; v=1; }
done
[ $v = 1 ] || ok "Zig $want everywhere"

# One way to start the fake model server: serve in tests/lib.sh. Each script had its own copy,
# and a log named by $RANDOM (two servers sharing one log) was fixed in one copy at a time.
if grep -n 'fake_sse\.py"\|\$RANDOM' tests/*.sh | grep -v '^tests/lib\.sh:\|^tests/lint\.sh:'; then
  fail "start the fake server with \`serve\` from tests/lib.sh, and name scratch files with mktemp, not \$RANDOM"
else ok "the fake server starts only through tests/lib.sh; no \$RANDOM names"; fi

# One place strips the budget line from a tool result: tests/budget.py. Three scripts each grew
# their own regex for it, one failing CI run at a time, when the line became the default.
if grep -n 're\.sub(.*\\\[time ' tests/*.sh tests/*.py | grep -v '^tests/budget\.py:'; then
  fail "strip the budget line with budget.strip (PYTHONPATH=\$HERE, tests/budget.py), not a local regex"
else ok "the budget line is stripped only by tests/budget.py"; fi

# Std lib only, no libc: no package dependency and nothing linked in.
if grep -nE '^\s*\.dependencies\b' build.zig.zon || grep -nE 'link_libc = true|linkLibC|linkSystemLibrary|linkFramework|linkLibrary|addCSourceFile|addObjectFile' build.zig; then
  fail "a dependency or libc (awl is std lib only, static, no libc)"
else ok "std lib only, no libc"; fi

# Only the files named here connect, start programs or write (create, rename and delete too): a new one is a decision
# for review. Tests and /dev/null do not count. It reads text, one file at a time: it does not see a call
# through a helper or an alias of another file, `@field`, a system call number in a variable or inline assembly,
# nor look for chmod, mount or ftruncate; an open whose flags come from a parameter or a function counts as a write. On `write`, `reads` is there only
# for a helper of its tests, as `prompts` is, and `sys` for its open(): a real write added to them needs a reader's eye.
effects=$(PYTHONPATH=tests python3 - <<'PY'
import glob, re
from zigcode import code
LISTS = {
    "connect": "dns ghlogin gitlogin herdr http listing llm quota tools unixsock",
    "run": "agents auth docker gitlogin image listing mcp sandbox selcopy tools tui undo",
    "write": "agents docker gitlogin main mcp prompts pushcheck reads sandbox session setup summary sys tools tui undo",
}
WHAT = {"connect": "opens a network connection", "run": "starts a program", "write": "writes, creates, renames or deletes a file"}
NAMES = {
    "connect": "socket connect bind listen accept accept4 sendto sendmsg sendmmsg io_uring_setup",
    "run": "fork vfork clone clone2 clone3 clone5 execve execveat posix_spawn posix_spawnp",
    "write": "creat openat2 rename renameat renameat2 unlink unlinkat rmdir mkdir mkdirat link linkat symlink symlinkat mknod mknodat",
}
ANY = {  # after any name: nothing else is called this
    "connect": r"\bhttp\s*\.\s*Client\b",
    "run": r"\bprocess\s*\.\s*(?:spawn\w*|replace\w*|run)\b",
    "write": r"\.\s*(?:%s)\b" % (r"renameAbsolute renamePreserve createFile\w* createDir\w* deleteFile\w* deleteDir\w* deleteTree\w* writeFile copyFile\w* symLink\w* hardLink updateFile setLength".replace(" ", "|"))
    + r"|\.ACCMODE\s*=(?!=)\s*(?!\s|\.RDONLY\b)|\.(?:CREAT|TRUNC|APPEND|TMPFILE)\s*=(?!=)|\.(?:write_only|read_write)\b",
}
RAW = {"connect": "", "run": "", "write": "|open|openat|truncate"}  # by number, the flags are not readable
nested = r"[^()]*"
for _ in range(5):
    nested = r"(?:[^()]|\(%s\))*" % nested
for f in sorted(glob.glob("src/**/*.zig", recursive=True)):
    name = f[4:-4]
    t = code(open(f, encoding="utf-8").read())
    low = "|".join({"linux", "sys"} | set(re.findall(r'\bconst (\w+) =\s+(?:@import\("(?:\w+/|\.\./)*sys\.zig"\)|std\.os\.linux|std\.posix);', t)))
    t = re.sub(r'open\("/dev/null", [^\n]*?, 0\)', "null", t)
    t = code(t, strings=False)
    t = re.sub(r'^( *)test(?: ""| \w+)? \{\n.*?^\1\}', lambda m: "\n" * m[0].count("\n"), t, flags=re.S | re.M)
    for kind, files in LISTS.items():
        names = NAMES[kind].replace(" ", "|")
        hits = list(re.finditer(r"\b(?:%s|http|tls|posix|net|fs)\s*\.\s*(?:%s)\b|\bsyscall\d\(\s*(?:[\w.]*\bSYS\s*)?\.\s*(?:%s%s)\b|\.\s*(?:%s)\((?:%s,)?\s*(?:\w+\.)?io\b|%s" % (low, names, names, RAW[kind], names, nested, ANY[kind]), t))
        if kind == "write":
            hits += re.finditer(r"\b(?:%s)\s*\.\s*(?:create\(|open(?:at)?\b(?!\())" % low, t)
            for m in re.finditer(r"\b(?:%s)\s*\.\s*open(?:at)?\(%s,\s*(?!\.\{)(@?[\w.]+(?:\(%s\))?)\s*,\s*(?:@?[\w.]+(?:\(%s\))?)\s*,?\s*\)" % (low, nested, nested, nested), t):
                if not re.search(r"\b(?:const|var) %s\b[^;]*\{[^;]*;" % re.escape(m[1]), t):
                    hits.append(m)
        if name in files.split():
            if not hits:
                print("src/%s.zig no longer %s: take it off the `%s` list in tests/lint.sh" % (name, WHAT[kind], kind))
            continue
        for line, m in {t.count("\n", 0, m.end()) + 1: m for m in hits}.items():
            print("%s:%d %s (%s): do it in a file on the `%s` list in tests/lint.sh, or add this file there and say why in the pull request"
                  % (f, line, WHAT[kind], " ".join(m[0].split())[:60], kind))
for kind, files in LISTS.items():
    for name in files.split():
        if not glob.glob("src/%s.zig" % name):
            print("src/%s.zig is gone: take it off the `%s` list in tests/lint.sh" % (name, kind))
PY
)
if [ -z "$effects" ]; then ok "only the listed files connect, start programs or write"
else
  while IFS= read -r line; do fail "effects: $line"; done <<EOF
$effects
EOF
fi

# Never in the repository: gateway keys, sessions, raw arena transcripts (.gitignore names them
# and keeps them out of `git add .`; this catches `git add -f`), or anything shaped like a live
# credential.
s=0
if git ls-files -ci --exclude-from=.gitignore | grep .; then
  fail "tracked files that .gitignore names (keys, sessions, raw transcripts): git rm --cached them"
  s=1
fi
# shellcheck disable=SC2046
if grep -nIE 'sk-or-v1-[A-Za-z0-9]{20,}|sk-ant-[A-Za-z0-9-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|AKIA[0-9A-Z]{16}|BEGIN [A-Z ]*PRIVATE KEY' $(git ls-files ':!arena/tasks'); then
  fail "a credential-shaped string is tracked (a test value: build it from pieces)"
  s=1
fi
[ $s = 1 ] || ok "no keys, sessions, raw transcripts or credentials tracked"

# The text that tells agents and maintainers what to do still matches the tree, and AGENTS.md
# stays under its byte cap (tests/textlint.py; its own test feeds it each thing it must reject).
if python3 tests/textlint.py; then ok "text: AGENTS.md under its cap; paths, settings and build steps in the docs exist"; else fail "stale or oversized text (tests/textlint.py)"; fi
selftest tests/textlint_test.sh "text check rejects what it should"
if out=$(python3 tests/facts.py --test); then ok "the docs repeat the code's values: $out"; else echo "$out"; fail "a doc and the code disagree (tests/facts.py)"; fi

# CI runs the end-to-end suite as parts, in jobs of their own: every check is in one, and every part is a
# job that the merge and the release wait for.
# Beside the checks below, which take as long; its result is under shellcheck's.
selftest tests/parts_test.sh "every end-to-end check is in a CI part, every part in a job" >"$parts" &
parts_pid=$!

# tests/claims.txt: every sandbox promise in the docs names the check that proves it.
# tests/good.txt: the checks that caught a real mistake, so that none goes unnoticed.
named() { # FILE: each line names a check that is there
  python3 - "$1" <<'PY'
import sys
gone = []
n = 0
for i, line in enumerate(open(sys.argv[1]), 1):
    if not line.strip() or line.startswith("#"):
        continue
    parts = [p.strip() for p in line.split(" | ")]
    if len(parts) != 3 or not all(parts):
        gone.append("  line %d: want 'file | check text | what it is for'" % i)
        continue
    n += 1
    try:
        found = parts[1] in open(parts[0], encoding="utf-8").read()
    except OSError:
        found = False
    if not found:
        gone.append("  line %d: no '%s' in %s (%s)" % (i, parts[1], parts[0], parts[2]))
if gone or n == 0:
    print(sys.argv[1] + ": a check named here is gone:\n" + "\n".join(gone))
sys.exit(1 if gone or n == 0 else 0)
PY
}
if named tests/claims.txt; then ok "every sandbox promise in tests/claims.txt has its check"; else fail "sandbox promise without a check (tests/claims.txt)"; fi
if named tests/good.txt; then ok "every check in tests/good.txt is there"; else fail "a check that caught a real mistake is gone (tests/good.txt)"; fi

# docs/safety.md is where awl makes its promises: a change to it comes with a line in
# tests/claims.txt naming the check (3 of 9 agent runs on 2026-12-09 added a promise and no claim).
# Against the commit this branch left main at, so a later change on main is not held against it.
cbase=$(git rev-parse --verify -q origin/main || git rev-parse --verify -q main || true)
[ -z "$cbase" ] || cbase=$(git merge-base "$cbase" HEAD 2>/dev/null || true)

# No new `catch {}` in src/: agents copy it (tests/newcode.py).
if [ -z "$cbase" ] && [ "${CI:-}" = true ]; then fail "no commit shared with main: tests/newcode.py has nothing to compare with"
elif [ -z "$cbase" ]; then echo "skip new ignored errors (no commit shared with main)"
elif out=$(python3 tests/newcode.py "$cbase" 2>&1); then ok "no new ignored error: $out"
else echo "$out"; fail "new ignored errors in src (tests/newcode.py)"; fi

# No new sleep or real clock in the tests; it names the unit tests that are new in tests/system_tests.txt (tests/testlint.py).
if [ -z "$cbase" ]; then echo "skip what the tests may not grow by (no main ref)"
elif out=$(python3 tests/testlint.py "$cbase" 2>&1); then ok "the tests grow no bad habit: $out"
else
  while IFS= read -r line; do fail "tests: ${line#testlint: }"; done <<EOF
$out
EOF
fi

if [ ! -s docs/safety.md ]; then
  fail "no docs/safety.md (tests/lint.sh compares it with tests/claims.txt)"
elif ! grep -q '](docs/safety.md)' README.md; then
  fail "README does not link docs/safety.md"
elif [ -z "$cbase" ]; then
  echo "skip docs/safety.md vs claims (no main ref)"
elif [ "$(git show "$cbase:docs/safety.md" 2>/dev/null)" != "$(cat docs/safety.md)" ] && git diff --quiet "$cbase" -- tests/claims.txt; then
  fail "docs/safety.md changed but tests/claims.txt did not: name the check that proves the new promise"
else ok "docs/safety.md and tests/claims.txt move together"; fi

# arena/LOG.md: a decision that says "next: X" is a promise (the row is a Keep on condition that X
# gets measured). Four October promises were never followed up. After 14 days the row fails lint:
# edit its decision cell to say what happened (done: the row that measured it; dropped: why).
# From day 10 it is named here without failing: twice the deadline passed on main with no
# commit and main's CI went red; the warning lands in whatever branch runs lint that week.
if python3 - <<'PY'
import datetime, re, sys
today = datetime.date.today()
stale, soon = [], []
for n, line in enumerate(open("arena/LOG.md"), 1):
    if not line.startswith("| 20"):
        continue
    cells = line.strip().strip("|").split("|")
    try:
        day = datetime.date.fromisoformat(cells[0].strip()[:10])
    except ValueError:
        continue
    age = (today - day).days
    if re.search(r"\bnext:", cells[-1], re.I) and age >= 10:
        (stale if age > 14 else soon).append("  line %d (%s, %d days): %s" % (n, day, age, cells[-1].strip()[:100]))
if soon:
    print("WARN arena/LOG.md promises that fail lint after day 14 (measure it, or edit the decision cell now):\n" + "\n".join(soon))
if stale:
    print("arena/LOG.md promises older than 14 days (edit the decision cell: what happened?):\n" + "\n".join(stale))
sys.exit(1 if stale else 0)
PY
then ok "no arena/LOG.md promise older than 14 days"; else fail "stale promise in arena/LOG.md"; fi

# One author: no commit, tag or commit message names anyone but the project's own identity (GitHub's
# contributors list is built from them, and only a history rewrite takes a name back out). The same
# script is the commit-msg and pre-push hook; its own test feeds it each thing it must reject.
if bash tests/attribution.sh; then ok "attribution"; else fail "attribution (tests/attribution.sh)"; fi
selftest tests/attribution_test.sh "attribution check rejects what it should"

# changelog/: a file that cannot go into CHANGELOG.md would stop the release
if python3 scripts/changelog.py --check; then ok "every file in changelog/ can go into CHANGELOG.md"; else fail "a file in changelog/ is not entries (changelog/README.md)"; fi
selftest tests/changelog_test.sh "the changelog loses no entry"

if [ "${CI:-}" != true ] && ! cmp -s tests/push_check.sh "$(git rev-parse --git-common-dir)/hooks/awl/push_check.sh"; then
  echo "skip lint and unit tests before a push (not installed, or out of date, in this clone; tests/attribution.sh --install)"
fi

# Every AWL_* setting the code reads is documented twice: a row in docs/settings.md's table and a
# mention in `awl -h` (main.zig's usage text). Five drifted before this check existed.
# AWL_RSS is the budget probe's own switch (tests/peak.sh), not a setting.
d=0
# Read through sys.getenv, or through main.zig's num() (AWL_TIMEOUT and AWL_CTX are read only that
# way and had no row).
read_vars=$(python3 tests/zigcode.py src/*.zig | grep -oE '(getenv|num)\("AWL_[A-Z_]*"' | sed 's/.*("//; s/"$//' | sort -u)
# The usage text alone: all of main.zig also holds the line that reads the setting, which made
# this half pass for every setting main.zig reads, whatever `awl -h` said.
usage=$(sed -n '/^const usage =$/,/^;$/p' src/main.zig)
[ -n "$usage" ] || { fail "no 'const usage =' block in src/main.zig (tests/lint.sh reads \`awl -h\` from it)"; d=1; }
for v in $read_vars; do
  [ "$v" = AWL_RSS ] && continue
  grep -q "^| \`$v\` |" docs/settings.md || { fail "$v is read by src/ but has no row in docs/settings.md"; d=1; }
  echo "$usage" | grep -qw "$v" || { fail "$v is read by src/ but \`awl -h\` (main.zig usage) does not mention it"; d=1; }
done
# And the other way: a row for a setting nothing reads is a setting that was removed or misspelled.
for v in $(sed -n 's/^| `\(AWL_[A-Z_]*\)` |.*/\1/p' docs/settings.md); do
  echo "$read_vars" | grep -qx "$v" || { fail "$v has a row in docs/settings.md but src/ does not read it"; d=1; }
done
[ $d = 1 ] || ok "every AWL_* setting is in docs/settings.md and in awl -h, and every row is a setting"

# arena/tasks and arena/qa hold task fixtures with planted bugs; they are not linted.
sh_files=$(git ls-files '*.sh' ':!arena/tasks' ':!arena/qa')
py_files=$(git ls-files '*.py' ':!arena/tasks')
[ -n "$sh_files" ] && [ -n "$py_files" ] || { fail "git ls-files found no scripts"; exit 1; }
if have shellcheck; then
  # shellcheck disable=SC2086
  if shellcheck -S warning $sh_files; then ok shellcheck; else fail shellcheck; fi
fi
wait $parts_pid || true
cat "$parts"
if ! grep -qE '^(ok|skip) ' "$parts"; then rc=1; fi # no line at all fails too
if have ruff; then
  # Pyflakes and syntax errors only: unused names, undefined names, bad imports.
  # shellcheck disable=SC2086
  if ruff check --no-cache --quiet --select F,E9 $py_files; then ok ruff; else fail ruff; fi
fi
if have actionlint; then
  if actionlint; then ok actionlint; else fail actionlint; fi
fi

# Each row of tui.zig's `commands` table names the function that runs it: /theme is run by cmdTheme, /copy
# and /copy code by cmdCopy. Zig refuses a row without one, but not a row that names another command's
# function, nor a function no row names, which is a command that works and can never be reached.
if PYTHONPATH=tests python3 - <<'PY'
import re, sys
from zigcode import code
t = code(open("src/tui.zig", encoding="utf-8").read())
table = re.search(r"^const commands = \[_\]Cmd\{\n(.*?)^\};", t, re.S | re.M)
if not table:
    print("  tui.zig: no `const commands = [_]Cmd{` table")
    sys.exit(1)
rows = [r for r in table.group(1).splitlines() if r.strip()]
named = [re.fullmatch(r'    \.\{ \.name = "/([a-z]+)(?: [a-z]+)?",.* \.run = (\w+) \},', r) for r in rows]
bad = ["  a row this check cannot read: %s" % r.strip() for r, m in zip(rows, named) if not m]
bad += ["  /%s is run by %s, not by cmd%s" % (m[1], m[2], m[1].capitalize()) for m in named if m and m[2] != "cmd" + m[1].capitalize()]
made = set(re.findall(r"^fn (cmd[A-Z]\w*)\(", t, re.M))
bad += ["  %s runs a command that is not in the table" % f for f in sorted(made - {m[2] for m in named if m})]
if bad or not rows:
    print("\n".join(bad))
sys.exit(1 if bad or not rows else 0)
PY
then ok "every slash command is both listed and run"; else fail "slash commands: the table and the functions that run them in tui.zig disagree (see above)"; fi

# A unit test with no expectation passes whatever the code does.
if PYTHONPATH=tests python3 - <<'PY'
import glob, re, sys
from zigcode import code
bad = []
for f in sorted(glob.glob("src/*.zig")):
    for m in re.finditer(r'^test "([^"]*)" \{\n(.*?)^\}', code(open(f, encoding="utf-8").read()), re.S | re.M):
        if "expect" not in m.group(2):
            bad.append('  %s: test "%s" has no expect' % (f, m.group(1)))
print("\n".join(bad), end="\n" if bad else "")
sys.exit(1 if bad else 0)
PY
then ok "every unit test expects something"; else fail "a unit test that cannot fail (see above)"; fi

# The files a mistake in costs most: the sandbox, credential redaction, auth and TLS. A branch that
# changes one also changes its proof: the suite that probes it, or a test or expectation in the
# file itself. (A reviewer reads these diffs first; this puts a check beside each.)
# A change of its comments alone needs none, and a comment is no test.
if [ -z "$cbase" ]; then
  echo "skip high-risk files vs tests (no main ref)"
else
  h=0
  for pair in "src/sandbox.zig:tests/sandbox.sh tests/nosandbox.sh tests/claims.txt" "src/redact.zig:tests/e2e.sh" "src/auth.zig:tests/e2e.sh" "src/tls.zig:tests/e2e.sh"; do
    f=${pair%%:*}
    git diff --quiet "$cbase" -- "$f" && continue
    python3 tests/newcode.py "$cbase" "$f" && continue
    # shellcheck disable=SC2086 # one path per word
    git diff --quiet "$cbase" -- ${pair#*:} || continue
    git diff "$cbase" -- "$f" | python3 tests/zigcode.py | grep -qE '^\+(test "|.*\bexpect)' && continue
    fail "$f changed over main with no test: add one to the file, or a check to ${pair#*:}"
    h=1
  done
  [ $h = 1 ] || ok "high-risk files (sandbox, redact, auth, tls) change only with a test"
fi

# Each rule above fires on the mistake it names: tests/lint_test.sh plants one per rule in a
# scratch copy. It takes about a minute, so it runs in CI and when the lint itself has changed.
if [ -n "${AWL_LINT_TEST:-}" ]; then
  echo "skip lint self-test (AWL_LINT_TEST=$AWL_LINT_TEST)"
elif [ "${CI:-}" = true ] || [ -z "$cbase" ] || ! git diff --quiet "$cbase" -- tests/lint.sh tests/lint_test.sh; then
  if bash tests/lint_test.sh "$ZIG" >/dev/null 2>&1; then ok "every lint rule fires on its mistake"; else fail "tests/lint_test.sh (run it to see which rule no longer fires)"; fi
else
  echo "skip lint self-test (tests/lint.sh unchanged over main; CI runs it)"
fi

[ $rc = 0 ] && echo "LINT PASS"
exit $rc
