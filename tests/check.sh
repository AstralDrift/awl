#!/bin/sh
# Budget gate. Usage: tests/check.sh [path/to/awl]
set -eu
B=${1:-zig-out/bin/awl}
fail() { echo "CHECK FAIL: $*"; exit 1; }
ok() { echo "ok  $*"; }

size=$(stat -c %s "$B")
budget=1094000 # release builds; raise it in the commit that earns the bytes (860000 -> 904000: #57-#66 merged, release x86_64 888192 B; 904000 -> 910000: #87, a per-call agy model, 903704 -> 907568 B; 910000 -> 926000: read on images and PDFs (#89), 907528 -> 922864 B; 926000 -> 952000: /undo of what commands changed (shadow git in its own sandbox, per-command trees, safety fixes), merged over #89: 922864 -> 948008 B; 952000 -> 956000: background jobs and agents tell the model when done, background subagents (#94), 950424 -> 954792 B; 956000 -> 988000: MCP client over stdio (config, JSON-RPC, approval, /mcp; what a server loads kept from where commands write; its session folder pinned, the config hidden, #! interpreters checked), merged over #94: 954792 -> 985600 B; 988000 -> 990000: no MCP through a link of yours, replaced links seen by a later session, AWL_MCP's folder pinned, #!/usr/bin/env /path checked, 986432 -> 989536 B; 990000 -> 994000: the MCP config hidden with its folder, the watch file read whole, no config folder pinned in /tmp or a cache, 989984 -> 991768 B, with 2 KB over it as CI builds about 250 B bigger than a local build: 990232 vs 989984 B at 218a1ac; 994000 -> 996000: no-think requests and llama.cpp's Qwen4 template (effort resent once without, template 500 not retried, effort checked at the boundary), merged over MCP: 991768 -> 993464 B; 996000 -> 998000: the reset note carries progress (files commands changed, the last progress text), merged over #98: 993464 -> 995128 B; on the AWL_SANDBOX_HIDE branch, its budgets over 994000: 994000 -> 1000000: AWL_SANDBOX_HIDE (masks, pins, a restart when a hidden path changes, the file tools' refusal), 991968 -> 997592 B; 1000000 -> 1006000: AWL_SANDBOX_HIDE fails closed (links and hard links stop commands, an unusable entry stops awl), an inotify watcher ends the sandbox when a hidden path changes, hidden instructions not loaded, git tracking warned, 997592 -> 1003984 B; 1006000 -> 1008000: AWL_SANDBOX_HIDE accepts the user's own links (where they lead hidden), names every problem, says when the watcher stopped the sandbox, fails closed without a watcher, 1003984 -> 1006184 B; 1008000 -> 1010000: AWL_SANDBOX_HIDE pins the folders above a hidden path not there yet, refuses a link with ".." on the way, 1007088 -> 1008472 B; 1010000 kept: folders above a link on the way pinned, a hidden link to nothing outside the project followed, 1008472 -> 1008576 B; 998000 -> 1014000: AWL_SANDBOX_HIDE merged over #98 and #99, its lists and messages mapped only when the setting is set (the 4 MB panic check), 995128 -> 1011928 B; 1014000 kept: AWL_SANDBOX_HIDE only in the project (one path for every entry, shorter messages), 1011928 -> 1011088 B; 1014000 kept: every hidden path there at the start, a hidden folder walked for links and hard links, a gone path stops commands, its messages written without format code, 1011088 -> 1011712 B; 1014000 kept: git's list of hidden paths read to its end, 1011792 -> 1011944 B; 1014000 -> 1036000: AWL_SANDBOX=docker (a Docker container with the bubblewrap sandbox's mounts, its limits checked, awl as the container's entrypoint and each command's runner), release 1011944 -> 1032800 B; 1036000 -> 1042000: its review fixes (an empty docker config of awl's own, a copy of awl to run, hidden folders empty, the user's tmpfs, a command's input framed on the lifeline, the container's init killed), 1032800 -> 1039272 B, merged over #101: 1040160 B; 1042000 -> 1044000: its second review's fixes (only the container's own init killed, a command's input kept until read), merged over #102: 1040160 -> 1042024 B; 1044000 -> 1045000: the terminal put back on SIGTERM, SIGHUP and SIGQUIT, more keys redacted and kept whole at output cuts, CRLF kept by a one-line edit, 1013872 -> 1015568 B before #103 and #105 (+1696 B), over main's 1042624 B; 1045000 -> 1048000: listed host sockets hidden, shared caches read-only, mise configs guarded and their folders pinned, 1042024 -> 1045224 B over #103 (+3200 B), over main's 1044232 B; 1048000 -> 1052000: output a command left running with & is kept (#107), bash output cut on whole lines with line numbers, progress frames collapsed, a key cut at a cut dropped (#110), 1047288 -> 1051064 B; 1052000 -> 1059000: an edit shows the changed lines (#108), other harnesses' argument names, the parameters in an invalid call's result (#109), merged over #123: 1051064 -> 1057520 B; 1059000 -> 1072000: AWL_PLAN, bash's `then` steps run while their guards hold (HarnessMinusMinus), with six reviews' fixes, merged as #126: CI release 1057520 -> 1071144 B; 1072000 -> 1074000: an empty reply asked for again twice, a third fails the run (#143), CI release 1071144 -> 1072144 B; 1074000 -> 1082000: a tool call written as text is asked for again, not taken as the answer (#133), with five reviews' fixes, merged over #143 and #144: release x86_64 1079288 B; 1082000 -> 1086000: a reply stuck repeating itself is stopped and the model told to go on (#133, AWL_REPEAT), release x86_64 1079264 -> 1081760 B; 1086000 -> 1090000: AWL_DEADLINE and --deadline (#115), release x86_64 1084928 -> 1087552 B over #157; 1090000 -> 1094000: AWL_DEADLINE merged over #159, release x86_64 1090928 B)
echo "    size $size B (release: budget $budget B)"

# Source rules ('== {}', test imports) moved to tests/lint.sh (zig build lint).

file "$B" | grep -q 'statically linked' || fail "not static"
ok "static"

# Release builds (stripped) panic through shortPanic: one line, exit 134, no stack trace, so
# unwind tables would be dead bytes. A Debug build keeps them for std's full panic trace, and
# neither check applies to it. A core is unwound with the .debug file `zig build release` writes
# beside the binary: it must be the same link.
if file "$B" | grep -q 'not stripped'; then
  echo "skip unwind tables, short panic and size (Debug build)"
else
  [ "$size" -le $budget ] || fail "release binary is $size B, over the $budget B budget in tests/check.sh"
  ok "release binary within the $budget B budget"
  # A program header, not a section: the shipped awl-linux-* file has no section headers.
  if command -v readelf >/dev/null; then
    ! readelf -lW "$B" | grep -q GNU_EH_FRAME || fail "unwind tables (PT_GNU_EH_FRAME) in a release binary"
    ok "no unwind tables"
  else
    [ "${CI:-}" = true ] && fail "no readelf: the unwind-table and build-id checks cannot run"
    echo "skip unwind tables (no readelf)"
  fi
  case $(basename "$B") in awl-linux-*)
    D=$B.debug
    [ -f "$D" ] || fail "no $D beside a release binary"
    # The shipped file is the .debug file's first $size bytes, but for the section header
    # fields (e_shoff at 40, e_shnum and e_shstrndx at 60).
    cmp -s -n 40 "$B" "$D" && cmp -s -i 48 -n 12 "$B" "$D" && cmp -s -i 64 -n $((size - 64)) "$B" "$D" ||
      fail "$D is not the link $B was cut from"
    if command -v readelf >/dev/null; then
      readelf -SW "$D" | grep -q ' \.debug_frame ' && readelf -SW "$D" | grep -q ' \.symtab ' ||
        fail "$D has no .debug_frame or .symtab"
    fi
    ok "$(basename "$D") is the same link, with symbols and .debug_frame"
    # gdb matches a core to its .debug by this id; it hashes only the shipped bytes, which
    # are the same on every machine (scripts/strip.zig).
    if command -v readelf >/dev/null; then
      id=$(readelf -n "$B" | sed -n 's/^ *Build ID: //p')
      python3 -c 'import hashlib,sys
b=bytearray(open(sys.argv[1],"rb").read()); i=bytes.fromhex(sys.argv[2]); n=b.find(i,0,4096)
assert len(i)==16 and n>0 and any(i); b[n:n+16]=bytes(16)
sys.exit(hashlib.sha256(b).digest()[:16]!=i)' "$B" "$id" 2>/dev/null ||
        fail "build id '$id' is not the SHA-256 of the shipped bytes"
      ok "build id $id, from the shipped bytes"
    fi
    ;;
  esac
  # Address space for the binary itself (its loadable segments, read from the file) and 512 KB more:
  # less than the arena reserves at start, so the mmap fails and panics. (A fixed 4 MB stopped the
  # kernel from loading a binary near that size at all: exit 139, nothing printed.)
  as_kb=$(python3 -c 'import struct,sys
b=open(sys.argv[1],"rb").read(); o,=struct.unpack_from("<Q",b,32); es,n=struct.unpack_from("<HH",b,54); t=0
for i in range(n):
  q=o+i*es
  if struct.unpack_from("<I",b,q)[0]==1:
    v,=struct.unpack_from("<Q",b,q+16); m,=struct.unpack_from("<Q",b,q+40); t+=((v+m+65535)//65536-v//65536)*65536
print(t//1024+512)' "$B")
  code=0
  msg=$(bash -c 'ulimit -c 0; ulimit -v "$1"; exec "$0" -p hi' "$B" "$as_kb" 2>&1 >/dev/null) || code=$?
  [ "$code" = 134 ] && [ "$msg" = "awl: panic: mmap" ] || fail "release panic under ulimit -v $as_kb: exit $code, stderr '$msg' (want 134, 'awl: panic: mmap')"
  ok "release panic prints one line and exits 134"
fi

idle=$("$B" --idle-rss)
echo "    idle RSS ${idle} KB (reported, not checked)"

if command -v hyperfine >/dev/null; then
  j=$(mktemp)
  hyperfine -N -w 20 -r 200 --export-json "$j" "$B --version" >/dev/null 2>&1
  ms=$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["results"][0]; print(round(r["summary"]["time_wall_clock"]["mean"]*1000 if "summary" in r else r["mean"]*1000,3))' "$j")
  python3 -c "import sys; sys.exit(0 if $ms <= 3 else 1)" || fail "startup ${ms} ms > 3 ms"
  ok "startup ${ms} ms"
  # The whole start but the network (--idle-rss: settings, sandbox, system prompt, skills), where
  # the version flag above stops before any of it. An empty HOME outside any repository, so the
  # figure is the binary's, not this machine's skills.
  e=$(mktemp -d)
  a=$(realpath "$B")
  (cd "$e" && HOME=$e hyperfine -N -w 20 -r 200 --export-json "$j" "$a --idle-rss" >/dev/null 2>&1)
  ms=$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["results"][0]; print(round(r["summary"]["time_wall_clock"]["mean"]*1000 if "summary" in r else r["mean"]*1000,3))' "$j")
  rm -rf "$e" "$j"
  python3 -c "import sys; sys.exit(0 if $ms <= 5 else 1)" || fail "full start ${ms} ms > 5 ms"
  ok "full start without the network ${ms} ms"
else
  [ "${CI:-}" = true ] && fail "no hyperfine: the startup budget cannot be checked"
  echo "skip startup (no hyperfine)"
fi

if [ -x tests/peak.sh ]; then
  peak=$(tests/peak.sh "$B")
  [ "$peak" -le 8192 ] || fail "peak RSS ${peak} KB > 8 MB"
  ok "peak RSS ${peak} KB (50-turn scripted session)"
fi
echo "CHECK PASS"
