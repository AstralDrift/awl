# Source audit — 2026-12-26

Source-only findings; no Zig build or end-to-end reproduction yet. Blob identities: http.zig e30b44bcf3993ca65b2a2c568416f42a26a593ff; log.zig b1b6945a7df1f81bac738446803a849283fb8fb9; tools.zig 5cd75bc6d355be0ecd2ce1cc082b72a0b23c339d; doubts.zig 4bebc481a6516a0c9a30f98f8bb8c9efd1903728.

## Performance
- #422: HTTP send emits header, optional auth prefix/key/CRLF, blank line, each body segment separately. Plaintext authenticated single-segment request needs at least six send calls. Compare sendmsg with partial-iovec advancement against current implementation; preserve cancellation, EAGAIN, EINTR, deadlines, bytes and TLS path. Measure actual syscalls and p50/p95/p99 before adopting.
- #420: log.otherMs subtracts model/tool/retry sums with saturation. Millisecond rounding and overlapping intervals can hide error. Use monotonic nanosecond interval unions and explicit unknown time; retain old UI until validated.
- #421: tools bash path invokes shellBefore/noteSnap and treeSeen conditionally. Separate interactive undo, headless changes-on and headless changes-off. Use disposable 100/10k/100k file trees, clean and dirty, with no-op and mutating commands. Validate undo semantics before accepting optimization.

## Doubts
- #419: agent.ranNow forwards failed bash; doubts.settles accepts ranSince command text. A failed command can be treated as evidence; inspect refusal, timeout and background variants independently.
- doubts.settles returns yes if ran.full(); ran is a 4 MiB buffer. Saturation is not evidence. Test a newly raised doubt after saturation with an unsupported done claim; include legitimate task quotation control. Proposed change: remove unconditional success, retain valid task evidence, surface loss of command evidence.
- ranSince accepts any matching ellipsis-delimited piece via holdsWords; word-boundary substring matching can conflate unrelated commands. Test echo pytest versus pytest, and quoted multi-piece commands. Do not replace with exact string matching without testing legitimate citations.
- Doubt.from is a byte offset into ran, not an artifact revision. Test successful check followed by mutation before closure. A generic successful command cannot establish semantic correctness; preserve distinction between observed evidence and proven claim.

## Priority
First reproduce saturation and failed-check closure in Zig tests, then evaluate a minimal patch. Benchmark measurement integrity before performance optimization. No changes to production code in this commit.
