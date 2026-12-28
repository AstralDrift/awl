#!/bin/bash
# What programs that run awl rely on (docs/embedding.md), held in place against
# tests/fake_sse.py. Usage: tests/embed.sh [path/to/awl]
set -u
AWL=$(realpath "${1:-zig-out/bin/awl}")
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$W"' EXIT
unset ${!AWL_@}
pass=0
fail=0
ok() { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1: $2"; fail=$((fail + 1)); }

# --version: one line on stdout, exit 0, the build.zig.zon version and a 7-digit commit
# (or "unknown" for a build without git).
ver=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' "$HERE/../build.zig.zon")
out=$("$AWL" --version 2>"$W/err")
rc=$?
[[ $rc -eq 0 && $out =~ ^awl\ ${ver//./\\.}\ \(([0-9a-f]{7}|unknown)\)$ && $(printf '%s\n' "$out" | wc -l) -eq 1 && ! -s $W/err ]] &&
  ok "--version: '$out'" || bad "--version" "rc=$rc out='$out' want 'awl $ver (<commit>)' err=$(cat "$W/err")"

. "$HERE/lib.sh"

# run [VAR=value...] -- TASK: awl -p TASK the way an embedder runs it: no terminal, a cleared
# environment, AWL_KEY always set (empty here), a scratch HOME and state dir. A key file
# planted where awl's fallback would look must never be read. Sets RC, OUT, SESSION.
H=$W/home
mkdir -p "$H/.local/state/omarchy/local-ai" "$W/proj"
echo planted-key >"$H/.local/state/omarchy/local-ai/gateway.key"
run() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1") && shift; done
  shift
  rm -rf "$W/state"
  OUT=$(cd "$W/proj" && env -i XDG_RUNTIME_DIR="$W" PATH=/usr/local/bin:/usr/bin:/bin HOME="$H" XDG_STATE_HOME="$W/state" \
    AWL_URL="http://127.0.0.1:$PORT" AWL_KEY= AWL_MODE=auto AWL_MODEL=m "${envs[@]}" \
    "$AWL" -p "$1" </dev/null 2>"$W/err")
  RC=$?
  SESSION=$(ls "$W"/state/awl/sessions/*.jsonl 2>/dev/null | tail -n 1)
}
# py CODE: run a python check with LOG and SESSION as argv[1], argv[2]
# results: tool results without the budget line fresh mode (the default) ends each one with; raw keeps it.
py() { PYTHONPATH=$HERE python3 -c "import budget, json, re, sys
reqs = [json.loads(l) for l in open(sys.argv[1])]
lines = [json.loads(l) for l in open(sys.argv[2])] if sys.argv[2] else []
msgs = [m for m in lines if 'role' in m]
raw = [m['content'] for m in msgs if m['role'] == 'tool']
results = [budget.strip(r) for r in raw]
$1" "$LOG" "${SESSION:-}"; }
# sumpy CODE: check the run summary, AWL_SUMMARY="$W/sum.json": one JSON object when a -p run ends (docs/embedding.md)
sumpy() { python3 -c "import json, sys
s = json.load(open(sys.argv[1]))
assert s['version'] == 1, s
assert set(s) - {'error'} == {'version', 'awl', 'status', 'exit', 'steps', 'tool_calls', 'commands', 'files_written', 'session'}, sorted(s)
outcomes = {'exit', 'timed_out', 'interrupted', 'background', 'not_run'}
for c in s['commands']:
    assert len(set(c) & outcomes) == 1 and set(c) - outcomes == {'command'}, c
    if 'not_run' in c:
        r = c['not_run']
        assert isinstance(r, str) and 0 < len(r) <= 300 and '\n' not in r, repr(r)
$1" "$W/sum.json"; }

# 1. A -p run: exit 0, empty AWL_KEY sent as is (no key file fallback), the session file in
#    $XDG_STATE_HOME/awl/sessions, OpenAI-style messages, and the bash result endings.
cat >"$W/one.json" <<'EOF'
[{"content":"Working.","tool_calls":[{"name":"bash","arguments":{"command":"printf hi"}},{"name":"bash","arguments":{"command":"echo out; exit 3"}},{"name":"bash","arguments":{"command":"true"}}]},
 {"tool_calls":[{"name":"write","arguments":{"path":"new.txt","content":"x\n"}},{"name":"nope","arguments":{}},{"name":"bash","arguments":{"cmdline":"ls"}},{"name":"bash","arguments":"{\"command\": \"ls"}]},
 {"content":"All done."}]
EOF
serve "$W/one.json"
run AWL_SUMMARY="$W/sum.json" -- "do it"
[ $RC -eq 0 ] && ok "-p: exit 0 when the model finishes" || bad "-p exit" "rc=$RC $(cat "$W/err")"
[ "$OUT" = $'Working.\nAll done.' ] && ok "-p: stdout is the model's text, one reply per line, the final reply last" || bad "-p stdout" "$OUT"
[[ $SESSION == "$W"/state/awl/sessions/*.jsonl ]] && ok "session file in \$XDG_STATE_HOME/awl/sessions/" || bad "session path" "'$SESSION' $(find "$W/state" "$H/.local/state" -name '*.jsonl')"
py '
assert len(reqs) == 3, len(reqs)  # with no request at all, "never sent the key" would hold too
assert all(r["_auth"].strip() == "Bearer" for r in reqs), [r["_auth"] for r in reqs]  # the server trims the space
' && ok "AWL_KEY set but empty: sent as is, the key file is never read" || bad "empty AWL_KEY" "see above"
py '
meta = lines[0]
assert set(meta) >= {"awl", "model", "cwd"} and meta["model"] == "m", meta
assert [m["role"] for m in msgs] == ["user", "assistant", "tool", "tool", "tool", "assistant", "tool", "tool", "tool", "tool", "assistant"], [m["role"] for m in msgs]
a = msgs[1]
assert a["content"] == "Working." and len(a["tool_calls"]) == 3, a
c = a["tool_calls"][1]
assert c["type"] == "function" and c["function"]["name"] == "bash", c
assert json.loads(c["function"]["arguments"]) == {"command": "echo out; exit 3"}, c
assert [m["tool_call_id"] for m in msgs[2:5]] == [x["id"] for x in a["tool_calls"]], msgs[2:5]
assert msgs[-1] == {"role": "assistant", "content": "All done."} or msgs[-1]["content"] == "All done.", msgs[-1]
' && ok "session lines: meta first, assistant tool_calls, tool messages with tool_call_id" || bad "session format" "see above"
py '
assert results[0] == "hi", repr(results[0])
assert all(re.search(r"\n\[time \d+s(, context \S+ of \S+)?\]\Z", r) for r in raw), raw  # docs/embedding.md: the budget line
assert results[1] == "out\n\n[exit 3]", repr(results[1])
assert results[2] == "(no output)", repr(results[2])
assert results[3].startswith("wrote ") or "new.txt" in results[3], repr(results[3])
assert results[4].startswith("unknown tool: nope. The tools are read, write, edit, bash"), repr(results[4])
assert results[5].startswith("invalid arguments for bash: missing command"), repr(results[5])
assert results[6] == "invalid arguments for bash: not valid JSON (was the call cut off?)", repr(results[6])
' && ok "bash results: output, [exit N] last line, (no output); refusals: unknown tool:, invalid arguments for; budget line last" || bad "result endings" "see above"
py '
recs = [l for l in lines[1:] if "awl" in l]
assert all(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z", r["t"]) for r in recs), [r.get("t") for r in recs]
assert [r["awl"] for r in recs] == ["start", "prompt", "request", "tool", "tool", "tool", "request", "tool", "tool", "tool", "tool", "request", "end"], [r["awl"] for r in recs]
# each record about a message is the line before it
for i, l in enumerate(lines):
    if l.get("awl") in ("prompt", "request", "tool"):
        assert lines[i + 1].get("role") == {"prompt": "user", "request": "assistant", "tool": "tool"}[l["awl"]], (l, lines[i + 1])
st = recs[0]
assert st["how"] == "new" and st["ui"] == "print" and st["model"] == "m" and st["mode"] == "auto" and re.fullmatch(r"http://127\.0\.0\.1:\d+", st["endpoint"]), st
assert st["version"] == lines[0]["awl"] and re.fullmatch(r"[0-9a-f]{7}|unknown", st["commit"]) and st["pid"] > 0 and st["sandbox"] in ("on", "off", "missing"), st
assert recs[1]["by"] == "user", recs[1]
rq = recs[2]
assert rq["model"] == "m" and rq["in"] > 0 and rq["out"] > 0 and rq["cached"] == 0 and rq["ms"] >= 0, rq
tools = [(r["tool"], r["status"], r.get("exit")) for r in recs if r["awl"] == "tool"]
assert tools == [("bash", "ok", 0), ("bash", "failed", 3), ("bash", "ok", 0), ("write", "ok", None), ("nope", "unknown", None), ("bash", "invalid", None), ("bash", "invalid", None)], tools
assert all(r["ms"] >= 0 for r in recs if r["awl"] == "tool"), recs
assert recs[-1]["outcome"] == "done" and recs[-1]["ms"] >= 0, recs[-1]
' && ok "session records: start, prompt, request, tool and end, each with its time; a message record is the line before its message" || bad "session records" "see above"
sumpy "
assert s['status'] == 'done' and s['exit'] == 0 and s['steps'] == 3, s
assert s['awl'] == '$("$AWL" --version | cut -c5-)', s['awl']
assert s['tool_calls'] == {'bash': 5, 'write': 1, 'nope': 1}, s['tool_calls']
cs = s['commands']
assert cs[:3] == [{'command': 'printf hi', 'exit': 0}, {'command': 'echo out; exit 3', 'exit': 3}, {'command': 'true', 'exit': 0}], cs
assert cs[3]['command'] is None and cs[3]['not_run'].startswith('invalid arguments for bash'), cs[3]
assert cs[4]['command'] is None and 'not valid JSON' in cs[4]['not_run'], cs[4]
assert s['files_written'] == ['new.txt'], s['files_written']
assert s['session'] == '$SESSION', s['session']
assert 'error' not in s, s
" && ok "AWL_SUMMARY: done, steps, tool counts, each command's exit, files written, session path" || bad "AWL_SUMMARY done" "$(cat "$W/sum.json")"
stop

# 2. Without AWL_KEY the key file is the fallback (what embedders avoid by always setting it).
serve "$W/one.json"
OUT=$(cd "$W/proj" && env -i XDG_RUNTIME_DIR="$W" PATH=/usr/bin:/bin HOME="$H" XDG_STATE_HOME="$W/state" AWL_URL="http://127.0.0.1:$PORT" AWL_MODE=auto AWL_MODEL=m "$AWL" -p x </dev/null 2>&1)
py 'assert reqs[0]["_auth"] == "Bearer planted-key", reqs[0]["_auth"]' && ok "AWL_KEY unset: the key file under \$HOME is used" || bad "key fallback" "see above"
stop

# 3. Exit status: the step limit is 1 (after one final report with tools off), and the
#    model was told how many steps were left; an unreachable model is 1; bad settings are 2.
echo '[{"tool_calls":[{"name":"bash","arguments":{"command":"true"}}]}]' >"$W/loop.json"
serve "$W/loop.json"
rm -f "$W/sum.json"
run AWL_MAX_STEPS=10 AWL_SUMMARY="$W/sum.json" -- "loop"
[ $RC -eq 1 ] && ok "step limit: exit 1" || bad "step limit exit" "rc=$RC"
py '
assert len(reqs) == 11 and reqs[-1].get("tool_choice") == "none", (len(reqs), reqs[-1].get("tool_choice"))
assert results[8].startswith("(no output)\n[awl: you have made this exact call 9 times") and results[8].endswith("\n[awl: 1 steps are left in this run. Stop checking and polishing: finish the essential work, then end with your final report.]"), repr(results[8])
' && ok "step limit: wrap-up note on a result, then one report request with tool_choice none" || bad "step limit" "see above"
sumpy "assert s['status'] == 'step_limit' and s['exit'] == 1 and s['steps'] == 11 and len(s['commands']) == 10, (s['status'], s['steps'])" && ok "AWL_SUMMARY: step_limit, exit 1" || bad "AWL_SUMMARY step limit" "$(head -c 300 "$W/sum.json")"
stop
# With AWL_MAX_STEPS unset the limit is a guard against a run that never ends, not a budget: a run still
# working past 200 steps (the old default) goes on to its answer, with no wrap-up note and no report request.
# AWL_MAX_STEPS still sets it, and over 200 the wrap-up note comes a twentieth of the limit before the end.
python3 -c '
import json, sys
calls = [{"tool_calls": [{"name": "read", "arguments": {"path": "f%d.txt" % i}}]} for i in range(300)]
json.dump(calls + [{"content": "done"}], open(sys.argv[1], "w"))' "$W/long.json"
serve "$W/long.json"
run -- "long"
[[ $RC -eq 0 && $OUT == "done" ]] && py '
assert len(reqs) == 301 and all(r.get("tool_choice") != "none" for r in reqs), len(reqs)
assert len(results) == 300 and not any("steps are left" in r for r in results), [r for r in results if "steps are left" in r][:1]
' && ok "default step limit: a run of 300 steps ends with its answer, no wrap-up note" || bad "default step limit" "rc=$RC out='${OUT:0:80}' $(tail -c 300 "$W/err")"
serve "$W/long.json"
run AWL_MAX_STEPS=220 -- "long"
[ $RC -eq 1 ] && py '
assert len(reqs) == 221 and reqs[-1].get("tool_choice") == "none", (len(reqs), reqs[-1].get("tool_choice"))
noted = [i for i, r in enumerate(results) if "steps are left" in r]
assert noted == [208] and results[208].endswith("\n[awl: 11 steps are left in this run. Stop checking and polishing: finish the essential work, then end with your final report.]"), (noted, results[noted[0]][-160:] if noted else "")
' && ok "AWL_MAX_STEPS=220: stops at 220, wrap-up note 11 steps before (a twentieth)" || bad "AWL_MAX_STEPS=220" "rc=$RC $(tail -c 300 "$W/err")"
stop
PORT=1
run AWL_RETRIES=0 -- "x" # nothing listens: no point waiting out 31 s of backoff
[ $RC -eq 1 ] && ok "model unreachable: exit 1" || bad "unreachable exit" "rc=$RC"
run AWL_MODE=yolo -- "x"
[ $RC -eq 2 ] && ok "bad setting (AWL_MODE=yolo): exit 2" || bad "bad setting exit" "rc=$RC"

# 3b. Exit 2 means nothing ran: bad arguments print the usage on stderr, a bad numeric setting
#     names itself, and neither sends a request. -h is the usage on stdout, exit 0.
echo '[{"content":"asked"}]' >"$W/never.json"
serve "$W/never.json"
# cli [VAR=value...] -- ARGS...: awl ARGS in the embedder's environment. Sets RC, OUT (stdout), ERR (stderr).
cli() {
  local envs=()
  while [ "$1" != -- ]; do envs+=("$1") && shift; done
  shift
  OUT=$(cd "$W/proj" && env -i XDG_RUNTIME_DIR="$W" PATH=/usr/local/bin:/usr/bin:/bin HOME="$H" XDG_STATE_HOME="$W/state" \
    AWL_URL="http://127.0.0.1:$PORT" AWL_KEY= AWL_MODE=auto AWL_MODEL=m "${envs[@]}" "$AWL" "$@" </dev/null 2>"$W/err")
  RC=$?
  ERR=$(cat "$W/err")
}
cli -- -h
[[ $RC -eq 0 && $OUT == "awl is a coding agent"*"usage: awl "* && $OUT == *AWL_URL* && -z $ERR ]] && ok "-h: usage on stdout, exit 0" || bad "-h" "rc=$RC out='${OUT:0:80}' err='${ERR:0:80}'"
cli -- --no-such-flag -p x
[[ $RC -eq 2 && -z $OUT && $ERR == "usage: awl "* ]] && ok "unknown flag: usage on stderr, exit 2" || bad "unknown flag" "rc=$RC out='${OUT:0:80}' err='${ERR:0:80}'"
cli -- -p ""
[[ $RC -eq 2 && -z $OUT && $ERR == "usage: awl "* ]] && ok "empty -p: usage on stderr, exit 2" || bad "empty -p" "rc=$RC out='${OUT:0:80}' err='${ERR:0:80}'"
cli -- -c -r "$W/any.jsonl" -p x
[[ $RC -eq 2 && -z $OUT && $ERR == "usage: awl "* ]] && ok "-c with -r: usage on stderr, exit 2" || bad "-c with -r" "rc=$RC out='${OUT:0:80}' err='${ERR:0:80}'"
cli AWL_MAX_STEPS=many -- -p x
[[ $RC -eq 2 && -z $OUT && $ERR == *'AWL_MAX_STEPS must be a whole number, not "many"'* ]] && ok "AWL_MAX_STEPS=many: exit 2, the setting named" || bad "bad numeric setting" "rc=$RC out='${OUT:0:80}' err='${ERR:0:120}'"
cli AWL_MAX_STEPS=0 -- -p x
[[ $RC -eq 2 && $ERR == *"AWL_MAX_STEPS must be at least 1"* ]] && ok "AWL_MAX_STEPS=0: exit 2" || bad "AWL_MAX_STEPS=0" "rc=$RC err='${ERR:0:120}'"
[ ! -s "$LOG" ] && ok "none of the exit 2 runs sent a request" || bad "exit 2 runs sent a request" "$(head -c 300 "$LOG")"
# control: the same call with nothing wrong does run
cli -- -p x
[[ $RC -eq 0 && $OUT == "asked" && $(wc -l <"$LOG") -eq 1 ]] && ok "control: the same call without the mistake runs (1 request)" || bad "exit 2 control" "rc=$RC out='$OUT' err='${ERR:0:120}'"
stop

# 4. Plan mode, timeouts, background jobs and their limit, and the no-terminal network refusal.
cat >"$W/more.json" <<'EOF'
[{"tool_calls":[{"name":"bash","arguments":{"command":"sleep 5","timeout":1}},{"name":"bash","arguments":{"command":"sleep 0.2","background":true}},{"name":"bash","arguments":{"command":"sleep 0.5"}},{"name":"bash","arguments":{"command":"curl https://example.com","network":true}}]},
 {"tool_calls":[{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 4","background":true}}]},
 {"tool_calls":[{"name":"bash","arguments":{"command":"sleep 4","background":true}},{"name":"bash","arguments":{"command":"sleep 5","timeout":1}}]},
 {"content":"ok"}]
EOF
serve "$W/more.json"
rm -f "$W/sum.json"
run AWL_SUMMARY="$W/sum.json" -- "more"
py '
import re
# still running at its timeout: it goes on as a background job
assert re.search(r"\n\[still running after 1 s: it continues as background job 1 \(pid \d+\); its output goes on in /tmp/awl-\d+-\d+\.log\. ", results[0]), repr(results[0])
# the first free number: a log in /tmp of a killed awl that had this pid takes one
n = re.match(r"started background job (\d+) \(pid ", results[1])
assert n and int(n[1]) > 1, repr(results[1])
# the job ended while the command after it ran, so the refusal comes behind its notice
assert re.search(r"(^|\]\n)not run: the network is off in the sandbox and only the user can approve", results[3]), repr(results[3])
# reaped at the top of the next tool result after the job ends (timing decides which)
assert any(re.match(r"\[background job %s \(sleep 0\.2\) exited with code 0; output in /tmp/awl-\d+-job%s\.log\]\n" % (n[1], n[1]), r) for r in results[2:]), results[2:5]
assert results[-2] == "too many background jobs (16); stop one with kill first", repr(results[-2])
# the limit is for new background jobs: a command still running at its timeout goes on
assert re.search(r"\n\[still running after 1 s: it continues as background job \d+ ", results[-1]), repr(results[-1])
' && ok "timeout continues as a job, also beside 16 others, background job start and exit notes, job limit, network refused without a terminal" || bad "jobs and refusals" "see above"
sumpy "
cs = s['commands']
assert cs[0] == {'command': 'sleep 5', 'background': 1}, cs[0]  # still running at its timeout: moved to a job
n = cs[1].pop('background')
assert cs[1] == {'command': 'sleep 0.2'} and n > 1, cs[1]
assert cs[2] == {'command': 'sleep 0.5', 'exit': 0}, cs[2]
assert cs[3]['command'] == 'curl https://example.com' and cs[3]['not_run'].startswith('not run: the network is off'), cs[3]
assert any(c['command'] == 'sleep 4' and 'background jobs' in c.get('not_run', '') for c in cs), cs
last = cs[-1].pop('background')
assert cs[-1] == {'command': 'sleep 5'} and last >= n + 16, (cs[-1], n, last)  # beside 16 jobs too
" && ok "AWL_SUMMARY: moved to a job, started as a job, exit, not-run reasons" || bad "AWL_SUMMARY outcomes" "$(cat "$W/sum.json")"
stop
echo '[{"tool_calls":[{"name":"write","arguments":{"path":"p.txt","content":"x"}}]},{"content":"ok"}]' >"$W/plan.json"
serve "$W/plan.json"
run AWL_MODE=plan -- "plan"
py 'assert results[0].startswith("Plan mode: files are read-only."), repr(results[0])' && ok "AWL_MODE=plan: write refused with 'Plan mode:'" || bad "plan mode" "see above"
stop

# 5. The user-level AGENTS.md: $XDG_CONFIG_HOME/awl/AGENTS.md, else $HOME/.config/awl/AGENTS.md.
mkdir -p "$H/.config/awl" "$W/xdg/awl"
echo "HOME-RULE-7" >"$H/.config/awl/AGENTS.md"
echo "XDG-RULE-9" >"$W/xdg/awl/AGENTS.md"
echo '[{"content":"ok"}]' >"$W/hi.json"
serve "$W/hi.json"
run -- "hi"
py 's = reqs[0]["messages"][0]["content"]; assert "HOME-RULE-7" in s, s[-300:]' && ok "user AGENTS.md from \$HOME/.config/awl" || bad "HOME AGENTS.md" "see above"
run XDG_CONFIG_HOME="$W/xdg" -- "hi"
py 's = reqs[-1]["messages"][0]["content"]; assert "XDG-RULE-9" in s and "HOME-RULE-7" not in s' && ok "XDG_CONFIG_HOME wins over \$HOME/.config" || bad "XDG AGENTS.md" "see above"
stop
rm -rf "$H/.config"

# 6. AWL_NETWORK=off: a command that asks for the network is refused without asking, and the
#    result says why; it also beats AWL_SANDBOX_NET=on, so no command shares the host network.
serve "$W/hi.json" # a host port for commands to try; it stays up beside the next two servers
TPID=$SPID TPORT=$PORT
keep
cat >"$W/net.json" <<EOF
[{"tool_calls":[{"name":"bash","arguments":{"command":"curl -sI https://example.com","network":true}},{"name":"bash","arguments":{"command":"(exec 3<>/dev/tcp/127.0.0.1/$TPORT) 2>/dev/null && echo reached || echo blocked"}}]},
 {"content":"ok"}]
EOF
serve "$W/net.json"
run AWL_NETWORK=off AWL_SANDBOX_NET=on -- "net"
py '
assert results[0].startswith("not run: AWL_NETWORK=off: commands cannot use the network in this session"), repr(results[0])
assert results[1].strip() == "blocked", repr(results[1])
s = reqs[0]["messages"][0]["content"]
assert "AWL_NETWORK=off" in s, s[-400:]
' && ok "AWL_NETWORK=off: network commands refused with a reason, AWL_SANDBOX_NET=on overruled, the model is told" || bad "AWL_NETWORK=off" "see above"
stop
serve "$W/net.json"
run AWL_SANDBOX_NET=on -- "net"
py 'assert results[1].strip() == "reached", repr(results[1])' && ok "control: AWL_SANDBOX_NET=on alone shares the host network" || bad "net control" "see above"
stop
kill $TPID 2>/dev/null
wait $TPID 2>/dev/null

# 7. AWL_SUMMARY=<path> when a run fails, and when it is not set (1, 3 and 4 have it for runs that go on to their end)
PORT=1
run AWL_SUMMARY="$W/sum.json" AWL_RETRIES=0 -- "x"
sumpy "assert s['status'] == 'error' and s['exit'] == 1 and 'cannot reach the model' in s['error'], s" && ok "AWL_SUMMARY: error with its message, exit 1" || bad "AWL_SUMMARY error" "$(cat "$W/sum.json")"
run AWL_SUMMARY="$W/sum.json" AWL_MODE=yolo -- "x"
sumpy "assert s['status'] == 'error' and s['exit'] == 2 and s['steps'] == 0 and 'AWL_MODE' in s['error'], s" && ok "AWL_SUMMARY: bad setting is an error, exit 2" || bad "AWL_SUMMARY exit 2" "$(cat "$W/sum.json")"
serve "$W/hi.json"
rm -f "$W/sum.json"
run -- "hi"
[ $RC -eq 0 ] && [ "$OUT" = ok ] && [ ! -e "$W/sum.json" ] && ok "no AWL_SUMMARY: no summary file" || bad "summary without AWL_SUMMARY" "file written"
run AWL_SUMMARY=/nonexistent/dir/sum.json -- "hi"
[ $RC -eq 0 ] && [ "$OUT" = ok ] && ok "AWL_SUMMARY in a missing directory: the run still exits 0" || bad "unwritable AWL_SUMMARY" "rc=$RC out=$OUT"
stop

# 8. awl acp: an editor over the Agent Client Protocol (docs/acp.md)
python3 "$HERE/acp.py" "$AWL" >"$W/acp.out" 2>&1
acp_rc=$?
cat "$W/acp.out"
pass=$((pass + $(grep -c "^ok " "$W/acp.out")))
fail=$((fail + $(grep -c "^FAIL " "$W/acp.out")))
[ "$acp_rc" -eq 0 ] || grep -q "^FAIL " "$W/acp.out" || bad "acp.py" "exit $acp_rc"

echo "embed: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
