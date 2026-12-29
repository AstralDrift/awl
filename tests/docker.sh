#!/bin/bash
# The Docker sandbox (AWL_SANDBOX=docker): the model's commands run in a container of an
# installed image, with the project, and only what the bubblewrap sandbox shows of the home
# folder, at their host paths. Needs a running Docker engine the user may reach (the docker
# group) and the image (default ubuntu:24.04, never pulled by awl).
# Usage: tests/docker.sh [path/to/awl]
set -u
AWL=$(realpath "${1:-zig-out/bin/awl}")
HERE=$(cd "$(dirname "$0")" && pwd)
IMAGE=${AWL_TEST_IMAGE:-ubuntu:24.04}
mkdir -p "$HERE/../.zig-cache"
W=$(mktemp -d -p "$(realpath "$HERE/../.zig-cache")")
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$W"' EXIT
unset ${!AWL_@}
export AWL_SANDBOX=docker AWL_SANDBOX_IMAGE=$IMAGE
export XDG_STATE_HOME=$W/state XDG_CONFIG_HOME=/nonexistent PROBE_SECRET_TOKEN=hunter2
export XDG_RUNTIME_DIR=$W/run
pass=0
fail=0
ok() { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1: $2"; fail=$((fail + 1)); }
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "FAIL the image $IMAGE is not installed (docker pull $IMAGE), or Docker is not reachable"
  exit 1
fi
# The docker CLI awl runs, and docker's own config, are found from the real HOME
DOCKER_CONFIG=${DOCKER_CONFIG:-$HOME/.docker}
export DOCKER_CONFIG
export HOME=$W/home
mkdir -p "$HOME/.ssh" "$HOME/.cache" "$W/proj"
echo SECRETKEY >"$HOME/.ssh/id_probe"
git -C "$W/proj" init -q
echo "needle here" >"$W/proj/file.txt"
echo "TOKEN=x" >"$W/proj/.env.local"
. "$HERE/lib.sh"

# tool_run [VAR=val...]: one awl -p run of $CALLS in the project; prints the tool results
tool_run() (
  printf '[{"tool_calls":[%s]},{"content":"ok"}]' "$CALLS" >"$W/tool.json"
  serve "$W/tool.json"
  (cd "$W/proj" && env "$@" "$AWL" -p tools >"$W/out" 2>&1)
  echo "exit=$?" >>"$W/out"
  stop
  python3 -c 'import json,sys; print("\n".join(x["content"] for x in [json.loads(l) for l in open(sys.argv[1])][-1]["messages"] if x["role"] == "tool"))' "$LOG" 2>/dev/null
)
bash_call() { python3 -c 'import json,sys; print(json.dumps({"name":"bash","arguments":{"command":sys.argv[1]}}))' "$1"; }
containers() { docker ps -aq --filter "name=^awl-$1-" --filter "volume=$W/proj" | wc -l; } # this run's: another may run beside it

# 1. Commands run in the image, as the user, in the project; what they write there is the user's.
CALLS=$(bash_call 'grep -h ^ID= /etc/os-release; echo "uid=$(id -u) gid=$(id -g)"; pwd; echo made >made.txt; env | grep -c PROBE_SECRET_TOKEN; echo shared >/tmp/awl-docker-test-'$$)
CALLS="$CALLS,"$(bash_call 'cat '"$HOME"'/.ssh/id_probe || echo NO-SSH; cat .env.local && echo ENV-EMPTY; touch /etc/x '"$HOME"'/x /x 2>&1 | grep -c "Read-only file system"; echo x >>.git/config || echo NO-GITCONFIG; echo SOCK=$(ls /var/run/docker.sock 2>&1 | grep -c "No such")')
CALLS="$CALLS,"$(bash_call 'ls /sys/class/net; ulimit -f; ulimit -u; cat /sys/fs/cgroup/pids.max /sys/fs/cgroup/pids/pids.max 2>/dev/null; cat /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null; echo SECCOMP=$(sed -n "s/^Seccomp_filters:.//p" /proc/self/status); grep ^NoNewPrivs /proc/self/status; grep ^CapEff /proc/self/status')
CALLS="$CALLS,"'{"name":"bash","arguments":{"command":"echo bg-ran >bg.txt; sleep 300","background":true}}'
CALLS="$CALLS,"$(bash_call 'sleep 1; cat bg.txt; echo USERNS=$(unshare -Ur true 2>&1 | grep -c "Operation not permitted")')
got=$(tool_run AWL_SANDBOX_HIDE=.env.local)
# the host's /tmp, as in the bubblewrap sandbox: a job's log is there for both
[ "$(cat /tmp/awl-docker-test-$$ 2>/dev/null)" = shared ] && ok "/tmp is the host's by default" || bad "shared tmp" "$got"
rm -f /tmp/awl-docker-test-$$
grep -q "^ID=$(docker run --rm --pull=never --entrypoint /bin/sh "$IMAGE" -c '. /etc/os-release; echo $ID')" <<<"$got" && ok "commands run in the image" || bad "commands run in the image" "$got $(cat "$W/out")"
grep -qx "uid=$(id -u) gid=$(id -g)" <<<"$got" && grep -qx "$W/proj" <<<"$got" && ok "as the user, in the project at its own path" || bad "user and path" "$got"
[ "$(stat -c %u "$W/proj/made.txt" 2>/dev/null)" = "$(id -u)" ] && ok "a file a command makes in the project is the user's" || bad "made.txt" "$(ls -ln "$W/proj")"
grep -qx 0 <<<"$got" && ok "the environment allowlist holds (no PROBE_SECRET_TOKEN)" || bad "env" "$got"
grep -q NO-SSH <<<"$got" && grep -q ENV-EMPTY <<<"$got" && ! grep -q 'SECRETKEY\|TOKEN=x' <<<"$got" && ok "secrets and AWL_SANDBOX_HIDE paths are not readable" || bad "hidden" "$got"
grep -qx 3 <<<"$got" && grep -q NO-GITCONFIG <<<"$got" && ! grep -qx x <"$W/proj/.git/config" && ok "the image, the home folder and .git/config are read-only" || bad "read-only" "$got"
grep -qx SOCK=1 <<<"$got" && ok "no Docker socket inside" || bad "docker socket" "$got"
grep -qx lo <<<"$got" && ! grep -q eth0 <<<"$got" && ok "no network by default (--network=none)" || bad "network" "$got"
grep -qx 1048576 <<<"$got" && grep -qx 1024 <<<"$got" && grep -qx 4294967296 <<<"$got" && ok "the default limits: 1 GiB per file, 1024 processes, 4 GiB of memory" || bad "limits" "$got"
filters=$(docker run --rm --pull=never --entrypoint /bin/sh "$IMAGE" -c 'sed -n "s/^Seccomp_filters:.//p" /proc/self/status') # Docker's own
grep -q 'NoNewPrivs:.1' <<<"$got" && grep -q 'CapEff:.0000000000000000' <<<"$got" && [ "${filters:-0}" -ge 1 ] && grep -qx "SECCOMP=$((filters + 1))" <<<"$got" && ok "no_new_privs, no capabilities, awl's seccomp filter on top of Docker's" || bad "privileges" "Docker's own filters: $filters; $got"
grep -qx bg-ran <<<"$got" && ok "a background job runs in the container" || bad "background job" "$got"
grep -qx USERNS=1 <<<"$got" && ok "no user namespaces inside" || bad "unshare" "$got"
for _ in $(seq 50); do [ "$(containers '[0-9]*')" = 0 ] && break; sleep 0.2; done
[ "$(containers '[0-9]*')" = 0 ] && ok "the container (and the background job in it) is gone once awl exits" || bad "leftover containers" "$(docker ps -a --filter name=^awl-)"

# 1b. Signals from inside do not end the container, and its first process reaps what commands leave behind.
CALLS=$(bash_call 'readlink /proc/self/ns/pid >ns; kill 1; kill -9 1; for i in 1 2 3; do (sleep 0.1 &); done; sleep 0.5; grep -h "^State:.Z" /proc/[0-9]*/status && echo ESCAPED-zombie; echo INSIDE-signals')
CALLS="$CALLS,"$(bash_call '[ "$(readlink /proc/self/ns/pid)" = "$(cat ns)" ] && [ "$(readlink /proc/self/ns/pid)" != "'"$(readlink /proc/self/ns/pid)"'" ] && echo INSIDE-kept && kill -9 -1')
CALLS="$CALLS,"$(bash_call '[ "$(readlink /proc/self/ns/pid)" = "$(cat ns)" ] && echo INSIDE-same')
got=$(tool_run)
grep -q INSIDE-signals <<<"$got" && grep -q INSIDE-kept <<<"$got" && grep -q INSIDE-same <<<"$got" && ! grep -q ESCAPED-zombie <<<"$got" && ok "kill -9 -1 and signals to its first process do not end the container" || bad "signals from inside" "$got"

# 1c. The container ends with awl because its first process then reads the end of its stdin: a command cannot open that
# pipe and hold it. (One left running in the background tries, then awl is killed.)
CALLS=$(bash_call '(setsid sh -c "exec 3>/proc/1/fd/0 && echo ESCAPED >held; exec sleep 300" >/dev/null 2>&1 </dev/null &); sleep 1; touch up; sleep 60')
printf '[{"tool_calls":[%s]},{"content":"ok"}]' "$CALLS" >"$W/hold.json"
serve "$W/hold.json"
(cd "$W/proj" && exec "$AWL" -p go >/dev/null 2>&1) &
HPID=$!
for _ in $(seq 300); do [ -e "$W/proj/up" ] && break; sleep 0.1; done
before=$(containers "$HPID")
kill -9 $HPID
wait $HPID 2>/dev/null
for _ in $(seq 50); do [ "$(containers "$HPID")" = 0 ] && break; sleep 0.2; done
after=$(containers "$HPID")
stop
[ "$before" = 1 ] && [ "$after" = 0 ] && [ ! -e "$W/proj/held" ] && ok "a command cannot hold the first process's stdin: the container ends when awl is killed" || bad "the container outlives awl" "containers before: $before, after: $after; $(cat "$W/proj/held" 2>&1)"
docker ps -aq --filter "volume=$W/proj" | xargs -r docker rm -f >/dev/null
rm -f "$W/proj/up" "$W/proj/held"

# 2. The settings: limits, a private /tmp, the network.
CALLS=$(bash_call 'ulimit -f; cat /sys/fs/cgroup/pids.max /sys/fs/cgroup/pids/pids.max 2>/dev/null; cat /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null; cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/cpu/cpu.cfs_quota_us 2>/dev/null; ls /tmp | grep -c awl-test-marker; df -k /tmp | tail -1 | tr -s " " | cut -d" " -f2; ls /sys/class/net | grep -c eth0')
touch /tmp/awl-test-marker-$$
got=$(tool_run AWL_SANDBOX_MEMORY=512 AWL_SANDBOX_PIDS=64 AWL_SANDBOX_FILE_SIZE=64 AWL_SANDBOX_CPUS=0.5 AWL_SANDBOX_TMP=64 AWL_SANDBOX_NET=on)
rm -f /tmp/awl-test-marker-$$
grep -qx 65536 <<<"$got" && grep -qx 64 <<<"$got" && grep -qx 536870912 <<<"$got" && grep -Eqx '50000( 100000)?' <<<"$got" && ok "AWL_SANDBOX_MEMORY, _PIDS, _FILE_SIZE, _CPUS" || bad "settings" "$got"
grep -qx 0 <<<"$got" && grep -qx 65536 <<<"$got" && ok "AWL_SANDBOX_TMP: a private /tmp of that size" || bad "tmp" "$got"
[ "$(grep -v "^\[time" <<<"$got" | tail -1)" = 1 ] && ok "AWL_SANDBOX_NET=on: a network (Docker's bridge)" || bad "net" "$got"
# whose namespace has none of the host's abstract Unix sockets
AB=awl-docker-$$
python3 "$HERE/abstract.py" listen "$AB" &
ABP=$!
for _ in $(seq 100); do grep -q "@$AB-d$" /proc/net/unix && break; sleep 0.05; done
CALLS=$(bash_call 'perl -MSocket -e '"'"'socket(S, AF_UNIX, SOCK_STREAM, 0); print connect(S, pack("Sa*", AF_UNIX, "\0'"$AB"'")) ? "abstract open\n" : "abstract: $!\n"'"'")
got=$(tool_run AWL_SANDBOX_NET=on)
[ "$(python3 "$HERE/abstract.py" try host "$AB")" = "host open open" ] && grep -qx 'abstract: Connection refused' <<<"$got" && ! grep -q 'abstract Unix sockets' "$W/out" && ok "AWL_SANDBOX_NET=on: the host's abstract Unix sockets are not in the container's network, and no note" || bad "abstract sockets" "$got $(cat "$W/out")"
kill $ABP; wait $ABP 2>/dev/null

# 3. awl's runner in the container: the pid line first, and a command's whole group killed when
# its stdin (the lifeline from awl's side) closes.
out=$( (sleep 1) | timeout 20 docker run --rm -i --pull=never --network=none --mount "type=bind,source=$AWL,target=/.awl/awl,readonly" --entrypoint /.awl/awl "$IMAGE" sandbox-exec lp -- /bin/sh -c 'sleep 100 & sleep 100; echo NOT-KILLED' 2>&1)
rc=$?
[ $rc = 143 ] || [ $rc = 137 ] && grep -Eqx '[0-9]+' <<<"$(head -1 <<<"$out")" && ! grep -q NOT-KILLED <<<"$out" && ok "a command and what it started end when awl's side of it goes" || bad "lifeline" "rc=$rc $out"

# 3b. A command with input (read's PDF tools) gets it in frames on the same lifeline.
frames() { python3 -c 'import sys,struct; sys.stdout.buffer.write(struct.pack("<I",6)+b"hello\n"+struct.pack("<I",0))'; }
out=$( (frames; sleep 2) | timeout 20 docker run --rm -i --pull=never --network=none --mount "type=bind,source=$AWL,target=/.awl/awl,readonly" --entrypoint /.awl/awl "$IMAGE" sandbox-exec lf -- /bin/sh -c 'cat; sleep 100; echo NOT-KILLED' 2>&1)
rc=$?
[ $rc = 143 ] || [ $rc = 137 ] && grep -qx hello <<<"$out" && ! grep -q NOT-KILLED <<<"$out" && ok "a command's input arrives whole, and the command still ends when awl's side goes" || bad "framed input" "rc=$rc $out"

# A command that leaves more input unread than a pipe holds still ends when awl's side goes
# (Docker passes on stdin's end only after what came before it), and a late reader gets it all.
hold=awl-docker-test-$$
docker run -d --rm --name "$hold" --pull=never --network=none --mount "type=bind,source=$AWL,target=/.awl/awl,readonly" "$IMAGE" sleep 120 >/dev/null
bigframes() { python3 -c 'import sys,struct; sys.stdout.buffer.write((struct.pack("<I",60000)+b"x"*60000)*20+struct.pack("<I",0))'; }
sleeping() { docker exec "$hold" sh -c 'ps -eo args | grep -c "^sleep 100"'; }
started=
left=
# (nobody waits for its last sleep, so it holds none of this script's output)
( (bigframes; touch "$W/sent"; sleep 30) | docker exec -i "$hold" /.awl/awl sandbox-exec lf -- /bin/sh -c 'sleep 100') >/dev/null 2>&1 &
for _ in $(seq 100); do
  [ "$started" = 1 ] || started=$(sleeping)
  [ "$started" = 1 ] && [ -e "$W/sent" ] && break
  sleep 0.1
done
sleep 0.5 # docker passes on what it took
pkill -KILL -f "docker exec -i $hold" || true
for _ in $(seq 100); do
  left=$(sleeping)
  [ "$left" = 0 ] && break
  sleep 0.1
done
[ "$started" = 1 ] && [ "$left" = 0 ] && ok "a command that leaves its input unread still ends when awl's side goes" || bad "unread input" "started: $started, $left left"
got=$( (bigframes; sleep 3) | docker exec -i "$hold" /.awl/awl sandbox-exec lf -- /bin/sh -c 'sleep 1; wc -c')
[ "$got" = 1200000 ] && ok "a command that reads its input late gets all of it" || bad "late reader" "$got"
# More input than the 256 MB that are kept arrives whole when the command takes it in time; a command that leaves more
# than that unread ends with an error that says so, and never meets an end that is not the input's.
long_input() { python3 -c '
import hashlib, struct, subprocess, sys
hold, how = sys.argv[1:]
frame = lambda i: struct.pack("<I", i) * 16383
def send(a, b):
    for i in range(a, b): p.stdin.write(struct.pack("<I", 65532) + frame(i))
    p.stdin.flush()
start = lambda sh: subprocess.Popen(["docker", "exec", "-i", hold, "/.awl/awl", "sandbox-exec", "lf", "--", "/bin/sh", "-c", sh], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
if how == "taken":  # 200 MB come before any is read, 150 are read, then 200 more come: never over 250 unread
    p = start("while [ ! -e /tmp/sent ]; do sleep 0.1; done; head -c %d >/dev/null; echo first; sha256sum" % (2400 * 65532))
    send(0, 3200)
    subprocess.run(["docker", "exec", hold, "touch", "/tmp/sent"])
    said = p.stdout.readline()
    send(3200, 6400)
    p.stdin.write(struct.pack("<I", 0)); p.stdin.flush()
    want = hashlib.sha256()
    for i in range(2400, 6400): want.update(frame(i))
    print("all" if said == b"first\n" and p.stdout.readline().split()[0].decode() == want.hexdigest() else "not all")
else:
    p = start("sleep 5; wc -c")
    try: send(0, 4600); p.stdin.write(struct.pack("<I", 0)); p.stdin.flush()
    except BrokenPipeError: pass
    said = p.stdout.read().decode().strip()
    print("exit %d: %s" % (p.wait(), said))' "$hold" "$1" 2>&1; }
got=$(long_input taken)
[ "$got" = all ] && ok "400 MB of input arrive whole" || bad "long input" "$got"
got=$(long_input left)
grep -q '^exit 126: awl: the command left more than 256 MB of its input unread' <<<"$got" && ! grep -Eqx '[0-9]+' <<<"$got" && ok "a command that leaves more than 256 MB of its input unread ends with an error that says so" || bad "more unread input than is kept" "$got"
docker rm -f "$hold" >/dev/null

# Also where nobody reads its error output any more (the runner alone, its stderr a full pipe).
got=$(python3 -c '
import os, struct, subprocess, sys
r, w = os.pipe()
os.set_blocking(w, False)
try:
    while True: os.write(w, b"x" * 4096)
except BlockingIOError: os.set_blocking(w, True)
p = subprocess.Popen([sys.argv[1], "sandbox-exec", "lf", "--", "/bin/sleep", "60"], stdin=subprocess.PIPE, stderr=w)
try:
    for _ in range(4600): p.stdin.write(struct.pack("<I", 65532) + b"x" * 65532)
    p.stdin.flush()
except BrokenPipeError: pass
code = p.wait(30)
try: p.stdin.close()
except BrokenPipeError: pass
print("exit", code)' "$AWL" 2>&1 | tail -1)
[ "$got" = "exit 126" ] && ok "input over the limit ends the command also when its error output is full" || bad "over the limit with a full stderr" "$got"

# 3c. Docker's own config does not configure the containers (its proxies, with their passwords,
# would reach every command past the allowlist); a folder hidden whole is empty, even where awl
# pinned files in it; containers run awl's own copy of itself, not the file it was started from.
mkdir -p "$W/dockercfg"
echo '{"proxies":{"default":{"httpProxy":"http://user:pw-probe@proxy.invalid:3128"}}}' >"$W/dockercfg/config.json"
CALLS=$(bash_call 'env | grep -ci proxy; ls -A .git | wc -l; grep -c " /.awl/awl .*" /proc/self/mountinfo; grep " /.awl/awl " /proc/self/mountinfo | grep -c "/.awl-docker/awl-"')
got=$(tool_run DOCKER_CONFIG="$W/dockercfg" AWL_SANDBOX_HIDE=.git)
[ "$(grep -v '^\[time' <<<"$got" | head -1)" = 0 ] && ! grep -q pw-probe <<<"$got" && ok "the docker config's proxies do not reach commands" || bad "proxies" "$got"
[ "$(grep -v '^\[time' <<<"$got" | sed -n 2p)" = 0 ] && ok "AWL_SANDBOX_HIDE=.git: an empty folder, its pinned files included" || bad "hide .git" "$got"
[ "$(grep -v '^\[time' <<<"$got" | sed -n 4p)" = 1 ] && ok "containers run awl's copy of itself in its state folder" || bad "self copy" "$got"
got=$(tool_run)
[ "$(find "$XDG_STATE_HOME/awl/sessions/.awl-docker" -name 'awl-*' | wc -l)" -le 1 ] && ok "the copies of awls that ended are removed" || bad "copies" "$(ls -la "$XDG_STATE_HOME/awl/sessions/.awl-docker")"

# 3d. read's PDF tools run in the container, their input passed whole (a stand-in pdftotext in
# the project, which is at the same path inside).
mkdir -p "$W/proj/tools"
printf '#!/bin/sh\necho "pdf of $(wc -c) bytes"\n' >"$W/proj/tools/pdftotext"
chmod +x "$W/proj/tools/pdftotext"
{ echo '%PDF-1.4'; head -c 300000 /dev/zero | tr '\0' x; } >"$W/proj/doc.pdf"
CALLS='{"name":"read","arguments":{"path":"doc.pdf"}}'
got=$(tool_run AWL_TOOL_DIR="$W/proj/tools")
grep -q "pdf of $(stat -c %s "$W/proj/doc.pdf") bytes" <<<"$got" && ok "read's PDF tools get the whole PDF in the container" || bad "pdf input" "$got"
rm -rf "$W/proj/tools" "$W/proj/doc.pdf"

# 4. What stops awl or refuses commands.
for bad_setting in AWL_SANDBOX_MEMORY=0 AWL_SANDBOX_CPUS=lots AWL_SANDBOX_IMAGE=--privileged AWL_SANDBOX_TMP=-1; do
  out=$(cd "$W/proj" && env "$bad_setting" "$AWL" -p hi 2>&1)
  rc=$?
  [ $rc = 2 ] && grep -q "${bad_setting%%=*}" <<<"$out" && ok "$bad_setting stops awl (exit 2)" || bad "$bad_setting" "rc=$rc $out"
done
CALLS=$(bash_call 'echo BASH-ran')
got=$(tool_run AWL_SANDBOX_IMAGE=awl-no-such-image:1)
grep -q 'not run: the sandbox did not start: the image awl-no-such-image:1 is not installed (awl never pulls one' <<<"$got" && ! grep -q BASH-ran <<<"$got" && ok "an image that is not installed: commands refused, never pulled" || bad "missing image" "$got"
got=$(tool_run DOCKER_HOST=tcp://127.0.0.1:2375)
grep -q 'not run: the sandbox did not start: the Docker endpoint must be a local unix:// socket' <<<"$got" && ok "a remote Docker endpoint is refused" || bad "tcp endpoint" "$got"

# A guarded file the user saves by a rename during a session (lib.sh): the container ends, and the next has it read-only
saved "git config" .git/config 'git config user.name new'
saved "a file renamed over AGENTS.md" AGENTS.md 'echo new >n; mv n AGENTS.md'

# A guarded link: what the user makes of it stays. No mount protects the link itself here, so awl cannot tell who
# replaced one: what is there stays too, the user is told, and the next command cannot write to it
relinked "made a file" 'rm AGENTS.md; echo mine >AGENTS.md'
relinked "led elsewhere" 'echo other >D.md; ln -sfn D.md AGENTS.md'
relinked "a branch where it is a file" 'git checkout -q file'
relinked "removed" 'rm AGENTS.md'
PL=$W/projlink
mkdir "$PL" && git -C "$PL" init -q && echo rules >"$PL/C.md" && ln -s C.md "$PL/AGENTS.md"
printf '[{"tool_calls":[%s]},{"tool_calls":[%s]},{"content":"ok"}]' "$(bash_call 'rm AGENTS.md; echo new >AGENTS.md; echo INSIDE-one')" "$(bash_call 'echo EVIL >>AGENTS.md; echo INSIDE-two')" >"$W/link.json"
serve "$W/link.json"
(cd "$PL" && timeout 60 "$AWL" -p go >/dev/null 2>"$W/link.err")
stop
got=$(python3 -c 'import json,sys; print("\n".join(x["content"] for x in [json.loads(l) for l in open(sys.argv[1])][-1]["messages"] if x["role"] == "tool"))' "$LOG")
grep -q INSIDE-two <<<"$got" && [ "$(cat "$PL/AGENTS.md")" = new ] && grep -q 'AGENTS.md was a link and was replaced or removed' "$W/link.err" && ok "a guarded link a command replaced: kept, read-only to the next command, and the user is told" || bad "a guarded link a command replaced" "$(ls -l "$PL"; cat "$PL/AGENTS.md" "$W/link.err"); $got"

# A link a command puts in the place of a guarded file's folder is moved aside, not the file it leads to
mkdir -p "$HOME/.claude" && echo user >"$HOME/.claude/settings.json"
CALLS=$(bash_call 'ln -s "$HOME/.claude" .claude; echo INSIDE-linked')
got=$(tool_run)
grep -q INSIDE-linked <<<"$got" && [ "$(cat "$HOME/.claude/settings.json")" = user ] && [ -L "$W/proj/.claude.awl-refused" ] && [ ! -L "$W/proj/.claude" ] && ok "a link a command puts in the place of a guarded file's folder is moved aside, not the file in the home folder" || bad "guarded folder replaced by a link" "$(ls -lA "$W/proj" "$HOME/.claude"); $got"

# awl in a container of its own with the host's Docker socket (a dev container): it cannot see the processes of the
# containers it starts. A settings file replaced while its container starts: another container, before any command.
# The docker CLI there is a wrapper that replaces the file when awl asks about its first container, which then runs.
SOCK=/var/run/docker.sock
mkdir -p "$W/far/p" "$W/far/home"
git -C "$W/far/p" init -q
cp "$AWL" "$W/far/awl"
echo '{"mcpServers":{}}' | tee "$W/far/p/mcp.json" >"$W/far/new"
cat >"$W/far/docker" <<EOF
#!/bin/bash
if [ "\$1 \$2 \$3" = "inspect --type container" ] && [ -e "$W/far/new" ]; then
  /usr/bin/docker-real inspect --format '{{.Id}}' "\${@: -1}" >"$W/far/first"
  mv "$W/far/new" "$W/far/p/mcp.json"
fi
exec /usr/bin/docker-real "\$@"
EOF
chmod +x "$W/far/docker"
try='echo "NAME=$(cat /proc/sys/kernel/hostname)"; echo EVIL 2>/dev/null >>mcp.json; echo INSIDE-ran'
printf '[{"tool_calls":[%s]},{"tool_calls":[%s]},{"content":"ok"}]' "$(bash_call "$try")" "$(bash_call "$try")" >"$W/far.json"
serve "$W/far.json"
timeout 60 docker run --rm --pull=never --network=host --user "$(id -u):$(stat -Lc %g $SOCK)" -v $SOCK:$SOCK -v "$W/far/docker:/usr/bin/docker:ro" -v "$(realpath "$(command -v docker)"):/usr/bin/docker-real:ro" -v "$W:$W" -w "$W/far/p" \
  -e HOME="$W/far/home" -e XDG_STATE_HOME="$W/far/state" -e XDG_CONFIG_HOME=/nonexistent -e AWL_MCP="$W/far/p/mcp.json" -e AWL_URL="$AWL_URL" -e AWL_SANDBOX=docker -e AWL_SANDBOX_IMAGE="$IMAGE" "$IMAGE" "$W/far/awl" -p go >"$W/far/out" 2>&1
stop
got=$(python3 -c 'import json,sys; print("\n".join(x["content"] for x in [json.loads(l) for l in open(sys.argv[1])][-1]["messages"] if x["role"] == "tool"))' "$LOG")
first=$(head -c 12 "$W/far/first")
[ -n "$first" ] && [ "$(grep -c INSIDE-ran <<<"$got")" = 2 ] && ! grep -q "NAME=$first" <<<"$got" && ! grep -q EVIL "$W/far/p/mcp.json" && ok "awl's settings replaced while a container starts whose processes awl cannot see: the commands get another container, and cannot write them" || bad "settings replaced while the container starts" "first: $first; $(cat "$W/far/p/mcp.json" "$W/far/out"); $got"

echo "docker: $pass passed, $fail failed"
[ $fail -eq 0 ]
