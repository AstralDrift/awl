#!/bin/bash
# arena/dogfood.sh stops a harness that passes the budget, whichever it is, with all it started, and stops no
# other process; summary.txt says why. mise, zig and the harnesses are stand-ins, HOME is a temp dir: no model.
set -u
W=$(mktemp -d)
R=$W/repo
D=/var/tmp/awl-dogfood/test-$$
others=()
clean() {
  echo "${others[@]}" | cat - "$W"/started.* 2>/dev/null | xargs kill -KILL 2>/dev/null
  rm -rf "$W" "$D"-*
  rmdir /var/tmp/awl-dogfood 2>/dev/null # kept if it holds a run
}
trap clean EXIT
mkdir -p "$R/arena/adapters" "$R/zig-out/bin" "$W/bin" "$W/home/.local/state/awl-arena"
cp "$(dirname "$0")/dogfood.sh" "$(dirname "$0")/proxy.py" "$R/arena/"
echo k >"$W/home/.local/state/awl-arena/openrouter.key"
echo task >"$W/prompt"
printf '#!/bin/bash\necho "%s"\n' "$W/bin" >"$W/bin/mise"
printf '#!/bin/bash\n' >"$W/bin/zig"
# The harness: logs one request of $COST as the proxy would. A dear one then works for 30 s beside a command that
# ignores SIGINT.
cat >"$W/bin/harness" <<'S'
#!/bin/bash
echo "{\"prompt_tokens\": 1, \"completion_tokens\": 1, \"cost\": $COST}" >"$OUT/proxy/default.jsonl"
[ "$COST" = 9 ] || exit 0
(trap '' INT; exec sleep 60) >/dev/null 2>&1 &
echo "$! $$" >"$STARTED"
exec sleep 30
S
chmod +x "$W"/bin/*
cp "$W/bin/harness" "$R/arena/adapters/omp.sh"
cp "$W/bin/harness" "$R/zig-out/bin/awl"
printf 'arena/results/\nzig-out/\n' >"$R/.gitignore"
git -C "$R" init -q
git -C "$R" add -A
git -C "$R" -c user.name=t -c user.email=t@example.com commit -qm t

dogfood() { # HARNESS COST: its output in $W/HARNESS.txt
  env HOME="$W/home" PATH="$W/bin:$PATH" COST="$2" OUT="$R/arena/results/dogfood/test-$$/$1" STARTED="$W/started.$1" \
    bash "$R/arena/dogfood.sh" "test-$$" "$W/prompt" --h "$1" --budget 1 >"$W/$1.txt" 2>&1
}
fail=0
check() { # NAME DETAIL COMMAND...
  local name=$1 detail=$2
  shift 2
  if "$@"; then echo "ok   $name"; else echo "FAIL $name: $detail"; fail=1; fi
}
running() { [[ $(ps -o stat= -p "$1") == [!Z]* ]]; }
gone() { [ $# = 2 ] && ! running "$1" && ! running "$2"; }

# another run's awl and pi, as `ps` shows them
bash -c 'exec -a "$0" sleep 60' "$R/zig-out/bin/awl --trust -p task" &
others+=($!)
bash -c 'exec -a "$0" sleep 60' "pi --provider omarchy-local --model m" &
others+=($!)
disown -a
t0=$SECONDS
dogfood omp 9 &
omp=$!
dogfood awl 9 &
wait $omp $!
took=$((SECONDS - t0))
check "a run over its budget ends" "after $took s" [ $took -lt 25 ]
for h in omp awl; do
  sum=$(cat "$R/arena/results/dogfood/test-$$/$h/summary.txt")
  read -ra ids <"$W/started.$h"
  check "$h: nothing of it is left" "$(cat "$W/$h.txt")" gone "${ids[@]}"
  check "$h: summary.txt has the reason, then the totals" "$sum" \
    grep -qzP "^dogfood: $h hit the \\\$1 budget, stopping it\n$h +exit [1-9]\d* .* 1 requests .*\n$" <<<"$sum"
done
for p in "${others[@]}"; do check "a process that only looks like the harness runs on" "$p was stopped" running "$p"; done

rm -rf "$D-omp"
dogfood omp 0
sum=$(cat "$R/arena/results/dogfood/test-$$/omp/summary.txt")
check "a new run of the same NAME starts summary.txt anew" "$sum" grep -qzP '^omp +exit 0 .*\n$' <<<"$sum"
exit $fail
