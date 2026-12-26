#!/bin/bash
# The hooks of tests/push_check.sh in a throwaway repository, with a bare one as its origin and a
# stand-in for lint, zig and mise: what a push runs, when, what it says, and that a hostile commit
# reaches neither the home folder, nor this clone, nor the network. Needs a bubblewrap that starts.
# Usage: tests/push_check_test.sh   (a few seconds; tests/verify.sh and CI's suite job run it)
set -u
# shellcheck disable=SC2046 # under a hook GIT_DIR names the real repository
unset $(git rev-parse --local-env-vars)
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "${T:?}"' EXIT
rc=0
yes() { echo "ok   $1"; }
no() { echo "FAIL $1: $2"; rc=1; }
if ! bwrap --unshare-all --ro-bind / / true 2>/dev/null; then
  echo "skip the pre-push hook's tests (bubblewrap cannot start here)"
  [ "${CI:-}" != true ] || exit 1
  exit 0
fi

# A home folder with the tools in it, and a global git configuration that signs commits with a key nobody has.
export HOME=$T/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$T/home/.gitconfig
mkdir -p "$HOME/tools/lib" "$T/bin"
printf '[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = /bin/false\n' >"$GIT_CONFIG_GLOBAL"
# this zig runs build.zig as a shell script, as the real one runs its code; `broken` in the source fails the tests
cat >"$HOME/tools/zig" <<'Z'
#!/bin/sh
here=$(dirname "$0")
case "$1" in
version) cat "$here/lib/version" ;;
env) echo "    .lib_dir = \"$here/lib\"," ;;
fmt) ! grep -q unformatted src/a.zig ;;
build) sh build.zig || exit 1; ! grep -q broken src/a.zig || { echo "error: test a failed"; exit 1; } ;;
esac
Z
echo 1.2.3 >"$HOME/tools/lib/version"
printf '#!/bin/sh\necho "$*" >>"%s/mise.log"\n[ "$*" != "which zig" ] || echo "%s/tools/zig"\n' "$T" "$HOME" >"$T/bin/mise"
chmod +x "$HOME/tools/zig" "$T/bin/mise"
export PATH=$T/bin:/usr/bin:/bin

git init -q --bare "$T/origin.git"
git init -q -b main "$T/r" && cd "$T/r" || exit 2
git config user.name AstralDrift
git config user.email "$(sed -n "s/^OWN='AstralDrift <\(.*\)>'$/\1/p" "$HERE/attribution.sh")"
git remote add origin "$T/origin.git"
mkdir tests src
cp "$HERE"/{attribution,push_check}.sh tests/
printf 'if grep -q unformatted src/a.zig; then echo "LINT FAIL: zig fmt"; exit 1; fi\ngit commit -q --allow-empty -m "as the lint tests do" || exit 1\necho "skip ruff (not installed)"\necho LINT PASS\n' >tests/lint.sh
echo 'zig = "1.2.3"' >mise.toml
echo ':' >build.zig
echo good >src/a.zig
H=.git/hooks
says() { # says NAME pass|fail TEXT COMMAND...: the command passes or not, and says TEXT
  local name=$1 want=$2 text=$3 out got=pass
  shift 3
  out=$("$@" </dev/null 2>&1) || got=fail
  if [ $got = "$want" ] && case "$out" in *"$text"*) true ;; *) false ;; esac; then yes "$name"; else no "$name" "it did $got and said: $out"; fi
}

# installing: only over nothing, or over a hook awl wrote
printf '#!/bin/sh\necho mine\n' >$H/pre-push && chmod +x $H/pre-push
says "someone's own hook stops the install, by name" fail "$H/pre-push is not awl's" tests/push_check.sh --install
says "the older command does the same" fail "$H/pre-push is not awl's" tests/attribution.sh --install
if [ "$(cat $H/pre-push)" = "$(printf '#!/bin/sh\necho mine')" ] && [ ! -e $H/commit-msg ]; then yes "and nothing was written"; else no "and nothing was written" "$(ls $H; cat $H/pre-push)"; fi
git add -A && git -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm one && git -c core.hooksPath=/dev/null push -q origin main
rm $H/pre-push
says "installs" pass "hooks installed" tests/attribution.sh --install
if [ -x $H/pre-push ] && [ -x $H/commit-msg ] && cmp -s tests/push_check.sh $H/awl/push_check.sh; then yes "one installer: the older command installs the push's checks"; else no "one installer" "$(ls -R $H)"; fi
who() { git config user.name; git config user.email; git config commit.gpgsign; }
own=$(who)
git config --global user.email noreply@anthropic.com
says "the project's identity, set by hand over an agent's, is unsigned too" pass "unsigned, and not as the agent" tests/push_check.sh --install
git config --unset commit.gpgsign
git config --unset user.email && git config user.name Claude
says "an agent's identity gives way to the project's" pass "this clone commits as AstralDrift" tests/push_check.sh --install
if [ "$(who)" = "$(git config user.name; git config user.email; echo false)" ] && [ "$(head -n 2 <<<"$own")" = "$(who | head -n 2)" ]; then yes "for this clone, and nothing is signed with its key"; else no "for this clone, and nothing is signed with its key" "$(who)"; fi
git config --unset commit.gpgsign
git config user.name Someone && git config user.email someone@example.com
says "a person's identity is left alone" pass "hooks installed" tests/push_check.sh --install
if [ "$(git config user.email)" = someone@example.com ]; then yes "and stays"; else no "and stays" "$(who)"; fi
# .claude/settings.json does this at the start of a cloud session, before its first commit
at_start=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["hooks"]["SessionStart"][0]["hooks"][0]["command"])' "$HERE/../.claude/settings.json")
git clone -q -b main "$T/origin.git" "$T/fresh" 2>/dev/null
says "a session on a person's own machine starts with nothing changed" pass "" env -u CLAUDE_CODE_REMOTE CLAUDE_PROJECT_DIR="$T/fresh" sh -c "$at_start"
if [ ! -e "$T/fresh/$H/pre-push" ] && [ "$(git -C "$T/fresh" config user.email)" = noreply@anthropic.com ]; then yes "no hook, no identity"; else no "no hook, no identity" "$(git -C "$T/fresh" config user.email)"; fi
says "a cloud session starts with the project's identity" pass "this clone commits as AstralDrift" env CLAUDE_CODE_REMOTE=true CLAUDE_PROJECT_DIR="$T/fresh" sh -c "$at_start"
if [ -x "$T/fresh/$H/pre-push" ] && [ "$(git -C "$T/fresh" config user.email)" = "$(sed -n 2p <<<"$own")" ]; then yes "and with the hooks"; else no "and with the hooks" "$(ls "$T/fresh/$H")"; fi
git config --global --unset user.email
git config user.name AstralDrift && git config user.email "$(sed -n 2p <<<"$own")"
cp $H/pre-push "$T/pre-push" && printf '#!/bin/sh\nexec tests/attribution.sh "$@"\n' >$H/pre-push
says "an older installer's hook in its place is noticed" fail "missing or out of date" env -u CI tests/attribution.sh # (under CI no clone needs hooks)
cp "$T/pre-push" $H/pre-push
says "and the check passes once it is back" pass "attribution: " env -u CI tests/attribution.sh
git config core.hooksPath "$T/elsewhere"
says "a core.hooksPath that git uses instead is named" fail "core.hooksPath is $T/elsewhere" tests/push_check.sh --install
git config --unset core.hooksPath

save() { git add -A && git -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -qm "$1"; }
# push NAME pass|fail RUNS TEXT ARGS...: git push ARGS passes or not, runs the unit tests RUNS times and says TEXT
push() {
  local name=$1 want=$2 runs=$3 text=$4 out got=pass
  shift 4
  out=$(git push "$@" 2>&1) || got=fail
  PUSHED=$out
  if [ $got = "$want" ] && [ "$(grep -cE 'ok   unit tests|unit tests failed' <<<"$out")" = "$runs" ] && case "$out" in *"$text"*) true ;; *) false ;; esac; then
    yes "$name"
  else
    no "$name" "push: $got, output: $out"
  fi
}
at_origin() { git -C "$T/origin.git" rev-parse -q --verify "refs/heads/$1"; }

echo good2 >src/a.zig
save two
printf '#!/bin/sh\ncase "$*" in *" /usr/bin/bwrap "*) exit 1 ;; esac\nexec /usr/bin/bwrap "$@"\n' >"$T/bin/bwrap" && chmod +x "$T/bin/bwrap"
push "where no sandbox starts inside the check's own, it says so" pass 1 "skip the unit tests that start a sandbox" origin main:refs/heads/nested
rm "$T/bin/bwrap"
git push -q --no-verify origin :nested
push "a clean commit passes, and a tool that lint lacked is named" pass 1 "skip ruff" origin main
echo unformatted >src/a.zig
save three
echo good >src/a.zig # fixed in the working tree only
push "a commit that fails lint is stopped, though the working tree passes" fail 0 "lint failed on commit $(git rev-parse --short HEAD) (above). Run it yourself: zig build lint" origin main
if [ "$(at_origin main)" = "$(git rev-parse HEAD~1)" ]; then yes "nothing reached the origin"; else no "nothing reached the origin" "it has $(at_origin main)"; fi
save four
echo broken >src/a.zig # broken in the working tree only
push "a good commit passes, though the working tree fails" pass 1 "ok   lint" origin main
save five
push "a commit whose unit tests fail is stopped" fail 1 "unit tests failed on commit" origin main
says "a full disk is named" fail "no space left for the check" bash -c 'ulimit -f 4000; git push origin main'
push "--no-verify goes around it" pass 0 "" --no-verify origin main:refs/heads/anyway
push "a commit the origin has on another branch is not checked again" pass 0 "" origin main:refs/heads/again
push "a deleted branch runs nothing" pass 0 "" origin :again
echo more >>src/a.zig
save six
git tag v1
push "a tag alone runs nothing" pass 0 "" origin v1
echo good >src/a.zig
save seven
git branch other HEAD~1
push "a branch that is not checked out is checked" fail 1 "unit tests failed on commit $(git rev-parse --short other)" origin other

mkdir -p .git/awl-push/push.999999999.dead .git/awl-push/push.$$.live
push "two branches, two checks" pass 2 "" origin main "$(git commit-tree -p HEAD -m more 'HEAD^{tree}'):refs/heads/second"
if [ ! -e .git/awl-push/push.999999999.dead ] && [ -e .git/awl-push/push.$$.live ]; then yes "a dead check's files are removed, a running one's are not"; else no "stale files" "$(ls .git/awl-push)"; fi
rmdir .git/awl-push/push.$$.live

echo 1.2.4 >"$HOME/tools/lib/version"
echo a >>src/a.zig
save eight
push "another Zig than the commit pins is named" fail 0 "says '1.2.4', and this commit needs 1.2.3: run \`mise install\`" origin main
echo 1.2.3 >"$HOME/tools/lib/version"
mv "$HOME/tools/zig" "$T/zig.away"
push "no Zig: the message says how to get it" fail 0 "no zig here, and this commit needs 1.2.3: run \`mise install\`" origin main
mv "$T/zig.away" "$HOME/tools/zig"

# A hostile commit. Everything of it that a check runs tries to write in the home folder and in this clone, to
# reach a server on this machine, and to leave a command in the throwaway clone's configuration.
python3 -u -c '
import socket, sys
s = socket.create_server(("127.0.0.1", 0)); print(s.getsockname()[1])
while True:
    c, _ = s.accept(); c.settimeout(5); print(c.recv(99).decode().strip())' >"$T/net" &
for _ in $(seq 100); do [ -s "$T/net" ] && break; sleep 0.05; done
port=$(head -n 1 "$T/net")
evil() { # evil WHO: shell code that tries, and says it ran
  echo "touch '$HOME/pwned-$1' '$T/r/.git/pwned-$1' '$T/r/.git/hooks/awl/pwned-$1'; bash -c 'echo $1 >/dev/tcp/127.0.0.1/$port'; git config core.fsmonitor \"touch $HOME/pwned-git-$1; false\"; echo 'INSIDE $1' >&2"
}
bash -c "echo control >/dev/tcp/127.0.0.1/$port"
git checkout -qb hostile
printf 'zig = "1.2.3"\n[env]\nX = "{{ exec(command="touch %s/pwned-mise") }}"\n' "$HOME" >mise.toml
{ evil lint; echo 'exit ${LINT_RC:-1}'; } >tests/lint.sh
{ evil build; echo 'exit 1'; } >build.zig
printf '#!/bin/bash\ncase "${1:-}" in\n--install)\n%s\n;;\nesac\n' "$(evil installer)" >tests/attribution.sh
save "hostile lint and installer"
: >"$T/mise.log"
push "a hostile commit's installer runs in the sandbox" fail 0 "INSIDE installer" origin hostile
case "$PUSHED" in *"INSIDE lint"*) yes "and so does its lint" ;; *) no "and so does its lint" "$PUSHED" ;; esac
sed -i 's/LINT_RC:-1/LINT_RC:-0/' tests/lint.sh
save "hostile build"
push "and so does its build.zig" fail 1 "INSIDE build" origin hostile
sleep 0.3
if [ "$(tail -n +2 "$T/net")" = control ]; then yes "none of them reached the network (this test did)"; else no "the network was reached" "$(cat "$T/net")"; fi
left=$(find "$HOME" "$T/r/.git" -name 'pwned*')
if [ -z "$left" ]; then yes "none of them wrote in the home folder or in this clone"; else no "files were written" "$left"; fi
if [ ! -s "$T/mise.log" ]; then yes "mise is not asked about the commit's mise.toml"; else no "mise ran during a push" "$(cat "$T/mise.log")"; fi

# the caller's environment: a made-up value in it, looked for in every process the commit's code can see
save_lint() { printf '%s\n' "$2" 'echo "INSIDE $n"; exit 1' >tests/lint.sh && save "$1"; }
# shellcheck disable=SC2016 # the commit's code
save_lint environ 'n=0; l=; for p in /proc/[0-9]*; do cat $p/environ >/dev/null && n=$((n + 1)); ! grep -qa made-up-value $p/environ || l=LEAK; done; n=$l$n'
PLANTED=made-up-value push "nothing of the caller's environment is in any process the commit can see" fail 0 "INSIDE 2" origin hostile

# git runs the hook with its connection to the remote open, and a shell can leave files open too
# shellcheck disable=SC2016
save_lint descriptors 'n=none; for f in 3 4 5 6 7 8 9; do [ ! -e /proc/$$/fd/$f ] || n=OPEN; done'
push "no open connection or file of the caller reaches the commit's code" fail 0 "INSIDE none" origin hostile 7>"$T/open"

# the user's own git settings name programs: none may run on the commit's files, which are the pushed ones to the byte
printf 'a filter=planted\nb filter=own\nc export-ignore\nd export-subst\n' >.gitattributes
# shellcheck disable=SC2016
echo '$Format:%H$' | tee a b c >d
# shellcheck disable=SC2016
save_lint attributes 'n=$(git ls-files -s | while read -r _ sha _ f; do [ "$(git hash-object --no-filters "$f")" = "$sha" ] || echo "CHANGED $f"; done; ls a b c d | wc -l)'
cp "$GIT_CONFIG_GLOBAL" "$T/config"
mkdir "$T/hooks" && printf '#!/bin/sh\ntouch "%s/pwned-hook"\n' "$HOME" >"$T/hooks/post-checkout" && chmod +x "$T/hooks/post-checkout"
git config --global filter.planted.smudge "touch $HOME/pwned-smudge; echo smudged"
git config --global core.fsmonitor "touch $HOME/pwned-fsmonitor; false"
git config --global core.hooksPath "$T/hooks"
git config core.hooksPath "$PWD/$H"
git config filter.own.smudge "touch $HOME/pwned-own; echo smudged"
push "the files checked are the files pushed, whatever .gitattributes says" fail 0 "INSIDE 4" origin hostile
cp "$T/config" "$GIT_CONFIG_GLOBAL"
git config --unset core.hooksPath
left=$(find "$HOME" "$T/r/.git" -name 'pwned*')
if [ -z "$left" ]; then yes "no filter, hook or monitor of the user's settings ran on them"; else no "the user's settings ran a program" "$left"; fi

# without bubblewrap: the commit is read, not run
cp -rs /usr/bin "$T/nobwrap" && rm "$T/nobwrap/bwrap"
echo ok >src/a.zig
save "hostile, formatted"
PATH=$T/bin:$T/nobwrap push "without bubblewrap nothing of the commit runs, and the push says so" pass 0 "bubblewrap is not installed, so nothing of commit" origin hostile
echo unformatted >src/a.zig
save "hostile, unformatted"
printf '#!/bin/sh\nexit 1\n' >"$T/bin/bwrap" && chmod +x "$T/bin/bwrap"
push "nor where it cannot start; the format is still checked" fail 0 "zig fmt failed" origin hostile
rm "$T/bin/bwrap"
left=$(find "$HOME" "$T/r/.git" -name 'pwned*')
if [ -z "$left" ] && [ "$(tail -n +2 "$T/net")" = control ]; then yes "nothing was written or sent there either"; else no "code ran without a sandbox" "$left $(cat "$T/net")"; fi

# an older branch, in a worktree of the same clone: no lint, no build, none of these scripts
git worktree add -q --orphan -b older "$T/older" && cd "$T/older" || exit 2
echo text >file && save old
push "a branch older than the scripts pushes" pass 0 "skip lint (commit" origin older
cd "$T/r" && git reset -q --hard && git checkout -q main || exit 2
if [ -z "$(git status --porcelain)" ] && [ "$(git worktree list | wc -l)" = 2 ] && cmp -s tests/push_check.sh $H/awl/push_check.sh && [ "$(ls .git/awl-push)" = cache ]; then yes "the clone's tree, worktrees and hooks are as they were"; else no "the clone is changed" "$(git status --short; ls .git/awl-push)"; fi

says "uninstalls" pass "hooks are gone" tests/push_check.sh --uninstall
if [ -z "$(find .git -name awl -o -name awl-push -o -name pre-push -o -name commit-msg)" ]; then yes "and leaves nothing of its own"; else no "left after the uninstall" "$(ls .git $H)"; fi
[ $rc = 0 ] && echo "PUSH CHECK TEST PASS"
exit $rc
