#!/bin/sh
# Budget gate. Usage: tests/check.sh [path/to/awl]
set -eu
HERE=$(dirname "$0")
B=${1:-zig-out/bin/awl}
fail() { echo "CHECK FAIL: $*"; exit 1; }
ok() { echo "ok  $*"; }

size=$(stat -c %s "$B")
# Size is reported, not gated: a small binary is the aim, and a feature that earns bytes
# must not fail the build. Startup and peak RSS stay gates.
echo "    size $size B (reported, not checked)"

# Source rules ('== {}', test imports) moved to tests/lint.sh (zig build lint).

file "$B" | grep -q 'statically linked' || fail "not static"
ok "static"

# Release builds (stripped) panic through shortPanic: one line, exit 134, no stack trace, so
# unwind tables would be dead bytes. A Debug build keeps them for std's full panic trace, and
# neither check applies to it. A core is unwound with the .debug file `zig build release` writes
# beside the binary: it must be the same link.
if file "$B" | grep -q 'not stripped'; then
  echo "skip unwind tables and short panic (Debug build)"
else
  grep -q 'integer overflow' "$B" || fail "no runtime checks in a release binary (build.zig: ReleaseSafe)"
  ok "runtime checks"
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

peak=$(bash "$HERE/peak.sh" "$B") && [ -n "$peak" ] || fail "no number from tests/peak.sh: the peak RSS is not checked"
[ "$peak" -le 8192 ] || fail "peak RSS ${peak} KB > 8 MB"
ok "peak RSS ${peak} KB (50-turn scripted session)"
echo "CHECK PASS"
