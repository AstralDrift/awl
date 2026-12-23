#!/bin/sh
# Print the checksums that the differential tests of the Blood port assert (the `zig 0.16: ...`
# tests in src/zig_diff_tests.blood, utf8_tests, width_tests, fmt_tests): what Zig's std and awl's
# own Zig functions give for the inputs those tests walk. Run it again when screen.zig's `cells`
# table or ui.zig's text functions change, and put the new numbers into the tests.
#
#   scripts/zigref.sh                 every family, ReleaseSmall (as awl ships)
#   scripts/zigref.sh --debug         the same in Debug: the family `width` panics there (std.unicode
#                                     asserts what ui.step does at a text cut inside a character);
#                                     every other family must print the same number as ReleaseSmall
#   scripts/zigref.sh FAMILY [t]      one family of ref.zig; `t`: every folded value, for a diff
#
# Needs zig 0.16 and python3. Works from the home tree and from a portbox.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
src=$root/src
[ ! -f "$root/.portbox" ] || src=$(cat "$root/.portbox")/src
mode=-OReleaseSmall
if [ "${1:-}" = --debug ]; then mode=-ODebug; shift; fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/zigref.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cp "$root/scripts/zigref-ref.zig" "$tmp/ref.zig"
cp "$root/scripts/zigref-ffmt.zig" "$tmp/ffmt.zig"
python3 - "$src" "$tmp/extract.zig" <<'PY'
import re, sys
src, out = sys.argv[1], sys.argv[2]
ui = open(src + '/ui.zig').read()
sc = open(src + '/screen.zig').read()
def fn(text, name):
    m = re.search(r'^(pub )?fn ' + name + r'\(', text, re.M)
    a = m.start(); b = text.index('\n}\n', a) + 3
    t = text[a:b]
    return t if t.startswith('pub ') else 'pub ' + t
o = 'const std = @import("std");\npub const screen = struct {\n' + fn(sc, 'cells') + '};\n'
for n in ['rowEnd', 'cellsOf', 'clipCells', 'step', 'plainText', 'escapeEnd', 'plainAscii', 'invisible']:
    o += fn(ui, n)
o += fn(sc, 'escEnd')
open(out, 'w').write(o)
PY
cd "$tmp"
zig build-exe $mode ref.zig
if [ $# -gt 0 ]; then ./ref "$@" 2>&1; exit 0; fi
zig build-exe $mode ffmt.zig
./ffmt 2>&1
./ref 2>&1 || true
