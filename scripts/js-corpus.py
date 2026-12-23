#!/usr/bin/env python3
"""Make src/js_corpus_tests.blood: what Zig 0.16's std.json says of a corpus of nasty texts.

    scripts/js-corpus.py [N]        (from the package root; needs zig 0.16; N texts, default 1200)

It writes the corpus as a Zig file beside copies of scripts/js-ref.zig and src/jint.zig in a
temporary folder, runs `zig run js-ref.zig` there, and writes each text (in hex) with the line Zig
printed for it into src/js_corpus_tests.blood. The tests there make the same line with awl.js
(`dump` in src/js_tests.blood) and compare. Two sections of a line are shortened here, as `dump`
does: `W:=` when encodeJsonString escaped nothing, `U:=` when escape_unicode changed nothing more.
The corpus is the same at every run (a fixed seed).
"""
import os, random, subprocess, sys, tempfile

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
home = open(os.path.join(root, ".portbox")).read().strip() if os.path.exists(os.path.join(root, ".portbox")) else root
N = int(sys.argv[1]) if len(sys.argv) > 1 else 1200
rnd = random.Random(20261223)

def b(s):
    return s if isinstance(s, bytes) else s.encode("utf-8")

# The typed struct of js-ref.zig has the fields a n b l o{x,y} s: texts that reach every branch of it.
seeds = [b(x) for x in [
    # whole documents
    '{"a":"x\\ny","n":"7","b":true,"l":["p","q"],"o":{"x":"\\u00e9","y":3.0},"s":[104,105]}',
    '{"a":"","n":null,"b":false,"l":null,"o":{},"s":null}',
    '{"a":"x","n":12,"zz":{"deep":[1,2,{"k":null}]},"b":true}',
    '{"a":"x","a":"y"}', '{"a":"x","n":1,"n":2}', '{"zz":1,"zz":2,"a":"k"}', '{"n":1}', '{}', '{"a":null}',
    '{"a":"x","o":{"x":"1","x":"2"}}', '{"a":"x","o":{"q":1}}', '{"a":"x","o":[]}', '{"a":"x","o":null}',
    '{"a":"x","b":"true"}', '{"a":"x","b":1}', '{"a":"x","b":null}', '{"a":"x","b":tru}', '{"a":"x","b":"a\\qb"}',
    '{"a":"x","b":"\\u00"}', '{"a":"x","b":-}', '{"a":"x","b":[}', '{"a":"x","b":{]}',
    '{"a":"x","l":["a",1]}', '{"a":"x","l":"ab"}', '{"a":"x","l":[]}', '{"a":"x","l":[null]}', '{"a":"x","l":{}}',
    '{"a":"x","n":12.00}', '{"a":"x","n":12.5}', '{"a":"x","n":"12.0"}', '{"a":"x","n":" 12 "}', '{"a":"x","n":-1}',
    '{"a":"x","n":4294967295}', '{"a":"x","n":4294967296}', '{"a":"x","n":1e2}', '{"a":"x","n":true}', '{"a":"x","n":[1]}',
    '{"a":"x","n":"1\\u0032"}', '{"a":"x","n":"+7"}', '{"a":"x","n":"1_0"}', '{"a":"x","n":""}', '{"a":"x","n":"12."}',
    '{"a":"x","o":{"y":255}}', '{"a":"x","o":{"y":256}}', '{"a":"x","o":{"y":"0255.000"}}', '{"a":"x","o":{"y":null,"x":"z"}}',
    '{"a":"x","s":"str"}', '{"a":"x","s":[]}', '{"a":"x","s":[0,255]}', '{"a":"x","s":[256]}', '{"a":"x","s":[-1]}',
    '{"a":"x","s":[1.0,2e0,30e-1,0.4e1]}', '{"a":"x","s":[1.5]}', '{"a":"x","s":["65","0x41"]}', '{"a":"x","s":[true]}',
    '{"a":"x","s":[-0,-0.0,0e9]}', '{"a":"x","s":[1e400]}', '{"a":"x","s":[1e-400]}', '{"a":"x","s":["1e1"," 1"]}',
    '{"a":"x","s":[25.5e1,2550e-1,0.0000255e7]}', '{"a":"x","s":["inf"]}', '{"a":"x","s":["nan"]}', '{"a":"x","s":[1_0]}',
    '{"a":"x","s":["1_0","+5","-0","1.","1.e1",".5","5e"]}', '{"a":"x","s":[[1]]}', '{"a":"x","s":"\\u0041\\n"}',
    '{"\\u0061":"esc key"}', '{"a\\n":"x","a":"y"}', '{"A":"x"}', '{"a" :\t"x"\r\n}', ' {"a":"x"} ', '{"a":"x"} x', '{"a":"x"}{}',
    '{"a":"x",}', '{,"a":"x"}', '{"a":"x" "n":1}', '{"a"}', '{"a":}', '{"a" "x"}', '{a:"x"}', "{'a':'x'}", '{"a":"x"',
    '{"a":"x","zz":', '{"a":"x","zz":[1,2', '{"a":"x","zz":"abc', '{"a":"x","zz":tr', '{"a":"x","zz":1.', '{"a":"x","zz":01}',
    '{"a":[1, 2] , "b" : {"t":[1, 2]} }', '{"zz":{"a":"inner"},"a":"outer"}', '{"a":-3.5,"id":5}', '{"a":"x\\"y"}',
    # arrays and scalars
    '[]', '[ ]', '[[]]', '[1]', '[1,2,3]', '[ "a" ,{"k":[]}, 3 ]', '[1,]', '[,1]', '[1 2]', '[1,,2]', '[', ']', '[}', '{]',
    '[104,105]', '[104, 105.0, "33"]', '["a","b"]', '[null]', '[true,false,null]', '[[[[[[[[[[1]]]]]]]]]]', '[{"a":1},{"a":2}]',
    '"plain"', '""', '"a\\nb"', '"\\"q"', '"q\\""', '"\\\\"', '"\\/"', '"a\\/b\\\\c\\"d"', '"\\b\\f\\n\\r\\t"', '"\\u0000"',
    '"\\u0041"', '"\\u00e9"', '"\\u20ac"', '"\\uFFFF"', '"\\uffff"', '"\\ud7ff"', '"\\ue000"', '"\\ud83d\\ude00"', '"\\uD83D\\uDE00"',
    '"\\ud800"', '"\\udc00"', '"\\udfff"', '"\\ud800\\ud800"', '"\\ud800\\u0041"', '"\\ud800x"', '"\\ud800\\n"', '"\\ud83d\\ude0"',
    '"\\ud83d\\ud', '"\\ud83d\\', '"\\ud83d', '"\\ud83d\\uce00"', '"\\ud83d\\ue000"', '"\\ud83d\\udbff"', '"\\udbff\\udfff"',
    '"\\u"', '"\\u1"', '"\\u12"', '"\\u123"', '"\\u123g"', '"\\uG000"', '"\\x41"', '"\\a"', '"\\', '"\\"', '"abc', '"', '"a\tb"',
    '"a\nb"', '"a\x00b"', '"a\x1fb"', '"\x7f"', 'abc', "'a'", '"a" "b"', '"a",', '"a":1',
    '0', '-0', '1', '-1', '12', '007', '01', '1.0', '1.', '.5', '-.5', '-', '+1', '1e2', '1E2', '1e+2', '1e-2', '1e', '1e+', '1.5e',
    '0e0', '0.0', '-0.0', '0x10', '1_0', '1.0.0', '12.00', '12.5', ' 12 ', '\t12', '12 ', '+7', '-0.00', '00', '0.', '1 2', '1,2',
    '255', '256', '255.0', '255.000', '4294967295', '4294967296', '18446744073709551615', '18446744073709551616',
    '99999999999999999999999999', '1e400', '-1e400', '1.7976931348623157e308', '123456789012345678901234567890.0',
    '12.', '12.e1', ' 12.0 ', '12.0 0', '', ' ', '\n', '\t\r\n ', 'null', 'true', 'false', 'nul', 'tru', 'fals', 'nulll', 'truefalse',
    'null ', ' null', 'NULL', 'True', 'nan', 'inf', 'undefined', '\ufeff{}', '{}\x00', '//c\n1', '/**/1', '1//c', '[1]#',
    # raw non-ASCII and what is not UTF-8
    '"é€😀"', '"\u0080\u07ff\u0800\uffff\U00010000\U0010ffff"', '{"é":"a","a":"é"}',
]]
seeds += [
    b'"\xff"', b'"\xc0\x80"', b'"\xc1\xbf"', b'"\xc2"', b'"\xc2\x41"', b'"\xe0\x80\x80"', b'"\xe0\x9f\xbf"', b'"\xe0\xa0\x80"',
    b'"\xed\x9f\xbf"', b'"\xed\xa0\x80"', b'"\xed\xbf\xbf"', b'"\xee\x80\x80"', b'"\xef\xbf\xbf"', b'"\xf0\x80\x80\x80"',
    b'"\xf0\x8f\xbf\xbf"', b'"\xf0\x90\x80\x80"', b'"\xf4\x8f\xbf\xbf"', b'"\xf4\x90\x80\x80"', b'"\xf5\x80\x80\x80"',
    b'"\xf8\x88\x80\x80\x80"', b'"\x80"', b'"\xbf"', b'"\xe2\x82"', b'"\xe2\x82', b'"\xf0\x9f\x98"', b'"\xf0\x9f\x98',
    b'"\xe2\x82\xac', b'"a\xe2\x82\xac\\n\xf0\x9f\x98\x80\\u00e9z"', b'{"a":"\xff"}', b'{"\xff":1,"a":"x"}', b'{"a":"x","zz":"\xff"}',
    b'\xff', b'\xc3\xa9', b'{"a":"x"}\xff', b'{"a":"x","n":"\xc3\xa9"}', b'\x00', b'"\x00"', b'[1\x0b]', b'[1\x0c]', b'[1\xa0]',
    b'{"a":"' + b'y' * 300 + b'\\n' + b'z' * 300 + b'"}', b'[' * 70 + b']' * 70, b'[' * 70 + b']' * 69, b'{"a":' * 40 + b'1' + b'}' * 40,
    b'[' + b','.join(b'"s%d"' % i for i in range(40)) + b']',
]

frags = [b'{', b'}', b'[', b']', b',', b':', b'"', b'\\', b'"a"', b'"n"', b'"b"', b'"l"', b'"o"', b'"s"', b'"x"', b'"y"', b'"zz"',
         b'"a":', b'"a":"v"', b'1', b'0', b'-', b'.', b'e', b'E', b'+', b'12', b'3.0', b'true', b'false', b'null', b' ', b'\n', b'\t',
         b'\\u', b'\\ud83d', b'\\ude00', b'\\u00e9', b'\\n', b'\\"', b'\\\\', b'\\/', b'\xc3\xa9', b'\xe2\x82\xac', b'\xf0\x9f\x98\x80',
         b'\xff', b'\xed\xa0\x80', b'\x00', b'\x1f', b'\x7f', b'd', b'D', b'c', b'F', b'9', b'[]', b'{}', b'""', b'"\\u0041"', b't', b'n', b'f']

def mutate(s):
    s = bytearray(s)
    for _ in range(rnd.choice([1, 1, 1, 2, 3])):
        k = rnd.randrange(8)
        at = rnd.randrange(len(s) + 1)
        if k == 0 and s:  # cut the end off
            del s[rnd.randrange(len(s)):]
        elif k == 1 and s:  # drop a byte
            del s[min(at, len(s) - 1)]
        elif k == 2:  # put a fragment in
            s[at:at] = rnd.choice(frags)
        elif k == 3 and s:  # change a byte
            s[min(at, len(s) - 1)] = rnd.choice(b'{}[]",:\\0123456789.eE+-tfnul \n\x00\x1f\x7f\x80\xbf\xc2\xe0\xed\xf0\xf4\xffudDcCaAxX')
        elif k == 4 and s:  # double a part
            a = rnd.randrange(len(s)); e = min(len(s), a + rnd.randrange(1, 12))
            s[a:a] = s[a:e]
        elif k == 5 and s:  # swap two bytes
            a = min(at, len(s) - 1); c = rnd.randrange(len(s))
            s[a], s[c] = s[c], s[a]
        elif k == 6 and s:  # drop a part
            a = rnd.randrange(len(s)); del s[a:a + rnd.randrange(1, 8)]
        else:  # replace a part by a fragment
            a = min(at, len(s)); s[a:a + rnd.randrange(0, 4)] = rnd.choice(frags)
    return bytes(s)

def soup():
    return b''.join(rnd.choice(frags) for _ in range(rnd.randrange(1, 14)))

def number():
    parts = [rnd.choice(['', '', '-', '+', ' ']), rnd.choice(['0', '1', '12', '255', '256', '00', '4294967296', '']),
             rnd.choice(['', '', '.', '.0', '.00', '.5', '.000000000000000000000000000000000000001', '.99999999999999999999999999999999999999', '.0.0']),
             rnd.choice(['', '', '', 'e0', 'e1', 'E2', 'e-1', 'e+1', 'e', 'e-400', 'e19', 'e20']), rnd.choice(['', '', ' ', 'x'])]
    t = ''.join(parts)
    k = rnd.randrange(4)
    return b(t if k == 0 else '[' + t + ']' if k == 1 else '["' + t + '"]' if k == 2 else '{"a":"x","n":' + t + ',"s":[' + t + ']}')

# sliceToInt goes through f128: numbers at the edge of "whole once rounded", exact to the last digit
from fractions import Fraction
def exact(q):
    n, d = q.numerator, q.denominator
    out = str(n // d) + "."
    n %= d
    while n:
        n *= 10; out += str(n // d); n %= d
    return out
edges = []
for K in [0, 1, 3, 8, 127, 255]:
    for up in [False, True]:
        if K == 0 and not up: continue
        t = Fraction(1, 2 ** (114 - K.bit_length()))
        eps = Fraction(1, 10 ** (125 if K else 126))
        for q in [t, t + eps, t - eps]:
            edges.append(exact(K + 1 - q if up else K + q))
edges += ["1e-4966", "3e-4966", "3.2e-4966", "3.3e-4966", "4e-4966", "9e-4966", "1e-4965", "1e-4967", "1e-5000", "-1e-5000", "-3e-4966",
          "1e40", "1e41", "0.1e41", "5192296858534827628530496329220096.5",
          "5192296858534827628530496329220095.5", "18446744073709551615.00000000000001", "1e-1e", "1_0.0", "1e0_1", "1.0_0", "0.0_"]
for n, x in enumerate(edges):
    seeds.append(b("[" + x + "]") if n % 3 else b('{"a":"x","s":["' + x + '"]}'))

def shaped():
    """An object in the shape of js-ref.zig's T, most values of the right type."""
    strs = ['"x"', '""', '"a\\nb"', '"\\u00e9\\ud83d\\ude00"', '"é"', '"\\"q\\""', '"k\\/v"']
    ints = ['0', '7', '"7"', '12.0', '"12.00"', '255', '256', '4294967295', '4294967296', '" 3 "', '-1', '1.5', '1e1', '"x"', '""', '+1']
    wrong = ['null', 'true', '1', '"s"', '[]', '{}', '[1]', '{"x":1}']
    def val(k):
        if rnd.randrange(8) == 0: return rnd.choice(wrong)
        if k == "a" or k == "x": return rnd.choice(strs)
        if k == "n" or k == "y": return rnd.choice(ints + ['null'])
        if k == "b": return rnd.choice(['true', 'false'])
        if k == "l": return rnd.choice(['null', '[]', '[' + ','.join(rnd.choice(strs) for _ in range(rnd.randrange(1, 4))) + ']'])
        if k == "o": return '{' + ','.join('"%s":%s' % (j, val(j)) for j in rnd.sample(['x', 'y', 'x', 'q'], rnd.randrange(0, 4))) + '}'
        if k == "s": return rnd.choice(['null', '"bytes"', '[]', '[104,105]', '[1.0,"2",3e0]', '[256]', '[0.5]', rnd.choice(strs)])
        return rnd.choice(wrong + ['{"a":[1,{"b":null}]}', '"\\ud800"'])
    keys = ['a'] * 6 + ['n', 'b', 'l', 'o', 's', 'zz', 'n', 'b']
    ks = ['a'] if rnd.randrange(6) else []
    ks += [rnd.choice(keys) for _ in range(rnd.randrange(0, 5))]
    rnd.shuffle(ks)
    sp = rnd.choice(['', '', ' ', '\n\t'])
    return b('{' + sp + (',' + sp).join('"%s":%s%s' % (k, sp, val(k)) for k in ks) + sp + '}' + rnd.choice(['', '', '', ' ', 'x', ',']))

corpus = []
have = set()
def add(x):
    if x not in have and len(x) <= 700:
        have.add(x); corpus.append(x)
for x in seeds: add(x)
while len(corpus) < N:
    k = rnd.randrange(10)
    add(soup() if k < 1 else number() if k < 3 else shaped() if k < 6 else mutate(rnd.choice(seeds)))

tmp = tempfile.mkdtemp(prefix="js-corpus-")
for src, dst in [(os.path.join(root, "scripts", "js-ref.zig"), "js-ref.zig"), (os.path.join(home, "src", "jint.zig"), "jint.zig")]:
    open(os.path.join(tmp, dst), "wb").write(open(src, "rb").read())
with open(os.path.join(tmp, "js_corpus_data.zig"), "w") as f:
    f.write("pub const items = [_][]const u8{\n")
    for x in corpus:
        f.write('    "' + ''.join('\\x%02x' % c for c in x) + '",\n')
    f.write("};\n")
# a cache of its own: the shared one answers with the output of an earlier corpus
r = subprocess.run(["zig", "run", "--cache-dir", os.path.join(tmp, "cache"), "js-ref.zig"], cwd=tmp, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
if r.returncode != 0:
    sys.stderr.write(r.stderr.decode("utf-8", "replace")[-4000:])
    sys.exit("js-corpus: zig failed (folder kept: %s)" % tmp)
lines = r.stderr.decode("ascii").split("\n")
if lines and lines[-1] == "": lines.pop()
if len(lines) != len(corpus): sys.exit("js-corpus: %d lines for %d texts" % (len(lines), len(corpus)))

def shorten(x, line):
    head, w = line.split(" W:")
    w, rest = w.split(" U:")
    u, tail = rest.split(" P:")
    if u == w: u = "="
    if w == (b'"' + x + b'"').hex(): w = "="
    return "%s W:%s U:%s P:%s" % (head, w, u, tail)

per = 40
out = ["// GENERATED by scripts/js-corpus.py (%d texts) from scripts/js-ref.zig with zig 0.16.0: do not edit." % len(corpus),
       "// Each line: a text in hex, and what Zig's std.json, awl's jint.zig and mcp.zig's J reader make of it",
       "// (the sections are named in js-ref.zig). `same` (src/js_tests.blood) makes the line again with awl.js.",
       "namespace awl.js", ""]
for i in range(0, len(corpus), per):
    out.append('test "corpus %02d: awl.js says what Zig std.json says (texts %d..%d)" {' % (i // per + 1, i, min(len(corpus), i + per) - 1))
    for x, line in zip(corpus[i:i + per], lines[i:i + per]):
        line = shorten(x, line)
        assert '"' not in line and "\\" not in line
        out.append('    assert same("%s", r"%s")' % (x.hex(), line))
    out.append("}")
    out.append("")
open(os.path.join(root, "src", "js_corpus_tests.blood"), "w").write("\n".join(out))
import shutil
shutil.rmtree(tmp, ignore_errors=True)
print("js-corpus: %d texts -> src/js_corpus_tests.blood" % len(corpus))
