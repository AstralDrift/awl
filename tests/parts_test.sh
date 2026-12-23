#!/bin/bash
# No end-to-end check is in no CI part. CI runs tests/e2e.sh as parts (core, tui1, tui2) in jobs of
# their own; a check outside every part, a part no job runs or a part the release does not wait for
# would be lost without a word. Reads the files, runs no suite: under a second. Then it plants
# each of those mistakes in a scratch copy and must reject it. Usage: tests/parts_test.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
rc=0

check() { # check DIR [FILE]: the parts of the tree in DIR lose nothing, FILE's side of it alone if named (prints why not, exit 1)
  python3 -B - "$1" "${2:-}" <<'PY'
import os, re, subprocess, sys
root = sys.argv[1]
sys.path.insert(0, os.path.join(root, "tests"))
read = lambda p: open(os.path.join(root, p), encoding="utf-8").read()
bad = []
looks = lambda f: sys.argv[2] in ("", f)
PARTS = ["core", "tui1", "tui2"]

# e2e.sh: between lib.sh and the summary every line is in a block that starts `if [ "$PART" ...` and ends
# `fi # name` at the left margin. A run without a part enters every block; core and tui2 their own; the TUI's
# block is entered by both halves.
def e2e():
    text = read("tests/e2e.sh")
    body = text[text.index('\n. "$HERE/lib.sh"\n'):text.index('\necho "e2e: $pass passed')].split("\n")[2:]
    opens, inside = [], False
    for line in body:
        if not inside and line.startswith('if [ "$PART" '):
            opens.append(line.split("; then")[0] + "; then")
            inside = True
        elif inside and re.match(r"fi # (core|tui|tui2)$", line):
            inside = False
        elif not inside and line.strip() and not line.startswith("#"):
            bad.append("e2e.sh: this runs in every part or in none; put it before `fi # core`: " + line[:80])
        elif inside and "PART" in line and not line.startswith(("tui=${PART/", 'python3 "$HERE/tui_part.py" "$AWL" "$PART" ')):
            bad.append("e2e.sh: a condition on PART inside a part: " + line[:80])
    def entered(part):
        script = "PART=%s\n" % part + "\n".join("%s echo %d; fi" % (c, i) for i, c in enumerate(opens))
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True).stdout.split()
    runs = {p: entered(p) for p in ["all"] + PARTS}
    if inside or runs != {"all": ["0", "1", "2"], "core": ["0"], "tui1": ["1"], "tui2": ["1", "2"]}:
        bad.append("e2e.sh: the parts do not cover its blocks once each: %s" % runs)
if looks("tests/e2e.sh"):
    e2e()

# tui.py: its halves are its sections, each once, in order; read a second way, from the text
def tui():
    import tui_part
    try:
        steps = tui_part.plan(read("tests/tui.py"))
        one, two, every = (tui_part.sections(steps, p) for p in ("tui1", "tui2", "all"))
        calls = list(dict.fromkeys(re.findall(r"^([a-z_0-9]+)\(\)(?:  ?#.*)?$", read("tests/tui.py"), re.M)))
        if not one or not two or one + two != every or every != ["first_session"] + calls:
            bad.append("tui.py: sections in no half or in both: %s" % sorted(set(every) ^ set(["first_session"] + calls)))
    except SystemExit as e:
        bad.append(str(e))
if looks("tests/tui.py"):
    tui()

# ci.yml: a job for every part, and `test (OS)`, the name the main ruleset requires, fails unless all passed
def ci():
    text = read(".github/workflows/ci.yml")
    job = dict(re.findall(r"^  ([a-z]+):\n(.*?)(?=^  \S|\Z)", text[text.index("\njobs:"):], re.M | re.S))
    suite, test = job.get("suite", ""), job.get("test", "")
    if "        part: [%s]\n" % ", ".join(PARTS) not in suite or "        run: bash tests/e2e.sh zig-out/bin/awl ${{ matrix.part }}\n" not in suite:
        bad.append("ci.yml: the suite job does not run every part (%s)" % ", ".join(PARTS))
    if "        run: bash tests/embed.sh zig-out/bin/awl\n" not in suite:
        bad.append("ci.yml: the suite job does not run tests/embed.sh")
    if not all(x in test for x in ("    needs: suite\n", "    if: always()", '[ "${{ needs.suite.result }}" = success ]')):
        bad.append("ci.yml: `test` does not fail when a part failed, was cancelled or never ran")
    if "        run: bash tests/push_check_test.sh\n" not in suite:
        bad.append("ci.yml: the suite job does not run tests/push_check_test.sh")
    # What may be written in the jobs that run tests on a pull request. Anything else (an if, continue-on-error,
    # an exclude in the matrix, another shell) can turn a check off and leave the job green.
    once = ["matrix.part == 'core'", "matrix.part == 'tui2'"]  # a step for one of the parts
    allowed = {4: {"strategy", "runs-on", "timeout-minutes", "steps"}, 6: {"fail-fast", "matrix"}, 8: {"os"}}
    for name in ("lint", "suite", "test", "sandbox", "ubuntu"):
        for line in job.get(name, "").split("\n"):
            if not line.strip() or line.lstrip().startswith("#") or line.startswith(" " * 10):
                if re.search(r"\|\||\bset \+|\bexit 0\b|[;&] *(true|:) *$", line) and not line.lstrip().startswith("#"):
                    bad.append("ci.yml: %s: a failure is let through: %s" % (name, line.strip()))
                continue
            m = re.match(r"( {4}| {8})()([\w-]+):( .*|)$", line) or re.match(r"( {6})(- |)([\w-]+):( .*|)$", line)
            if not m:
                bad.append("ci.yml: %s: not written as this check reads it: %s" % (name, line.strip()))
                continue
            key, value = m.group(3), re.sub(r"\s+#.*", "", m.group(4)).strip()
            step = m.group(2) or (len(m.group(1)) == 8 and key not in ("os", "part", "exclude", "include"))
            ok = key in ("name", "uses", "with", "run") if step else key in allowed[len(m.group(1))]
            if step and key == "if":
                ok = name == "suite" and (value in once or value == "matrix.part == 'core' && matrix.os == 'ubuntu-22.04'")
            if not step:
                ok = ok or (name, key) in (("suite", "part"), ("test", "needs")) or (name, key, value) == ("test", "if", "always()")
            if key in ("fail-fast", "timeout-minutes"):
                ok = ok and value != "true"
            if key == "run" and re.search(r"\|\||[;&]", value):
                ok = "needs.suite.result" in value
            if not ok:
                bad.append("ci.yml: %s: `%s: %s` may turn a check off (tests/parts_test.sh lists what may be written here)" % (name, key, value))
    for step in re.split(r"^      - ", suite, flags=re.M)[1:]:
        cond = re.search(r"^        if: (.*?)(?:\s+#.*)?$", step, re.M)
        if "tests/e2e.sh" in step and cond:
            bad.append("ci.yml: the step that runs the parts has a condition: " + cond.group(1))
        if cond and "ubuntu-22.04" in cond.group(1) and not step.startswith("uses: actions/setup-python@"):
            bad.append("ci.yml: a check that runs on one system alone: " + cond.group(1))
    for name, command in (("lint", "zig build lint"), ("sandbox", "zig build sandbox"), ("suite", "zig build test")):
        if "        run: %s\n" % command not in job.get(name, ""):
            bad.append("ci.yml: %s does not run `%s`" % (name, command))
    head = re.sub(r"\s+#.*", "", text[:text.index("\njobs:") + 1])
    known = {"name", "on", "permissions", "concurrency", "defaults"}
    if set(re.findall(r"^(\S.*?):", head, re.M)) != known or "\ndefaults:\n  run:\n    shell: bash\n" not in head + "\n" or not re.search(r"^  pull_request:\n(?!    )", head, re.M):
        bad.append("ci.yml: above the jobs: only %s, the shell bash, and every pull request" % ", ".join(sorted(known)))
    if "AWL_LINT_TEST" in text:
        bad.append("ci.yml: AWL_LINT_TEST leaves tests out")
    def oses(j):
        m = re.search(r"^        os: (.*)$", j, re.M)
        return m and m.group(1)
    if not oses(suite) or oses(suite) != oses(test):
        bad.append("ci.yml: suite and test run on different systems")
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
  rm -rf "$T/t" && mkdir -p "$T/t/tests" "$T/t/.github/workflows"
  cp "$HERE"/{e2e.sh,tui.py,tui_part.py} "$T/t/tests/"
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
rejects "a part no job runs" .github/workflows/ci.yml 's/part: \[core, tui1, tui2\]/part: [core, tui1]/' "does not run every part"
rejects "no job for the embedder contract" .github/workflows/ci.yml '/^  suite:/,/^  test:/{/embed\.sh/d}' "embed.sh"
ci=.github/workflows/ci.yml
off="may turn a check off"
rejects "a step in a part that does not exist" $ci "s/if: matrix.part == 'core'$/if: matrix.part == 'cor'/" "$off"
rejects "no job for the pre-push hook's tests" $ci '/run: bash tests\/push_check_test/d' "push_check_test.sh"
rejects "an if on the parts' step" $ci "s/^        run: bash tests.e2e.sh .*/        if: matrix.part == 'core'\n&/" "the parts has a condition"
rejects "an if that no run meets" $ci 's/^        run: zig build sandbox/        if: false\n&/' "$off"
rejects "an if written first in its step" $ci 's/^      - name: End-to-end/      - if: false\n        name: End-to-end/' "$off"
rejects "continue-on-error on a step" $ci 's/^        run: zig build lint/        continue-on-error: true\n&/' "$off"
rejects "continue-on-error on the suite" $ci 's/^  suite:$/&\n    continue-on-error: true/' "$off"
rejects "an if on a job" $ci "s/^  sandbox:$/&\n    if: github.event_name == 'push'/" "$off"
rejects "an exclude in the matrix" $ci 's/^        part: .*/&\n        exclude:\n          - part: tui1/' "$off"
head="above the jobs"
rejects "an environment for every job" $ci 's/^permissions:$/env:\n  AWL_LINT_TEST: rules\n&/' "$head"
rejects "another shell for every job" $ci 's/^    shell: bash .*/    shell: bash {0}/' "$head"
rejects "pull requests left out by path" $ci 's/^  pull_request:$/&\n    paths: [src]/' "$head"
rejects "a quoted key" $ci 's/^        run: zig build lint/        "continue-on-error": true\n&/' "not written as this check reads it"
rejects "a step on one line" $ci 's/^      - name: End-to-end/      - {run: "true"}\n&/' "not written as this check reads it"
rejects "a lint that may fail" $ci 's/^        run: zig build lint/& || true/' "does not run"
rejects "a sandbox suite that may fail" $ci 's/^        run: zig build sandbox/& || true/' "does not run"
rejects "a Docker suite that may fail" $ci 's/^          bash tests.docker.sh .*/& || true/' "a failure is let through"
rejects "another shell" $ci 's/^        run: zig build lint/        shell: bash {0}\n&/' "$off"
rejects "a test job that is skipped when a part fails" .github/workflows/ci.yml '/^    if: always()/d' "does not fail when a part failed"
rejects "a release that does not wait for a part" .github/workflows/release.yml 's/ "suite (ubuntu-24.04-arm, tui2)"//' "passes without 'suite (ubuntu-24.04-arm, tui2)'"
[ $rc = 0 ] && echo "PARTS TEST PASS"
exit $rc
