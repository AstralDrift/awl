#!/usr/bin/env python3
"""Print the signature sheet of the port: for every top-level `fn` and every struct method of
src/*.zig, what its Blood signature must carry by the rules of CONVENTIONS.md:

  state   -      touches no file-level variable, directly or through what it calls
          a      only reads state               -> first parameter `a: awl.app.App`
          mut a  writes state (or runs a hook)  -> first parameter `mut a: awl.app.App`
  os      Os     reaches a syscall              -> `needs { awl.os.Os }`
  fails   Err    the Zig return type has `!`    -> `fails { awl.err.Err }`

It is a TEXT analysis of the Zig sources (no compiler): a call graph by name, closed over.
It errs on the side of MORE (a local that shadows a variable's name counts as that variable; a
method call `x.name(` reaches every method of that name in the module and its imports; calling a
stored function pointer counts as `mut a` + Os, since a hook may do anything). So `-` and `a`
can be trusted less than `mut a`: when the sheet says `mut a`, a narrower signature (a flag, a
`mut s: State`) may still be right; see CONVENTIONS.md section 4.4.

    scripts/sigsheet.py [SRC_DIR] > SIGNATURES.md        all modules
    scripts/sigsheet.py [SRC_DIR] tools ui               some
"""
import glob, os, re, sys

args = sys.argv[1:]
src = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'src')
if args and os.path.isdir(args[0]): src = args.pop(0)
only = set(args)

KEYWORDS = {'loop', 'match', 'move', 'priv', 'region', 'self', 'test', 'recur', 'requires', 'ensures', 'str', 'fn', 'fail'}
def snake(n):
    s = re.sub(r'(?<=[a-z0-9])(?=[A-Z])', '_', n)
    s = re.sub(r'(?<=[A-Z])(?=[A-Z][a-z])', '_', s).lower()
    return s + '_' if s in KEYWORDS else s

def strip(text):
    """Comments and string contents out, lengths kept."""
    out = []; i = 0; n = len(text)
    while i < n:
        c = text[i]
        if text.startswith('//', i):
            j = text.find('\n', i); j = n if j < 0 else j
            out.append(' ' * (j - i)); i = j
        elif text.startswith('\\\\', i):
            j = text.find('\n', i); j = n if j < 0 else j
            out.append(' ' * (j - i)); i = j
        elif c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == '\\' else 1
            out.append('"' + ' ' * (j - i - 1) + '"'); i = j + 1
        elif c == "'":
            j = i + 1
            while j < n and text[j] != "'":
                j += 2 if text[j] == '\\' else 1
            if j - i > 12: out.append(c); i += 1; continue
            out.append("'" + ' ' * (j - i - 1) + "'"); i = j + 1
        else:
            out.append(c); i += 1
    return ''.join(out)

class Fn:
    def __init__(s, mod, name, sig, body, pub, owner):
        s.mod, s.name, s.sig, s.body, s.pub, s.owner = mod, name, sig, body, pub, owner
        s.reads = s.writes = s.os = s.hook = False
        s.calls = set()
    @property
    def key(s): return (s.mod, (s.owner + '.' if s.owner else '') + s.name)

mods = {}      # name -> dict(vars, hooks, alias, fns, methods_by_name)
for path in sorted(glob.glob(os.path.join(src, '*.zig'))):
    mod = os.path.basename(path)[:-4]
    raw = open(path).read()
    text = strip(raw)
    text = re.sub(r'^test "[^\n]*\{\n.*?^\}\n', lambda m: re.sub(r'[^\n]', ' ', m.group(0)), text, flags=re.M | re.S)
    m = dict(vars=set(), hooks=set(), alias={}, fns={}, by_name={}, text=text)
    for a, f in re.findall(r'^(?:pub )?const (\w+) = @import\("(\w+)\.zig"\)', raw, re.M): m['alias'][a] = f
    for v, rest in re.findall(r'^(?:pub )?(?:threadlocal )?var (\w+)([^\n]*)', text, re.M):
        if (mod, v) == ('sys', 'last_errno'): continue   # kept on the C side in the port (awl.sys.last_errno())
        m['vars'].add(v)
        if re.search(r'\bfn \(', rest): m['hooks'].add(v)
    mods[mod] = m
    # functions: top-level and one level of nesting (struct methods)
    for mm in re.finditer(r'^( *)(pub )?(?:inline )?fn (\w+)\(', text, re.M):
        ind = mm.group(1)
        if len(ind) not in (0, 4): continue
        end = text.find('\n' + ind + '}', mm.end())
        if end < 0: continue
        brace = text.find('{\n', mm.end())
        one = text.find('\n', mm.end())
        if brace < 0 or brace > end: brace = one
        sig = ' '.join(raw[mm.start():brace].split())
        owner = ''
        if ind:
            om = None
            for om in re.finditer(r'^(?:pub )?const (\w+) = (?:extern |packed )?(?:struct|union|enum)[^\n]*\{', text[:mm.start()], re.M): pass
            if om is None: continue
            # still inside that type?
            if text.find('\n};', om.end()) < mm.start(): continue
            owner = om.group(1)
        f = Fn(mod, mm.group(3), sig, text[brace:end], bool(mm.group(2)), owner)
        m['fns'][f.key[1]] = f
        if owner: m['by_name'].setdefault(f.name, []).append(f)

ASSIGN = r'(?:\[[^\n=;]*\])?(?:\.[\w.\[\]*?]+)?\s*(?:[-+*/|&^%]|<<|>>|\+%|-%|\*%|\+\||-\|)?=(?!=)'
READONLY = {'items', 'full'}
def shadowed(f, v):
    return re.search(r'\b(?:const|var) %s\b|[(,] *(?:comptime )?%s:|\|\*?%s[,|]|, \*?%s\|' % (v, v, v, v), f.sig + f.body) is not None
def touch(f, m, prefix, v):
    """How f's body touches variable v written as prefix+v: 0 none, 1 read, 2 write."""
    pat = (r'(?<![\w.])' if not prefix else r'(?<![\w.])' + re.escape(prefix)) + v + r'\b'
    best = 0
    for mm in re.finditer(pat, f.body):
        rest = f.body[mm.end():mm.end() + 200]
        before = f.body[max(0, mm.start() - 1):mm.start()]
        if before == '&' or re.match(ASSIGN, rest): return 2
        cm = re.match(r'(?:\[[^\n;]*?\])?\.(\w+)\(', rest)
        if cm and cm.group(1) not in READONLY: return 2
        if re.match(r'(?:\.\?)?\(', rest): return 2          # a call of a stored function
        best = 1
    return best

for mod, m in mods.items():
    for f in m['fns'].values():
        if re.search(r'\blinux\.\w|\bstd\.posix\.|\bstd\.os\.linux\.', f.body): f.os = True
        if re.search(r'= (?:extern )?struct \{[^}]*\bvar \w', f.body, re.S): f.writes = True
        for v in m['vars']:
            if shadowed(f, v): continue
            t = touch(f, m, '', v)
            if t and v in m['hooks'] and re.search(r'(?<![\w.])%s(?:\.\?)?\(|\(%s\) \|\w+\| \w+\(|%s orelse' % (v, v, v), f.body): f.hook = True
            if t == 2: f.writes = True
            elif t == 1: f.reads = True
        for al, target in m['alias'].items():
            tm = mods.get(target)
            if not tm: continue
            for name in set(re.findall(r'(?<![\w.])%s\.(\w+)' % al, f.body)):
                if name in tm['vars']:
                    t = touch(f, tm, al + '.', name)
                    if name in tm['hooks'] and re.search(r'%s\.%s(?:\.\?)?\(|\(%s\.%s\) \|\w+\| \w+\(|%s\.%s orelse' % ((al, name) * 3), f.body): f.hook = True
                    if t == 2: f.writes = True
                    elif t == 1: f.reads = True
                elif name in tm['fns']: f.calls.add((target, name))
        for name in set(re.findall(r'(?<![\w.])(\w+)\(', f.body)):
            if name in m['fns'] and not m['fns'][name].owner: f.calls.add((mod, name))
        for name in set(re.findall(r'\.(\w+)\(', f.body)):
            for tm_name in [mod] + list(m['alias'].values()):
                tm = mods.get(tm_name)
                if tm:
                    for g in tm['by_name'].get(name, []): f.calls.add(g.key)
        if f.hook: f.writes = True; f.os = True

changed = True
while changed:
    changed = False
    for m in mods.values():
        for f in m['fns'].values():
            for (tm, tn) in f.calls:
                g = mods[tm]['fns'].get(tn)
                if not g: continue
                for attr in ('reads', 'writes', 'os'):
                    if getattr(g, attr) and not getattr(f, attr):
                        setattr(f, attr, True); changed = True

print('# SIGNATURES: what every function of the port carries (generated by scripts/sigsheet.py)\n')
print(__doc__.split('\n\n')[0].split('\n', 1)[1].strip() if False else
      'state: `-` none, `a` reads, `mut a` writes (or runs a hook). os: `Os` = `needs { awl.os.Os }`. fails: `Err` = `fails { awl.err.Err }`.\n'
      'A text analysis of the Zig sources that errs towards MORE; read scripts/sigsheet.py\'s header before trusting a `-`.\n'
      'Names are the mechanical ones of CONVENTIONS.md section 3; `(priv)` marks a function that is not `pub` in Zig.\n')
for mod in sorted(mods):
    if only and mod not in only: continue
    m = mods[mod]
    if not m['fns']: continue
    hooks = ', '.join(sorted(m['hooks']))
    print('## awl.%s  (%d file-level variables%s)\n' % (mod, len(m['vars']), '; stored functions: ' + hooks if hooks else ''))
    print('| Blood name | state | os | fails | Zig |')
    print('|---|---|---|---|---|')
    for f in m['fns'].values():
        name = (f.owner + '.' if f.owner else '') + snake(f.name)
        st = 'mut a' if f.writes else 'a' if f.reads else '-'
        ret = f.sig.rsplit(')', 1)[-1]
        sig = f.sig.replace('|', '\\|')
        if len(sig) > 150: sig = sig[:147] + '...'
        print('| `%s`%s | %s | %s | %s | `%s` |' % (name, '' if f.pub else ' (priv)', st, 'Os' if f.os else '', 'Err' if '!' in ret else '', sig))
    print()
if os.environ.get('SIGSHEET_DEBUG'):
    mod, name = os.environ['SIGSHEET_DEBUG'].split('.')
    f = mods[mod]['fns'][name]
    sys.stderr.write('%r\ncalls=%r reads=%r writes=%r os=%r hook=%r\nbody=%s\n' % (f.sig, sorted(f.calls), f.reads, f.writes, f.os, f.hook, f.body[:600]))
