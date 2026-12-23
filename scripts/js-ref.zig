//! The reference for src/js_corpus_tests.blood: what Zig 0.16's std.json (and awl's jint.zig and
//! mcp.zig J reader on top of it) makes of each text of a corpus. scripts/js-corpus.py writes the
//! corpus next to a copy of this file as js_corpus_data.zig, runs it and turns the lines it
//! prints (on stderr) into the Blood test file. One line a text; awl.js must print the same.
const std = @import("std");
const data = @import("js_corpus_data.zig");
const jint = @import("jint.zig"); // a copy of src/jint.zig
const Int = jint.Int;
const Str = jint.Str;
const p = std.debug.print;

fn hex(s: []const u8) void {
    for (s) |c| p("{x:0>2}", .{c});
}

// mcp.zig's J reader, copied (one guard added in value()).
const J = struct {
    sc: std.json.Scanner,
    a: std.mem.Allocator,
    pub fn open(a: std.mem.Allocator, text: []const u8, array: bool) ?J {
        var j = J{ .sc = std.json.Scanner.initCompleteInput(a, text), .a = a };
        const tok = j.sc.next() catch return null;
        if (if (array) tok != .array_begin else tok != .object_begin) return null;
        return j;
    }
    pub fn entry(j: *J) ?struct { k: []const u8, v: []const u8 } {
        const k = switch (j.sc.nextAllocMax(j.a, .alloc_if_needed, j.sc.input.len) catch return null) {
            .string, .allocated_string => |x| x,
            else => return null,
        };
        return .{ .k = k, .v = j.value() orelse return null };
    }
    pub fn item(j: *J) ?[]const u8 {
        if ((j.sc.peekNextTokenType() catch return null) == .array_end) return null;
        return j.value();
    }
    fn value(j: *J) ?[]const u8 {
        const at = j.sc.cursor;
        // Not in mcp.zig: on `[1}` its item() asks skipValue to skip a `}`, which is `unreachable`
        // there (a panic in a safe build). awl.js.Scanner.skip_value says SyntaxError instead.
        switch (j.sc.peekNextTokenType() catch return null) {
            .object_end, .array_end => return null,
            else => {},
        }
        j.sc.skipValue() catch return null;
        return std.mem.trim(u8, j.sc.input[at..j.sc.cursor], " \t\r\n:,");
    }
};
fn get(a: std.mem.Allocator, obj: ?[]const u8, key: []const u8) ?[]const u8 {
    var j = J.open(a, obj orelse return null, false) orelse return null;
    while (j.entry()) |e| if (std.mem.eql(u8, e.k, key)) return e.v;
    return null;
}
fn str(a: std.mem.Allocator, v: ?[]const u8) ?[]const u8 {
    const x = v orelse return null;
    if (x.len == 0 or x[0] != '"') return null;
    var sc = std.json.Scanner.initCompleteInput(a, x);
    return switch (sc.nextAllocMax(a, .alloc_if_needed, x.len) catch return null) {
        .string, .allocated_string => |r| r,
        else => null,
    };
}

const T = struct {
    a: Str,
    n: ?Int(u32) = null,
    b: bool = false,
    l: ?[]const Str = null,
    o: struct { x: Str = .{ .v = "" }, y: ?Int(u8) = null } = .{},
    s: ?[]const u8 = null,
};

fn typed(a: std.mem.Allocator, s: []const u8, ignore: bool) void {
    const r = std.json.parseFromSliceLeaky(T, a, s, .{ .ignore_unknown_fields = ignore }) catch |e| {
        p("!{s}", .{@errorName(e)});
        return;
    };
    if (!ignore) {
        p("ok", .{});
        return;
    }
    p("a=", .{});
    hex(r.a.v);
    if (r.n) |n| p(";n={d}", .{n.v}) else p(";n=-", .{});
    p(";b={d}", .{@intFromBool(r.b)});
    if (r.l) |l| {
        p(";l=", .{});
        for (l) |x| {
            hex(x.v);
            p("/", .{});
        }
    } else p(";l=-", .{});
    p(";ox=", .{});
    hex(r.o.x.v);
    if (r.o.y) |n| p(";oy={d}", .{n.v}) else p(";oy=-", .{});
    if (r.s) |x| {
        p(";s=", .{});
        hex(x);
    } else p(";s=-", .{});
}

fn one(a: std.mem.Allocator, s: []const u8) !void {
    // A: validate
    p("v{d} ", .{@intFromBool(std.json.validate(a, s) catch false)});
    // B: whole tokens (nextAlloc), the cursor after each
    {
        var sc = std.json.Scanner.initCompleteInput(a, s);
        while (true) {
            const tok = sc.nextAlloc(a, .alloc_if_needed) catch |e| {
                p("!{s}@{d}", .{ @errorName(e), sc.cursor });
                break;
            };
            switch (tok) {
                .object_begin => p("{{", .{}),
                .object_end => p("}}", .{}),
                .array_begin => p("[", .{}),
                .array_end => p("]", .{}),
                .true => p("t", .{}),
                .false => p("f", .{}),
                .null => p("n", .{}),
                .number => |x| {
                    p("N", .{});
                    hex(x);
                },
                .allocated_number => |x| {
                    p("M", .{});
                    hex(x);
                },
                .string => |x| {
                    p("S", .{});
                    hex(x);
                },
                .allocated_string => |x| {
                    p("A", .{});
                    hex(x);
                },
                .end_of_document => {
                    p("E@{d}", .{sc.cursor});
                    break;
                },
                else => unreachable,
            }
            p("@{d},", .{sc.cursor});
        }
    }
    // C: the pieces next() gives
    p(" ", .{});
    {
        var sc = std.json.Scanner.initCompleteInput(a, s);
        while (true) {
            const tok = sc.next() catch |e| {
                p("!{s}@{d}", .{ @errorName(e), sc.cursor });
                break;
            };
            switch (tok) {
                .object_begin => p("{{", .{}),
                .object_end => p("}}", .{}),
                .array_begin => p("[", .{}),
                .array_end => p("]", .{}),
                .true => p("t", .{}),
                .false => p("f", .{}),
                .null => p("n", .{}),
                .number => |x| {
                    p("N", .{});
                    hex(x);
                },
                .string => |x| {
                    p("S", .{});
                    hex(x);
                },
                .partial_string => |x| {
                    p("p", .{});
                    hex(x);
                },
                .partial_string_escaped_1 => |x| {
                    p("e", .{});
                    hex(&x);
                },
                .partial_string_escaped_2 => |x| {
                    p("e", .{});
                    hex(&x);
                },
                .partial_string_escaped_3 => |x| {
                    p("e", .{});
                    hex(&x);
                },
                .partial_string_escaped_4 => |x| {
                    p("e", .{});
                    hex(&x);
                },
                .end_of_document => {
                    p("E", .{});
                    break;
                },
                else => unreachable,
            }
            p(",", .{});
        }
    }
    // D: skipValue from the start, then what is next
    p(" K", .{});
    {
        var sc = std.json.Scanner.initCompleteInput(a, s);
        if (sc.peekNextTokenType()) |_| {
            if (sc.skipValue()) |_| {
                p("@{d}h{d}", .{ sc.cursor, sc.stackHeight() });
                if (sc.peekNextTokenType()) |tt| p("{s}", .{@tagName(tt)}) else |e| p("!{s}", .{@errorName(e)});
            } else |e| p("!{s}@{d}", .{ @errorName(e), sc.cursor });
        } else |e| p("!{s}", .{@errorName(e)});
    }
    // E: the typed parser
    p(" T:", .{});
    typed(a, s, true);
    p(" u:", .{});
    typed(a, s, false);
    // F: the J reader
    p(" G:", .{});
    const g = get(a, s, "a");
    if (g) |x| hex(x) else p("-", .{});
    p(" g:", .{});
    if (str(a, g)) |x| hex(x) else p("-", .{});
    p(" I:", .{});
    if (J.open(a, s, true)) |j0| {
        var j = j0;
        while (j.item()) |x| {
            hex(x);
            p("/", .{});
        }
    } else p("-", .{});
    // G: std.json's own string, and the writer
    p(" Y:", .{});
    if (std.json.parseFromSliceLeaky([]const u8, a, s, .{})) |x| hex(x) else |e| p("!{s}", .{@errorName(e)});
    {
        var aw: std.Io.Writer.Allocating = .init(a);
        try std.json.Stringify.encodeJsonString(s, .{}, &aw.writer);
        p(" W:", .{});
        hex(aw.written());
        p(" U:", .{});
        if (std.unicode.utf8ValidateSlice(s)) {
            var au: std.Io.Writer.Allocating = .init(a);
            try std.json.Stringify.encodeJsonString(s, .{ .escape_unicode = true }, &au.writer);
            hex(au.written());
        } else p("-", .{});
    }
    // H: jint and sliceToInt on the text itself
    p(" P:", .{});
    if (Int(u8).parse(s)) |x| p("{d}", .{x}) else p("-", .{});
    if (Int(u32).parse(s)) |x| p(",{d}", .{x}) else p(",-", .{});
    if (Int(u64).parse(s)) |x| p(",{d}", .{x}) else p(",-", .{});
    p("\n", .{});
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    for (data.items) |s| {
        _ = arena.reset(.retain_capacity);
        try one(arena.allocator(), s);
    }
}
