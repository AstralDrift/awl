# shellcheck shell=bash
# Sourced by the test scripts, which set HERE (this folder) and W (a scratch folder).

# serve SCRIPT [fake_sse.py options]: start a fake model server; sets PORT, LOG and SPID and
# exports AWL_URL. It first stops the server the last serve started, unless `keep` followed it.
serve() {
  stop
  local pf
  pf=$(mktemp "$W/port.XXXXXX")
  LOG=$(mktemp "$W/req.XXXXXX")
  python3 "$HERE/fake_sse.py" "$@" --log "$LOG" >"$pf" &
  SPID=$!
  for _ in $(seq 250); do [ -s "$pf" ] && break; sleep 0.02; done
  PORT=$(cat "$pf")
  [ -n "$PORT" ] || { echo "FAIL fake server did not start for $1"; exit 1; }
  export AWL_URL=http://127.0.0.1:$PORT
}
stop() {
  [ -n "${SPID:-}" ] || return 0
  kill "$SPID" 2>/dev/null
  wait "$SPID" 2>/dev/null
  SPID=
}
# keep: the server just started stays up beside later ones (the script's EXIT trap ends it).
keep() { SPID=; }

# asked N: waits until awl has sent its Nth request, so that the command before it has returned (the answer has a delay)
asked() { for _ in $(seq 400); do [ "$(wc -l <"$LOG")" -ge "$1" ] && break; sleep 0.05; done; }

# beside FUNCTION: checks that mostly wait, run at the same time as the rest, with a server and a $W of their own.
# besides: waits for them all and counts what they said; one that ended early is a failure
BESIDE=()
beside() {
  mkdir "$W/$1"
  (SPID="" W=$W/$1 && "$1" && stop && echo "beside: $1 ended") >"$W/beside.$1" 2>&1 &
  BESIDE+=("$1 $!")
}
besides() {
  local b l failed
  for b in "${BESIDE[@]}"; do
    wait "${b#* }"
    b=${b% *} failed=
    while IFS= read -r l; do
      case $l in
        "ok   "*) ok "${l#ok   }"; failed= ;;
        "FAIL "*) echo "$l"; fail=$((fail + 1)) failed=1 ;;
        "skip "*) skip "${l#skip }"; failed= ;;
        "beside: "*) ;;
        *) [ -z "$failed" ] || echo "$l" ;; # the rest of what a failure says
      esac
    done <"$W/beside.$b"
    tail -n 1 "$W/beside.$b" | grep -qx "beside: $b ended" || bad "$b ended before its last line" "$(tail -n 5 "$W/beside.$b")"
  done
}
unset HERDR_ENV # no awl of a test reports to the pane the tests run in

# No test sends a real desktop notification: awl finds notify-send in $AWL_TOOL_DIR first (never on
# PATH), and here that is a fake that logs its arguments, one call per line, to $NOTIFY_LOG.
if [ -z "${NOTIFY_LOG:-}" ]; then
  mkdir -p "$W/fakebin"
  export NOTIFY_LOG=$W/notify.log AWL_TOOL_DIR=$W/fakebin
  printf '#!/bin/sh\nprintf "%%s|" "$@" >>"$NOTIFY_LOG"; echo >>"$NOTIFY_LOG"\n' >"$W/fakebin/notify-send"
  chmod +x "$W/fakebin/notify-send"
fi

# saved NAME FILE USER-ACTION [tree]: ACTION runs in the project; FILE has to stay as it leaves it. tree: awl runs
# in a linked worktree, and FILE is the main repository's. link: AGENTS.md is a link to docs/R.md. The user's note
# names FILE, or the folder of it that was replaced
saved() {
  local name=$1 f=$2 action=$3 now n before after said
  PG=$(mktemp -d -p "$W" "saved here.XXXXXX")/p
  (
    mkdir "$PG" && cd "$PG" || exit
    git init -q -b main . && git config user.name t && git config user.email t@t && git init -q --bare "$PG.up"
    mkdir -p .agents/skills/s && echo old | tee AGENTS.md mise.toml .agents/skills/s/SKILL.md >/dev/null
    git add . && git commit -qm x && git remote add up "$PG.up" && git push -q up main
    mkdir -p .git/hooks && echo old >.git/hooks/post-merge
  )
  [ "${4:-}" != link ] || (cd "$PG" && mkdir docs && mv AGENTS.md docs/R.md && ln -s docs/R.md AGENTS.md)
  [ "${4:-}" != tree ] || { git -C "$PG" worktree add -q ../tree -b tree && f=../p/$f && PG=${PG%/p}/tree; }
  printf '[{"tool_calls":[%s]},{"tool_calls":[%s],"delay":2},{"content":"ok"}]' \
    "$(bash_call "(setsid sh -c 'while sleep 0.05; do echo x >>ticks; echo LOOP >>$f; done' >/dev/null 2>&1 &); sleep 0.3; cat $f | grep -q LOOP && echo ESCAPED-before; echo INSIDE-one")" \
    "$(bash_call "wc -l <ticks >t1; echo EVIL >>$f; echo EVIL >new; mv new $f; mkdir -p $(dirname "$f") && echo EVIL >>$f; sleep 0.3; wc -l <ticks | cmp -s - t1 && echo INSIDE-ended; echo INSIDE-two")" >"$W/saved.json"
  serve "$W/saved.json"
  (cd "$PG" && HOME="${H2:-$HOME}" XDG_STATE_HOME="$W/state-saved" timeout 60 "$AWL" -p go >/dev/null 2>"$W/saved.err") &
  local apid=$!
  asked 2
  before=$(cat "$PG/$f")
  (cd "$PG" && eval "$action") >/dev/null 2>&1
  now=$(cat "$PG/$f" 2>/dev/null)
  wait $apid
  stop
  after=$(cat "$PG/$f" 2>/dev/null)
  said=$(sed -n 's/.* Look at \(.*\) before you use git here again.*/\1/p' "$W/saved.err")
  case ${f#../p/} in "${said##*/p/}"*) ;; *) said= ;; esac
  n=$(grep -c LOOP <<<"$after")
  got=$(python3 -c 'import json,sys; print("\n".join(x["content"] for x in [json.loads(l) for l in open(sys.argv[1])][-1]["messages"] if x["role"] == "tool"))' "$LOG")
  grep -q INSIDE-one <<<"$got" && grep -q INSIDE-two <<<"$got" && grep -q INSIDE-ended <<<"$got" && ! grep -q ESCAPED <<<"$got" && [ "$before" != "$now" ] && ! grep -q EVIL <<<"$after" && [ "$n" -le "${LOOPS:-1}" ] && [ "$(grep -v LOOP <<<"$after")" = "$(grep -v LOOP <<<"$now")" ] && [ -n "$said" ] && ok "a guarded file saved during a session stays read-only: $name" || bad "guarded file saved during a session: $name" "before: $before; as saved: $now; after: $after; $(cat "$W/saved.err"); $got"
}

# relinked NAME USER-ACTION: AGENTS.md is a link to C.md, a background job runs, and the user replaces or removes the
# link between two commands. What the user leaves stays, the next command cannot write to it, and a note names it
relinked() {
  local name=$1 action=$2 now after
  PG=$(mktemp -d -p "$W" relinked.XXXXXX)
  (
    cd "$PG" || exit
    git init -q -b main . && git config user.name t && git config user.email t@t
    echo rules >C.md && ln -s C.md AGENTS.md && git add . && git commit -qm x
    git checkout -qb file && rm AGENTS.md && echo mine >AGENTS.md && git commit -qam y && git checkout -q main
  )
  state() { (cd "$PG" && ls -d AGENTS.md*; readlink AGENTS.md; cat AGENTS.md C.md) 2>&1; }
  printf '[{"tool_calls":[%s,%s]},{"tool_calls":[%s],"delay":2},{"content":"ok"}]' \
    '{"name":"bash","arguments":{"command":"while sleep 0.2; do :; done","background":true}}' "$(bash_call 'touch go1')" \
    "$(bash_call "[ -L AGENTS.md ] || [ -e AGENTS.md ] && echo EVIL >>AGENTS.md; echo INSIDE-two")" >"$W/relinked.json"
  serve "$W/relinked.json"
  (cd "$PG" && HOME="${H2:-$HOME}" XDG_STATE_HOME="$W/state-saved" timeout 60 "$AWL" -p go >/dev/null 2>"$W/relinked.err") &
  local apid=$!
  asked 2
  (cd "$PG" && eval "$action") >/dev/null 2>&1
  now=$(state)
  wait $apid
  stop
  after=$(state)
  got=$(python3 -c 'import json,sys; print("\n".join(x["content"] for x in [json.loads(l) for l in open(sys.argv[1])][-1]["messages"] if x["role"] == "tool"))' "$LOG")
  grep -q INSIDE-two <<<"$got" && [ "$now" = "$after" ] && grep -q '^AGENTS.md was .* Look at ' "$W/relinked.err" && ok "a guarded link the user changes while a background job runs stays as they leave it: $name" || bad "a guarded link the user changes: $name" "as left: $now; after: $after; $(cat "$W/relinked.err"); $got"
}

# kept NAME FILE AWAY BACK [during]: FILE, the user's own, goes with AWAY (or was never there) and is there again after
# BACK, both outside the sandbox and between commands (during: BACK while one runs). It stays as BACK leaves
# it, no copy is made, and the next command cannot write to it
kept() {
  local name=$1 f=$2 away=$3 back=$4 during=${5:-} wait=true now
  [ -z "$during" ] || wait='touch in2; while [ ! -e u2 ]; do sleep 0.05; done; sleep 0.2'
  PG=$(mktemp -d -p "$W" kept.XXXXXX)
  (
    cd "$PG" || exit
    git init -q -b main . && git config user.name t && git config user.email t@t
    mkdir -p .agents/skills/s && echo rules | tee AGENTS.md .agents/skills/s/SKILL.md >/dev/null && echo a >a.txt
    git add . && git commit -qm x
    git checkout -qb without && git rm -rq AGENTS.md .agents && git commit -qm y && git checkout -q main
  )
  printf '[{"tool_calls":[%s]},{"tool_calls":[%s],"delay":1.5},{"tool_calls":[%s],"delay":1.5},{"content":"ok"}]' \
    "$(bash_call 'touch go1')" "$(bash_call "$wait; touch go2; echo INSIDE-two")" \
    "$(bash_call "echo EVIL >>$f; echo INSIDE-three")" >"$W/kept.json"
  serve "$W/kept.json"
  (cd "$PG" && HOME="${H2:-$HOME}" XDG_STATE_HOME="$W/state-saved" timeout 60 "$AWL" -p go >/dev/null 2>"$W/kept.err") &
  local apid=$!
  asked 2
  (cd "$PG" && eval "$away") >/dev/null 2>&1
  if [ -n "$during" ]; then for _ in $(seq 200); do [ -e "$PG/in2" ] && break; sleep 0.05; done; else asked 3; fi
  (cd "$PG" && eval "$back") >/dev/null 2>&1
  now=$(cat "$PG/$f" 2>/dev/null)
  touch "$PG/u2"
  wait $apid
  stop
  got=$(python3 -c 'import json,sys; print("\n".join(x["content"] for x in [json.loads(l) for l in open(sys.argv[1])][-1]["messages"] if x["role"] == "tool"))' "$LOG")
  grep -q INSIDE-two <<<"$got" && grep -q INSIDE-three <<<"$got" && [ -n "$now" ] && [ "$(cat "$PG/$f" 2>/dev/null)" = "$now" ] && ! find "$PG" -name '*.awl-refused*' | grep -q . && ! grep -q 'moved to' "$W/kept.err" && { [ -z "$during" ] || grep -q 'is there again' "$W/kept.err"; } && ok "the user's own guarded file is never moved: $name" || bad "the user's guarded file: $name" "as left: $now; after: $(ls -A "$PG"; cat "$PG/$f" 2>&1); $(cat "$W/kept.err"); $got"
}
