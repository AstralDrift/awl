#!/bin/bash
# No end-to-end check is in no CI part. CI runs tests/e2e.sh as parts (core, tui) in jobs of
# their own; a check outside every part, a part or a test file no job runs, or a part the release does not
# wait for would be lost without a word. The rules read the tree, so a new check has no list or count to
# update. Runs no suite: a second or two. Then it plants each of those mistakes in a scratch copy and must
# reject it. Usage: tests/parts_test.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
U=
trap 'rm -rf "$T" ${U:+"$U"}' EXIT
rc=0

check() { # check DIR [FILE]: the parts of the tree in DIR lose nothing, FILE's side of it alone if named (prints why not, exit 1)
  python3 -B - "$1" "${2:-}" <<'PY'
import glob, os, re, subprocess, sys
root = sys.argv[1]
sys.path.insert(0, os.path.join(root, "tests"))
read = lambda p: open(os.path.join(root, p), encoding="utf-8").read()
bad = []
looks = lambda f: sys.argv[2] in ("", f)
PARTS = ["core", "tui"]

# e2e.sh: between lib.sh and the summary every line is in a block that starts `if [ "$PART" ...` and ends
# `fi # name` at the left margin. A run without a part enters every block, a part its own.
def e2e():
    text = read("tests/e2e.sh")
    body = text[text.index('\n. "$HERE/lib.sh"\n'):text.index('\necho "e2e: $pass passed')].split("\n")[2:]
    opens, inside = [], False
    for line in body:
        if not inside and line.startswith('if [ "$PART" '):
            opens.append(line.split("; then")[0] + "; then")
            inside = True
        elif inside and re.match(r"fi # (core|tui)$", line):
            inside = False
        elif not inside and line.strip() and not line.startswith("#"):
            bad.append("e2e.sh: this runs in every part or in none; put it before `fi # core`: " + line[:80])
        elif inside and "PART" in line:
            bad.append("e2e.sh: a condition on PART inside a part: " + line[:80])
    def entered(part):
        script = "PART=%s\n" % part + "\n".join("%s echo %d; fi" % (c, i) for i, c in enumerate(opens))
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True).stdout.split()
    runs = {p: entered(p) for p in ["all"] + PARTS}
    if inside or len(opens) != 2 or runs != {"all": ["0", "1"], "core": ["0"], "tui": ["1"]}:
        bad.append("e2e.sh: the parts do not cover its blocks once each: %s" % runs)
if looks("tests/e2e.sh"):
    e2e()

# tui.py: every section runs, each once; read a second way, from the text
def tui():
    import tui_run
    try:
        every = tui_run.sections(tui_run.plan(read("tests/tui.py")))
        calls = list(dict.fromkeys(re.findall(r"^([a-z_0-9]+)\(\)(?:  ?#.*)?$", read("tests/tui.py"), re.M)))
        if every != ["first_session"] + calls:
            bad.append("tui.py: sections that do not run: %s" % sorted(set(every) ^ set(["first_session"] + calls)))
        for f in re.findall(r"^def (\w+)", read("tests/tui.py"), re.M):
            if len(re.findall(r"\b%s\b" % f, read("tests/tui.py"))) < 2:
                bad.append("tui.py: nothing calls %s()" % f)
    except SystemExit as e:
        bad.append(str(e))
if looks("tests/tui.py"):
    tui()

# ci.yml: a job for every part, and `test (OS)`, the name the main ruleset requires, fails unless all passed
def ci():
    text = read(".github/workflows/ci.yml")
    job = dict(re.findall(r"^  ([a-z]+):\n(.*?)(?=^  \S|\Z)", text[text.index("\njobs:"):], re.M | re.S))
    suite, test = job.get("suite", ""), job.get("test", "")
    if "        part: [%s]\n" % ", ".join(PARTS) not in suite:
        bad.append("ci.yml: the suite job does not run every part (%s)" % ", ".join(PARTS))
    if not all(x in test for x in ("    needs: suite\n", "    if: always()", '[ "${{ needs.suite.result }}" = success ]')):
        bad.append("ci.yml: `test` does not fail when a part failed, was cancelled or never ran")
    # every test file of the tree and every build step that checks is a command of a job, or of lint
    wanted = ["zig build test", "zig build check", "zig build sandbox", "tests/embed.sh", "tests/docker.sh", "tests/nosandbox.sh"]
    wanted += [os.path.relpath(f, root) for f in glob.glob(root + "/arena/test_*") + glob.glob(root + "/tests/*_test.sh")]
    ran = "\n".join(line for j in ("suite", "sandbox", "ubuntu") for line in job.get(j, "").split("\n") if not re.match(r"\s*(#|- name:)", line))
    ran += "\n" + re.sub(r"(?m)^ *#.*", "", read("tests/lint.sh")) if "        run: zig build lint\n" in job.get("lint", "") else ""
    for w in wanted + ["bash tests/e2e.sh zig-out/bin/awl ${{ matrix.part }}\n"]:
        if w not in ran:
            bad.append("ci.yml: no job of a pull request runs " + w.strip())
    for line in re.findall(r".*(?:continue-on-error|\|\| *true).*", text):
        bad.append("ci.yml: a failure is let through: " + line.strip())
    for cond in re.findall(r"^ +(?:- )?if: (.*?)(?: +#.*)?$", suite, re.M):
        if not re.match(r"matrix\.part == '(%s)'" % "|".join(PARTS), cond):
            bad.append("ci.yml: a step of the suite that no part runs: if: " + cond)
if looks(".github/workflows/ci.yml"):
    ci()

# release.yml: its gate, run against a stub `gh`, passes when every job passed and stops when any one is missing
def release():
    rel = read(".github/workflows/release.yml")
    step = rel[rel.index("name: CI passed on the tagged commit"):]
    gate = re.sub(r"^ {10}", "", re.search(r"run: \|\n((?: {10}.*\n)+)", step).group(1), flags=re.M)
    want = ["lint"] + ["%s (%s)" % (j, o) for o in ("ubuntu-24.04", "ubuntu-24.04-arm") for j in ("test", "sandbox")]
    want += ["suite (%s, %s)" % (o, p) for o in ("ubuntu-24.04", "ubuntu-24.04-arm") for p in PARTS]
    def passes(jobs):
        env = dict(os.environ, JOBS="\n".join(jobs), GITHUB_REPOSITORY="o/r", SHA="0", GITHUB_REF_NAME="v0")
        return subprocess.run(["bash", "-ec", 'gh() { printf "%s\\n" "$JOBS"; }\n' + gate], env=env, capture_output=True).returncode == 0
    if not passes([j + "=success" for j in want]):
        bad.append("release.yml: the gate wants a job that ci.yml does not have")
    for gone in want:
        if passes([j + "=success" for j in want if j != gone]) or passes([j + ("=failure" if j == gone else "=success") for j in want]):
            bad.append("release.yml: the gate passes without '%s'" % gone)
if looks(".github/workflows/release.yml"):
    release()

print("\n".join(bad), end="\n" if bad else "")
sys.exit(1 if bad else 0)
PY
}

if check "$HERE/.."; then echo "ok  every end-to-end check is in a part, and every part is a job the merge and the release wait for"; else echo "FAIL a check or a part is lost (above)"; rc=1; fi

rejects() { # rejects NAME FILE SED TEXT: with that edit the check fails and says TEXT
  local out
  rm -rf "$T/t" && mkdir -p "$T/t/.github/workflows"
  mkdir "$T/t/tests" "$T/t/arena" && cp "$HERE"/*.{sh,py} "$T/t/tests/"
  for f in "$HERE"/../arena/test_*; do : >"$T/t/arena/${f##*/}"; done # their names are all it reads
  cp "$HERE"/../.github/workflows/{ci,release}.yml "$T/t/.github/workflows/"
  sed -i "$3" "$T/t/$2"
  if out=$(check "$T/t" "$2" 2>&1); then
    echo "FAIL $1: not noticed"
    rc=1
  else
    case "$out" in *"$4"*) echo "ok  $1" ;; *) echo "FAIL $1: wrong message: $out"; rc=1 ;; esac
  fi
}
rejects "a check after the core block" tests/e2e.sh 's/^fi # core$/&\nok "a new section"/' "put it before"
rejects "a block for a part that does not exist" tests/e2e.sh 's/^fi # tui$/&\nif [ "$PART" = tui3 ]; then\nok "new"\nfi # tui/' "do not cover its blocks"
rejects "a check only an unsplit run makes" tests/e2e.sh 's/^fi # core$/[ "$PART" != all ] || ok "new"\n&/' "a condition on PART inside a part"
rejects "a TUI check outside every section" tests/tui.py 's/^copy_on_select()$/&\nfor f in (1, 2):\n    check("new", True)/' "put this in a function"
rejects "a TUI section that takes an argument" tests/tui.py 's/^copy_on_select()$/&\nnew_section(1)/' "put this in a function"
rejects "a part no job runs" .github/workflows/ci.yml 's/part: \[core, tui\]/part: [core]/' "does not run every part"
rejects "a TUI function nothing calls" tests/tui.py 's/^copy_on_select()$//' "nothing calls copy_on_select()"
ci=.github/workflows/ci.yml
rejects "no job for the embedder contract" $ci '/^  suite:/,/^  test:/{/embed\.sh/d}' "runs tests/embed.sh"
rejects "no budgets" $ci 's/zig build check/true/' "runs zig build check"
rejects "an arena test no job runs" $ci '/run: .*test_stats/d' "runs arena/test_stats.py"
rejects "no lint" $ci 's/^        run: zig build lint/& --help/' "runs tests/lint_test.sh"
rejects "a step in a part that does not exist" $ci "s/if: matrix.part == 'core'$/if: matrix.part == 'cor'/" "that no part runs"
rejects "continue-on-error on a step" $ci 's/^        run: zig build lint/        continue-on-error: true\n&/' "a failure is let through"
rejects "a sandbox suite that may fail" $ci 's/^        run: zig build sandbox/& || true/' "a failure is let through"
rejects "a test job that is skipped when a part fails" .github/workflows/ci.yml '/^    if: always()/d' "does not fail when a part failed"
rejects "a release that does not wait for a part" .github/workflows/release.yml 's/ "suite (ubuntu-24.04-arm, tui)"//' "passes without 'suite (ubuntu-24.04-arm, tui)'"

# a run that ends before its last line fails, whatever its exit status: here with nothing between
ends() { # ends NAME TEXT COMMAND...: the command fails and says TEXT
  local name=$1 text=$2 out
  shift 2
  if out=$("$@" 2>&1); then echo "FAIL $name: it passed"; rc=1
  else case "$out" in *"$text"*) echo "ok  $name" ;; *) echo "FAIL $name: wrong message: $out"; rc=1 ;; esac; fi
}
mkdir -p "$T/e/tests" && cp "$HERE"/{lib.sh,tui_run.py} "$T/e/tests/"
sed 's/^if \[ "$PART" = all .*core.*/exit 0\n&/' "$HERE/e2e.sh" >"$T/e/tests/e2e.sh"
sed -i '/^case $HERE\/ in \/tmp\//d' "$T/e/tests/e2e.sh" # this copy may be in /tmp
ends "an early exit 0 in e2e.sh" "ended before its last line" bash "$T/e/tests/e2e.sh" /bin/true
cat >"$T/e/beside.sh" <<'EOF'
W=$(mktemp -d) HERE=$1 pass=0 fail=0
trap 'rm -rf "$W"' EXIT
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
. "$HERE/lib.sh"
whole() { ok "all of it"; }
early() { ok "a part"; exit 0; }
beside whole
beside early
besides
exit $fail
EOF
ends "checks that run beside the rest and end early" "FAIL early ended before its last line" bash "$T/e/beside.sh" "$T/e/tests"
U=$(mktemp -d /tmp/awl-parts.XXXXXX)
cp "$HERE"/{e2e,sandbox}.sh "$U/"
ends "e2e.sh from a checkout in /tmp" "this checkout is in /tmp" bash "$U/e2e.sh" /bin/true
ends "sandbox.sh from a checkout in /tmp" "this checkout is in /tmp" bash "$U/sandbox.sh" /bin/true
cat >"$T/e/tests/tui.py" <<'PY'
import sys
class pty: fork = staticmethod(lambda: (0, 0))
class srv: kill = staticmethod(lambda: None)
def early(): sys.exit(0)
def later(): pass
pid, fd = pty.fork()
srv.kill()
early()
later()
sys.exit(0)
PY
ends "an early exit 0 in tui.py" "ended before its last line" python3 -B "$T/e/tests/tui_run.py" /bin/true
sed -i 's/^def early.*/def early(): print("ran early")/; s/^def later.*/def later(): print("ran later")/' "$T/e/tests/tui.py"
ends "a section tui.py does not have" "no section nosuch" python3 -B "$T/e/tests/tui_run.py" /bin/true early nosuch
if [ "$(python3 -B "$T/e/tests/tui_run.py" /bin/true later | grep '^ran')" = "ran later" ]; then echo "ok  one section of tui.py runs alone"
else echo "FAIL one section of tui.py does not run alone"; rc=1; fi
[ $rc = 0 ] && echo "PARTS TEST PASS"
exit $rc
