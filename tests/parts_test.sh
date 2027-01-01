#!/bin/bash
# No end-to-end check is in no CI part. CI runs tests/e2e.sh as parts (core, tui) in jobs of
# their own; a check outside every part, a part or a test file no job runs, or a part the release does not
# wait for would be lost without a word. The rules read the tree, so a new check has no list or count to
# update. Runs no suite. Then it plants each of those mistakes in a scratch copy and must
# reject it. The same for the release's notes and for the suites verify.sh chooses. Usage: tests/parts_test.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
U=
trap 'rm -rf "$T" ${U:+"$U"}' EXIT
rc=0

check() { # check DIR [FILE]: the parts of the tree in DIR lose nothing, FILE's side of it alone if named (prints why not, exit 1)
  python3 -B - "$1" "${2:-}" <<'PY'
import glob, json, os, re, subprocess, sys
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

# ci.yml: a job for every part, and `test (OS)`, the names the main ruleset requires, fail unless all passed.
# GitHub takes a required check that was skipped for a passed one, so both run on every event.
def ci():
    text = read(".github/workflows/ci.yml")
    job = dict(re.findall(r"^  ([a-z]+):\n(.*?)(?=^  \S|\Z)", text[text.index("\njobs:"):], re.M | re.S))
    suite = job.get("suite", "")
    if "        part: [%s]\n" % ", ".join(PARTS) not in suite:
        bad.append("ci.yml: the suite job does not run every part (%s)" % ", ".join(PARTS))
    # their steps, run with each result that a job they need can have: a job that did not run has no output
    def gate(j, suite, arm):
        for step in re.findall(r"^        run: '(.*)'$", job.get(j, ""), re.M):
            step = step.replace("${{ needs.suite.result }}", suite).replace("${{ needs.sandbox.outputs.arm }}", arm)
            if subprocess.run(["bash", "-ec", step], capture_output=True).returncode:
                return False
        return True
    for j, needs in ("test", "suite"), ("arm", "[suite, sandbox]"):
        if "    needs: %s\n" % needs not in job.get(j, "") or "    if: always()\n" not in job.get(j, ""):
            bad.append("ci.yml: job %s does not always run after what it speaks for" % j)
        if not gate(j, "success", "passed") or any(gate(j, r, "passed") for r in ("failure", "cancelled", "skipped")):
            bad.append("ci.yml: job %s does not fail when a part failed, was cancelled or never ran" % j)
    if gate("arm", "success", ""):
        bad.append("ci.yml: job arm passes when the sandbox suites did not pass on aarch64")
    last = "\n        id: arm\n        if: matrix.os == 'ubuntu-24.04-arm'\n        run: echo \"result=passed\" >>\"$GITHUB_OUTPUT\"\n"
    if not re.sub(r"(?m)^  #.*\n|^\n", "", job.get("sandbox", "")).endswith(last) or "\n      arm: ${{ steps.arm.outputs.result }}" not in job.get("sandbox", ""):
        bad.append("ci.yml: the sandbox job does not say, as its last step and on aarch64 alone, that aarch64 passed")
    # what each event runs: the sandbox on both, the suite on aarch64 nightly and by hand only
    def value(expr, event):
        for a, b in (("github.event_name", repr(event)), ("&&", " and "), ("||", " or "), ("always()", "True")):
            expr = expr.replace(a, b)
        return eval(expr, {"fromJSON": json.loads})
    def systems(j, event):
        cond = re.search(r"^    if: (.*)$", job.get(j, ""), re.M)
        if cond and not value(cond.group(1), event):
            return []
        name = re.search(r"^    name: test \((.*)\)$", job.get(j, ""), re.M)
        matrix = re.search(r"^        os: \$\{\{ (.*) \}\}$", job.get(j, ""), re.M)
        return [name.group(1)] if name else value(matrix.group(1), event) if matrix else []
    on = re.findall(r"^  (\w+):", text[text.index("\non:"):text.index("\npermissions:")], re.M)
    x86, arm = ["ubuntu-24.04"], ["ubuntu-24.04-arm"]
    for event, suites in ("pull_request", x86), ("push", x86), ("schedule", x86 + arm), ("workflow_dispatch", x86 + arm):
        if event not in on:
            bad.append("ci.yml: nothing runs on %s" % event)
        for j, want in ("suite", suites), ("sandbox", x86 + arm):
            ran = [o for o in systems(j, event) if o in x86 + arm]
            if ran != want:
                bad.append("ci.yml: on %s the %s job runs on %s, not on %s" % (event, j, ran, want))
        says, ran = systems("test", event) + systems("arm", event), systems("sandbox", event)
        if sorted(says) != sorted(ran):
            bad.append("ci.yml: on %s the `test` checks speak for %s, the sandbox runs on %s" % (event, says, ran))
    # every test file of the tree and every build step that checks is a command of a job, or of lint
    wanted = ["zig build test", "zig build check", "zig build sandbox", "tests/embed.sh", "tests/docker.sh", "tests/nosandbox.sh"]
    wanted += [os.path.relpath(f, root) for f in glob.glob(root + "/arena/test_*") + glob.glob(root + "/tests/*_test.sh")]
    ran = "\n".join(line for j in ("suite", "sandbox", "ubuntu") for line in job.get(j, "").split("\n") if not re.match(r"\s*(#|- name:)", line))
    ran += "\n" + re.sub(r"(?m)^ *#.*", "", read("tests/lint.sh")) if "        run: zig build lint\n" in job.get("lint", "") else ""
    for w in wanted + ["bash tests/e2e.sh zig-out/bin/awl ${{ matrix.part }}\n"]:
        if w not in ran:
            bad.append("ci.yml: no job of a pull request runs " + w.strip())
    # the sandbox checks of a pull request run whatever the event: a job or a step with a condition can be skipped
    code = lambda j: "\n".join(line for line in job.get(j, "").split("\n") if not re.match(r"\s*(#|- name:)", line)) + "\n"
    for j in "sandbox", "ubuntu":
        for cond in re.findall(r"^ +(?:- )?if: (.*)$", code(j).replace(last, ""), re.M):
            bad.append("ci.yml: job %s, or a step of it, can be skipped: if: %s" % (j, cond))
    # and Ubuntu's protection stays on: first blocked, then with the profile of docs/ubuntu.md, never turned off
    at, on_ = 0, '[ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns)" = 1 ]\n'
    for w in ("    runs-on: ubuntu-24.04\n", on_, "if bwrap --ro-bind / / true; then", "bash tests/nosandbox.sh zig-out/bin/awl blocked\n",
              "docs/ubuntu.md | tee /dev/stderr | bash -e\n", "if bwrap --ro-bind / / true; then", "bash tests/sandbox.sh /usr/local/bin/awl\n", "bash tests/nosandbox.sh /usr/local/bin/awl\n", on_):
        found = code("ubuntu").find(w, at)
        if found < 0:
            bad.append("ci.yml: the ubuntu job does not run, in its place: " + w.strip())
            break
        at = found + len(w)
    if re.search(r"userns *=|sysctl", code("ubuntu")):
        bad.append("ci.yml: the ubuntu job changes a kernel setting, so it does not test Ubuntu as people have it")
    for line in re.findall(r".*(?:continue-on-error|\|\| *true).*", text):
        bad.append("ci.yml: a failure is let through: " + line.strip())
    for cond in re.findall(r"^ +(?:- )?if: (.*?)(?: +#.*)?$", suite, re.M):
        if not re.match(r"matrix\.part == '(%s)'" % "|".join(PARTS), cond):
            bad.append("ci.yml: a step of the suite that no part runs: if: " + cond)
if looks(".github/workflows/ci.yml"):
    ci()

# release.yml: its gate (scripts/ci_passed.sh), run against a stub `gh`, passes when every job passed and stops when any one is missing,
# failed or skipped. The push to main leaves an aarch64 check on the commit for which only the sandbox was tested there: the gate asks
# for the aarch64 parts of the suite by name.
def release():
    rel = read(".github/workflows/release.yml")
    step = rel[rel.index("name: CI passed on the tagged commit"):]
    gate = re.search(r"^        run: (.*)$", step, re.M).group(1)
    want = ["lint"] + ["%s (%s)" % (j, o) for o in ("ubuntu-24.04", "ubuntu-24.04-arm") for j in ("test", "sandbox")]
    want += ["suite (%s, %s)" % (o, p) for o in ("ubuntu-24.04", "ubuntu-24.04-arm") for p in PARTS]
    def passes(jobs):
        env = dict(os.environ, JOBS="\n".join(jobs), GITHUB_REPOSITORY="o/r", SHA="0", GITHUB_REF_NAME="v0")
        return subprocess.run(["bash", "-ec", 'gh() { printf "%s\\n" "$JOBS"; }; export -f gh\n' + gate], cwd=root, env=env, capture_output=True).returncode == 0
    if not passes([j + "=success" for j in want]):
        bad.append("release.yml: the gate wants a job that ci.yml does not have")
    for gone in want:
        rest = [j + "=success" for j in want if j != gone]
        if passes(rest) or passes(rest + [gone + "=failure"]) or passes(rest + [gone + "=skipped"]):
            bad.append("release.yml: the gate passes without '%s'" % gone)
    # the notes hold the tag's own section of the changelog, and not that of a version it is the start of
    log = "## v0.5.10 (2026-12-27)\nten\n## v0.5.1 (2026-12-23)\none\n## v0.5.0\nzero\n"
    awk = re.search(r"awk .*(?= \.\./CHANGELOG\.md)", rel).group()
    for tag, want in ("v0.5.10", "ten"), ("v0.5.1", "one"), ("v0.5.0", "zero"):
        got = subprocess.run(["bash", "-c", awk], input=log, env=dict(os.environ, GITHUB_REF_NAME=tag), capture_output=True, text=True).stdout
        if got.split("\n")[1:] != [want, ""]:
            bad.append("release.yml: the notes of %s are not its section: %r" % (tag, got))
if looks(".github/workflows/release.yml"):
    release()

print("\n".join(bad), end="\n" if bad else "")
sys.exit(1 if bad else 0)
PY
}

if check "$HERE/.."; then echo "ok  every end-to-end check is in a part, and every part is a job the merge and the release wait for"; else echo "FAIL a check or a part is lost (above)"; rc=1; fi

rejects() { # rejects NAME FILE SED TEXT [SIDE]: with that edit the check (of SIDE, else of FILE) fails and says TEXT
  local out
  rm -rf "$T/t" && mkdir -p "$T/t/.github/workflows"
  mkdir "$T/t/tests" "$T/t/arena" "$T/t/scripts" && cp "$HERE/../scripts/ci_passed.sh" "$T/t/scripts/" && cp "$HERE"/*.{sh,py} "$T/t/tests/"
  for f in "$HERE"/../arena/test_*; do : >"$T/t/arena/${f##*/}"; done # their names are all it reads
  cp "$HERE"/../.github/workflows/{ci,release}.yml "$T/t/.github/workflows/"
  sed -i "$3" "$T/t/$2"
  if out=$(check "$T/t" "${5:-$2}" 2>&1); then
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
rejects "an arena test no job runs" $ci '/run: .*test_proxy/d' "runs arena/test_proxy.py"
rejects "no lint" $ci 's/^        run: zig build lint/& --help/' "runs tests/lint_test.sh"
rejects "a step in a part that does not exist" $ci "s/if: matrix.part == 'core'$/if: matrix.part == 'cor'/" "that no part runs"
rejects "continue-on-error on a step" $ci 's/^        run: zig build lint/        continue-on-error: true\n&/' "a failure is let through"
rejects "Docker sandbox tests that run at night only" $ci "s/^      - name: Docker sandbox tests.*/&\n        if: github.event_name == 'schedule'/" "job sandbox, or a step of it, can be skipped"
rejects "a pull request without Ubuntu's protection" $ci "s/^  ubuntu:$/&\n    if: github.event_name == 'schedule'/" "job ubuntu, or a step of it, can be skipped"
rejects "Ubuntu's protection turned off for its own job" $ci '/^  ubuntu:/,/^  release:/s/^          bash tests.sandbox.sh.*/          sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0\n&/' "the ubuntu job changes a kernel setting"
rejects "no check that awl refuses commands where Ubuntu blocks bubblewrap" $ci '/nosandbox.sh zig-out.bin.awl blocked$/d' "does not run, in its place: bash tests/nosandbox.sh"
rejects "a sandbox suite that does not follow docs/ubuntu.md" $ci '/^  ubuntu:/,/^  release:/s/docs.ubuntu.md | tee/docs\/other.md | tee/' "does not run, in its place: docs/ubuntu.md"
rejects "a sandbox suite that may fail" $ci 's/^        run: zig build sandbox/& || true/' "a failure is let through"
rejects "a test job that is skipped when a part fails" .github/workflows/ci.yml '/^    if: always()/d' "job test does not always run"
rejects "an aarch64 check that passes whatever its parts did" $ci '/^  arm:/,/^  sandbox:/s/run: .*/run: true/' "job arm does not fail when a part failed"
rejects "an aarch64 check that is skipped on a pull request" $ci "/^  arm:/,/^  sandbox:/s/if: always().*/if: always() \&\& github.event_name == 'schedule'/" "on pull_request the \`test\` checks speak for"
rejects "an aarch64 check that does not look at the sandbox" $ci '/needs.sandbox.outputs.arm/d' "job arm passes when the sandbox suites did not pass on aarch64"
rejects "an aarch64 result that x86_64 can give" $ci "/^        id: arm/,/^        run:/s/if: .*/if: matrix.os != 'ubuntu-26.04'/" "that aarch64 passed"
rejects "an aarch64 result that a failed step does not stop" $ci "/^        id: arm/,/^        run:/s/if: /if: always() \&\& /" "that aarch64 passed"
rejects "a test after the aarch64 result" $ci 's/^        run: echo "result=passed".*/&\n      - run: bash tests\/more.sh/' "that aarch64 passed"
rejects "a pull request whose sandbox leaves out aarch64" $ci "/^  sandbox:/,/^  ubuntu:/s/|| '\[\"ubuntu-24.04\",\"ubuntu-24.04-arm\"\]'/|| '[\"ubuntu-24.04\"]'/" "on pull_request the sandbox job runs on"
rejects "a nightly suite without aarch64" $ci '/^  suite:/,/^  test:/s/"ubuntu-24.04-arm",//' "on schedule the suite job runs on"
rejects "a nightly sandbox without aarch64" $ci '/^  sandbox:/,/^  ubuntu:/s/"ubuntu-24.04-arm",//' "on schedule the sandbox job runs on"
rejects "a nightly run that takes no aarch64" $ci "s/github.event_name == 'schedule' || //" "on schedule the suite job runs on"
rejects "no nightly run" $ci '/^  schedule:/,/cron:/d' "nothing runs on schedule"
rejects "no run by hand" $ci '/^  workflow_dispatch:/d' "nothing runs on workflow_dispatch"
rejects "a release that does not wait for a part" scripts/ci_passed.sh 's/ "suite (ubuntu-24.04-arm, tui)"//' "passes without 'suite (ubuntu-24.04-arm, tui)'" .github/workflows/release.yml
rejects "a release that takes a skipped job for a passed one" scripts/ci_passed.sh 's/"$job=success"/-e & -e "$job=skipped"/' "passes without 'sandbox (ubuntu-24.04-arm)'" .github/workflows/release.yml
rejects "a release that does not ask for CI" .github/workflows/release.yml 's/run: scripts.ci_passed.sh .*/run: true/' "passes without 'lint'"
rejects "the notes of v0.5.1 with those of v0.5.10" .github/workflows/release.yml 's/\$2 == tag/index($2, tag) == 1/' "the notes of v0.5.1 are not its section"

# verify.sh runs a suite for each file that it uses, also one that only another helper names (zig and python3 are stubs)
mkdir -p "$T/v/arena" "$T/bin" && cp -r "$HERE" "$T/v/tests" && cp "$HERE"/../arena/*.py "$T/v/arena/"
for f in zig python3; do printf '#!/bin/sh\n' >"$T/bin/$f" && chmod +x "$T/bin/$f"; done
chosen=$(
  # shellcheck disable=SC2046 # one name per word
  unset $(git rev-parse --local-env-vars)
  runs() { TMPDIR=$T PATH=$T/bin:$PATH bash tests/verify.sh | grep -q "^ok   $2 " || echo "$1 alone does not run $2;"; }
  cd "$T/v" && : >tests/new_helper.py && echo "import base64 as b, new_helper" >>tests/tui.py &&
    git init -q -b main && git config color.ui always && git add -A &&
    git -c core.hooksPath=/dev/null -c commit.gpgsign=false -c user.name=t -c user.email=t@localhost commit -qm tree || exit
  while read -r f suite; do
    echo "#" >>"tests/$f"
    runs "$f" "$suite"
    git checkout -q "tests/$f"
  done <<<$'new_helper.py e2e\ndrip.py e2e\nlate_size.py e2e\nbudget.py sandbox\njobs.py sandbox\npeak.sh check\nfake_sse.py proxy'
  git mv tests/drip.py tests/drop.py && runs "drip.py renamed" e2e
) && [ -z "$chosen" ] && echo "ok  verify.sh runs the suites that use a changed helper" || { echo "FAIL verify.sh:" $chosen; rc=1; }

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
