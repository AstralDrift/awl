# Blood for people porting Zig (awl -> Blood 0.0.19)

Everything here was compiled and run with `blood 0.0.19 (#5e13f0cd)` on Linux x86-64 unless a
line says **UNVERIFIED** (then it is quoted from Blood's docs only). Probe projects with every
snippet: `/tmp/claude-0/s/888852506525/scratchpad/probes/blood-lang/{p1,p3,p4,p5}`.

Setup: `export PATH="$HOME/.blood/bin:$PATH"`. Read first:
`/home/user/anomalyco/blood/skills/blood/SKILL.md`, `skills/blood/references/{language,traps,errors}.md`,
`docs/guide/*.md`. Inside a project: `blood guide std`, `blood map --sig 'std.text.*'`,
`blood show --docs std.Vec.sort_by`.

## 0. The ten facts that change how awl must be written

1. **No imports, no file-level `var`.** A top-level value is only `const`. Mutable program state
   lives in a struct you pass as `mut`, or behind a `service` whose `layer` owns it (section 9).
2. **A package is a directory** with `package.blood`; every `.blood` file below it (subfolders
   too) is in it. Names are found by `namespace`, not by file. Cycles between namespaces are
   fine (functions and `const`s), so awl's `agent <-> tools <-> agents` cycles port directly.
3. **No pointers, no `&`, no lifetimes.** Parameters are read borrows; `mut x` and `move x` are
   written both in the signature and at the call. Views (`view str`, `[u8]`) may be returned
   from a parameter and stored in struct fields; they may not outlive a local.
4. **Errors are `fails { E }` rows**, with `?`, `??`, `try`, `catch`. Error types are structs or
   enums, not a global error set.
5. **No trait objects (`dyn`), closures are second-class** (only passed as a literal at a call,
   never stored). Stored function values are `fn(A) -> B` pointers and must be **pure**: a
   function with `needs` or `fails` cannot be stored. A table of effectful tool handlers must
   be an `enum` + `match` (section 10).
6. **No `as`, no implicit int widening in arithmetic**, no `usize`/`u128`/odd widths. `x.to_u64()`.
   Arithmetic is overflow-checked in release too (trap, exit 101).
7. **No `@embedFile`, no build options, no compile-time arch.** Use a generated `.blood` file of
   `const`s (section 13); arch is a runtime fact, `std.os.host_cpu()`.
8. **Memory is freed deterministically** at scope exit (no GC, no refcount). 2M iterations
   allocating strings and Vecs stayed at 1.8 MB RSS. `Bytes.with_capacity(1 << 30)` costs no RSS.
9. **Binaries link libc.** Default is dynamic glibc; `--target x86_64-unknown-linux-musl` gave a
   static binary (166 KB hello world). awl's "no libc" is not available.
10. **`blood test` checks only what the selected tests reach.** Run `blood check` (whole
    package) and `blood build` before calling anything done.

## 1. Files, namespaces, packages, visibility

```
awl/                    package.blood   Package { name: "p1", version: "0.1.0", entry: "p1.main" }
  main.blood            namespace p1
  types.blood           namespace p1              (same namespace, second file)
  types_tests.blood     namespace p1              (tests; skipped by `blood build`)
  sub/agent.blood       namespace p1.agent
  sub/tools.blood       namespace p1.tools
```

- `namespace a.b` applies to the end of the file (or the next `namespace`). The namespace does
  not have to match the folder or the package name (`namespace elsewhere.far` inside package
  `p4` worked), but keep `awl.<module>` for sanity.
- Refer to another namespace by full path: `p1.tools.call(n)`. Inside the same namespace, bare.
- One name per package: the same `p4.fnp.dispatch` in two files is
  `[load] rejected duplicate_definition: \`p4.fnp.dispatch\` is declared in dup.blood and fnp.blood`.
- `pub` = exported; `priv` = hidden. A bare item is public today; always write one of the two.
- `priv fn helper()` is callable by short name from any file of the **same namespace and
  package** (verified from a sibling `_tests` file). From another namespace it is
  `unbound_name` (the message names the namespace, `unbound_name: elsewhere.far`).
- `priv fn Type.method` is visible only in its own file (**UNVERIFIED**, from `traps.md`); use a
  free `priv fn` for helpers shared between files.
- More than one package: `workspace.blood` + `Dep { name, source: .Path { path: "../x" } }`
  (**UNVERIFIED**, `blood guide packages`). One package is enough for awl.

Circular references, verified (`p1/sub/agent.blood`, `p1/sub/tools.blood`):

```blood
namespace p1.agent
pub const MAX_STEPS: u64 = 50
pub fn run(n: u64) -> u64 { if n == 0 { 0 } else { p1.tools.call(n - 1) + 1 } }
priv fn hidden() -> u64 { 5 }
pub fn use_hidden() -> u64 { hidden() + p1.tools.LIMIT }
```
```blood
namespace p1.tools
pub const LIMIT: u64 = p1.agent.MAX_STEPS * 2          // const uses the other namespace's const
pub fn call(n: u64) -> u64 { if n == 0 { 0 } else { p1.agent.run(n - 1) + 1 } }
pub struct Tool { pub name: str, pub run: fn(u64) -> u64 }
pub fn table() -> Vec<Tool> { [Tool { name: "run", run: p1.agent.run }, Tool { name: "call", run: call }] }
```

## 2. Syntax in one screen

- One statement per line; `;` optional but required between two statements on one line
  (`expected a newline or ';'`). Comments `//` and `///` only.
- `let x: u64 = 0` is mutable. There is no `let mut`, no `const` inside a function
  (`inside a function a constant is a \`let\``), no nested `fn` (`unsupported word in this position: fn`).
- Shadowing with a second `let x` is allowed. Unused locals are not an error.
- `if`/`match` are expressions; an `if` used as a value needs `else` (`expected \`u64\`, found \`()\``).
- No labelled `break`; use a flag or `return` from a helper function.
- Default parameter values exist (`fn dflt(a: u64, b: u64 = 2)`, `dflt(1) == 3`); named
  arguments at the call do not (`b: 5` is refused).
- No `unreachable`/`@panic`/never type. `assert cond` traps (exit 101). `let .Some(p) = o else { assert false }`
  compiled, so `assert false` is accepted as a diverging `else`.

## 3. Structs, methods, enums, tagged unions, optionals

```blood
pub struct Buf {
    pub data: Vec<u8>
    pub cap: u64 = 4096                    // field default; `Buf { data: [] }` is legal
}
pub fn Buf.new(cap: u64) -> Buf { Buf { data: [], cap } }      // shorthand field
pub fn Buf.add(mut b: Buf, s: [u8]) {                           // method: first param is the type
    for c in s { if b.data.len() < b.cap { b.data.push(c) } }
}
pub fn Buf.items(b: Buf) -> [u8] { b.data }                     // returns a view of b

@derive(Copy, Eq, Show)
pub enum Kind { Word, Num, Punct }

pub enum Tok {                       // Zig union(enum)
    Ident(str)
    Number(u64)
    Pair { a: u64, b: u64 }
    Eof
}
pub fn describe(t: Tok) -> str {
    match t {
        .Ident(s) => "id:$s"
        .Number(n) => "n:$n"
        .Pair { a, b } => "p:${a + b}"
        .Eof => "eof"
    }
}
```

Calls: `let b = Buf.new(4)`, `b.add("hello")` (the receiver's `mut` is automatic on a dot call;
a `str` literal auto-borrows as `[u8]`), `describe(.Ident("x"))`, `Tok.Pair { a: 1, b: 2 }`.
`"$k"` of a `@derive(Show)` enum prints `Kind.Num`, not `Num`.

Optionals (`?T`) and the Zig idioms:

```blood
struct Cfg { name: str, effort: Option<str> = .None, price: Option<[f64; 3]> = .None,
             steer: Option<fn() -> Option<str>> = .None }
let c = Cfg { name: "x" }
c.effort = .Some("high")
if c.effort is .Some(e) { assert e == "high" }          // if (x) |e|
let eff = c.effort ?? "none"                            // x orelse "none"
let .Some(p) = c.price else { return }                  // const p = x orelse return;
while lx.next() is .Some(t) { n += t.len() }            // while (it.next()) |t|
c.steer = .Some(steer_hi)
if c.steer is .Some(f) { assert (f() ?? "") == "hi" }
```

- Bare `None`/`Some(x)` as a value is `unbound_name ... hint: \`None\` is \`.None\``.
- No `.unwrap()`: `hint: ... use \`o.get()?\` or \`o ?? fallback\``.
- `==` on `Option<(u64, u64)>` works: `find_nested(g, 4) == .Some((1, 1))`.

Recursive data needs `Box` or `Vec`:

```blood
enum Node { Leaf(u64), Add { l: Box<Node>, r: Box<Node> }, List(Vec<Node>) }
fn eval(n: Node) -> u64 {
    match n {
        .Leaf(v) => v
        .Add { l, r } => eval(l.view()) + eval(r.view())
        .List(xs) => { let t: u64 = 0; for x in xs { t += eval(x) }; t }
    }
}
let tree = Node.Add { l: Box.new(Node.Leaf(2)), r: Box.new(Node.List([Node.Leaf(3), Node.Leaf(4)])) }
```

Enum <-> integer: there is no cast and no explicit discriminant (`Red = 1` is a syntax error;
`c.to_u8()` is `no method \`.to_u8\` on \`p4.Color\``). `@repr(u8)` parses but gives no
conversion. Write both directions:

```blood
@derive(Copy, Eq) @repr(u8) pub enum Color { Zero, Red, Green }
pub fn Color.code(c: Color) -> u8 { match c { .Zero => 0, .Red => 1, .Green => 2 } }
pub fn Color.from_code(n: u8) -> Option<Color> { match n { 1 => .Some(.Red), 2 => .Some(.Green), _ => .None } }
```

`match` on integers, chars and strings works; there are no range patterns, use a guard:

```blood
fn classify(c: u8) -> str {
    match c { '\n' | '\r' => "nl", ' ' => "sp", x if x >= '0' && x <= '9' => "digit", _ => "other" }
}
fn kw(s: str) -> u64 { match s { "if" => 1, "else" => 2, _ => 0 } }
```

**Trap (hit): a pattern binding is a copy.** `if h.o is .Some(p) { p.x = 5 }` compiles and
silently changes nothing (value stayed 1). The same in `match` is refused:
`cannot_mutate_immutable_borrow: pattern binding in \`match\` holds a copy of the scrutinee, so mutating it in place does not update the matched value`.
To change a payload, rebuild it or take it out:

```blood
if h.o is .Some(old) { h.o = .Some(P { x: old.x + 1, name: old.name.clone() }) }
let cur = std.mem.replace(mut h.o, .None)
if cur is .Some(pp) { let q = pp; q.x += 1; h.o = .Some(move q) }
```

Prefer plain struct fields (`h.count += 1` writes in place) over state kept inside enum payloads.

## 4. Errors: error sets -> `fails`, `try`, `catch`, `?`, `??`

```blood
pub struct ParseError { pub at: u64 }
pub enum LexError { Bad { at: u64 }, Eof }

pub fn parse_digit(c: u8) -> u64 fails { ParseError } {
    if c >= '0' && c <= '9' { (c - '0').to_u64() } else { fail ParseError { at: 0 } }
}
pub fn lex1(c: u8) -> u64 fails { LexError, ParseError } {
    if c == 0 { fail .Eof }                 // variant picked from the fails row
    if c == 1 { fail .Bad { at: 7 } }
    parse_digit(c)?                         // try parse_digit(c)
}
```

| Zig | Blood (all verified) |
|---|---|
| `try f()` | `f()?` |
| `f() catch 9` | `f() ?? 9` |
| `f() catch \|e\| switch (e) {...}` | `try { f()? } catch { LexError.Eof => 100, LexError.Bad { at } => at, ParseError { at } => at + 50 }` |
| `f() catch \|e\| ...` on one call | `Llm.ask(q) catch { LlmError { code } => "error $code" }` |
| `if (f()) \|v\| ... else \|e\|` | `let r = try f()` gives `Result<T, E>`; `r.is_err()`; only when `f` has exactly one failure type |
| ignore any error | `let o: Option<u64> = try work()` |
| `orelse return error.X` | `std.num.parse_u64(s) ?? fail Usage { msg: "nan" }` |
| `!T` in a return type | `-> T fails { E1, E2 }` (after `needs`) |
| `Result`-shaped value | `fn f() -> Result<u64, str> { .Err("bad") }`; `?` works inside a fn returning the same `Result` |

- `try f()` on a function with two failure types:
  `type_mismatch: \`try\` wraps exactly one failure into a \`Result<T, E>\` and this call names 2: write \`let x: Option<T> = try ...\` to drop them, or catch them at the call`.
- A `catch` must cover every failure or end with `_ => ?` / `_ => value`.
- Forgetting to handle: `unhandled_failure: \`std.num.parse_u64\` raises \`std.Overflow\`, \`std.Malformed\`, which are not handled here`.
- Tests need no `fails` row; a `?` in a test fails the test.
- Many `std` calls you expect to be infallible are not: `std.sys.Fs.exists(p)?`,
  `Stdio.CaptureControl.stdout_text()?`.

`defer` / `errdefer` (verified order in a built binary: `errdefer ran` then `defer ran`):

```blood
fn work(mode: str) -> u64 needs { std.sys.Stdio, std.sys.Fs } fails { std.sys.IoError, Usage } {
    defer std.sys.Stdio.eprintln("defer ran")
    errdefer std.sys.Stdio.eprintln("errdefer ran")
    if mode == "fail" { fail Usage { msg: "bad mode" } }
    ...
}
```

`defer` inside a loop body runs at the end of each iteration, also on `continue`
(log was `b0 d0 d1 b2 d2`). **Traps skip defers.**

`main` and exit codes:

```blood
pub fn main() -> u8 needs { std.sys.Stdio, std.sys.Fs, std.sys.Env } {
    let args = std.os.args()                              // args[0] is the FIRST ARGUMENT, not argv[0]
    let mode = if args.len() > 0 { args[0].clone() } else { "" }
    try { let _ = work(mode)?; 0 } catch {
        Usage { msg } => { std.sys.Stdio.eprintln("usage: $msg"); 2 }
        std.sys.IoError { path, kind } => { std.sys.Stdio.eprintln("io: $path $kind"); 1 }
    }
}
```
`io: /nonexistent/x No such file or directory` is what `"$path $kind"` printed.

## 5. Ownership: borrow / mut / move, views vs owners

```blood
pub fn take(move v: Vec<u8>) -> u64 { v.len() }     // callee owns; call: take(move v)
pub fn grow(mut v: Vec<u8>) { v.push(1) }           // call: grow(mut v)
pub fn peek(v: Vec<u8>) -> u64 { v.len() }          // read borrow; call: peek(v)
```

| Zig | Blood |
|---|---|
| `[]const u8` parameter | `[u8]` (bytes) or `str` (UTF-8 text); `str`, `Vec<u8>`, `Bytes`, `[u8; N]`, `b"..."` all auto-borrow to `[u8]` |
| `[]u8` parameter you write into | `mut d: [u8]`, called as `f(mut buf)` or `f(mut buf[n..])` |
| `[]const u8` returned from an argument | `-> [u8]` or `-> view str` |
| `[]const u8` struct field pointing at someone else's memory | `text: view str` / `src: [u8]` field (allowed) |
| owned heap string | `str` (owner, 24 bytes, <= 23 bytes inline) |
| `std.ArrayList(u8)` / awl `Buf` | `std.bytes.Bytes` (or `Vec<u8>`) |
| `allocator.dupe(u8, s)` | `s.clone()` on an owner, `v.to_owned()` on a `view str`, `d.to_vec()` on a slice (**`to_vec` UNVERIFIED**) |
| `*T` / `*const T` | `mut x: T` / `x: T` |

Returning a slice of an input and storing views in structs (verified):

```blood
pub fn first_word(s: str) -> view str { let i = s.find(" ") ?? s.len(); s[0..i] }
pub fn tail_bytes(d: [u8], n: u64) -> [u8] { if d.len() <= n { d } else { d[d.len() - n..] } }

pub struct Span { pub text: view str, pub at: u64 }
pub struct Lexer { pub src: [u8], pub pos: u64 = 0 }
pub fn Lexer.next(mut l: Lexer) -> Option<[u8]> {
    while l.pos < l.src.len() && l.src[l.pos] == ' ' { l.pos += 1 }
    if l.pos >= l.src.len() { return .None }
    let start = l.pos
    while l.pos < l.src.len() && l.src[l.pos] != ' ' { l.pos += 1 }
    .Some(l.src[start..l.pos])
}
pub fn mk_span(s: str) -> Span { Span { text: first_word(s), at: 0 } }   // view of the parameter: ok
let lx = Lexer { src: "ab  cd e" }
```

What is refused, with the exact text:

| You wrote | Diagnostic | Fix |
|---|---|---|
| return `Span { text: s[0..5] }` where `s` is a local | `[access] rejected view_escapes: borrowed view ... hint: the view borrows local \`s\` past its scope: write \`.clone()\` where the view is kept ...` | return an owner (`str`), or take `s` as a parameter |
| `let w = move v; v.len()` | `use_after_move: use of moved value \`v\`` | clone before the move |
| `let first = v[0]; v.push("b"); first.len()` | `live_view: cannot mutate or move \`v\` while view \`first\` borrows it` | finish using `first`, or `v[0].clone()` |
| `fn f(s: str) { out.push(s) }` | `convention_mismatch: takes argument 2 by \`move\`, but this argument is \`view\`` | `out.push(s.clone())` or `move s: str` |
| `fn f(a: T2) -> T2 { let b = a; b }` | `moved_read_param: cannot move out of \`b\` because it borrows read parameter \`a\`` | `move a: T2` or `a.clone()` |
| `fn f(v: Vec<u8>) { v.push(1) }` | `cannot_mutate_immutable_borrow: this argument is a read borrow, so it cannot be passed \`mut\`` | `mut v: Vec<u8>` |
| `n13b(v)` where the param is `mut` | `convention_mismatch: \`p4.n13b\` takes argument 1 by \`mut\`, but this argument is \`view\` ... write \`mut\` at the call` | `n13b(mut v)` |
| `&x` | `Blood has no \`&\`: pass \`x\`; a call borrows it unless you write \`mut\` or \`move\`` | drop `&` |

Rules of thumb: `let t: view str = s[a..b]` keeps a slice a view (without the annotation a
`str` slice may allocate, per `traps.md`). `Vec<str>` always owns; a list of views is
`Vec<view str>` (`std.text.split_views(s, ",")`, verified). `v[i]` is a view and traps out of
range; `v.get_view(i)` is `Option<view T>`. Take a value out of a place with
`std.mem.take(mut items[0].name)` (leaves the default) or `std.mem.replace(mut h.o, .None)`.

## 6. Integers, casts, bit ops, floats

Types: `u8 u16 u32 u64 i8 i16 i32 i64 f32 f64 bool`. `usize` -> `u64` (`hint: \`usize\` is \`u64\``).
No `u128`, no `u1`/`u21`. Index type must be unsigned (`invalid_index_type: expected \`u64\`, found \`i64\``);
`u8/u16/u32` indexes widen.

```blood
let a: u8 = 250
assert a.wrapping_add(10) == 4                 // a +% 10
assert a.saturating_add(10) == 255             // a +| 10
assert (7u64).saturating_sub(9) == 0           // a -| b
let r = try (250u8).checked_add(10)            // std.math.add -> fails { std.Overflow }
let big: u64 = 0x1_0000_00ff
assert big.to_u8() == 255                      // @truncate
assert big.to_u32() == 255
let neg: i64 = -4
assert neg.to_u64() == 18446744073709551612    // @bitCast; conversions never trap
let i: i32 = -1
assert i.to_i64() == -1                        // sign-extends by SOURCE type
assert i.to_u32().to_u64() == 4294967295
assert (big >> 4) & 0xf == 0xf
assert (1u64 << 40) | 1 == 1099511627777
assert ~0u8 == 255                             // bitwise not is ~ (logical not is !)
assert 5u64 ^ 1 == 4
assert std.u64.MAX == 18446744073709551615
assert std.num.min(3u64, 4) == 3               // @min / @max / clamp
assert (9u64).leading_zeros() == 60            // @clz; also trailing_zeros, popcount, rotate_left, swap_bytes
assert (-7i64) % 3 == -1                       // / truncates, % takes the left sign

@overflow(wrap)                                // whole function wraps: + - * and shift counts
fn hash(d: [u8]) -> u32 {
    let h: u32 = 2166136261
    for c in d { h = (h ^ c.to_u32()) * 16777619 }
    h
}
```

- `a + b` with `a: u32, b: u64` is `type_mismatch: expected \`u32\`, found \`u64\``. Only
  comparisons and shift counts widen unsigned operands.
- `-x` on unsigned: `invalid_operator: found \`u64\``. `bool` has no `.to_u64()`: write `if b { 1 } else { 0 }`.
- Literal too big: `literal_out_of_range`. A literal with no type from context: `untyped_literal`
  (write `5u64` or annotate). `fn f() -> u64 { let x = 5; x }` is fine (type flows from the return).
- Char literals are ASCII integers typed by their slot: `c == ','`, `c - '0'`, `'0' + (x % 10).to_u8()`.
  `'é'` is refused (`not_built_yet: construct: malformed`). There is no `b'x'`.
- No generic arithmetic: `fn add<T>(a: T, b: T) -> T { a + b }` is `invalid_operator: found \`T\``.
  Zig `fn Int(comptime T: type)` becomes one function per width, or just `u64`. Generic
  comparison works: `fn largest<T: std.Ord + std.Copy>(xs: [T]) -> T`.

Decimal and hex, parse and format (verified):

```blood
assert std.num.parse_u64("123")? == 123               // fails { std.Malformed, std.Overflow }
assert std.num.parse_i64("-5")? == -5
assert std.num.parse_u64_radix("ff", 16)? == 255
assert (std.num.parse_u64("x1") ?? 7) == 7
// also parse_u8/u16/u32/i8/i16/i32, parse_bool, parse_f64, parse_i64_bytes([u8])
assert std.text.fmt_hex_u64(255, 4) == "00ff"         // {x:0>4}
assert std.text.fmt_hex_u64(255, 0) == "ff"
let s: str = ""
s.push_u64(7); s.push("-"); s.push_i64(-8)
std.text.push_u64_pad_start(mut s, 5, 3, std.text.Char('0'))    // {d:0>3}
assert s == "7--8005"
// also std.text.push_pad_start / push_pad_end(mut s, x: str, width, fill), push_hex_u64(mut s, x, width)
```

Floats: `1.5 * 2.0`, `f.to_u64()` (truncates, saturates, NaN -> 0), `n.to_f64()`,
`std.text.fmt_f64_fixed(3.14159, 2) == "3.14"`, `std.num.parse_f64("2.5")?`, `"$f" == "1.5"`,
`x.abs()`, `x.sqrt()`, `std.f64.to_bits(x)`/`from_bits`. Linking floats costs nothing special.

## 7. Fixed arrays, stack buffers, constants, compile-time evaluation

```blood
const KB: u64 = 1 << 10
const TABLE: [u8; 4] = [1, 2, 3, 4]
const NAMES: [str; 3] = ["a", "bb", "ccc"]
const HEXD: [u8; 16] = b"0123456789abcdef"
const SUMMED: u64 = sum_to(10)                    // an ordinary fn, run at compile time
fn sum_to(n: u64) -> u64 {
    loop (i: u64 = 0, acc: u64 = 0) { if i > n { break acc }; continue(i + 1, acc + i) }
}
pub const VERSION_LINE: str = "${p3.build.VERSION} (${p3.build.COMMIT})"     // Zig `++` at comptime
pub struct Tool2 { pub name: str, pub op: Op }
pub const TOOLS: [Tool2; 2] = [Tool2 { name: "echo", op: .Echo }, Tool2 { name: "fail", op: .Fail }]
```

There is no `const fn` keyword (`const fn` is a syntax error) and no `comptime` blocks; a
`const` initializer may call normal functions (`@budget(max_steps: ..)` bounds it). `inline for`
over a tuple and `@typeInfo` have no equivalent: write the cases out, or `@derive`.

Stack buffers (`var buf: [N]u8 = undefined`): there is no `undefined`; initialise.

```blood
let buf: [u8; 64] = [0; 64]
buf[0] = 'x'
fill(mut buf, 'z')                          // [u8; N] coerces to `mut [u8]`
let part: [u8] = buf[0..4]
let grid: [[u8; 4]; 2] = [[0; 4]; 2]

fn bufprint(mut dst: [u8], n: u64) -> u64 {          // std.fmt.bufPrint for a decimal
    let tmp: [u8; 20] = [0; 20]
    let i: u64 = 20
    let x = n
    loop {
        i -= 1
        tmp[i] = '0' + (x % 10).to_u8()
        x /= 10
        if x == 0 { break }
    }
    std.slice.copy_bytes(mut dst, tmp[i..])          // @memcpy; returns bytes copied
}
let n = bufprint(mut buf, 12345)
let k = bufprint(mut buf[n..], 67)                   // write into a sub-slice
assert std.bytes.to_str(buf[0..n + k])? == "1234567"
std.slice.fill(mut buf[0..4], '-')                   // @memset
```

`[x; n]` needs a `Copy` element: `@derive(Copy) struct Req { at: u64 = 0, tokens: u64 = 0 }`,
`struct Ring { items: [Req; 4], n: u64 = 0 }`, `Ring { items: [Req {}; 4] }`, `r.items[r.n % 4] = q`.
Slice compare: `buf[0..n] == b"12345"[..]` or `d.eq(b"ef")` (a `[u8]` never compares with a `str`
literal: `expected \`[u8]\`, found \`str\``).

## 8. Text and bytes

```blood
let s: str = "  Hello, World  "
assert s.trim() == "Hello, World"
assert s.trim().starts_with("Hello") && s.contains("World")
assert s.trim().replace("l", "L") == "HeLLo, WorLd"
assert (s.find("World") ?? 0) == 9                 // fails { NotFound }
let t: view str = s[2..7]                          // traps on a non-UTF-8 boundary
assert t.byte(0) == 'H'                            // s[0] on a str is refused: `unsupported construct: index_nominal`
assert std.text.join(["a", "b"], "-") == "a-b"
assert "abc" < "abd" && "abc".upper() == "ABC" && "x".repeat(3) == "xxx"
let o: str = t.to_owned(); o.push("!")
assert std.text.from_utf8_slice(b"hi")? == "hi"    // fails { std.Malformed }
assert std.text.from_utf8_lossy(b"h\xffi").len() == 5
```

- No `+` on strings: `\`str\` has no \`+\`: interpolate, \`"${a}${b}"\``.
- Interpolation: `"n=$n x=$x h=${std.text.fmt_hex_u64(n, 2)}"`. `"$user.name"` is `$user` then
  `.name`; write `"${user.name}"`. A literal dollar is `$$` (JSON templates and shell text in
  awl's prompts need this; raw strings `r"..."`, `r#"..."#` do not interpolate or escape).
- To scan bytes fast, take `let b: [u8] = s` once and index `b[i]`.
- awl treats model output as bytes that may be invalid UTF-8: keep such data as `[u8]`/`Bytes`
  and convert with `from_utf8_lossy` only for display. `str` must be valid UTF-8.
- `str.push_char` wants `std.text.Char`; passing a computed `u32` is
  `type_mismatch: the checker cannot prove this value meets the refined type's rule: construct it with \`std.text.Char(x)\``.

`std.bytes.Bytes`, the replacement for awl's `Buf` (verified):

```blood
let b = std.bytes.Bytes.with_capacity(64)
b.push_str("hello "); b.push_bytes(b"world"); b.push_byte('!'); b.push_u64(99)
b.push_hex(255, 2, .Lower)                        // std.enc.Case
let v: [u8] = b.view_of()
b.truncate(5); b.clear()                          // keep capacity
let text: str = b.to_str()?                       // validates and copies
let moved: str = std.bytes.Bytes.into_str(move b)?   // validates, no copy
```

`std.text.Builder` is the same for text (`push_str`, `push_u64`, `push_i64`, `push_hex`,
`push_line`, `finish(move b) -> str`); it has no `.push`.

Byte search: `d.find_byte(0, d.len(), '=')` returns the index or `to`;
`std.bytes.find_byte_opt(d, '\n') -> Option<u64>`; `std.bytes.find(buf, from, to, needle)`;
`d.starts_with("key")`, `std.bytes.rfind`, `trim_ascii`, `count_byte`, `cmp`, `eq`.

Formatting speed, 5M iterations building a 36-byte JSON line into a reused `Bytes` (release, glibc):
`out.push_str("{\"id\":$i,...}")` 325 ms; `push_str` + `push_u64` pieces 101 ms. Use piecewise
pushes on hot paths (request bodies, the screen), interpolation elsewhere.

## 9. Global mutable state (awl's file-level `var`s)

`var`/`static` at top level: `a top-level value is a \`const\`: \`const NAME: u64 = 1\``.
Three working patterns.

**A. One state struct passed as `mut`** (no machinery; best for module-private state):
`fn step(mut a: Agent, n: u64) { a.tokens_in += n }`, called `step(mut agent, 3)`.

**B. A service whose layer owns the state; ops take a closure** (closest to "any function can
reach `agent.cfg`"; verified in `p5/app.blood`):

```blood
namespace p5.app
pub struct Agent {
    pub tokens_in: u64 = 0
    pub model: str = "none"
    pub msgs: std.bytes.Bytes
    pub hist: [u64; 8] = [0; 8]
}
pub fn Agent.new() -> Agent { Agent { msgs: std.bytes.Bytes.new() } }

pub service App {
    fn with(f: (mut Agent) -> ());
    fn tokens() -> u64;
}
pub layer App.Live(): App {
    let st: std.sync.Shared<std.sync.Mutex<Agent>> = std.sync.Shared.new_mutex<Agent>(Agent.new())
    fn with(f: (mut Agent) -> ()) { std.sync.Shared.with_mutex(st) { mut a => f(mut a) } }
    fn tokens() -> u64 { std.sync.Shared.with_mutex(st) { mut a => a.tokens_in } }
}

pub fn record(n: u64, text: str) needs { App } {
    App.with { mut a =>
        a.tokens_in += n
        a.msgs.push_str(text)
        a.hist[n % 8] = n
    }
}
pub fn model() -> str needs { App } {
    let out: str = ""
    App.with { mut a => out = a.model.clone() }      // closures may write captured locals
    out
}
```
Wiring, in `main` or a test: `provide { App.Live() } { record(3, "hello"); assert App.tokens() == 3 }`.
Each `provide` gets fresh state (verified), which is what tests want.

**C. A single counter or flag:** `let c: std.sync.Atomic<u64> = std.sync.Atomic.new<u64>(0)` in the
layer, `c.fetch_add(1, std.sync.Ordering.Relaxed)`, `c.load(...)`, `c.store(v, ...)`.

Limits found:
- A layer's `let` cannot be written directly: `n += 1` in an op is
  `cannot_mutate_immutable_borrow: cannot mutate local \`n\` through an immutable borrow`. Use
  `Shared<Mutex<T>>`, `Atomic<T>` or `std.cell.Cell<T>` (Cell **UNVERIFIED**).
- Re-entering the same state traps at run time: `App.with { mut x => x + App.bump() }` gave
  `blood trap: requires_violation in std.sync.mutex_trap_deadlock`, exit 101. Never call a
  function that `needs { App }` from inside an `App.with` closure. Copy what you need out first.
- A layer op cannot call its own service (`service_wiring`).
- Every function that touches the state carries `needs { App }` up to `main`. Split the state
  into a few services (`Agent`, `Screen`, `Session`) rather than one per Zig file.
- A layer with `let` state cannot be a `default` layer; `main` must `provide` it.

## 10. Function values, closures, callbacks, interfaces

```blood
fn apply(x: u64, f: u64 -> u64) -> u64 { f(x) }                // closure parameter
fn apply_ptr(x: u64, f: fn(u64) -> u64) -> u64 { f(x) }        // function pointer parameter
fn each_line(s: str, f: (str) -> ()) { for l in s.lines() { f(l) } }
pub fn each_word(s: str, f: (str) -> () fails E) fails E { for w in s.split(" ") { f(w)? } }

assert apply(1) { x => x + k } == 11                           // trailing closure, captures k
assert apply(1, double) == 2                                   // named pure fn as a closure
let count: u64 = 0
each_line("a\nb\nc") { l => count += l.len() }                 // mutates a captured local
let r = try each_word("a bb") { w => if w.len() > 1 { fail ToolErr { msg: w.clone() } } }
let fp: fn(u64) -> u64 = double                                // fn pointers CAN be stored
```

Limits, each hit:
- Storing a closure: `unsupported closure: a closure is second-class: pass a closure literal directly as a call argument`.
- `fn` pointer types cannot carry `needs`/`fails`: `pub run: fn(str) -> str needs { Out }` and
  `... fails { ToolErr }` are both `syntax_error: expected comma, newline or }`.
- Storing an effectful or fallible function in a `fn(str) -> str` field:
  `second_class_closure: cannot pass named \`fn\` \`t_echo\` directly as a closure argument because \`t_echo\` declares \`needs { ... }\`` (same text with `fails { ... }`).
- Calling a function-typed field: `t.run(4)` is `no method \`.run\` on \`p4.T\``, and `(t[0].run)(4)`
  is `not_built_yet: construct: malformed`. Write `let f = t.run` then `f(4)`.
- In an `if`/`while`/`for` header, parenthesise a trailing closure call.

So awl's tool table (`name -> handler` where handlers do I/O and fail) becomes an enum:

```blood
@derive(Copy, Eq) pub enum Op { Echo, Fail }
pub fn run_op(op: Op, arg: str) -> str needs { Out } fails { ToolErr } {
    match op { .Echo => t_echo(arg)?, .Fail => t_fail(arg)? }
}
pub fn dispatch(name: str, arg: str) -> str needs { Out } {
    for t in TOOLS {
        if t.name == name { return run_op(t.op, arg) catch { ToolErr { msg } => "ERR $msg" } }
    }
    "unknown tool"
}
```

and awl's `pub var steer: ?*const fn () ?[]const u8` becomes either an `Option<fn() -> Option<str>>`
field if the function is pure, or a service with one layer per implementation if it does I/O.

Interfaces:

```blood
pub trait Shape {
    fn area(s: Self) -> u64;
    fn name(s: Self) -> str { "shape" }          // default method
}
impl Shape for Sq { fn area(s: Self) -> u64 { s.n * s.n } }
fn total<T: Shape>(xs: [T]) -> u64 { let t: u64 = 0; for x in xs { t += x.area() }; t }
```
Traits are static only. `dyn Shape`:
`unsupported_type: \`dyn Shape\`: Blood has no trait objects yet: use a closed \`enum\` with one variant per case, a generic parameter \`<T: Trait>\` (monomorphized, no vtable), or a \`service\` with one \`layer\` per implementation`.
A `service` is the run-time-swappable interface (section 15 shows a fake).

Generics: `pub struct Pair<A, B> { pub a: A, pub b: B }`, `fn swap<A, B>(move p: Pair<A, B>) -> Pair<B, A>`,
`struct Stack<T> { items: Vec<T> }` with `fn Stack.new<T>() -> Stack<T>`, `fn Stack.push<T>(mut s: Stack<T>, move x: T)`,
`fn Stack.top<T>(s: Stack<T>) -> Option<view T>`; `let s: Stack<str> = Stack.new()`.
Derives: `@derive(Copy, Eq, Ord, Hash, Show, Default)`; never derive `Clone` (`.clone()` is built in).

## 11. Loops and iteration

```blood
for i in 0..5 { }                       // for (0..5) |i|
for i in 1..=3 { }
for c in bytes { }                      // for (bytes) |c|
for it in mut items { it.n *= 10 }      // for (items) |*it|
for ix in 0..parts.len() { parts[ix] }  // index + item (there is no .enumerate())
while i < bytes.len() && bytes[i] != ',' { i += 1 }
let found = for x in parts { if x == "cd" { break true } } else { false }
let idx = loop (j: u64 = 0) {           // while (cond) : (j += 1) with a result
    if j >= bytes.len() { break j }
    if bytes[j] == 'e' { break j }
    continue(j + 1)
}
loop { i -= 1; if x == 0 { break } }    // plain loop needs a break or return
for l in "x\ny\r\nz".lines() { }        // Vec<str>, allocates; strips \n and \r\n
let parts = s.split(",")                // Vec<str> (owned)
let views = std.text.split_views(s, ",")   // Vec<view str> (no copies)
for c in s.chars() { }                  // c: u32 code point
let twice: Vec<u64> = [x * 2 for x in [1u64, 2, 3] if x != 2]
let total = items.fold(0u64) { acc, it => acc + it.n }
```
Zero-allocation line walk over bytes: `std.bytes.next_line(src, mut at) -> u64` (**UNVERIFIED**
usage; see `blood guide bytes`). No labelled break; nested search returns from a helper:
`fn find_nested(grid: Vec<Vec<u64>>, want: u64) -> Option<(u64, u64)>`.

## 12. Sorting, Map, Set

```blood
let v: Vec<u64> = [3, 1, 2]
v.sort()
rows.sort_by { a, b => a.name.cmp(b.name) }          // stable ("keeping equal items in order")
rows.sort_by { a, b => b.n.cmp(a.n) }                // descending
let xs: [u64; 5] = [5, 3, 9, 1, 4]
std.slice.sort(mut xs)                               // also std.slice.sort_by(mut xs) { a, b => .. }

let m: Map<str, u64> = []
m.insert("x", 1)
assert m.contains("x")
assert (m.lookup("y") ?? 0) == 2                     // clones the value
if m.get_view("x") is .Some(val) { assert val == 1 } // borrows
m.for_each { k, val => sum += val + k.len() }        // no `for x in m`
for key in m.keys_view() { }
let _ = m.remove("x")                                // returns Option<V>
let s: Set<u64> = []
let _ = s.insert(4)                                  // returns bool
@derive(Eq, Hash, Copy) struct Key { a: u32, b: u32 }
let km: Map<Key, str> = []
```
`Map` keeps insertion order until a `remove` (`shift_remove` keeps it). Maps are unseeded.
`items.pop()?` fails `NotFound` when empty; `items.truncate(0)`; `items.is_empty()`.

## 13. Embedding files, build options, feature flags, arch

There is no `@embedFile` (`@include_bytes(...)` in a `const` is a syntax error; it exists only
as a comment in the compiler), no `build.zig`, no `-D` options, and `@target` is only for C
bindings (`@target marks a foreign op or a top-level @c_fn/@export function`).

Working replacement: generate one `.blood` file before `blood build` (verified, `p3/gen.sh`):

```sh
#!/bin/sh
{
  echo "// GENERATED by gen.sh - do not edit"
  echo "namespace p3.build"
  echo "pub const VERSION: str = \"${VERSION:-0.0.0}\""
  echo "pub const COMMIT: str = \"${COMMIT:-unknown}\""
  echo "pub const NO_SKILLS: bool = ${NO_SKILLS:-false}"
  printf 'pub const PROMPT: str = r###"'
  cat prompt.txt
  echo '"###'
} > build_options.blood
```
A raw string keeps `$name`, `${x}`, `"` and `\n` verbatim (tested with all four in the file);
pick more `#` than any `"#` run in the text. The echo adds one trailing newline. Binary files
would need a generated `[u8; N]` literal (**UNVERIFIED**).

Use: `p3.build.VERSION`, `const VERSION_LINE: str = "${p3.build.VERSION} (${p3.build.COMMIT})"`,
`if p3.build.NO_SKILLS { 0 } else { 1 }` (both branches are type-checked; the dead one is left
to the optimiser). The manifest also has a `version` field, but nothing reads it from code
(**UNVERIFIED** that no API exists).

Arch: `std.os.host_cpu()` returns `std.os.CpuArch` (`.X86_64` / `.Aarch64`) at run time via
`uname`, cached; std's own comment says "std has no compile-time arch fact yet".
`match std.os.host_cpu() { .X86_64 => "x86_64", .Aarch64 => "aarch64" }` verified.
`std.os.target() is .Linux` verified. awl's per-arch code is mostly raw syscall numbers, which
disappear because Blood goes through libc.

## 14. Allocation model, RSS, traps

- No allocator parameter. `str`, `Vec`, `Map`, `Bytes`, `Box` allocate from the libc heap and
  free when their owner goes out of scope. No leaks to manage, no arena needed for correctness.
- Measured (`p5`, release, glibc): 2M iterations making a heap string plus a 3-element
  `Vec<str>`: 152 ms, RSS 1760 -> 1776 kB. Static musl build of the same: 302 ms, RSS 452 -> 472 kB.
- `Bytes.with_capacity(1 << 30)` then one push: RSS 1848 kB. So awl's "reserve 1 GB virtual, touch
  pages as used" `Buf` maps to a big `with_capacity` (growth otherwise reallocates and copies).
- A `Bytes` grown to 149 MB showed 180 MB RSS while live and 34 MB after it was dropped.
- Reuse buffers in loops: `out.clear()` keeps capacity.
- Scratch slices: `provide { std.mem.Arena } { let tmp: [u64] = std.slice.new<u64>(n, 0); ... }`
  (verified); the slice cannot leave the block (`region_escape_return`).
- Hidden clones to avoid: `v.get(i)`, `m.get(k)`/`lookup`, `Vec.slice`, `filter`, `Map.keys()`.
  Use `v[i]`, `get_view`, `v.view_of()[a..b]`, `retain`, `keys_view()`.
- Allocation budget for a test: `@budget(max_heap_allocs: 0)` on a private wrapper (**UNVERIFIED**).

What the user sees (built binary, verified):

```
blood trap: bounds_check in p1:p1.work#9fd4...d676 at main.blood:15: index 3 out of bounds for len 1
backtrace:
  #0 0x55e988fc3f72
  ...
exit=101
blood trap: integer_overflow in p1:p1.work#... at main.blood:20          exit=101
blood trap: assertion_failed in p1:p1.work#... at main.blood:24          exit=101
```
An uncaught failure from `main` prints `blood failure: ..` and exits 1 (**UNVERIFIED**; my `main`
caught everything). Traps skip `defer`, so the terminal is not restored: awl must keep the tty
restore path out of trap range (validate indexes, use `get_view`, `saturating_sub`, `checked_*`)
or install its own handler via libc (**UNVERIFIED**).

## 15. Tests

- Put tests in a sibling `foo_tests.blood` with the **same namespace** as `foo.blood`; they see
  its `priv fn`s. Inline `test "..." { }` in a normal file also works (`blood new` does that).
- `blood test` (all), `blood test FILE.blood` (that file's tests; a non-test file runs its sibling
  tests), `blood test -k TEXT` (name filter), `blood test "p3.arena"` (exact name = namespace + title),
  `blood test --list`, `--show-output` (shows `dbg(x)` as `file:line: value`), `--release`.
  No match: `refused nomatch: no matching tests`, exit 2.
- Result line: `ok listed=0 picked=7 executed=5 passed=7 failed=0 skipped=0 refused=0 cached=2`.
  `refused` means a compile error in that test or something it reaches; results are cached.
- A failed assert shows both sides: `"Kind.Num" != "Num"`.
- Assert helpers outside a test body need `needs { std.r#test.Asserts }` (`test` is a keyword, hence `r#test`):
  `fn check_eq(a: u64, b: u64) needs { std.r#test.Asserts } { assert a == b }`.

Fixtures and fakes (all verified in `p3/env_tests.blood`):

```blood
pub service Llm { fn ask(q: str) -> str fails { LlmError }; }
pub struct LlmError { pub code: u64 }
pub layer Llm.Fake(move answers: Vec<str>): Llm {
    let i: std.sync.Atomic<u64> = std.sync.Atomic.new<u64>(0)
    fn ask(q: str) -> str fails { LlmError } {
        let n = i.fetch_add(1, std.sync.Ordering.Relaxed)
        if n >= answers.len() { fail LlmError { code: 429 } }
        answers[n].clone()
    }
}
pub fn chat(q: str) -> str needs { Llm } { Llm.ask(q) catch { LlmError { code } => "error $code" } }

test "fake service" {
    provide { Llm.Fake(["one", "two"]) } {
        assert chat("a") == "one"
        assert chat("b") == "two"
        assert chat("c") == "error 429"
    }
}
test "tempdir" {
    provide { std.sys.Host } {
        let t = std.r#test.TempDir.with_prefix("p3")?
        defer std.r#test.TempDir.close_quiet(move t)
        save(t.join("a/b"), "hi")?
        assert std.sys.Fs.read_text(t.join("a/b/out.txt"))? == "hi"
    }
}
test "memfs" {
    provide { std.sys.MemFs } {
        save("/x/y", "mem")?
        assert std.sys.Fs.exists("/x/y/out.txt")?
    }
}
test "capture stdout" {
    provide { std.sys.Stdio.Capture } {
        std.sys.Stdio.write_out("abc")?
        assert std.sys.Stdio.CaptureControl.stdout_text()? == "abc"
    }
}
```
with `pub fn save(dir: str, text: str) needs { std.sys.Fs } fails { std.sys.IoError } { std.sys.Fs.make_dir_all(dir)?; std.sys.write_text(std.path.join(dir, "out.txt"), text)? }`.
Also in std (**UNVERIFIED**): `std.sys.Clock.Fixed`, `Clock.Test`, `Env.Test`, `Random.Fixed`, `Stdio.Null`.

`blood lint` flags `unwired_export` on every `pub fn` that only tests reach, and `unmarked_copy`
on structs that could be `@derive(Copy)`. Expect noise until `main` calls everything.

## 16. Build

```
blood check                       # whole package
blood build -o awl                # release by default, 2.3 s for a small program; dynamic glibc, PIE, stripped
blood build --target x86_64-unknown-linux-musl -o awl     # static (musl-gcc is installed here)
blood build --opt z -o awl        # 134 KB -> 101 KB hello world
blood run -- args
```
`--target aarch64-unknown-linux-gnu` failed here (`ld.lld-18: error: unable to find library -lgcc_s`),
and `aarch64-unknown-linux-musl` failed with
`missing musl CRT or static libc for aarch64-unknown-linux-musl: install musl-dev ... or set BLOOD_MUSL_SYSROOT`.

## 17. Every trap I hit, in order

| # | What I wrote | Diagnostic | Fix |
|---|---|---|---|
| 1 | `(t[0].run)(4)` | `not_built_yet: construct: malformed` | `let g = t[0].run; g(4)` |
| 2 | `assert "$k" == "Num"` | failed: `"Kind.Num" != "Num"` | Show prints `Type.Variant` |
| 3 | `n += 1` on a layer `let` | `cannot_mutate_immutable_borrow` | `Atomic` / `Shared<Mutex<T>>` |
| 4 | `out.push_char(c - 32)` | `type_mismatch: ... refined type's rule: construct it with \`std.text.Char(x)\`` | `std.text.Char(c - 32)` |
| 5 | `tail_bytes(..) == "ef"` | `expected \`[u8]\`, found \`str\`` | `.eq(b"ef")` or `== b"ef"[..]` |
| 6 | `const fn f()` | `syntax_error: \`fn\` is a keyword; use \`r#fn\` to name it` | plain `fn` |
| 7 | `dyn Shape` | `Blood has no trait objects yet` | enum / generic / service |
| 8 | `parts.enumerate()` | `no method \`.enumerate\` on \`std.Vec<str>\`` | index loop |
| 9 | `"abc".to_upper()` | `no method \`.to_upper\` on \`str\`` | `.upper()` / `std.text.ascii_upper_str` |
| 10 | `try work()` with two failure types | `\`try\` wraps exactly one failure ...` | `let o: Option<T> = try ..` or `catch` |
| 11 | `@include_bytes("f")` | `syntax_error: expected an unescaped identifier` | generated `.blood` file |
| 12 | `Fs.exists(p)` / `stdout_text()` unhandled | `unhandled_failure: ... raises \`std.sys.IoError\`` / `std.Malformed` | add `?` |
| 13 | `-> never` | `unbound_name: never` | no never type; `assert false` |
| 14 | `x as u64` | `Blood has no \`as\` cast operator; use \`.to_u64()\` instead` | `.to_u64()` |
| 15 | `let a = 1 let b = 2` | `expected a newline or ';'` | `;` or newline |
| 16 | `fn(str) -> str needs { Out }` as a type | `syntax_error: expected comma, newline or }` | enum dispatch |
| 17 | `enum Color { Red = 1 }` | `syntax_error: expected comma, newline or }` | `code()`/`from_code()` |
| 18 | a `match` missing a variant | `non_exhaustive_match: no arm matches \`Zero\`` | add arm or `_ =>` |
| 19 | `f(arg) catch {..}` where `f` is a pure fn pointer | `type_mismatch: the operand of \`?\` is a call that can fail ...` | nothing to catch |
| 20 | effectful fn stored in a struct | `second_class_closure: cannot pass named \`fn\` ...` | enum dispatch |
| 21 | layer op calling its own service | `service_wiring ... hint: add \`needs { p5.Ctx }\`` | do not; restructure |
| 22 | `App.with` re-entered | run-time `requires_violation in std.sync.mutex_trap_deadlock` | no service calls inside the closure |
| 23 | `sb.push("a")` on `std.text.Builder` | `dot_call: push` | `push_str` |
| 24 | `const K` in a fn / nested `fn` / `outer:` label | syntax errors quoted in section 2 | `let` / top-level fn / flag |
| 25 | `u128`, `usize` | `unbound_name: u128`; `hint: \`usize\` is \`u64\`` | `u64` |
| 26 | `if o is .Some(p) { p.x = 5 }` | **no diagnostic**, the write is lost | rebuild the payload (section 3) |
| 27 | `@target(os: "linux")` on a normal fn | `@target marks a foreign op or a top-level @c_fn/@export function` | run-time `std.os.target()` |
| 28 | `'é'` | `not_built_yet: construct: malformed` | `0xe9` or a string |
| 29 | `blood test` green but `blood check` red | unreached code is not checked by `test` | always run `blood check` |
| 30 | one syntax error anywhere | the whole package refuses to load, one error at a time (`--all-errors` shows more) | fix parse errors first |

## 18. Zig construct -> Blood construct

| Zig | Blood |
|---|---|
| `const x = @import("x.zig");` | nothing; write `awl.x.name` |
| `pub fn` / file-private `fn` | `pub fn` / `priv fn` |
| `pub const N = 5;` | `pub const N: u64 = 5` |
| `var g: T = ...;` (file level) | field of a state struct passed `mut`, or a `service` + stateful `layer` |
| `threadlocal var` | not needed (single-threaded); same as above |
| `const S = struct { a: u32 = 0, pub fn f(self: *S) void {} };` | `pub struct S { a: u32 = 0 }` + `pub fn S.f(mut s: S) { }` |
| `S{ .a = 1 }` / `.{ .a = 1 }` | `S { a: 1 }` |
| `enum { a, b }` | `@derive(Copy, Eq) enum E { A, B }` |
| `union(enum) { a: u32, b: struct {..}, c }` | `enum U { A(u32), B { x: u64, y: u64 }, C }` |
| `switch (u) { .a => \|v\| ..., else => ... }` | `match u { .A(v) => ..., _ => ... }` |
| `?T`, `null`, `x.?` | `Option<T>`, `.None`, `x ?? d` / `let .Some(v) = x else { .. }` |
| `if (opt) \|v\| {}` / `while (it.next()) \|v\|` | `if opt is .Some(v) { }` / `while it.next() is .Some(v) { }` |
| `x orelse y` | `x ?? y` |
| `error{A,B}!T` | `-> T fails { A, B }` with `struct A {}` or one `enum Err { A, B }` |
| `return error.A;` | `fail A {}` / `fail .A` |
| `try f()` | `f()?` |
| `f() catch \|e\| ...` | `f() catch { E { .. } => ... }` / `f() ?? default` |
| `defer` / `errdefer` | `defer` / `errdefer` (skipped on traps) |
| `@panic("m")` / `unreachable` | `assert false` (trap, exit 101); print the message first |
| `[]const u8` | `[u8]` or `str` / `view str` |
| `[]u8` | `mut d: [u8]` |
| `[N]u8`, `var b: [N]u8 = undefined` | `[u8; N]`, `let b: [u8; N] = [0; N]` |
| `[_]u8{1,2}` / `"abc"` as bytes | `[1, 2]` / `b"abc"` |
| `a[i..j]`, `a.len` | `a[i..j]`, `a.len()` |
| `std.mem.eql(u8, a, b)` | `a == b` (str) / `a.eq(b)` (bytes) |
| `std.mem.indexOf` / `indexOfScalar` | `s.find(t)` / `d.find_byte(0, d.len(), c)`, `std.bytes.find_byte_opt` |
| `std.mem.startsWith` / `trim` / `splitScalar` | `.starts_with` / `.trim()`, `std.bytes.trim_ascii` / `.split`, `std.text.split_views` |
| `@memcpy` / `@memset` | `std.slice.copy_bytes(mut dst, src)` / `std.slice.fill(mut xs, v)` |
| `std.ArrayList(T)` | `Vec<T>` |
| `std.StringHashMap(V)` / `AutoHashMap` | `Map<str, V>` / `Map<K, V>` with `@derive(Eq, Hash)` |
| `std.sort.block(T, xs, {}, lessThan)` | `xs.sort()` / `xs.sort_by { a, b => a.k.cmp(b.k) }` |
| allocator, arena, `FixedBufferAllocator` | none; owners free themselves; `provide { std.mem.Arena }` for scratch slices |
| `usize` / `u21` / `u128` | `u64` / `u32` / none |
| `@intCast`, `@truncate`, `@as`, `@bitCast` | `.to_u8()` ... `.to_i64()` (never trap, keep low bits) |
| `@intFromEnum` / `@enumFromInt` | hand-written `code()` / `from_code()` |
| `@intFromBool(b)` | `if b { 1 } else { 0 }` |
| `+%` `-%` `*%` | `.wrapping_add/sub/mul`, or `@overflow(wrap)` on the fn |
| `+\|` `-\|` | `.saturating_add` / `.saturating_sub` |
| `std.math.add` (checked) | `.checked_add(b)?` (fails `std.Overflow`) |
| `@min/@max`, `@clz/@ctz/@popCount` | `std.num.min/max`, `.leading_zeros()/.trailing_zeros()/.popcount()` |
| `std.fmt.parseInt(T, s, 10)` | `std.num.parse_u64(s)?` (`parse_u32`, `parse_i64`, `parse_u64_radix(s, 16)`) |
| `std.fmt.bufPrint` / `w.print("{d} {s}", ..)` | `"$n $s"`, or `b.push_u64(n)` / `b.push_str(s)` on `Bytes` |
| `{x:0>4}` | `std.text.fmt_hex_u64(x, 4)` / `b.push_hex(x, 4, .Lower)` |
| `a ++ b` (comptime) | `const C: str = "${A}${B}"` |
| `comptime` block / `inline for` | a `const` initialised by a normal fn; no type reflection |
| `fn F(comptime T: type) type` | `struct F<T>` + `fn F.m<T>(..)`; no arithmetic on `T` |
| `anytype` with a duck-typed method | `<T: Trait>` |
| `*const fn (A) R` (pure) | `fn(A) -> R` |
| `*const fn` that does I/O or fails | enum + `match`, or a `service` |
| closure-like context struct + fn | closure literal `{ x => ... }` passed at the call |
| interface via vtable struct | `service` + `layer` (dynamic), `trait` + generics (static) |
| `@embedFile("x")` | generated `const X: str = r#"..."#` |
| `@import("build_options").version` | generated `awl.build.VERSION` |
| `builtin.cpu.arch` | `std.os.host_cpu()` at run time |
| `test "name" { try expectEqual(a, b); }` | `test "name" { assert b == a }` in `x_tests.blood` |
| `std.testing.tmpDir` | `std.r#test.TempDir.with_prefix("p")?` under `provide { std.sys.Host }`, or `provide { std.sys.MemFs }` |
| `zig build test -Dtest-filter=x` | `blood test -k x` |
| `std.debug.print` | `dbg(expr)` (stderr, stripped in release) / `std.sys.Stdio.eprintln(s)` |
| `std.process.exit(n)` | return `u8` from `main` |
