
## 2026-12-23, leaf-fmt: awl.utf8, awl.width, awl.fmt, more of awl.zig, and three Zig 0.16 formatting facts

Landed in the home tree; `blood check` clean, 94 tests pass there.

### Corrections to CONVENTIONS.md (each one is the output of `zig run`, Zig 0.16.0)

1. Section 10.3 says "A width pads to code points". Wrong: Zig 0.16 pads to BYTES
   (`Io.Writer.alignBuffer` uses `buffer.len`). `[{s:<3}]` of "é" is `[é ]`, one space.
   `awl.buf` now does that. If a row of yours lines up text that may hold non-ASCII with
   `{s:<12}`, it is misaligned in the Zig program too: port it as it is.
2. A SIGNED integer that is not negative gets a plus sign whenever the placeholder has a width:
   `{d:0>2}` of an `i64` 5 is `+5`, of 0 is `+0`; `{d: >4}` of an `i32` 7 is `  +7`; `-5` at
   `{d:0>4}` is `00-5`. Without a width there is no plus. `awl.buf` now does that for `.I(..)`.
   So the Arg must follow the ZIG type of the argument: `.U` for u8..u64, usize and for a
   comptime integer literal, `.I` only for i8..i64/isize. The Zig sources know the quirk
   (log.zig casts to u64 before `{d:0>2}`); a `+` in your output means you passed `.I` for
   something unsigned in Zig.
3. `{u}` is never padded (`{u:>3}` of 'A' is `A`). A NaN with the sign bit prints `-nan`
   (a run-time `0.0 / 0.0` on x86-64 is one).
4. `std.fmt.parseInt` of an unsigned type reads a negative text digit by digit: "-1x" is
   Overflow (the 1 comes first), "-0x" in base 10 is InvalidCharacter. `awl.zig.parse_uint` gave
   InvalidCharacter for the first; fixed. `awl.zig.index_of_pos(h, start, "")` with `start` past
   the end is `.Some(start)` as in Zig (was `.None`).

### New namespaces (no Zig file behind them)

    awl.utf8   byte_sequence_length(c) -> u64 fails Err      utf8ByteSequenceLength (Utf8InvalidStartByte)
               seq_len_or(c, dflt) -> u64                    `utf8ByteSequenceLength(c) catch dflt`, no failure path
               decode(bytes) -> u32 fails Err                utf8Decode; decode_opt(bytes) -> Option<u32> for `catch null`
               encode(cp, mut out) -> u64 fails Err          utf8Encode (the length)
               codepoint_sequence_length(cp) fails Err       valid_codepoint(cp) -> bool
               count_codepoints(s) -> u64 fails Err          count_or_len(s) for `utf8CountCodepoints(s) catch s.len`
               validate_slice(s) -> bool                     next_codepoint(s, mut i) -> Option<u32> (valid text only)
    awl.width  cells(c) -> u64                 screen.cells          esc_end(l, i)        screen.escEnd
               cells_of(s)  clip_cells(s, max)  step(s, i, mut cols)  row_end(s, w)        ui.cellsOf / clipCells / step / rowEnd
               plain_text(mut out, s) -> u64   ui.plainText          escape_end(s, i)     ui.escapeEnd
               plain_ascii(s)                  ui.plainAscii         invisible(cp: u32)   ui.invisible
    awl.fmt    parse_float(s) -> f64 fails Err              std.fmt.parseFloat(f64, s) (InvalidCharacter; no hex floats)

The ports of screen, ui, fit, wrap, diff, owl call `awl.width.*` (or keep a one-line function
of the Zig name that does); `fit.escape` and `fit.piece` stay in awl.fit. `awl.utf8.decode` is
Zig's to the letter: ONE byte decodes to that byte (0x80..0xff too), and a slice shorter than
its lead byte asks for is computed on as the ReleaseSmall binary does (Zig only asserts the lead
byte's form). `awl.buf.utf8_seq_len` / `utf8_decode` stay for awl.buf's own use (they return 0 /
`.None` where the awl.utf8 ones fail); use awl.utf8 in new code.
The new error names are in `awl.err.E`: Utf8InvalidStartByte, Utf8ExpectedContinuation,
Utf8OverlongEncoding, Utf8EncodesSurrogateHalf, Utf8CodepointTooLarge,
Utf8CannotEncodeSurrogateHalf, CodepointTooLarge, TruncatedInput.

There is NO `awl.mem`: std.mem / std.ascii stay in `awl.zig` (section 10.4), which gained

    index_of_none_pos(h, start, set)   index_of_diff(a, b) -> Option<u64>   all_equal(s, c)
    order(a, b) -> Order (.lt .eq .gt)   less_than(a, b)
    replace(input, needle, replacement, mut output) -> u64 (how many)   replacement_size(input, needle, replacement)
    reverse(mut s)   rotate(mut s, amount)   concat(parts: [[u8]]) -> Vec<u8>
    index_of_ignore_case_pos(h, start, n)   lower_string(mut out, s) -> u64   upper_string(mut out, s) -> u64
    div_ceil(a, b)   lossy_u32(x: i64) -> u32      (std.math.clamp is std.num.clamp; readInt is std.bytes.load_u32_be ...)

Zig 0.16 renamed trimLeft/trimRight to trimStart/trimEnd: the sources say `std.mem.trimStart`
and `trimEnd`; they are `awl.zig.trim_left` / `trim_right`.

### Differential tests against Zig: how to add one

`scripts/zigref.sh` builds `scripts/zigref-ref.zig` (+ the functions it cuts out of
src/screen.zig and src/ui.zig) and prints one checksum per family; the Blood tests named
`zig 0.16: ...` walk the same generated inputs (`awl.zigref.Rng`, `pick`, `text` in
src/zigref_tests.blood, a test-only file) and assert that checksum. To pin a function of your
module: add a family to zigref-ref.zig that folds the Zig function's results with `hu` / `hb`,
mirror it in your `_tests.blood` with `awl.zigref.H` (`x.u`, `x.b`, `x.o`, `x.t`), paste the
number. On a mismatch: `scripts/zigref.sh FAMILY t > z.txt`, set `x.on = true` and
`x.dump(path)` in the test, `diff`. 100000 cases cost about a second.

## 2026-12-23, leaf-json: awl.js (std.json) and awl.jint

Landed: `src/js.blood`, `src/js_tests.blood`, `src/js_corpus_tests.blood` (GENERATED),
`src/jint.blood`, `src/jint_tests.blood`, `scripts/js-ref.zig`, `scripts/js-corpus.py`.

### What to use for JSON (there is no Zig file behind awl.js)

Do NOT use Blood's `std.json` (`Cursor`, `decode<T>`, `push_str`) in awl code: its rules are
not Zig's (lazy validation, lone surrogates become U+FFFD, its own error type, u64 refuses
`12.0`). `awl.js.Scanner` is a state-for-state port of Zig 0.16's `std.json.Scanner` for
complete input and agrees with Zig on 1200 landed texts (and 30000 more in a one-off run):
tokens, pieces, cursor, error names.

    Zig                                                   Blood
    std.json.Scanner.initCompleteInput(a, text)           let sc = awl.js.Scanner.init_complete_input()   (the text goes to every call)
    sc.next()                                             sc.next(text)? -> awl.js.Token                  (.string(span), .partial_string(span), .partial_string_escaped(esc), .number(span), .true_ ...)
    sc.peekNextTokenType()                                sc.peek_next_token_type(text)? -> awl.js.TokenType   (.true_ .false_ .null_ for the keywords)
    sc.nextAllocMax(a, .alloc_if_needed, max)             sc.next_alloc_max(text, mut val, max)?          then awl.js.text(text, tok, val) -> [u8]
    sc.nextAlloc(a, .alloc_if_needed)                     sc.next_alloc(text, mut val)?
    sc.skipValue()                                        sc.skip_value(text)?
    sc.cursor / sc.stackHeight()                          sc.cursor / sc.stack_height()
    std.json.validate(a, s) catch false                   awl.js.validate(s)
    mcp.J.open/entry/item, mcp.get, mcp.str               awl.js.J.open(text, array) / j.entry(text) / j.item(text), awl.js.get(obj, key) -> Option<[u8]>, awl.js.str_(v) -> Option<Vec<u8>>
    std.json.Stringify.encodeJsonString(s, .{}, w)        awl.js.encode_json_string(mut out: Vec<u8>, s, false)   (awl itself writes strings with awl.buf.escape / str_, which is a different escaper)
    jint.Int(u32).parse(s)                                awl.jint.Int.parse(s, std.u32.MAX.to_u64()) -> Option<u64>   (u8: 255; u64, usize: std.u64.MAX)
    (try jint.Int(u32).jsonParse(a, source, o)).v         awl.jint.Int.json_parse(mut sc, text, max)?.v
    (try jint.Str.jsonParse(a, source, o)).v              awl.jint.Str.json_parse(mut sc, text)?.v        (a Vec<u8>)
    jint.empty                                            awl.jint.empty()

A typed parse (`std.json.parseFromSliceLeaky(struct {..}, a, s, .{ .ignore_unknown_fields = true })`)
is written out field by field with the steps of static.zig's innerParse; the header of
`src/js.blood` has the pattern, `typed_parse` in `src/js_tests.blood` a full example (optional
fields, a nested struct, a list of strings, duplicate / missing / unknown fields), and the
corpus checks that example against Zig:

    awl.js.object_begin(mut sc, s)?                 `{` or UnexpectedToken
    awl.js.next_field(mut sc, s, mut key)? -> bool  the next key into `key`; false at `}`
    awl.js.once(mut seen, i)?                       DuplicateField the second time field i comes (before its value is read)
    awl.js.parse_null(mut sc, s)? -> bool           `?T`: true when the value was null (taken)
    awl.js.parse_bool(mut sc, s)? -> bool
    awl.js.array_begin(mut sc, s)?  awl.js.array_next(mut sc, s)? -> bool      `[]const T`
    awl.js.parse_string(mut sc, s)? -> Vec<u8>      a bare `[]const u8` (a string, or an array of byte numbers)
    sc.skip_value(s)?                               an unknown field (ignore_unknown_fields); else `fail .UnknownField`
    `if seen & 1 == 0 { fail awl.err.Err { e: .MissingField } }`   after the loop, for each field with no default
    awl.js.end_of_document(mut sc, s)?              last: nothing may follow the value

A `jsonParse` hook (session.Content, llm.Says / Arch, plan.Raw / List) ports line for line onto
the same scanner: `source.peekNextTokenType()`, `source.next()`, `source.skipValue()`,
`source.nextAllocMax(..)` are the methods above. Error names are Zig's (plan.zig tests
`e == error.UnknownField`).

### One deliberate difference, and a defect it shows in the Zig program

`sc.skip_value(s)` asked to skip a `}` or `]` fails with SyntaxError. In Zig that is
`unreachable`: a panic in the Debug test build, undefined behaviour in the ReleaseSmall binary.
awl's own loops reach it on a list closed by the wrong bracket, `[1}`: `mcp.J.item` (text from
an MCP server) and `llm.Says.jsonParse` (a model listing). Port those loops as they are; with
awl.js they end in "not found" / an error instead.

### Compiler traps met

| What was written | Diagnostic | Fix |
|---|---|---|
| a `match` arm that is a block or ends in `)?`, followed by an arm that starts with `.` (`.a => { .. }` newline `.b => ..`) | `syntax_error: expected comma, newline or }` (or `expected a newline or ';'`) at the `=>` of the SECOND arm: the `.b` was read as a method call on the first arm | end such an arm with a comma: `.a => { .. },` |
| a statement ending in `}` and, on the next line, a last expression that starts with `.` (`.Some(x)`, `.None`) | the same errors | `return .Some(x)` |
| `Token.string(span)` where the variant has a lower-case name | `unsupported closure: a closure is second-class ..` | let the slot give the type: `let t: Token = .string(span)`, `return .string(span)` |
| `v.push(f()?.v)` (a field of a temporary) | `convention_mismatch: takes argument 2 by move, but this argument is view` | `let it = f()?` then `v.push(move it.v)` |

Zig side: `zig run x.zig` in a NEW folder printed the output of an earlier run of a file with
the same text whose `@import`ed data file had other contents (the shared cache answered).
Give such a run its own `--cache-dir` (scripts/js-corpus.py does).
