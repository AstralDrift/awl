#!/bin/bash
# tests/lint.sh fires on what it says it does: each case plants one mistake in a scratch copy of
# this tree and the lint must fail with that rule's message. A rule without a case here fails too.
# Usage: tests/lint_test.sh [path/to/zig]   (under a minute)
set -u
# Under a git hook or `git --git-dir`, GIT_DIR and GIT_INDEX_FILE point at the repository lint was
# started from: with them set, the commits and resets below landed there, not in the scratch copy.
# shellcheck disable=SC2046 # one name per word
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null # nor a global hooks path or commit signing
HERE=$(cd "$(dirname "$0")" && pwd)
ZIG=${1:-zig}
# Zig itself, not a version manager's shim: that one goes online for the version a case plants in mise.toml.
ZIG=$("$ZIG" env | sed -n 's/^ *\.zig_exe = "\(.*\)",$/\1/p')
[ -x "$ZIG" ] || { echo "FAIL zig env names no zig_exe"; exit 2; }
T=$(mktemp -d)
F=$(mktemp) # every LINT FAIL line the cases produce
B=$(mktemp -d)
trap 'rm -rf "$T" "$F" "$B"' EXIT
# Two thirds of a lint is shellcheck, on files no case touches: the lint of a case finds this shellcheck
# first on PATH, and it gives the real one every file but those that passed before, unchanged.
if real=$(command -v shellcheck); then
  cat >"$B/shellcheck" <<SHIM
#!/bin/bash
[ "\$1 \$2" = "-S warning" ] || exec "$real" "\$@"
mapfile -t new < <(sha256sum -- "\${@:3}" | grep -vxFf "$B/passed")
[ \${#new[@]} -gt 0 ] || exit 0
"$real" -S warning -- "\${new[@]#*  }" && printf '%s\n' "\${new[@]}" >>"$B/passed"
SHIM
  chmod +x "$B/shellcheck" && : >"$B/passed"
fi
rc=0
cd "$HERE/.." || exit 2
# The scratch copy is this working tree as one commit, and that commit is its origin/main: the
# rules that look at "what this branch changed over main" then see the planted mistake only.
git ls-files -co --exclude-standard -z | xargs -0 cp --parents -t "$T" 2>/dev/null
cd "$T" && git init -q . || exit 2
git config user.name AstralDrift
git config user.email "$(sed -n "s/^OWN='AstralDrift <\(.*\)>'$/\1/p" tests/attribution.sh)"
git add -A && git -c core.hooksPath=/dev/null commit -qm "tree" && tests/attribution.sh --install >/dev/null || exit 2
git update-ref refs/remotes/origin/main HEAD
base=$(git rev-parse HEAD)
: >.git/lint-test-copy
# AWL_LINT_TEST=rules: every rule, and not the lint's other self-tests, which the first run below makes
lint() { PATH=$B:$PATH AWL_LINT_TEST=${1:-rules} sh tests/lint.sh "$ZIG" 2>&1; }
# fires NAME TEXT: after a mistake was planted, lint fails and one LINT FAIL line says TEXT (TEXT
# anywhere in the output passed "shellcheck" on the `ok  shellcheck` line of a lint that failed
# for another reason); then the tree is put back.
fires() {
  local out
  out=$(lint)
  if [ $? != 0 ] && echo "$out" | grep '^LINT FAIL: ' | grep -qF -- "$2"; then
    echo "ok  $1"
  else
    echo "FAIL $1: lint did not say '$2'"
    echo "$out" | grep 'LINT FAIL' | sed 's/^/     /'
    rc=1
  fi
  echo "$out" | grep 'LINT FAIL' >>"$F"
  git reset -q --hard "$base" && git clean -fdq
}
commit() { git add -A && git -c core.hooksPath=/dev/null commit -q "$@"; }

out=$(lint 1) || { echo "FAIL the scratch copy does not pass lint before any mistake is planted:"; echo "$out" | grep 'LINT FAIL'; exit 1; }
echo "ok  the unchanged copy passes"

echo 'const  x = 1;' >>src/jint.zig
fires "unformatted Zig" "zig fmt"

echo '// return f() == {};' >>src/jint.zig
fires "'== {}'" "'== {}' in src"

echo "fn planted(self: *Editor) void { self.text[0] = '/'; }" >>src/tui.zig
fires "a pasted slash's mark overwritten" "a byte written into the prompt's text past src/marked.zig"

echo "fn planted(self: *Editor) void { std.mem.replaceScalar(u8, self.text[0..1], 0, 1); }" >>src/tui.zig
fires "a mark overwritten by a replace" "a byte written into the prompt's text past src/marked.zig"

echo "fn planted(text: []u8) void { for (text) |*c| c.* = 0; }" >>src/prompts.zig
fires "a mark overwritten in a loop, in prompts.zig" "a byte written into the prompt's text past src/marked.zig"

echo 'fn planted() void { _ = linux.nanosleep(&ts, null); }' >>src/jint.zig
fires "a sleep that a key ends" "a wait that a key cuts short"

echo 'fn planted(b: []u8) usize { return sys.read(sys.stdin, b) catch 0; }' >>src/tui.zig
fires "a second reader of the terminal" "the terminal is read past src/terminal.zig"

echo 'fn planted(_: linux.SIG) callconv(.c) void { wake(); }' >>src/terminal.zig
fires "a signal handler that a contained call could catch a panic of" "a signal handler set as it is"

echo 'const planted = "\x1b[?1003h";' >>src/dash.zig
fires "a terminal mode that a crash leaves on" "everything_off in src/tui.zig does not set back: ?1003"

echo 'const planted = "\x1b[>1u";' >>src/dash.zig
fires "a keyboard mode that a crash leaves on" "everything_off in src/tui.zig does not set back: \x1b[>1u"

sed -i '/_ = @import("jint.zig");/d' src/main.zig
fires "a file whose tests are not in the test build" "jint.zig has tests but main.zig"

sed -i 's/^zig = ".*"$/zig = "0.0.1"/' mise.toml
fires "a Zig version pin that differs" "Zig version: mise.toml says 0.0.1"

fires_newcode() { fires "$1" "new comments or ignored errors in src"; }
echo 'const planted = 1; // the test is flaky' >>src/jint.zig
fires_newcode "a new comment"

printf 'fn planted() void {\n    main() catch {};\n}\n' >>src/jint.zig
fires_newcode "one more ignored error"

printf 'fn planted() void {\n    if (main()) |_| {} else |_| {}\n}\n' >>src/jint.zig
fires_newcode "one more ignored error, in an else"

printf 'fn planted() void {\n    main() catch {\n    };\n}\n' >>src/jint.zig
fires_newcode "one more ignored error, its braces on two lines"

# A comment that was there before, so that it is not the new comment that lint refuses.
moved=$(grep -m1 '^ *// ' src/jint.zig)
sed -i '0,/^ *\/\/ /{/^ *\/\/ /d}' src/jint.zig
printf 'fn planted() void {\n    if (main()) |_| {} else |_| {\n%s\n    }\n}\n' "$moved" >>src/jint.zig
fires_newcode "one more ignored error, in an else with a comment between its braces"

printf '// main() catch {}\n// else |_| {\n// }\nconst planted = "else |_| {}";\n' >>src/jint.zig
out=$(python3 tests/newcode.py "$base")
if grep -q 'new comment: // main' <<<"$out" && ! grep -q 'ignored errors' <<<"$out"; then echo "ok  no comment and no string counts as an ignored error"; else echo "FAIL a comment or a string counts as an ignored error: $out"; rc=1; fi
git reset -q --hard "$base"

git update-ref refs/remotes/origin/main "$(git commit-tree -m other "HEAD^{tree}")"
export CI=true
fires "nothing to compare with, on CI" "no commit shared with main"
rm .git/lint-test-copy
fires "tests left out on CI" "AWL_LINT_TEST is set on CI"
: >.git/lint-test-copy
unset CI
git update-ref refs/remotes/origin/main "$base"

printf 'const planted = "https://a.b"; // x\n' >>src/jint.zig
fires_newcode "a comment after a string that holds two slashes"

{ echo 'const planted = "https://a.b catch {}";'; echo "const planted2 = '\"';"; grep -m1 '^ *// ' src/sandbox.zig; } >>src/jint.zig
sed -i "$(grep -n -m1 '^ *// ' src/sandbox.zig | cut -d: -f1)d" src/sandbox.zig
if out=$(python3 tests/newcode.py "$base"); then echo "ok  a comment may move, and a string holds none"; else echo "FAIL a moved comment, or a string, count as new: $out"; rc=1; fi
git reset -q --hard "$base"

# shellcheck disable=SC2016 # the text, not its value
echo 'x=$RAN''DOM' >>tests/embed.sh
fires "a scratch file named by a random number" "start the fake server with"

echo ': re.s''ub(r"\[time .*", "", s)' >>tests/embed.sh
fires "a local regex for the budget line" "strip the budget line with budget.strip"

echo '// link_libc = true' >>build.zig
fires "libc" "a dependency or libc"

plant() { # NAME CODE WHAT: one more line that lint must name by its number
  printf 'fn planted(p: [*:0]const u8) void {\n    _ = %s;\n}\n' "$2" >>src/ui.zig
  planted+=("$1|effects: src/ui.zig:$(($(wc -l <src/ui.zig) - 1)) $3")
}
planted=()
plant "a connection from a new file" 'linux.connect(0, @ptrCast(p), 0)' "opens a network connection"
plant "a program started from a new file" 'linux.execve(p, @ptrCast(p), @ptrCast(p))' "starts a program"
plant "a file deleted from a new file" 'linux.unlink(p)' "writes, creates, renames or deletes a file"
plant "a file written through sys.open" 'sys.open("x", .{ .ACCMODE = .WRONLY }, 0) catch 0' "writes, creates, renames or deletes a file"
plant "flags that lint cannot read" 'sys.open("x", @bitCast(p.*), 0) catch 0' "writes, creates, renames or deletes a file"
plant "flags from a function" 'sys.open("x", flags(p), @intCast(p[0])) catch 0' "writes, creates, renames or deletes a file"
plant "the standard library's web client" 'std.http.Client{ .allocator = undefined }' "opens a network connection"
plant "the standard library's program start" 'std.process.spawnPath(p)' "starts a program"
plant "a connection by a method of the standard library" 'p.connect(io, .{ .mode = .stream })' "opens a network connection"
# one lint for them all
out=$(lint)
st=$?
echo "$out" | grep 'LINT FAIL' >>"$F"
for p in "${planted[@]}"; do
  if [ $st != 0 ] && echo "$out" | grep '^LINT FAIL: ' | grep -qF -- "${p#*|} ("; then
    echo "ok  ${p%%|*}"
  else
    echo "FAIL ${p%%|*}: lint did not say '${p#*|} ('"
    echo "$out" | grep 'LINT FAIL' | sed 's/^/     /'
    rc=1
  fi
done
git reset -q --hard "$base" && git clean -fdq

fires_effect() { # NAME CODE WHAT
  plant "$@"
  fires "$1" "${planted[-1]#*|}"
}
fires_effect "a rename by a method of the standard library" 'p.rename("a", p, "b", io)' "writes, creates, renames or deletes a file"
fires_effect "a mode from a function" 'sys.open("x", @bitCast(p.*), mode(p)) catch 0' "writes, creates, renames or deletes a file"
fires_effect "a system call by its full name" 'linux.syscall3(linux.SYS.connect, 0, 0, 0)' "opens a network connection"
fires_effect "a call by its number" 'linux.syscall1(.creat, 0)' "writes, creates, renames or deletes a file"

# What tests/testlint.py says, in one lint: each line is a mistake and what the lint says of it
cat >>src/jint.zig <<'ZIG'
fn planted() void {
    _ = fake.shell;
}
fn took(f: *const fn () void) u64 {
    const t0 = sys.nowNs();
    f();
    return sys.nowNs() - t0;
}
test "planted waits" {
    sys.nap(&ts);
    try expect(sys.wallSec() > 0);
}
test "planted takes the time" {
    const t0 = sys.nowNs();
    try expect(sys.nowNs() - t0 < 5);
}
test "planted takes the time in a function" {
    try expect(took(planted) < 5);
}
ZIG
echo 'sleep 2' >>tests/embed.sh
echo 'time.sleep(2)' >>tests/tui.py
{ echo "jint.test.gone"; echo "agent.test.gone"; } >>tests/system_tests.txt
out=$(lint)
echo "$out" | grep 'LINT FAIL' >>"$F"
while IFS='|' read -r name says; do
  if echo "$out" | grep '^LINT FAIL: tests: ' | grep -qF -- "$says"; then echo "ok  $name"; else
    echo "FAIL $name: lint did not say '$says'"
    rc=1
  fi
done <<'CASES'
a unit test that waits|a unit test that waits: 
a unit test that reads the real clock|a unit test that reads the real clock: 
a fixed sleep in a shell check|a line in $LOG
a fixed sleep in a TUI check|read_until, back_at_prompt
a fake in the released program|a fake in the released program
a time taken with the clock that stands still|test "planted takes the time" takes the time
the same in a function of the tests|test "planted takes the time in a function" takes the time
a list of them that is not in order|is not sorted
a name in it that no test has|names a test that is not there: jint.test.gone
CASES
git reset -q --hard "$base" && git clean -fdq

# An end-to-end check alone, a unit test less, and a new test that is named in the list and waits: no mistake
echo 'ok "planted"' >>tests/e2e.sh
sed -i "$(grep -n -m1 '^test "' src/jint.zig | cut -d: -f1),/^}\$/d" src/jint.zig
cat >>src/jint.zig <<'ZIG'
test "planted waits" {
    sys.nap(&ts);
    try expect(sys.wallSec() > 0);
}
ZIG
echo "jint.test.planted waits" >>tests/system_tests.txt
LC_ALL=C sort -o tests/system_tests.txt tests/system_tests.txt
"$ZIG" fmt src/jint.zig >/dev/null # the blank line that the deleted test leaves
if ! git diff "$base" -- src/jint.zig | grep -q '^-test "'; then
  echo "FAIL no unit test was deleted from src/jint.zig"
  rc=1
elif out=$(lint) && echo "$out" | grep -qF "new in tests/system_tests.txt: jint.test.planted waits"; then
  echo "ok  an end-to-end check alone, a deleted unit test and a listed test that waits pass, and lint names the last"
else
  echo "FAIL an end-to-end check alone, a deleted unit test or a listed test that waits: $out"
  rc=1
fi
git reset -q --hard "$base" && git clean -fdq

sed -i 's/^    "run": "/&jint /' tests/lint.sh
fires "a list entry that matches nothing" "effects: src/jint.zig no longer starts a program"

sed -i 's/^    "write": "/&planted /' tests/lint.sh
fires "a list entry whose file is gone" "effects: src/planted.zig is gone"

cat >>src/ui.zig <<'ZIG'
fn planted() void {
    const how: linux.O = .{ .CLOEXEC = true };
    _ = sys.open("linux.unlink(x)", how, 0) catch 0;
    _ = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    var more: linux.O = .{ .CLOEXEC = true };
    more.NONBLOCK = more.ACCMODE == .WRONLY;
    _ = sys.open("x", more, 0) catch 0;
    _ = .{ Role.link, keys.bind, times.connect, parser.accept(.comma), session.fork(0), list.truncate(0) };
}

test "planted" {
    try std.testing.expect(linux.unlink("x") != 0);
}
ZIG
if out=$(lint); then echo "ok  reading a file, names that only sound like a call, /dev/null and a test pass"; else echo "FAIL reading a file, /dev/null or a test does not pass: $out"; rc=1; fi
git reset -q --hard "$base"

echo "token = gh""p_$(printf 'aB3dE5fG7h%.0s' 1 2 3 4)" >notes.txt
git add notes.txt
fires "a credential-shaped string" "a credential-shaped string is tracked"

echo "## Not an entry" >changelog/planted.md
fires "a changelog file with a heading" "a file in changelog/ is not entries"

echo 'README.md | a check that exists nowhere zz | a promise' >>tests/claims.txt
fires "a sandbox promise whose check is gone" "sandbox promise without a check"

echo 'README.md | a check that exists nowhere zz | a mistake' >>tests/good.txt
fires "a good test that is gone" "a check that caught a real mistake is gone"

sed -i 's/^# Safety$/# Safety\n\nCommands can never read anything.\n/' docs/safety.md
fires "a Safety promise with no claim" "docs/safety.md changed but tests/claims.txt did not"

commit --allow-empty -m "feat" --author "Someone Else <someone@example.com>"
fires "another author" "attribution (tests/attribution.sh)"

echo '// sys.getenv("AWL_NOT_DOCUMENTED")' >>src/jint.zig
fires "an undocumented setting" "AWL_NOT_DOCUMENTED is read by src/ but has no row"

echo '// sys.getenv("AWL_NOT_IN_HELP")' >>src/jint.zig
echo '| `AWL_NOT_IN_HELP` | a row, but nothing in awl -h |' >>docs/settings.md
fires "a setting awl -h does not mention" "AWL_NOT_IN_HELP is read by src/ but \`awl -h\`"

echo '| `AWL_NOT_READ` | a row, but nothing in src/ reads it |' >>docs/settings.md
fires "a settings row nothing reads" "AWL_NOT_READ has a row in docs/settings.md but src/ does not read it"

sed -i 's/^const usage =$/const usage_text =/' src/main.zig
fires "no usage text for lint to read" "no 'const usage =' block in src/main.zig"

rm docs/safety.md
fires "no docs/safety.md" "no docs/safety.md"

sed -i 's|](docs/safety.md)|](docs/missing.md)|g' README.md
fires "README does not link docs/safety.md" "README does not link docs/safety.md"

mkdir -p arena/results && echo x >arena/results/planted.jsonl
git add -f arena/results/planted.jsonl
fires "a tracked file that .gitignore names" "tracked files that .gitignore names"

printf '#!/bin/sh\nunused=1\n' >tests/planted.sh
git add tests/planted.sh
fires "a shell warning" "shellcheck"

printf 'import os\n' >tests/planted.py
git add tests/planted.py
fires "an unused Python import" "ruff"

echo 'nonsense: true' >>.github/workflows/ci.yml
fires "a broken workflow" "actionlint"

sed -i '/\.name = "\/theme"/d' src/tui.zig
fires "a command that runs but is not listed" "slash commands: the table and the functions that run them in tui.zig disagree"

sed -i 's|\.run = cmdTheme }|.run = cmdHelp }|' src/tui.zig
fires "a command that runs another command's function" "slash commands: the table and the functions that run them in tui.zig disagree"

printf 'test "nothing" {\n    const x = 1;\n    _ = x;\n}\n' >>src/jint.zig
fires "a unit test without an expectation" "a unit test that cannot fail"

for f in sandbox redact auth tls; do
  echo '// a change' >>src/$f.zig
  fires "src/$f.zig changed with no test" "src/$f.zig changed over main with no test"
done

echo '// a change' >>src/sandbox.zig
echo '# a change' >>tests/embed.sh
fires "src/sandbox.zig changed with another suite's test" "src/sandbox.zig changed over main with no test"

# The same four files with comments and strings to change, as main has them
tree=$base
for f in sandbox redact auth tls; do
  cat >>src/$f.zig <<'ZIG'
// This one "goes.
const planted = "https://a.b"; // it's gone too
const planted_quote = '"'; // "and this
// This one moves.
const planted_text =
    \\ // text
    \\ "https://a.b
;
ZIG
done
commit -m "planted"
base=$(git rev-parse HEAD)
git update-ref refs/remotes/origin/main "$base"
for f in sandbox redact auth tls; do
  sed -i -e '/^\/\/ This one/d' -e "s| // it's gone too||; s| // \"and this||" src/$f.zig
  echo '// This one moves.' >>src/$f.zig
done
if out=$(lint); then echo "ok  comments that go or move in the high-risk files need no test"; else echo "FAIL a comment that goes or moves needs a test: $(grep 'LINT FAIL' <<<"$out")"; rc=1; fi
git reset -q --hard "$base"
sed -i 's|"https://a.b"|"https://a.c"|' src/tls.zig
fires "a string changed after its two slashes" "src/tls.zig changed over main with no test"
no_test() { # NAME SED-SCRIPT: the same for another change that is not only comments, without a whole lint
  sed -i "$2" src/tls.zig
  python3 tests/newcode.py "$base" src/tls.zig 2>"$T/.git/err"
  if [ $? = 1 ] && [ ! -s "$T/.git/err" ] && ! git diff --quiet; then echo "ok  $1"; else echo "FAIL $1 counts as comments only"; rc=1; fi
  git reset -q --hard "$base"
}
no_test "a multiline string changed after its two slashes" 's|// text|// other|'
no_test "a line gone from a multiline string" '/\\\\ \/\/ text/d'
no_test "a character changed beside a comment that goes" "s|'\"'; // \"and this|'x';|"
no_test "code put into a comment" 's|^const planted = |// &|'
no_test "one more of a comment, as if from another file" '$a // This one moves.'
base=$tree
git update-ref refs/remotes/origin/main "$base"
git reset -q --hard "$base"

# shellcheck disable=SC2016 # the text, not its value
echo 'See `tests/no_such_file.sh`.' >>README.md
fires "a doc that names a file that is gone" "stale or oversized text (tests/textlint.py)"

sed -i 's/"AWL_RETRIES", u32, 5/"AWL_RETRIES", u32, 6/' src/main.zig
fires "a default that changed in the code alone" "a doc and the code disagree (tests/facts.py)"

sed -i 's/(Zig 0\.16\.0,/(Zig 0.15.0,/' .github/workflows/release.yml
fires "a Zig version in the release notes left behind" "Zig version: mise.toml says"

# Every rule has a case: each `fail "..."` in lint.sh must have been printed by a case above
# (its variables stand for anything). Not rules: a missing tool, and a self-test's own line (tests/*_test.sh).
python3 - "$HERE/lint.sh" "$F" <<'PY' || rc=1
import re, sys
fired = open(sys.argv[2], encoding="utf-8").read().splitlines()
bad = 0
for msg in re.findall(r'(?:^|[ ;{])fail "((?:[^"\\]|\\.)*)"', open(sys.argv[1], encoding="utf-8").read(), re.M):
    if re.match(r"\$1 not installed|\$1 does not pass|git ls-files found no scripts|tests/\w+_test\.sh", msg):
        continue
    parts = re.split(r"\$\([^)]*\)[^ ]*|\$\(.*|\$\{[^}]*\}|\$\w+|\\`[^`]*`", msg.replace("\\$", "$"))
    pat = ".*".join(re.escape(x) for x in parts)
    if not any(re.search(pat, line) for line in fired):
        print("FAIL no case plants a mistake for the rule that says: " + msg)
        bad = 1
sys.exit(bad)
PY
[ $rc = 0 ] && echo "LINT TEST PASS"
exit $rc
