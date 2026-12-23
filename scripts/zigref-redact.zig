// Reference output for src/redact_tests.blood ("differential: ..."), from the Zig code itself.
// Not part of any build. To run it, put it beside the Zig sources:
//     mkdir /tmp/ref && cp src/*.zig scripts/zigref-redact*.zig /tmp/ref && cd /tmp/ref && zig run zigref-redact.zig > out
// The Blood test redoes the same steps with the same generator and pins the length of `out` and
// its FNV-1a (64 bit): python3 -c "import sys;d=open('out','rb').read();h=0xcbf29ce484222325
// for c in d: h=((h^c)*0x100000001b3)&(2**64-1)
// print(len(d),h)"
// Change both sides together.
const std = @import("std");
const redact = @import("redact.zig");

var x: u64 = 43;
fn rnd() u64 {
    x = x *% 6364136223846793005 +% 1442695040888963407;
    return x >> 33;
}
const aws_id = "AK" ++ "IA" ++ "Z3QX7M2LPNW4RTY6";
const ghp = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
const sk = "sk" ++ "-ant-api03-" ++ "Q7d9KfL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k-Xy_Z";
const slk = "xo" ++ "xp-" ++ "2741063-48261957-Zq9VbN3mK7wR";
const jw = "ey" ++ "JhbGciOiJIUzI1NiJ9.ey" ++ "JzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk";
const pem_key = "-----BEGIN OPENSSH " ++ "PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n-----END OPENSSH " ++ "PRIVATE KEY-----";
const stripe = "sk" ++ "_live_" ++ "51HqZ8kL2mN4pR6sT8vW0xY2zA4bC6";
const google = "AI" ++ "za" ++ "SyD4kL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k";
const gitlab = "gl" ++ "pat-" ++ "x7Kq2LmN4pR6sT8vW0yZ";
const hf = "hf" ++ "_" ++ "QzKpLmNbVcXzAsDfGhJkLqWeRtYuIoPaSd";
const npm = "np" ++ "m_" ++ "Q7d9KfL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k";
const aws_secret = "wJalrXUtnFEMI" ++ "/K7MDENG/" ++ "bPxRfiCY" ++ "EXAMPLEKEY";
const grep_on = "\x1b[01;31m\x1b[K";
const grep_off = "\x1b[m\x1b[K";
const l = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d";
const h = "-----BEGIN RSA " ++ "PRIVATE KEY-----";
const e = "-----END RSA " ++ "PRIVATE KEY-----";
const parts = [_][]const u8{
    ghp,        sk,         jw,          aws_id,                   aws_secret,   slk,                      h,                         h,                 e,                            e,
    l,          l,          l ++ "\n",   l ++ "\n",                l[0..20],     "\n",                     "\n",                      "\n",              "\\n",                        "\r\n",
    "\x1b[32m", grep_on,    grep_off,    "\x1b[20G",               "\\u001b[1m", "aws_secret_access_key=", "\"SecretAccessKey\": \"", " ",               ": ",                         ".",
    "-",        "_",        "/",         "+",                      "k.pem:12:",  "     7\t",               "word",                    "the end is here", "DEK-Info: AES-128-CBC,0A1B", "-----BEGIN CERTIFICATE-----",
    "\r",       "\\033[1m", "-----END ", "PRIVATE " ++ "KEY-----", gitlab,       "x.",
    // more than the Zig test has
    "\x1b[38;5;231m", "\x1b(B", "^[[1m", "\\e[", "\x1b[", "\x1b", "\\", "sk-", "eyJ", "AKIA", "ASIA", "xoxb-", "=", ",", "\"", "Proc-Type: 4,ENCRYPTED", "\t", "> ", "1234",
    "ABCDEFGHIJ0123456789", "abcdefghijklmnopqrstuvwxyz0123456789ABCD", "SecretAccessKey", "AWS_SECRET_ACCESS_KEY", ".eyJ", "MIIEowIBAAKCAQEAq7Bz", stripe, google, hf, npm, pem_key,
    "-----BEGIN ", "-----BEGIN OPENSSH ", "github_pat_", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "\\x1b[0m", "\x1b[K", "'", "y", "KEY", "_KEY", "5rS7tU9v==\n", "     8\t", "a.pem-2-", "\\t",
};
fn bit(b: bool) u8 {
    return if (b) '1' else '0';
}
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var obuf: [1 << 16]u8 = undefined;
    var fw = std.Io.File.stdout().writer(io, &obuf);
    const w = &fw.interface;
    var text: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var sb: [redact.stub_max]u8 = undefined;
    for (0..4000) |round| {
        var n: usize = 0;
        for (0..1 + rnd() % 12) |_| {
            const p = parts[rnd() % parts.len];
            @memcpy(text[n..][0..p.len], p);
            n += p.len;
        }
        const t = text[0..n];
        try w.print("#{d}\n", .{round});
        @memcpy(b[0..n], t);
        const r = redact.scan(b[0..n]);
        try w.writeAll(b[0..r.len]);
        try w.print("\n{d} {d} {d} {s}\n", .{ r.len, r.hits, r.kinds, redact.names(r.kinds, &sb) });
        const open = rnd() % 2 == 0;
        const from = if (rnd() % 3 == 0) rnd() % (n + 1) else 0;
        const near = if (rnd() % 4 == 0) rnd() % 200 else 0;
        @memcpy(b[0..n], t);
        const q = redact.scanPart(b[0..n], .{ .open = open, .from = from, .near = near });
        try w.writeAll(b[0..q.len]);
        try w.print("\n{d} {d} {d} {d} {d}\n", .{ q.len, q.hits, q.kinds, q.start, q.sure });
        const k = rnd() % (n + 1);
        try w.print("{d} {d} {c} {d} {d} {d} {d} {d}\n", .{ redact.edge(t), redact.lead(t), bit(redact.keyLike(t)), redact.pemRest(t), if (redact.find(t, "-----BEGIN")) |i| @as(i64, @intCast(i)) else -1, redact.edge(t[0..k]), redact.lead(t[k..]), redact.pemRest(t[k..]) });
        const at = rnd() % (n + 1);
        if (redact.stub(t, at, &sb)) |s| {
            try w.print("{d} {d} ", .{ at, s.from });
            try w.writeAll(s.line);
            try w.writeByte('\n');
        } else try w.print("{d} n\n", .{at});
        var keys = redact.Keys{ .s = t };
        var lo: usize = 0;
        while (lo < n) {
            const hi = if (std.mem.indexOfScalarPos(u8, t, lo, '\n')) |i| i + 1 else n;
            try w.writeByte(bit(keys.cut(lo, hi)));
            lo = hi;
        }
        try w.writeByte('\n');
    }
    try w.flush();
}
