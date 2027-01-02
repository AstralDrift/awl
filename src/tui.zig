//! Interactive prompt: a small raw-mode line editor, inline (no alternate screen).
//! SIGTERM, SIGQUIT and SIGHUP put the terminal back before awl exits (sys.catchQuit).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const ui = @import("ui.zig");
const agent = @import("agent.zig");
const image = @import("image.zig");
const session = @import("session.zig");
const http = @import("http.zig");
const Buf = @import("buf.zig").Buf;
const tools = @import("tools.zig");
const sandbox = @import("sandbox.zig");
const llm = @import("llm.zig");
const screen = @import("screen.zig");
const fit = @import("fit.zig");
const agents = @import("agents.zig");
const glance = @import("glance.zig");
const dash = @import("dash.zig");
const prompts = @import("prompts.zig");
const propose = @import("propose.zig");
const marked = @import("marked.zig");
const skills = @import("skills.zig");
const selcopy = @import("selcopy.zig");
const terminal = @import("terminal.zig");
const contain = @import("contain.zig");

var orig: linux.termios = undefined;
var have_orig = false;
var mode_signals = false;
var mode_set: linux.termios = undefined;

fn setMode(signals: bool) void {
    if (!have_orig) return;
    mode_signals = signals;
    var t = orig;
    t.lflag.ECHO = false;
    t.lflag.ICANON = false;
    t.lflag.ISIG = terminal.kernelSignals(signals);
    t.lflag.IEXTEN = false;
    t.iflag.IXON = false;
    t.iflag.ICRNL = false;
    t.cc[@intFromEnum(linux.V.MIN)] = 1;
    t.cc[@intFromEnum(linux.V.TIME)] = 0;
    t.cc[@intFromEnum(linux.V.QUIT)] = 0; // _POSIX_VDISABLE: no SIGQUIT (and core dump) mid-turn
    if (editor != null and !terminal.inFront()) {
        terminal.continued = true;
        return;
    }
    _ = linux.ioctl(sys.stdin, linux.T.CSETS, @intFromPtr(&t));
    mode_set = t;
    out("\x1b[?2004h"); // bracketed paste, asked for again each time: the shell turns it off around Ctrl-Z and fg
    out(terminal.keysOn());
}

fn leave() void {
    restore();
    @import("session.zig").writeLate();
}

/// Put the terminal back the way we found it (also called on panic).
pub fn restore() void {
    herdr.release();
    if (!have_orig) return;
    terminal.asks = false;
    terminal.away = false;
    const front = terminal.inFront();
    if (!front) {
        var set = linux.sigemptyset();
        linux.sigaddset(&set, .TTOU);
        _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
    }
    if (dash.on) dash.close(); // the agents view's alternate screen
    if (callview.on) callview.close();
    leaveFull();
    selcopy.stop();
    owlOff();
    settle(false);
    terminal.lend();
    sys.event = null;
    reports = false;
    if (front) {
        _ = linux.ioctl(sys.stdin, linux.T.CSETSW, @intFromPtr(&orig));
        out(terminal.keys_off ++ "\x1b[?2004l");
    }
    out("\x1b[?1004l\x1b[?25h\x1b[0m");
    if (title_on) out("\x1b[23;2t"); // the title the terminal had before
    title_on = false;
}

const everything_off = "\x1b\\\x1b[?2026l\x1b7\x1b[r\x1b8\x1b[=0u\x1b[>4m\x1b[?1049l" ++ screen.mouse_off ++ "\x1b[?2004l\x1b[?1004l\x1b[?7h\x1b[?25h\x1b]8;;\x1b\\\x1b[0m\r\n\x1b[J";

pub fn everythingOff() void {
    if (!have_orig or !terminal.inFront()) return;
    _ = linux.ioctl(sys.stdin, linux.T.CSETS, @intFromPtr(&orig));
    sys.show(sys.stdout, if (title_on) everything_off ++ "\x1b[23;2t" else everything_off);
}

const listing = @import("listing.zig");
const callview = @import("callview.zig");
const herdr = @import("herdr.zig");
const rewrap = @import("rewrap.zig");
const look = @import("look.zig");
const vector = @import("vector.zig");
const update = @import("update.zig");

fn settle(keep: bool) void {
    const end = sys.nowNs() + 300 * std.time.ns_per_ms;
    var b: [4096]u8 = undefined;
    var n: usize = 0;
    while (look.awaited() and n + look.part_max < b.len) {
        const left = (end -| sys.nowNs()) / std.time.ns_per_ms;
        if (!terminal.wait(@intCast(if (look.graphics) left else @min(left, 100)))) break;
        const k = terminal.read(b[n..]);
        if (k == 0) break;
        if (keep and (k > 1 or b[n] != 0)) n += k;
    }
    terminal.putBack(b[0..n]);
}

var title_on = false; // AWL_TITLE=off keeps the terminal's title
var title_mark: []const u8 = "";

/// The terminal's title: a state mark (⋯ working, ? waiting for you) and the folder's name.
fn setTitle(mark: []const u8) void {
    title_mark = mark;
    if (!title_on) return;
    var nb: [128]u8 = undefined;
    var n: usize = 0;
    const name = std.fs.path.basename(session.start_cwd);
    var i: usize = 0;
    while (i < name.len and n + 4 < nb.len) { // the name goes inside an escape sequence: no controls, no bidi marks
        const len = std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
        const ch = name[i..@min(i + len, name.len)];
        const bad = ch[0] < 0x20 or ch[0] == 0x7f or (ch.len == 2 and ch[0] == 0xC2 and ch[1] < 0xA0) or
            (ch.len == 3 and ch[0] == 0xE2 and ch[1] == 0x80 and ch[2] >= 0xAA and ch[2] <= 0xAE) or
            (ch.len == 3 and ch[0] == 0xE2 and ch[1] == 0x81 and ch[2] >= 0xA6 and ch[2] <= 0xA9) or len == 1 and ch[0] >= 0x80;
        if (!bad) {
            @memcpy(nb[n .. n + ch.len], ch);
            n += ch.len;
        }
        i += ch.len;
    }
    var b: [200]u8 = undefined;
    out(std.fmt.bufPrint(&b, "\x1b]2;{s}{s}{s} · awl\x07", .{ mark, if (mark.len > 0) " " else "", nb[0..n] }) catch return);
}

fn out(s: []const u8) void {
    if (terminal.away) return;
    ui.sceneEnd();
    sys.writeAll(sys.stdout, s) catch {};
}

pub var start_full = false; // awl --full / AWL_FULL=1

var reports = false;
var stop_pid: linux.pid_t = 0;

fn catchStop() void {
    var was: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(.TSTP, null, &was)) != .SUCCESS or was.handler.handler == linux.SIG.IGN) return;
    reports = true;
    stop_pid = linux.getpid();
    setStop(.{ .handler = &contain.handler(stopping) });
}

fn setStop(handler: @FieldType(linux.Sigaction, "handler")) void {
    _ = linux.sigaction(.TSTP, &.{ .handler = handler, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART }, null);
}

fn stopping(_: linux.SIG) void {
    const ours = reports and linux.getpid() == stop_pid and terminal.inFront();
    if (ours) tell(terminal.keys_off ++ "\x1b[?1004l\x1b[?2004l", screen.mouse_off);
    const stops = terminal.stops;
    setStop(.{ .handler = linux.SIG.DFL });
    _ = linux.kill(linux.getpid(), .TSTP);
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .TSTP);
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, &set, null);
    setStop(.{ .handler = &contain.handler(stopping) });
    if (ours and terminal.stops == stops) tell(if (terminal.keysOn().len > 0) terminal.keys_on ++ "\x1b[?1004h\x1b[?2004h" else "\x1b[?1004h\x1b[?2004h", screen.mouse_on);
}

fn tell(s: []const u8, mouse: []const u8) void {
    var p = [1]linux.pollfd{.{ .fd = sys.stdout, .events = linux.POLL.OUT, .revents = 0 }};
    if (sys.poll(&p, 1, 0) != 1) return;
    _ = linux.write(sys.stdout, s.ptr, s.len);
    if (screen.on or callview.on) _ = linux.write(sys.stdout, mouse.ptr, mouse.len);
}

/// Full-screen mode on: the alternate screen, mouse reports with drags (SGR encoding), for the
/// wheel and for copy on select.
fn enterFull() void {
    if (screen.on) return;
    rewrap.forget();
    terminal.enterAlt(out);
    out(screen.mouse_on ++ "\x1b[H\x1b[2J");
    screen.on = true;
    ui.redraw = &fullDraw;
}

/// Back to the normal screen, and print there what was shown, so it stays in the scrollback.
fn leaveFull() void {
    if (!screen.on) return;
    ui.openSteps();
    ui.closeFolds();
    screen.on = false;
    ui.redraw = null;
    out(vector.hide());
    out(screen.mouse_off ++ "\x1b[r\x1b[?25h");
    terminal.leaveAlt(out);
    const t = screen.all();
    out(t);
    if (t.len > 0 and t[t.len - 1] != '\n') out("\r\n");
    screen.reset();
}

var full_size = [2]u16{ 0, 0 };

/// Full-screen mode: compose the rows under the conversation (live area while a turn
/// runs, the input, the status line) and draw.
fn fullDraw() void {
    if (terminal.away) return;
    full_size = .{ sys.termRows(), sys.termCols() };
    const w: usize = full_size[1];
    const h: usize = full_size[0];
    var b = Buf.init(1 << 20);
    defer b.free();
    var rows: [128][]const u8 = undefined;
    var n: usize = 0;
    var ends: [128]usize = undefined;
    const S = struct {
        fn cut(bb: *Buf, e: *[128]usize, nn: *usize) void {
            if (nn.* < e.len) {
                e[nn.*] = bb.len;
                nn.* += 1;
            }
        }
    };
    var region: [2]usize = undefined;
    if (ui.busy) {
        var lb = Buf.init(1 << 20);
        defer lb.free();
        region = ui.region(&lb, w -| 1, false, 0);
        var it = std.mem.splitScalar(u8, lb.items(), '\n');
        while (it.next()) |r| {
            b.add(r);
            S.cut(&b, &ends, &n);
        }
    }
    var cursor: ?[2]usize = null;
    const ed = editor;
    const typing = ed != null and !ui.busy and ed.?.foot;
    if (typing) {
        const e = ed.?;
        var menu = Buf.init(64 << 10);
        defer menu.free();
        e.offerRows(&menu, w);
        const under = std.mem.count(u8, menu.items(), "\r\n") + @intFromBool(statusOn());
        const max_rows = std.math.clamp(h -| (1 + under), 1, @max(h / 3, 3));
        var lb = Buf.init(e.len * 8 + 4096);
        defer lb.free();
        var folded = Buf.init(8 * e.len);
        defer folded.free();
        const shown = e.view(&folded);
        const all_ = shown.layout(w, 0, 0, null);
        var lo: usize = 0;
        var hi: usize = all_.rows;
        if (all_.rows > max_rows) {
            hi = @min(all_.rows, @max(all_.cur_row + 1, max_rows));
            lo = hi - max_rows;
        }
        const r = shown.layout(w, lo, hi, &lb);
        var it = std.mem.splitSequence(u8, lb.items(), "\r\n");
        const first = n;
        while (it.next()) |row| {
            b.add(row);
            S.cut(&b, &ends, &n);
        }
        cursor = .{ first + r.cur_row - lo, r.cur_col };
        var offered = std.mem.splitSequence(u8, menu.items(), "\r\n");
        _ = offered.first();
        while (offered.next()) |row| {
            b.add(row);
            S.cut(&b, &ends, &n);
        }
    } else if (ui.busy) {
        cursor = region;
    } else {
        b.print("{s}{s}{s}", .{ ui.accent(), prompt, ui.plain() });
        S.cut(&b, &ends, &n);
    }
    if (statusOn() and !ui.busy) {
        footer(&b, w -| 1);
        S.cut(&b, &ends, &n);
    }
    var start: usize = 0;
    for (ends[0..n], 0..) |e, k| {
        rows[k] = b.items()[start..e];
        start = e;
    }
    screen.draw(rows[0..n], if (ui.asking() and about != .typing) null else cursor);
}

fn busyRows(b: *Buf, w: usize) usize {
    const typing = about == .typing;
    const label = if (typing) about_prompt else prompt;
    b.print("{s}{s}{s}", .{ if (ui.asking() and !typing) ui.sty(.quiet) else ui.accent(), label, ui.plain() });
    const d = ui.draft.bytes;
    const tail = fit.typedTail(d, d.len -| (w * 4), w -| (cellsIn(label) + 1));
    ui.draftRow(b, tail.start, "");
    if (statusOn()) {
        b.byte('\n');
        footer(b, w);
    }
    return cellsIn(label) + tail.cols;
}

fn cellsIn(s: []const u8) usize {
    return fit.cols(s);
}

/// PgUp/PgDn and the mouse wheel scroll the full-screen view; End, scrolled up, returns to the newest output. `s` is a CSI sequence's
/// body ("5~", "<64;10;3M"); true when it was one of these.
fn scrollKey(s: []const u8) bool {
    if (!screen.on) return false;
    const page: isize = @intCast(@max(@as(usize, sys.termRows()) / 2, 1));
    if (std.mem.eql(u8, s, "5~")) {
        screen.scrollBy(page);
    } else if (std.mem.eql(u8, s, "6~")) {
        screen.scrollBy(-page);
    } else if (!screen.follows() and (std.mem.eql(u8, s, "F") or std.mem.eql(u8, s, "4~"))) { // End
        screen.toEnd();
    } else if (mouseOf(s)) |m| {
        const x = m.x;
        const y = m.y;
        switch (m.button) {
            64 => screen.scrollBy(3), // wheel
            65 => screen.scrollBy(-3),
            0 => if (m.up) { // left button: press, drag, release copies what was selected
                screen.drag(x, y);
                var b = Buf.init(64 << 20); // reserved, not used: pages come as the text needs them
                defer b.free();
                screen.selection(&b);
                if (b.len > 0) copy(b.items()) else if (screen.clicked()) |no| ui.toggleFold(no) else if (!asking) switch (screen.clickedCall(x, y)) {
                    .none => {},
                    .call => |id| want_call = id,
                    .foot => |row| if (ui.busy and row >= ui.call_rows[0] and row < ui.call_rows[1]) {
                        want_call = callview.newest();
                    },
                };
            } else screen.press(x, y),
            32 => screen.drag(x, y),
            else => {},
        }
        // the wheel reports take the mouse from the terminal, so a middle click arrives here instead of pasting
        if (std.mem.startsWith(u8, s, "<1;") and s[s.len - 1] == 'M') ui.note("middle click pastes with Shift held (awl --full has the mouse, for the wheel and copy on select)", .{});
    } else return false;
    ui.drawNow();
    return true;
}

/// Put `t` on the clipboard (OSC 52) and say so: /copy and copy on select.
fn copy(t: []const u8) void {
    ui.clipboard(t);
    const n = std.mem.count(u8, std.mem.trimEnd(u8, t, "\n"), "\n") + 1;
    ui.note("copied {d} line{s} to the clipboard", .{ n, if (n == 1) "" else "s" });
}

/// Copy on select has output: a selection made in this terminal goes on the clipboard, and the
/// status line says so for 2 s. False while keys wait on the terminal: they are read first (a
/// focus out among them drops the selection).
fn selected() bool {
    const keys = terminal.wait(0);
    defer sys.event_fd = selcopy.pollFd(); // the selection being read, the watcher, or none
    switch (selcopy.ready(keys)) {
        .none => return true,
        .later => return false,
        .too_large => ui.sel_hint = "selection too large to copy",
        .copy => |t| {
            ui.clipboard(t);
            const n = selcopy.lineCount(t);
            ui.sel_hint = std.fmt.bufPrint(&ui.sel_b, "copied {d} line{s}", .{ n, if (n == 1) "" else "s" }) catch "copied";
            selcopy.done();
        },
    }
    ui.sel_until = sys.nowNs() + 2 * std.time.ns_per_s;
    if (screen.on) {
        if (!modal) fullDraw();
    } else if (ui.busy) {
        ui.tick();
    } else if (editor) |ed| if (!modal) ed.render();
    return true;
}

/// What background work finished while the prompt sat empty (Editor.woken), for the turn it starts.
var wake_note = Buf.init(tools.out_cap + 4096);

pub fn takeKeys() void {
    if (!sys.isatty(sys.stdin) or !sys.isatty(sys.stdout)) return;
    have_orig = linux.errno(linux.ioctl(sys.stdin, linux.T.CGETS, @intFromPtr(&orig))) == .SUCCESS;
    if (!have_orig) return;
    sys.catchQuit(&leave);
    setMode(true);
}

pub fn repl() u8 {
    if (!sys.isatty(sys.stdin) or !sys.isatty(sys.stdout)) return plain();
    defer restore();
    selcopy.start(); // copy on select: needs the focus reports (turned on after the welcome)
    sys.event_fd = selcopy.pollFd();
    sys.event = &selected;
    title_on = if (sys.getenv("AWL_TITLE")) |v| !std.mem.eql(u8, v, "off") else true;
    if (title_on) out("\x1b[22;2t"); // keep the terminal's title to put back
    terminal.start(&orig, &keylog) catch return plain();
    setMode(false); // before anything is drawn: until then the kernel turns a typed Enter into LF
    terminal.takeBack();
    ui.askColors();
    if (start_full) enterFull();
    welcome();
    personalNote();
    // what loading the skills found wrong (a bad name, a hidden duplicate); control bytes already shown as ?
    var nit = std.mem.splitScalar(u8, @import("skills.zig").notes(), '\n');
    while (nit.next()) |l| if (l.len > 0) ui.note("{s}", .{l});
    ui.gap();
    ui.row_log = null;
    if (agent.resumed) recap();
    out("\x1b[?1004h");
    catchStop();
    sys.watchResize(&resized);
    var ed = Editor{ .text = text_mem };
    editor = &ed;
    ui.prompt_rows = &busyRows;
    ui.step_aside = &stepAside;
    agent.attach = &attach;
    session.loadHistory(&ed.hist);
    if (tools.mode == .plan) agent.mode_note = planNote();
    while (true) {
        setMode(false);
        if (dash_busy) ed.resumeDash();
        if (takeQueued()) |t| {
            setMode(true);
            ed.putBack();
            ui.userEcho(t);
            agent.cancelled_before_start = listing.cancelledInWait();
            agent.say(t, "user");
            runAgent(&ed);
            if (screen.on) ui.raw("") else ui.write("\n");
            continue;
        }
        const line = if (q_n > 0) heldCommand() else ed.read() orelse return 0;
        showQueue();
        setMode(true);
        ed.putBack();
        if (wake_note.len > 0) { // background work finished at an empty prompt: the model hears it now
            agent.withhold(&wake_note);
            const note = std.mem.trimEnd(u8, wake_note.items(), "\n");
            ui.background(note);
            agent.cancelled_before_start = listing.cancelledInWait();
            agent.wake(note);
            wake_note.reset();
            runAgent(&ed);
            continue;
        }
        const given = marked.Text{ .bytes = std.mem.trim(u8, line, " \t\r\n") };
        var text = given.bytes;
        if (text.len == 0) continue;
        var typed = Buf.init(text.len);
        defer typed.free();
        (marked.Text{ .bytes = text }).addPlain(&typed);
        if (std.mem.eql(u8, typed.items(), "/")) {
            noteBareSlash();
            continue;
        }
        const task = planTask(text);
        if (task) |t| {
            if (tools.mode != .plan) userMode(.plan);
            text = t;
        }
        const is_command = task == null and std.mem.startsWith(u8, text, "/");
        if (is_command) if (command(typed.items(), .{ .bytes = text })) |quit| {
            if (quit) {
                quitUnsent();
                return 0;
            }
            continue;
        };
        var expanded = Buf.init(8 << 20);
        defer expanded.free();
        // A prompt command's body comes from a file, maybe the project's (.agents/prompts in a cloned
        // repo): it is text for the model, never a `!` command to run here or `@` files to attach.
        var from_file = false;
        if (is_command and promptCommand(.{ .bytes = text }, &expanded)) {
            if (expanded.len == 0) continue; // an unknown skill, or nothing to send
            text = expanded.items();
            from_file = true;
        } else if (is_command and looksLikeCommand(typed.items())) {
            noteUnknown(typed.items());
            continue;
        }
        // One line: several that start with ! are pasted text (a markdown image), as they are mid-turn.
        if (!from_file and task == null and text[0] == '!' and std.mem.indexOfScalar(u8, text, '\n') == null) {
            shell(typed.items()[1..]);
            continue;
        }
        const sent = if (from_file) text else prompts.withSkills(.{ .bytes = text }, &expanded) catch {
            noteRefused();
            ed.keep(text);
            continue;
        };
        var msg = Buf.init(sent.len + (1 << 20));
        defer msg.free();
        msg.add(sent);
        if (!from_file) attach(.{ .bytes = text }, &msg);
        agent.cancelled_before_start = listing.cancelledInWait();
        agent.user(msg.items(), given);
        agent.noteSkills();
        runAgent(&ed);
    }
}

/// The project folder with ~ for $HOME.
fn homeDir(ob: []u8) []const u8 {
    return ui.homeShort(session.start_cwd, ob);
}

fn readGit(path: []const u8, buf: []u8) sys.Error![]u8 {
    const fd = try sys.open(path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0);
    defer sys.close(fd);
    return buf[0..try sys.fill(fd, buf)];
}

/// The checked-out branch (or short commit) of the git repo holding the project, read
/// from .git/HEAD; "" outside a repo.
fn gitBranch(ob: []u8) []const u8 {
    const root = agent.projectRoot(session.start_cwd);
    var pb: [4300]u8 = undefined;
    var fb: [512]u8 = undefined;
    var gb: [512]u8 = undefined;
    var head: []const u8 = readGit(std.fmt.bufPrint(&pb, "{s}/.git/HEAD", .{root}) catch return "", &fb) catch blk: {
        // a worktree or submodule: .git is a file naming the real git dir
        const g = readGit(std.fmt.bufPrint(&pb, "{s}/.git", .{root}) catch return "", &gb) catch return "";
        if (!std.mem.startsWith(u8, g, "gitdir: ")) return "";
        const gd = std.mem.trim(u8, g[8..], " \r\n");
        var qb: [4300]u8 = undefined;
        const p = if (gd.len > 0 and gd[0] == '/') std.fmt.bufPrint(&qb, "{s}/HEAD", .{gd}) else std.fmt.bufPrint(&qb, "{s}/{s}/HEAD", .{ root, gd });
        break :blk readGit(p catch return "", &fb) catch return "";
    };
    head = std.mem.trim(u8, head, " \r\n");
    const ref = "ref: refs/heads/";
    const name = if (std.mem.startsWith(u8, head, ref)) head[ref.len..] else head[0..@min(head.len, 7)];
    const n = @min(name.len, ob.len);
    @memcpy(ob[0..n], name[0..n]);
    return ob[0..n];
}

/// Shown once at startup: on a fresh start in a terminal with room for it, the owl emblem
/// (owl.zig), then the name, version and model, and one hint. AWL_WELCOME=off: one line.
fn welcome() void {
    var b = Buf.init(16 << 10);
    defer b.free();
    const art = vector.mode();
    if (art == .off) {
        b.print("awl · {s} · /help", .{fit.row(agent.cfg.model, 512)});
        ui.raw(b.items());
        return updateRow("");
    }
    const fresh = !agent.resumed and agent.n_msgs <= 1;
    const owl = @import("owl.zig");
    const ind: []const u8 = if (art == .ascii and fresh and owl.fits(sys.termRows(), sys.termCols())) "  " else "";
    if (ind.len > 0) {
        if (screen.on or ui.no_color) owl.print() else {
            for (0..owl.h) |_| ui.raw("");
            play = .{};
            ui.row_log = &play.?.under;
        }
        ui.raw("");
    } else if (fresh and look.graphics_waits > 0 and !screen.on) {
        play = .{ .vector = true, .rows = 0 };
        ui.row_log = &play.?.under;
    }
    b.print("{s}{s}\x1b[1mawl{s} " ++ @import("main.zig").version ++ " · {s}{s}", .{ ind, ui.accent(), ui.plain(), if (sys.termCols() >= 32 + colsOf(agent.cfg.model)) "coding agent · " else "", fit.row(agent.cfg.model, 512) });
    ui.raw(b.items());
    updateRow(ind);
    b.reset();
    var one: [1]session.Entry = undefined;
    const l = if (fresh) session.list(session.start_cwd, &one) else one[0..0];
    if (l.len > 0) { // the last conversation held here
        const pr = l[0].prompt();
        const pc = cutCols(pr, @as(usize, sys.termCols()) -| 40);
        var ab: [32]u8 = undefined;
        b.print("{s}/resume 1 continues “{s}{s}” ({s})", .{ ind, fit.row(pc, pc.len), if (pc.len < pr.len) "…" else "", l[0].age(&ab) });
    } else {
        b.print("{s}/help for commands", .{ind});
        if (sys.termCols() > 45) b.add(" · Shift-Tab changes mode");
    }
    ui.raw(b.items());
    if (agent.project_agents_md) {
        b.reset();
        b.print("{s}AGENTS.md loaded", .{ind});
        ui.raw(b.items());
    }
    const sk = @import("skills.zig");
    if (sk.untrusted + sk.untrusted_prompts + sk.untrusted_agents > 0) { // the repository's own skills, prompts or AGENTS.md were not loaded
        var ob: [96]u8 = undefined;
        b.reset();
        b.print("{s}repo {s} off (untrusted)", .{ ind, sk.offText(&ob, sk.untrusted, sk.untrusted_prompts, sk.untrusted_agents) });
        ui.raw(b.items());
    }
    if (sandbox.missing) {
        ui.note("{s}", .{if (sandbox.backend == .docker) "no docker CLI: the model's commands are refused (install Docker, or AWL_SANDBOX=off)" else "no bwrap: the model's commands are refused (`awl setup` shows the step for it; or AWL_SANDBOX=off)"});
    } else if (!sandbox.on) ui.note("no sandbox: commands run unconfined", .{});
    if (sandbox.blockedAtStart()) |held| ui.note("the sandbox cannot start, so the model's commands are refused: `awl setup` shows the step for it ({s})", .{held.why});
    if (sandbox.unlockable()) |why| ui.noteAs(false, "the model's commands, write and edit do not run here: {s}", .{ui.eachLine(why)});
    const hp = sandbox.hiddenPaths();
    if (hp.len == 0) return;
    // each as resolved: started in a subfolder, `.env` is the project's (git root's) .env
    b.reset();
    for (hp, 0..) |h, i| {
        if (i == 8) {
            b.print(" and {d} more", .{hp.len - 8});
            break;
        }
        b.print("{s}{s}", .{ if (i > 0) ", " else "", h });
    }
    if (!sandbox.enforce) {
        ui.note("AWL_SANDBOX_HIDE: read, write and edit refuse {s}; with AWL_SANDBOX=off commands can still read them", .{b.items()});
    } else ui.note("AWL_SANDBOX_HIDE: hidden from the model: {s}", .{b.items()});
    if (sandbox.hideLinks().len > 0) ui.note("{s}", .{sandbox.hideLinks()});
    if (sandbox.hiddenInGit().len > 0) ui.note("{s}", .{sandbox.hiddenInGit()});
    if (sandbox.on) if (sandbox.hideProblem()) |why| ui.note("{s}", .{why});
}

fn updateRow(ind: []const u8) void {
    const v = update.atStart() orelse return;
    var b = Buf.init(4096);
    defer b.free();
    b.print("{s}awl {f} is out · /update", .{ ind, v });
    if (sys.termCols() > 60) b.add(" installs it and restarts");
    ui.raw(b.items());
}

const owl_ = @import("owl.zig");
const Play = struct {
    t0: u64 = 0,
    was: usize = 0,
    under: ui.RowLog = .{},
    low: usize = 0,
    rows: usize = owl_.h,
    vector: bool = false,
    flying: bool = false,

    fn frame(p: *const Play) usize {
        return (sys.nowNs() -| p.t0) / p.pace();
    }
    fn pace(p: *const Play) u64 {
        return if (p.vector) vector.step else owl_ns;
    }
    fn last(p: *const Play) usize {
        return if (p.vector) vector.frames else owl_.frames;
    }
    fn up(p: *const Play, e: *const Editor, prompt_rows: usize) ?usize {
        const w: usize = sys.termCols();
        if (w < owl_.w + 2 or p.under.n > p.under.cols.len) return null;
        var n: usize = p.rows;
        for (p.under.cols[0..p.under.n]) |c| n += ui.rowsNow(c, w);
        if (n + prompt_rows * ui.rowsNow(e.drawn_w, w) > sys.termRows()) return null;
        return n + e.upNow();
    }
};
var play: ?Play = null;
const owl_ns = 40 * std.time.ns_per_ms;

fn owlPaint(t: usize) void {
    const p = &(play orelse return);
    const e = editor orelse return;
    if (p.rows == 0 or t == p.was) return;
    var b = Buf.init(16 << 10);
    defer b.free();
    if (p.up(e, p.low)) |up| if (p.vector) {
        vector.paint(&b, t, up);
        look.pictureSent();
        p.flying = true;
    } else owl_.paint(&b, t, p.was, up);
    p.was = t;
    if (b.len > 0) sys.show(sys.stdout, b.items());
}

fn owlEnd() void {
    if (play) |p| owlPaint(p.last());
    play = null;
}

fn owlOff() void {
    ui.sceneEnd();
    var b: [48]u8 = undefined;
    if (herdr.inPane()) out(vector.takeOff(&b));
}

fn owlAnswer() void {
    if (!look.graphics_said) return;
    look.graphics_said = false;
    const p = &(play orelse return);
    if (!p.vector) return;
    p.flying = false;
    if (p.rows > 0 and look.graphics) return;
    if (look.graphics and p.t0 != 0 and sys.nowNs() -| p.t0 < vector.answer_ns and vectorRoom(p)) return;
    play = null;
    ui.scene = null;
}

fn vectorRoom(p: *Play) bool {
    const e = editor orelse return false;
    if (modal or ui.busy or !e.up or sys.termRows() < 18) return false;
    p.rows = vector.rows + 1;
    const up = p.up(e, p.low) orelse return false;
    const below = (ui.floor + e.offered) -| (1 + e.row);
    var b = Buf.init(1024);
    defer b.free();
    b.add("\x1b[?2026h");
    if (below > 0) b.print("\x1b[{d}B", .{below});
    for (0..p.rows) |_| b.add("\r\n");
    b.print("\x1b[{d}A\x1b[{d}L\x1b[{d}B\r\x1b[{d}C\x1b[?2026l", .{ below + up, p.rows, up, e.at_col });
    sys.show(sys.stdout, b.items());
    p.t0 = sys.nowNs();
    return true;
}

fn owlDue() ?i32 {
    const p = play orelse return null;
    if (p.rows == 0 or p.flying) return null;
    const gone = sys.nowNs() -| p.t0;
    return @intCast((p.pace() - gone % p.pace()) / std.time.ns_per_ms + 1);
}

fn owlTick() void {
    const p = play orelse return;
    const t = p.frame();
    if (t >= p.last()) return ui.sceneEnd();
    var waiting: c_int = 0;
    if (linux.errno(linux.ioctl(sys.stdout, linux.T.IOCOUTQ, @intFromPtr(&waiting))) == .SUCCESS and waiting > 0) return;
    owlPaint(t);
}

fn stepAside() void {
    if (editor) |e| if (e.up and !modal) e.aside();
}

var resizes: usize = 0;

fn resized() void {
    sys.screen_lost.store(true, .monotonic);
    resizes +%= 1;
    Still.laid_for = 0;
    Still.asks_left = 5;
    ui.redrawAll();
    if (screen.on or ui.busy or modal or dash.on or callview.on) {
        if (modal and !dash.on and !callview.on) rewrap.forget();
        return;
    }
    ui.sceneEnd();
    if (editor) |e| if (e.up) e.render();
}

const Still = struct {
    const answer_ns = 500 * std.time.ns_per_ms;
    var laid_for: usize = 0;
    var asks_left: usize = 0;
    var asked: ?struct { size: [2]usize, up: usize } = null;

    fn now() [2]usize {
        return .{ sys.termRows(), sys.termCols() };
    }

    fn drawn() void {
        asked = null;
        if (laid_for == sys.termCols()) return;
        sys.settle = &ask;
        sys.settle_at = sys.nowNs() + @as(u64, if (ui.inTmux()) 300 else 120) * std.time.ns_per_ms;
    }

    fn ask() void {
        sys.settle_at = 0;
        const e = editor orelse return;
        if (!e.up or screen.on or ui.busy or modal or dash.on or callview.on or terminal.away) return;
        asks_left -|= 1;
        if (asks_left == 0 or rewrap.part(sys.termCols(), sys.termRows()) == null) {
            laid_for = sys.termCols();
            return;
        }
        asked = .{ .size = now(), .up = e.row };
        sys.settle = &giveUp;
        sys.settle_at = sys.nowNs() + answer_ns;
        var b = Buf.init(64);
        defer b.free();
        b.print("\r\x1b[{d}C{s}\r", .{ sys.termCols(), look.cursorQuestion() });
        if (e.at_col > 0) b.print("\x1b[{d}C", .{e.at_col});
        sys.show(sys.stdout, b.items());
    }

    fn giveUp() void {
        sys.settle_at = 0;
        asked = null;
        laid_for = sys.termCols();
    }

    fn room() ?usize {
        const a = asked orelse return null;
        const row = look.cursor_row orelse return null;
        if (!std.meta.eql(a.size, now()) or look.cursor_col + 1 != a.size[1]) return null;
        sys.settle_at = 0;
        laid_for = a.size[1];
        return row -| a.up;
    }
};

fn modeColor() []const u8 {
    return switch (tools.mode) {
        .ask, .edits => ui.sty(.you),
        .auto => ui.sty(.quiet),
        .full => ui.sty(.bad),
        .plan => ui.sty(.live),
    };
}

/// The start of `s` that fits `w` columns.
fn cutCols(s: []const u8, w: usize) []const u8 {
    return if (w == 0) "" else s[0..fit.prefix(s, w)];
}

var status_items: []const u8 = "model,mode,branch,net,agents,ctx";
var branch_b: [128]u8 = undefined;
var branch: []const u8 = "";

fn statusOn() bool {
    return status_items.len > 0 and !std.mem.eql(u8, status_items, "off");
}

var foot_names_mode = false;

fn footer(b: *Buf, w: usize) void {
    foot_names_mode = false;
    const m = ui.sty(.quiet);
    const right = @min(w, @as(usize, if (sys.termRows() > 8) 103 else 40));
    b.add(indent);
    const start = b.len;
    var cols: usize = indent.len;
    if (esc_armed != 0) {
        b.print("{s}esc again to rewind{s}", .{ ui.sty(.live), ui.plain() });
        return;
    }
    if (!ui.busy) if (editor) |ed| if (ed.input().canClose()) {
        b.print("{s}{s}{s}", .{ ui.sty(.live), cutCols("Tab closes the pasted text", w -| indent.len), ui.plain() });
        return;
    } else if (ed.input().itemBeside()) |at| {
        const large = agent.ctx_limit > 0 and at[1] - at[0] > agent.ctx_limit;
        const hint = if (large) "Ctrl-F keeps it as a file, read in parts · Tab opens it" else if (at[1] == ed.cur) "Tab opens the pasted text · Backspace removes it" else "Tab opens the pasted text";
        b.print("{s}{s}{s}", .{ ui.sty(.live), cutCols(hint, w -| indent.len), ui.plain() });
        return;
    };
    var it = std.mem.tokenizeScalar(u8, status_items, ',');
    var first = true;
    if (sys.nowNs() < ui.sel_until) {
        b.print("{s}{s}", .{ ui.sty(.live), ui.sel_hint });
        cols += colsOf(ui.sel_hint);
        first = false;
    }
    var item_b: [512]u8 = undefined;
    while (it.next()) |name0| {
        const name = std.mem.trim(u8, name0, " ");
        const eq = std.mem.eql;
        var color: []const u8 = m;
        const text: []const u8 = if (eq(u8, name, "model")) cutCols(agent.cfg.model, 32) //
            else if (eq(u8, name, "mode")) blk: {
                color = modeColor();
                break :blk if (tools.approve_safe) std.fmt.bufPrint(&item_b, "{s} · approve safe", .{tools.modeName(tools.mode)}) catch "" else tools.modeName(tools.mode);
            } else if (eq(u8, name, "think")) (std.fmt.bufPrint(&item_b, "thinking {s}", .{@tagName(ui.think_view)}) catch "") //
            else if (eq(u8, name, "view")) blk: { // and the thinking view, when it is not the view's own
                const own = ui.think_view == ui.viewThink(ui.view);
                break :blk std.fmt.bufPrint(&item_b, "view {s}{s}{s}", .{ ui.viewName(ui.view), if (own) "" else " · thinking ", if (own) "" else @tagName(ui.think_view) }) catch "";
            } //
            else if (eq(u8, name, "net")) blk: {
                const sx = @import("sandbox.zig");
                color = ui.sty(.you);
                break :blk if (sx.on and sx.net) "network on" else "";
            } else if (eq(u8, name, "branch")) (if (branch.len > 0) std.fmt.bufPrint(&item_b, "⎇ {s}", .{branch}) catch "" else "") //
            else if (eq(u8, name, "dir")) homeDir(&item_b) //
            else if (eq(u8, name, "session")) std.fs.path.basename(session.path) //
            else if (eq(u8, name, "tokens")) agent.usageShort(agent.token_use, &item_b) //
            else if (eq(u8, name, "agents")) blk: {
                if (agent_sum.waiting > 0) {
                    color = ui.sty(.you);
                    var rb: [32]u8 = undefined;
                    const running = if (agent_sum.running > 0) (std.fmt.bufPrint(&rb, " · ◆ {d} running", .{agent_sum.running}) catch "") else "";
                    break :blk std.fmt.bufPrint(&item_b, "? {d} need{s} you{s} · ←", .{ agent_sum.waiting, if (agent_sum.waiting == 1) "s" else "", running }) catch "";
                }
                if (ui.busy or agent_sum.running + tools.shellJobs() == 0) break :blk "";
                color = ui.sty(.live);
                break :blk ui.runLabel(&item_b, "◆ ", 0, agent_sum.running);
            } //
            else if (eq(u8, name, "ctx")) blk: {
                const k = @as(f64, @floatFromInt(agent.ctxTokens())) / 1000;
                if (agent.ctx_limit == 0) break :blk if (agent.ctxTokens() == 0) "" else std.fmt.bufPrint(&item_b, "context {d:.1}k, limit unknown", .{k}) catch "";
                const pct = agent.ctxTokens() * 100 / agent.ctx_limit;
                // amber once old tool output starts being trimmed (60%), red near compaction (80%)
                color = if (pct >= 80) ui.sty(.bad) else if (pct >= 60) ui.sty(.you) else m;
                break :blk std.fmt.bufPrint(&item_b, "context {d}% of {d}k", .{ pct, agent.ctx_limit / 1000 }) catch "";
            } else "";
        if (text.len == 0) continue;
        const sep: usize = if (first) 0 else 3;
        const tw = fit.cols(text);
        if (cols + sep + tw > w) continue;
        if (eq(u8, name, "ctx") and it.peek() == null and cols + 3 + tw <= right) {
            for (0..right - tw - cols) |_| b.byte(' ');
            b.print("{s}{s}", .{ color, text });
            break;
        }
        if (!first) b.print("{s} · ", .{m});
        b.add(color);
        cols += sep + fit.addRow(b, text, tw);
        if (eq(u8, name, "mode")) foot_names_mode = true;
        first = false;
    }
    if (b.len > start) b.add(ui.plain());
}

/// /usage's last part: the background agents started in this folder, and the tokens each has used
/// (from their status files; an agent started before this awl had token counts shows none).
fn bgUsage(o: *Buf) void {
    const cap = 64;
    var row_mem = Buf.init(cap * @sizeOf(agents.Row));
    defer row_mem.free();
    const all = @as([*]agents.Row, @ptrCast(@alignCast(row_mem.extend(cap * @sizeOf(agents.Row)).ptr)))[0..cap];
    var n_bg: usize = 0;
    var sum = [2]u64{ 0, 0 };
    var ib: [16]u8 = undefined;
    var ob: [16]u8 = undefined;
    for (agents.scan(session.start_cwd, all)) |*r| {
        const l = &r.live;
        if (!r.has_live or l.kind != .bg or l.tin + l.tout == 0) continue;
        if (n_bg == 0) o.add("\n\nbackground agents in this folder");
        const st = @tagName(l.state);
        o.print("\n  {s}", .{st});
        for (st.len..9) |_| o.byte(' ');
        const t = fit.row(r.title(), 34);
        o.add(t);
        for (fit.cols(t)..34) |_| o.byte(' ');
        o.print("  ↑{s} ↓{s}", .{ agent.fmtTokens(l.tin, &ib), agent.fmtTokens(l.tout, &ob) });
        sum[0] += l.tin;
        sum[1] += l.tout;
        n_bg += 1;
    }
    if (n_bg > 1) o.print("\n  all {d}: ↑{s} ↓{s}", .{ n_bg, agent.fmtTokens(sum[0], &ib), agent.fmtTokens(sum[1], &ob) });
}

/// Run the agent with type-ahead on; then send whatever was queued, and leave any
/// unsent draft in the editor.
fn runAgent(ed: *Editor) void {
    hist = &ed.hist;
    if (ed.preset > 0) {
        draft_opened = ed.opened;
        keepDraft(ed.text[0..ed.preset]);
    }
    ed.preset = 0;
    showDraft();
    ta_paste = ta_paste or ed.pasting;
    ed.pasting = false;
    showQueue();
    defer ui.endTurn();
    agents.set(.running);
    defer agents.set(.idle);
    setTitle("⋯");
    herdr.report(.working);
    tools.ask = &askUser;
    defer tools.ask = null;
    tools.ask_plan = &askPlan;
    defer tools.ask_plan = null;
    tools.ask_question = &askQuestion;
    defer tools.ask_question = null;
    sys.tick = &tick;
    sys.key_fd = terminal.fd;
    agent.steer = &takeQueued;
    ui.startTurn();
    defer {
        sys.tick = null;
        sys.key_fd = -1;
        sys.settle_at = 0;
        agent.steer = null;
        ui.draft = .{ .bytes = "" };
        ui.queued = 0;
        ui.held = "";
        dash.clearKids();
    }
    var o: agent.Outcome = .done;
    var secs: f64 = 0;
    while (true) {
        o = agent.run();
        secs += agent.run_secs;
        _ = pump();
        if (o != .done) break;
        if (q_count > 0 and (escEnds() or stopWaits())) {
            o = .cancelled;
            break;
        }
        const t = takeQueued() orelse break;
        ui.userEcho(t);
        agent.say(t, "user");
    }
    if (agents.focus == .out and o != .cancelled) if (agents.notifyMinSecs()) |min| if (secs >= @as(f64, @floatFromInt(min))) notify(o, secs);
    // Interrupted: nothing auto-sends; queued text and the draft go back to the prompt.
    var n: usize = if (o == .done) 0 else textsBack(ed.text);
    for ([_][]const u8{ if (n > 0 and draft_n > 0) "\n" else "", draft_mem[0..draft_n] }) |part| {
        const k = @min(part.len, ed.text.len - n);
        @memcpy(ed.text[n .. n + k], part[0..k]);
        ed.opened = draft_opened;
        ed.opened.at += n;
        n += k;
    }
    ed.preset = n;
    dash.busy = false;
    if (dash_busy) { // the agents view is up and reads ed.in: its keys and paste state stay
        replay.reset();
        draft_n = 0;
        esc = .none;
        ta_paste = false;
        return;
    }
    // Keys the type-ahead does not use (arrows, Home, ...) and a half-read escape
    // sequence go to the editor as if typed now.
    if (esc != .none) {
        replay.byte(27);
        if (esc == .seq) {
            replay.add("[");
            replay.add(ta_seq[0..@min(seq_n, ta_seq.len)]);
        }
    }
    ed.pasting = ta_paste;
    ed.in_n = 0;
    ed.in_i = 0;
    if (ed.preset > 0) replay.truncate(replay.len - 3 * std.mem.replace(u8, replay.items(), "\x1b[A", "", replay.items()));
    if (!ed.pasting) terminal.putBack(replay.items()); // keys from before the paste would be read as part of it
    if (!ed.pasting) paste = .{};
    replay.reset();
    draft_n = 0;
    esc = .none;
    ta_paste = false;
}

fn runEditor(path: [:0]const u8, what: []const u8, in_turn: bool) bool {
    if (in_turn and !screen.on) ui.takeDown();
    // the editor gets the terminal as we found it
    reports = false;
    rewrap.forget();
    out(terminal.keys_off ++ "\x1b[?2004l\x1b[?1004l");
    if (screen.on) {
        out(vector.hide());
        out(screen.mouse_off);
    }
    settle(true);
    terminal.lend();
    _ = linux.ioctl(sys.stdin, linux.T.CSETSW, @intFromPtr(&orig));
    var st: u32 = 0;
    const pid = linux.fork();
    if (pid == 0) {
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "exec ${VISUAL:-${EDITOR:-vi}} \"$1\"", "sh", path };
        _ = linux.execve("/bin/sh", &argv, sys.childEnvp(sys.envp, &env));
        linux.exit(127);
    }
    if (linux.errno(pid) == .SUCCESS) _ = linux.wait4(@intCast(pid), &st, 0, null);
    if (in_turn) _ = stopWaits();
    setMode(in_turn);
    terminal.takeBack();
    out("\x1b[?1004h");
    if (screen.on) { // the editor may have left the alternate screen
        terminal.enterAlt(out);
        out(screen.mouse_on);
    }
    reports = true;
    const code = (st >> 8) & 0xff;
    if (linux.errno(pid) != .SUCCESS) {
        ui.note("the editor could not be started; the {s} is unchanged", .{what});
    } else if (st & 0x7f != 0) {
        ui.note("the editor was ended by signal {d}; the {s} is unchanged", .{ st & 0x7f, what });
    } else if (code != 0) {
        ui.note("the editor exited with {d}; the {s} is unchanged", .{ code, what });
    }
    if (in_turn and screen.on) fullDraw();
    return linux.errno(pid) == .SUCCESS and st == 0;
}

/// Text inside a bracketed paste (ESC[200~ … ESC[201~) is data, never keys: a pasted Ctrl-C, Ctrl-D,
/// backspace or escape sequence must not edit, run or quit anything. Only the end marker is read.
const Paste = struct {
    const end = terminal.paste_end;
    m: u8 = 0, // bytes of the end marker seen so far (it may arrive split across reads)
    cr: bool = false, // the last byte was '\r': "\r\n" is one newline
    b: [8]u8 = undefined,
    left: []const u8 = "",

    /// One pasted byte in; the text to add (often nothing) out, or null when the paste ended.
    fn feed(p: *Paste, c: u8) ?[]const u8 {
        if (c == end[p.m]) {
            p.m += 1;
            if (p.m < end.len) return "";
            p.* = .{};
            return null;
        }
        // not the marker after all: what looked like it was text (without the ESC)
        var n: usize = p.m -| 1;
        @memcpy(p.b[0..n], end[1..][0..n]);
        p.m = @intFromBool(c == 27);
        const after_cr = p.cr;
        p.cr = c == '\r';
        if (c == '\r' or (c == '\n' and !after_cr)) {
            p.b[n] = '\n';
            n += 1;
        } else if (c == '\t' or (c >= 32 and c != 127)) {
            p.b[n] = c;
            n += 1;
        }
        return p.b[0..n];
    }
};
test "pasted bytes are text: only the end marker, whole or in pieces, ends a paste" {
    var p = Paste{};
    var got = Buf.init(4096);
    defer got.free();
    const in = "a\rb\r\nc\n\td\x03\x04\x7f\x1b[A\x1b\x1b[20x\x1b[201";
    for (in) |c| got.add(p.feed(c).?);
    try std.testing.expectEqualStrings("a\nb\nc\n\td[A[20x", got.items());
    try std.testing.expectEqual(null, p.feed('~'));
    try std.testing.expectEqual(@as(u8, 0), p.m);
}

var paste = Paste{}; // one paste at a time: it carries over when a turn ends in the middle of one

var replay = Buf.init(64 << 20);

/// A long turn finished while the terminal reported it was not focused: a desktop notification
/// naming the task, and a bell for the terminal's urgency hint.
fn notify(o: agent.Outcome, secs: f64) void {
    out("\x07");
    var tb: [agents.title_head]u8 = undefined;
    var title_b: [120]u8 = undefined;
    var mb: [200]u8 = undefined;
    agents.desktop(if (o == .done) "awl finished" else "awl stopped", std.fmt.bufPrint(&mb, "“{s}” after {d:.0}s", .{ agents.titleOf(session.path, &title_b, &tb), secs }) catch return);
}

// Largest prompt (typed, pasted, or queued while the agent runs). These live in .bss: no binary size, no RSS until touched.
// They used to be 64 KiB (editor), 8 KiB (draft) and 16 KiB (queue) and silently cut longer pastes.
const input_cap = 4 << 20;

// Type-ahead while the agent runs: keys are read on each tick, never blocking.
var draft_mem: *[input_cap]u8 = undefined; // these three: lazy mmaps, see bigBuffersLazy
var draft_n: usize = 0;
var draft_cur: usize = 0;
var draft_opened: marked.Opened = .{};
var draft_folded = Buf.init(2 * input_cap);
var q_mem: *[input_cap]u8 = undefined;

/// The three 4 MiB input buffers as lazy anonymous mappings outside .bss: with THP "always" a .bss this
/// big was backed by 2 MB pages at load (idle RSS 4.4 MB instead of ~0.3 MB). Called first thing in main.
pub fn bigBuffersLazy() void {
    for ([_]**[input_cap]u8{ &draft_mem, &q_mem, &text_mem }) |slot| {
        const rc = linux.mmap(null, input_cap, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        if (linux.errno(rc) != .SUCCESS) @panic("mmap");
        _ = linux.madvise(@ptrFromInt(rc), input_cap, linux.MADV.NOHUGEPAGE);
        slot.* = @ptrFromInt(rc);
    }
}
var q_n: usize = 0;
var q_count: usize = 0;
var esc: enum { none, esc, seq } = .none;
var ta_seq: [16]u8 = undefined;
var seq_n: usize = 0;
var ta_paste = false;
var ta_rest: []const u8 = ""; // what follows the byte key() is looking at, in the same read

var hist: ?*Buf = null; // the editor's history: queued messages are added to it

var about: enum { no, typing, typed, waiting } = .no;
var about_back = false;
const about_prompt = " ask › ";
const about_hint = "Enter asks why, or type a question · Esc goes back";
const wait_hint = "asking the model · Esc goes back";
var set_aside = Buf.init(input_cap);
var replay_was: usize = 0;
var asked_now: ?ui.Question = null;
var asked_at_size: [2]u16 = .{ 0, 0 };

fn startAbout() void {
    set_aside.reset();
    set_aside.add(draft_mem[0..draft_n]);
    replay_was = replay.len;
    clearAbout();
    about = .typing;
    ui.typing_question = true;
    ui.keys_rest = true;
    ui.askHint(about_hint);
    ui.tick();
}

fn clearAbout() void {
    draft_n = 0;
    paste_open = false;
    ui.draft_changed = true;
    showDraft();
}

fn endAbout() void {
    if (about == .no) return;
    about = .no;
    ui.typing_question = false;
    ui.keys_rest = false;
    esc = .none;
    replay.truncate(replay_was);
    draft_n = set_aside.len;
    @memcpy(draft_mem[0..draft_n], set_aside.items());
    ui.draft_changed = true;
    showDraft();
}

fn typeAbout(b: []const u8) void {
    for (b, 1..) |c, i| {
        ta_rest = b[i..];
        key(c);
        if (about != .typing) break;
    }
    showDraft();
    ui.askHint(about_hint);
    ui.tick();
}

fn askAbout() enum { back, stop } {
    var q = Buf.init(8 * draft_n + 64);
    defer q.free();
    (marked.Text{ .bytes = std.mem.trim(u8, draft_mem[0..draft_n], " \t\n") }).addPlain(&q);
    if (q.len == 0) q.add(agent.standard_question);
    var o = Buf.init(4 << 20);
    defer o.free();
    clearAbout();
    about = .waiting;
    about_back = false;
    ui.typing_question = false;
    ui.askHint(wait_hint);
    setTitle("⋯");
    herdr.report(.working);
    defer {
        setTitle("?");
        herdr.report(.blocked);
    }
    tools.questions_asked += 1;
    const got = agent.explain(q.items(), &o);
    if (about_back and got != .cancelled) _ = stopWaits();
    _ = dropKeys();
    if (got == .cancelled and !about_back) return .stop;
    ui.askHint(if (got == .answered) "above: the model's own words, not checked by awl" else "");
    if (got != .cancelled) {
        ui.exchange(q.items(), o.items(), if (got == .answered) .model else .awl);
        ui.askBelow();
    }
    return .back;
}

fn askUser() tools.Answer {
    const first = if (tools.asking_once) "" else tools.sessionPrefix(tools.ask_command);
    const pre = if (first.len <= 40 and ui.plainAscii(first)) first else "";
    var wider: [2]ui.Key = undefined;
    var wider_n: usize = 0;
    var pb: [100]u8 = undefined;
    if (pre.len > 0) {
        const every = std.fmt.bufPrint(&pb, "allow every `{s}` command in this session", .{pre}) catch "allow every command like it in this session";
        wider[wider_n] = .{ .key = "p", .short = every, .long = every };
        wider_n += 1;
    }
    const offers_all = !tools.asking_once and (pre.len > 0 or tools.mode == .ask or tools.mode == .edits);
    if (offers_all) {
        wider[wider_n] = .{ .key = "a", .short = "allow everything from now on (Auto mode)", .long = "allow every command and change from now on without asking (Auto mode)" };
        wider_n += 1;
    }
    const question = ui.Question{ .text = tools.ask_text, .why = tools.ask_why, .once = &.{ .{ .key = "y", .short = "yes", .long = "yes" }, .{ .key = "n", .short = "no", .long = "no, go on without it" }, .{ .key = "Esc", .short = "stop", .long = "stop the task" } }, .about = &.{.{ .key = "e", .short = "ask", .long = "ask the model about this request" }}, .wider = wider[0..wider_n] };
    var keys = [_]u8{ 'y', 'n', 0, 0 };
    if (pre.len > 0) keys[2] = 'p';
    if (offers_all) keys[3] = 'a';
    switch (askKey(question, &keys, "allow?") orelse return .cancel) {
        'y' => return .yes,
        'n' => return .no,
        'p' => {
            const kept = tools.allowPrefix(pre);
            if (kept) ui.note("`{s}` runs without asking from now on", .{pre}) else ui.note("allowed this once: no room to keep `{s}`, so it asks again next time", .{pre});
            return .yes;
        },
        else => {
            if (tools.mode == .ask or tools.mode == .edits) {
                ui.note("mode is now Auto: nothing in the project asks from here on", .{});
                if (@import("personal.zig").place) |p| ui.warn("{s}: what runs can change any of your files there", .{p.said()});
            }
            return .always;
        },
    }
}

fn askPlan(plan: *Buf, words: *Buf) tools.PlanAnswer {
    showPlan(plan.items());
    while (true) {
        const saved = propose.keep(plan.items());
        var pb: [600]u8 = undefined;
        var hb: [600]u8 = undefined;
        var wb: [700]u8 = undefined;
        const path = if (saved) propose.filePath(&pb) else null;
        const question = ui.Question{
            .text = "",
            .head = "Carry out this plan?",
            .why = if (path) |p| std.fmt.bufPrint(&wb, "it is kept in {s}", .{ui.homeShort(p, &hb)}) catch "" else "",
            .once = &.{
                .{ .key = "y", .short = "yes, Auto", .long = "yes, in Auto" },
                .{ .key = "m", .short = "yes, Supervised", .long = "yes, in Supervised: each change and command asks" },
                .{ .key = "n", .short = "no, change it", .long = "keep planning, and say what to change" },
                .{ .key = "Esc", .short = "stop", .long = "stop the task" },
            },
            .wider = if (path != null) &.{.{ .key = "e", .short = "edit it", .long = "edit the plan in your editor" }} else &.{},
        };
        switch (askKey(question, if (path != null) "ymne" else "ymn", "carry out the plan?") orelse return .cancel) {
            'e' => if (runEditor(path.?, "plan", true)) {
                _ = editedPlan(plan);
            },
            'n' => return if (ownWords("say what to change in the plan, then Enter · Enter alone gives no reason", words)) .again else .cancel,
            else => |pressed| if (path == null or !editedPlan(plan)) {
                if (pressed == 'y') if (@import("personal.zig").place) |p| ui.warn("{s}: in Auto, what runs can change any of your files there", .{p.said()});
                return if (pressed == 'y') .yes_in_auto else .yes_in_supervised;
            },
        }
    }
}

fn askQuestion(text: []const u8, options: []const []const u8, answer: *Buf) bool {
    var rows = Buf.init(64 << 10);
    defer rows.free();
    var at: [tools.max_options + 1]usize = undefined;
    for (options, 0..) |o, i| {
        at[i] = rows.len;
        _ = fit.addRow(&rows, o, std.math.maxInt(usize));
    }
    at[options.len] = rows.len;
    _ = fit.addRow(&rows, text, std.math.maxInt(usize));
    const numbers = "1234";
    var once: [tools.max_options + 2]ui.Key = undefined;
    for (options, 0..) |_, i| {
        const o = rows.items()[at[i]..at[i + 1]];
        once[i] = .{ .key = numbers[i .. i + 1], .short = o, .long = o };
    }
    once[options.len] = .{ .key = "t", .short = "type an answer", .long = "type an answer of your own" };
    once[options.len + 1] = .{ .key = "Esc", .short = "stop", .long = "stop the task" };
    const question = ui.Question{ .text = "", .head = rows.items()[at[options.len]..], .listed = true, .once = once[0 .. options.len + 2] };
    var keys: [tools.max_options + 1]u8 = undefined;
    @memcpy(keys[0..options.len], numbers[0..options.len]);
    keys[options.len] = 't';
    while (true) {
        const pressed = askKey(question, keys[0 .. options.len + 1], "a question") orelse return false;
        if (pressed != 't') {
            answer.add(options[pressed - '1']);
            return true;
        }
        if (!ownWords("type your answer, then Enter · Enter alone goes back to the options", answer)) return false;
        if (answer.len > 0) return true;
    }
}

fn showPlan(plan: []const u8) void {
    ui.content(plan);
    ui.endMessage();
}

fn editedPlan(plan: *Buf) bool {
    var kept = Buf.init(4 * propose.max_bytes);
    defer kept.free();
    switch (propose.readKept(&kept)) {
        .read => {
            if (propose.same(kept.items(), plan.items())) return false;
            plan.reset();
            plan.add(kept.items());
            showPlan(plan.items());
            ui.note("the plan was edited: this is what you approve now", .{});
        },
        .none => ui.note("the plan's file is gone: written again as shown above", .{}),
        .empty => ui.note("the plan's file is empty: written again as shown above", .{}),
        .too_long => ui.note("the plan's file is over 32 KB: written again as shown above", .{}),
    }
    return true;
}

var own_words: ?*Buf = null;

fn ownWords(says: []const u8, words: *Buf) bool {
    asking = true;
    defer asking = false;
    own_words = words;
    defer own_words = null;
    ui.words_wanted = true;
    defer ui.words_wanted = false;
    setTitle("?");
    herdr.report(.blocked);
    defer {
        setTitle("⋯");
        herdr.report(.working);
    }
    ui.note("{s}", .{says});
    while (own_words != null) {
        if (sys.key_fd < 0) return false;
        var p = [3]linux.pollfd{
            .{ .fd = terminal.fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.winch_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        _ = sys.check(sys.poll(&p, p.len, if (esc == .esc) sys.tick_ms else 250)) catch 0;
        if (stopWaits()) return false;
        if (p[2].revents != 0) sys.drainResize();
        if (!pump() and esc == .esc and escStops()) return false;
    }
    return true;
}

fn takeOwnWords(t: []const u8) bool {
    const words = own_words orelse return false;
    (marked.Text{ .bytes = t }).addPlain(words);
    if (t.len > 0) {
        ui.userEcho(.{ .bytes = t });
        remember(.{ .bytes = t });
    }
    draft_n = 0;
    ui.draft_changed = true;
    own_words = null;
    return true;
}

fn askKey(question: ui.Question, keys: []const u8, desktop_says: []const u8) ?u8 {
    asking = true;
    defer asking = false;
    asked_now = question;
    defer asked_now = null;
    defer endAbout();
    // The agents view was up: take it down, so no key meant for it answers this. Keys are
    // dropped (Esc too) until a second passes with none, and Enter does not answer here.
    const took_over = dash_busy;
    var quiet_until: u64 = 0;
    var ready_at: u64 = 0;
    var stops_from: u64 = 0;
    if (took_over) {
        const what = if (callview.on) "call's window" else "agents view";
        closeBusyDash();
        _ = dropKeys();
        quiet_until = sys.nowNs() + quiet_ns;
        ui.note("{s}the {s} closed: this session needs an answer · keys paused, press y/n when ready{s}", .{ ui.asIs(ui.yellow()), what, ui.asIs(ui.plain()) });
    }
    defer ui.answered();
    setTitle("?");
    herdr.report(.blocked);
    defer {
        setTitle("⋯");
        herdr.report(.working);
    }
    // One notification per question: at once when the terminal said it lost the focus, else after
    // 30 s unanswered unless it said it has the focus (a terminal that sends no reports, tmux).
    var told = false;
    const asked_at = sys.nowNs();
    var size: ?[2]u16 = null; // the window's size when it was asked
    while (true) {
        if (tellAgain()) ready_at = sys.nowNs() + read_ns;
        var now = [2]u16{ sys.termRows(), sys.termCols() };
        if (size == null or !std.mem.eql(u16, &now, &size.?)) {
            if (size != null and !screen.on and !terminal.away) {
                var w = [1]linux.pollfd{.{ .fd = sys.winch_fd, .events = linux.POLL.IN, .revents = 0 }};
                while (sys.check(sys.poll(&w, 1, 300)) catch 0 > 0) sys.drainResize();
                ui.askCursor();
                var typed = false;
                while (ui.cursorDue()) if (terminal.wait(20)) {
                    const dropped = dropInput();
                    typed = typed or dropped.typed;
                    if (!dropped.any) break;
                };
                if (dropInput().typed or typed) ui.askHint(too_soon);
                now = .{ sys.termRows(), sys.termCols() };
            }
            size = now;
            asked_at_size = now;
            screen.toEnd(); // a view scrolled up would hide it
            const again = ui.asking();
            ui.ask(question);
            if (again) {} else if (sys.nowNs() < quiet_until) {
                if (dropKeys()) quiet_until = sys.nowNs() + quiet_ns;
            } else tick();
            ui.askKeys();
            ready_at = sys.nowNs() + read_ns;
        }
        if (!told and (agents.focus == .out or agents.focus == .unknown and sys.nowNs() - asked_at >= 30 * std.time.ns_per_s)) {
            told = true;
            var lb: [300]u8 = undefined;
            var nb: [320]u8 = undefined;
            agents.desktop("awl asks", std.fmt.bufPrint(&nb, "{s} {s}", .{ desktop_says, agents.askLine(&lb) }) catch desktop_says);
        }
        var p = [3]linux.pollfd{
            .{ .fd = terminal.fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.winch_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        if (sys.check(sys.poll(&p, p.len, if (screen.on or terminal.continued) 250 else 1000)) catch 0 == 0) {
            ui.tick();
            continue;
        }
        if (p[1].revents != 0) {
            sys.drainSignals();
            return null;
        }
        if (p[2].revents != 0) {
            sys.drainResize();
            continue;
        }
        if (terminal.continued) {
            if (terminal.away) _ = dropInput();
            continue;
        }
        var b: [512]u8 = undefined;
        var n = terminal.read(&b);
        if (n == 0) return null;
        if (sys.nowNs() < quiet_until) { // still keys aimed at the view
            _ = dropKeys();
            quiet_until = sys.nowNs() + quiet_ns;
            continue;
        }
        if (escHeld(&b, &n)) {
            if (about != .typing) {
                if (sys.nowNs() >= stops_from) return null;
                ui.askHint("too soon, ignored · Esc again stops the task");
                continue;
            }
            endAbout();
            ui.askHint("");
            ready_at = sys.nowNs() + read_ns;
            stops_from = ready_at;
            continue;
        }
        if (about == .typing) {
            typeAbout(b[0..n]);
            if (about != .typed) continue;
            const next = askAbout();
            endAbout();
            if (next == .stop) return null;
            size = null;
            stops_from = sys.nowNs() + read_ns;
            continue;
        }
        // Only a key pressed on its own answers. More than one byte is a paste (or a focus report,
        // an arrow): pasted text is type-ahead for the draft, and no letter or newline in it allows anything.
        if (n > 1 or b[0] == 27 or ta_paste or esc != .none) {
            const had = draft_n;
            while (n > 0) {
                for (b[0..n]) |c| {
                    ta_rest = " "; // no Enter in here sends
                    key(c);
                }
                if (!terminal.wait(60)) break;
                n = terminal.read(&b);
                if (n > 0 and esc == .none and escHeld(&b, &n)) return null;
            }
            if (draft_n > had) { // say where the text went: the draft is not drawn at a question
                showDraft();
                ui.askHint("text kept for the prompt · answer with one key");
                ready_at = sys.nowNs() + read_ns;
            }
            continue;
        }
        if (b[0] == 0) continue;
        const answers = ui.offers(std.ascii.toLower(b[0]));
        if (sys.nowNs() < ready_at or !answers) {
            if (sys.nowNs() < ready_at) ui.askHint(too_soon);
            ready_at = sys.nowNs() + read_ns;
            continue;
        }
        if (!std.mem.eql(u16, &.{ sys.termRows(), sys.termCols() }, &size.?)) continue;
        const pressed = std.ascii.toLower(b[0]);
        if (pressed == 's') {
            ui.askWhole();
            size = null;
        } else if (pressed == 'e' and question.about.len > 0) {
            startAbout();
            if (ui.has_prompt) continue;
            const next = askAbout();
            endAbout();
            if (next == .stop) return null;
            size = null;
            stops_from = sys.nowNs() + read_ns;
        } else if (std.mem.indexOfScalar(u8, keys, pressed) != null) return pressed;
    }
}

fn escHeld(b: *[512]u8, n: *usize) bool {
    while (!ta_paste and std.mem.allEqual(u8, b[0..n.*], 27)) {
        if (n.* > 2 or !terminal.wait(30)) return true;
        const more = terminal.read(b[n.*..]);
        if (more == 0) return true;
        n.* += more;
    }
    return false;
}

const quiet_ns = std.time.ns_per_s;
const read_ns = 500 * std.time.ns_per_ms;
const too_soon = "too soon, ignored · read it, then answer";

/// Read and drop what is waiting on stdin; true when there was something.
fn dropKeys() bool {
    return dropInput().any;
}

fn dropInput() terminal.Dropped {
    const dropped = terminal.drop();
    ta_paste = dropped.open;
    if (!ta_paste) endPaste(draftLine());
    paste = .{ .m = dropped.m };
    return dropped;
}

fn takeQueued() ?marked.Text {
    taken.reset();
    var at: usize = 0;
    while (at < q_n and q_mem[at] == queued_text) {
        const end = queuedEnd(at);
        const message = marked.Text{ .bytes = q_mem[at + 1 .. end] };
        marked.addMessage(&taken, message);
        remember(message);
        at = end + 1;
    }
    if (at == 0) return null;
    dropQueued(0, at);
    return .{ .bytes = taken.items() };
}

fn tick() void {
    const any = pump();
    if (about == .waiting) {
        clearAbout();
        const now = [2]u16{ sys.termRows(), sys.termCols() };
        if (!std.mem.eql(u16, &now, &asked_at_size)) {
            asked_at_size = now;
            if (asked_now) |q| ui.ask(q);
        }
    }
    if (any or esc != .esc) return;
    if (!escStops()) return;
    about_back = about == .waiting;
    _ = linux.kill(linux.getpid(), .INT);
}

fn escStops() bool {
    // A lone Esc (nothing followed it within a tick) interrupts, like Ctrl-C.
    esc = .none;
    // the first one within 350 ms of the view closing was a second Esc meant for it (esc_at is read a tick late)
    defer dash_closed_at = 0;
    return esc_at -| dash_closed_at > 350 * std.time.ns_per_ms;
}

fn escEnds() bool {
    while (esc == .esc and !dash_busy) {
        if (!terminal.wait(sys.tick_ms)) return escStops();
        if (!pump()) break;
    }
    return false;
}

fn stopWaits() bool {
    var p = [1]linux.pollfd{.{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 }};
    if ((sys.check(sys.poll(&p, 1, 0)) catch 0) == 0) return false;
    sys.drainSignals();
    return true;
}

fn pump() bool {
    _ = tellAgain();
    pollKids();
    if (dash_busy) {
        busyDash();
        return true;
    }
    terminal.suspendDue();
    var b: [1024]u8 = undefined;
    var got_any = false;
    while (true) {
        if (!terminal.wait(0)) break;
        const n = terminal.read(&b);
        if (n == 0) { // the terminal is gone: waits stop waking for it
            sys.key_fd = -1;
            break;
        }
        got_any = true;
        feedKeys(b[0..n]);
        if (dash_busy) {
            busyDash();
            return true;
        }
    }
    showDraft();
    ui.queued = q_count;
    selcopy.expire(); // a selection still being read after 5 s is dropped
    sys.event_fd = selcopy.pollFd();
    ui.tick();
    return got_any;
}

fn feedKeys(b: []const u8) void {
    for (b, 1..) |c, i| {
        ta_rest = b[i..];
        key(c);
        if (want_dash or want_call != 0) return openBusyDash(b[i..]);
    }
}

// ← with an empty draft while a turn runs: the agents view, over the running turn. Each tick
// reads its keys and redraws it; the turn's output is held until it closes. Opening another
// session waits for the turn to end (the view says so); the view stays up when it ends.
var want_dash = false;
var want_call: u32 = 0;
var dash_busy = false;
var asking = false; // askUser is reading keys: ← is not the view's
var dash_closed_at: u64 = 0;
var esc_at: u64 = 0;

fn openBusyDash(rest: []const u8) void {
    const id = want_call;
    want_dash = false;
    want_call = 0;
    const ed = editor orelse return;
    if (id != 0 and !callview.show(id)) return ui.note(call_gone, .{});
    @memcpy(ed.in[0..rest.len], rest); // what followed ← in the same read is for the view
    ed.in_n = rest.len;
    ed.in_i = 0;
    setMode(false); // Ctrl-C closes the view, as at the prompt; it does not stop the turn
    ui.hold(true);
    modal = true;
    dash.busy = true;
    if (id != 0) callview.open() else dash.open();
    dash_busy = true;
}

const call_gone = "that call is too old: awl no longer has its text";

fn wantNewest() void {
    want_call = callview.newest();
    if (want_call == 0) ui.note("no tool call yet", .{});
}

fn busyDash() void {
    while (true) {
        const k = dashKey(0);
        if (k == .none) break;
        if (if (callview.on) callview.feed(k) else dash.feed(k) != null) return closeThenType(); // only .close: opening waits for the turn
    }
    if (callview.on) callview.tick() else dash.tick();
}

fn closeThenType() void {
    var b: [4096]u8 = undefined;
    const ed = editor orelse return closeBusyDash();
    const rest = b[0 .. ed.in_n - ed.in_i];
    @memcpy(rest, ed.in[ed.in_i..ed.in_n]);
    closeBusyDash();
    const second_esc = rest.len > 0 and rest[0] == 27 and (rest.len == 1 or (rest[1] != '[' and rest[1] != 'O'));
    feedKeys(rest[@intFromBool(second_esc)..]);
}

fn closeBusyDash() void {
    if (callview.on) callview.close() else dash.close();
    dash.busy = false;
    dash_busy = false;
    modal = false;
    if (editor) |ed| ed.in_i = ed.in_n; // a second Esc behind the first: not an interrupt
    if (editor) |ed| ed.pasting = false;
    dash_closed_at = sys.nowNs();
    setMode(true);
    ui.hold(terminal.away);
    watch_until = sys.nowNs() + 15 * std.time.ns_per_s; // an agent may have been started
    _ = pollAgentsAs(true);
    if (screen.on) fullDraw();
}

/// Enter or Tab with more input right behind it was not pressed: it came in a paste the terminal did
/// not bracket (or after an end marker that was itself in the pasted text). It is a newline or a tab
/// of the text; only the last one of the burst is a key.
const burst_ms = 8;
fn inBurst(rest: []const u8, ms: i32) bool {
    if (rest.len > 0) return rest[0] != 27 or std.mem.startsWith(u8, rest, terminal.paste_end);
    var b: [1024]u8 = undefined;
    while (terminal.wait(ms)) {
        const n = terminal.read(&b);
        if (n == 0) return false;
        if (n == 1 and b[0] == 0) continue;
        terminal.putBack(b[0..n]);
        return inBurst(b[0..n], 0);
    }
    return false;
}

/// Ctrl-V reaches awl as a key with no text: the terminal pastes on other keys (Omarchy's Super-V presses Ctrl-Shift-V).
const paste_hint = "Ctrl-V is not paste in a terminal: press Ctrl-Shift-V or Shift-Insert";

fn key(c: u8) void {
    if (ta_paste) {
        if (paste.feed(c)) |t| {
            const from = draft_n;
            keepDraft(t);
            _ = marked.enter(draft_mem[from..draft_n], .pasted);
        } else {
            ta_paste = false;
            endPaste(draftLine());
            noteDropped(&draft_dropped);
        }
        return;
    }
    if (c == 27) esc = .none;
    switch (esc) {
        .esc => {
            esc = if (c == '[' or c == 'O') .seq else .none;
            seq_n = 0;
            if (c == '\r') addDraft("\n"); // Alt-Enter
            return;
        },
        .seq => {
            if (seq_n < ta_seq.len) ta_seq[seq_n] = c;
            seq_n += 1;
            if (c >= 0x40 and c <= 0x7e) {
                esc = .none;
                const s = ta_seq[0..@min(seq_n, ta_seq.len)];
                if (std.mem.eql(u8, s, "I") or std.mem.eql(u8, s, "O")) {
                    agents.setFocused(s[0] == 'I');
                } else if (std.mem.eql(u8, s, "200~")) {
                    ta_paste = true;
                    startPaste(draftLine());
                } else if (std.mem.eql(u8, s, "201~")) {
                    ta_paste = false;
                } else if (std.mem.eql(u8, s, "Z")) {
                    if (about == .no) cycleMode(); // Shift-Tab: the next tool call follows it
                } else if (scrollKey(s) or s[0] == '<') {
                    // scrolled (or a mouse click): not for the editor
                } else if (std.mem.eql(u8, s, "D") and draft_n == 0 and !asking and editor != null) {
                    want_dash = true; // ← as at an empty prompt
                } else if (seq_n <= ta_seq.len) {
                    replay.add("\x1b[");
                    replay.add(s);
                }
            }
            return;
        },
        .none => {},
    }
    const after_cr = paste.cr; // "\r\n" in a burst is one newline
    paste.cr = false;
    switch (c) {
        27 => {
            esc = .esc;
            esc_at = sys.nowNs();
        },
        '\r' => if (inBurst(ta_rest, burst_ms)) {
            addDraft("\n");
            paste.cr = true;
        } else queueDraft(),
        '\t' => if (inBurst(ta_rest, burst_ms)) addDraft("\t") else if (draftLine().toggleItem()) {
            ui.draft_changed = true;
        } else replay.byte('\t'), // completion runs in the editor
        '\n' => if (!after_cr) addDraft("\n"),
        127, 8 => {
            draft_n = marked.before(draft_mem[0..draft_n], draft_n);
            ui.draft_changed = true;
        },
        21 => { // Ctrl-U
            draft_n = 0;
            ui.draft_changed = true;
        },
        6 => keepAsFile(draftLine()),
        20 => _ = ui.togglePlan(), // Ctrl-T
        15 => ui.cycleView(), // Ctrl-O: how much of the work shows
        24 => if (!asking) wantNewest(),
        22 => { // Ctrl-V: an image on the clipboard goes with the queued message
            var mb: [16]u8 = undefined;
            if (pasteImage(&mb, false)) |m| {
                addDraft(m);
                addDraft(" ");
            }
        },
        else => if (c >= 32 or c == '\t' or c >= 0x80) addDraft(&[_]u8{c}),
    }
}

var draft_dropped: usize = 0;

fn noteDropped(n: *usize) void {
    if (n.* == 0) return;
    ui.note("input limit reached: {d} KB of the paste were not added (limit {d} MB)", .{ (n.* + 1023) / 1024, input_cap >> 20 });
    n.* = 0;
}

fn draftLine() marked.Line {
    draft_cur = draft_n;
    return .{ .text = draft_mem[0 .. draft_mem.len - q_n], .len = &draft_n, .cur = &draft_cur, .opened = &draft_opened };
}

fn showDraft() void {
    const draft = marked.Text{ .bytes = draft_mem[0..draft_n] };
    if (!draft.hasItem()) {
        ui.draft = draft;
    } else if (ui.draft_changed) {
        draft_folded.reset();
        _ = draft.addFolded(draft_n, &draft_folded);
        ui.draft = .{ .bytes = draft_folded.items() };
    }
}

var paste_open = false;

fn startPaste(line: marked.Line) void {
    endPaste(line);
    paste_open = line.startPaste();
}

fn endPaste(line: marked.Line) void {
    if (!paste_open) return;
    paste_open = false;
    if (!attachDropped(line)) line.endPaste();
    ui.draft_changed = true;
}

fn addDraft(s: []const u8) void {
    const from = draft_n;
    keepDraft(s);
    _ = marked.enter(draft_mem[from..draft_n], .typed);
}

fn keepDraft(s: []const u8) void {
    const k = @min(s.len, draft_mem.len -| (draft_n + q_n));
    @memcpy(draft_mem[draft_n .. draft_n + k], s[0..k]);
    draft_n += k;
    draft_dropped += s.len - k;
    ui.draft_changed = true;
}

// A /command or !command typed during a run waits for the turn to end, then runs.
const queued_text = 't';
const queued_command = 'c';
var held_b: [64]u8 = undefined;
var taken = Buf.init(input_cap);

fn waitsForTurn(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "/bg ") or planTask(t) != null) return true;
    if (t[0] == '!') return std.mem.indexOfScalar(u8, t, '\n') == null;
    if (!startsCommand(t)) return false;
    var folded = Buf.init(8 * t.len);
    defer folded.free();
    _ = (marked.Text{ .bytes = t }).addFolded(t.len, &folded);
    return std.mem.indexOfScalar(u8, folded.items(), '\n') == null;
}

fn addFoldedPlain(t: []const u8, out_b: *Buf) void {
    var folded = Buf.init(8 * t.len);
    defer folded.free();
    _ = (marked.Text{ .bytes = t }).addFolded(t.len, &folded);
    (marked.Text{ .bytes = folded.items() }).addPlain(out_b);
}

fn queuedEnd(at: usize) usize {
    return std.mem.indexOfScalarPos(u8, q_mem[0..q_n], at, 0).?;
}

fn dropQueued(from: usize, to: usize) void {
    std.mem.copyForwards(u8, q_mem[from .. q_n - (to - from)], q_mem[to..q_n]);
    q_n -= to - from;
    showQueue();
}

fn showQueue() void {
    q_count = 0;
    var names = Buf.init(8 * q_n);
    defer names.free();
    var at: usize = 0;
    while (at < q_n) : (at = queuedEnd(at) + 1) {
        if (q_mem[at] == queued_text) {
            q_count += 1;
            continue;
        }
        if (names.len > 0) names.add(", ");
        addFoldedPlain(q_mem[at + 1 .. queuedEnd(at)], &names);
    }
    const n = @min(names.len, held_b.len);
    @memcpy(held_b[0..n], names.items()[0..n]);
    std.mem.replaceScalar(u8, held_b[0..n], '\n', ' ');
    ui.held = held_b[0..n];
    ui.queued = q_count;
    const draft = if (editor) |ed| ed.text[0..ed.preset] else "";
    image.waiting = false;
    for ([_][]const u8{ q_mem[0..q_n], draft_mem[0..draft_n], draft }) |rest| image.waiting = image.waiting or image.named(rest);
}

fn textsBack(out_b: []u8) usize {
    var n: usize = 0;
    var at: usize = 0;
    while (at < q_n) {
        const end = queuedEnd(at);
        if (q_mem[at] == queued_command) {
            at = end + 1;
            continue;
        }
        for ([_][]const u8{ if (n > 0) "\n\n" else "", q_mem[at + 1 .. end] }) |part| {
            @memcpy(out_b[n .. n + part.len], part);
            n += part.len;
        }
        dropQueued(at, end + 1);
    }
    return n;
}

fn remember(t: marked.Text) void {
    if (hist) |h| histPush(h, t.bytes);
    session.appendHistory(t);
}

fn heldCommand() []const u8 {
    const end = queuedEnd(0);
    taken.reset();
    taken.add(q_mem[1..end]);
    dropQueued(0, end + 1);
    ui.userEcho(.{ .bytes = taken.items() });
    remember(.{ .bytes = taken.items() });
    return taken.items();
}

fn noteBareSlash() void {
    ui.note("/ alone is not sent · /help lists the commands", .{});
}

fn noteUnknown(text: []const u8) void {
    const word = text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
    if (@import("skills.zig").find(word[1..]) != null) {
        ui.note("unknown command {s} · the skill runs as /skill:{s}", .{ word, word[1..] });
    } else if (nearCommand(word)) |c| {
        ui.note("unknown command {s} · did you mean {s}? (/help lists them all)", .{ word, c });
    } else ui.note("unknown command {s} (/help lists them{s})", .{ word, if (editor != null) "; a leading space sends the line as text" else "" });
}

fn quitUnsent() void {
    while (q_n > 0) {
        const end = queuedEnd(0);
        noteUnsent(q_mem[1..end]);
        dropQueued(0, end + 1);
    }
    const ed = editor orelse return;
    noteUnsent(std.mem.trim(u8, ed.text[0..ed.preset], " \t\n"));
}

fn noteUnsent(t: []const u8) void {
    if (t.len == 0) return;
    remember(.{ .bytes = t });
    var plain_text = Buf.init(8 * t.len);
    defer plain_text.free();
    addFoldedPlain(t, &plain_text);
    ui.note("not sent, awl quit first (↑ has it next time): {s}", .{plain_text.items()});
}

fn queueDraft() void {
    if (about == .typing) about = .typed;
    if (about != .no) return;
    const t = std.mem.trim(u8, draft_mem[0..draft_n], " \t\n");
    if (takeOwnWords(t) or t.len == 0) return;
    if (t.len == 1 and marked.isSlash(t[0])) {
        draft_n = 0;
        ui.draft_changed = true;
        return noteBareSlash();
    }
    const kind: u8 = if (waitsForTurn(t)) queued_command else queued_text;
    if (kind == queued_text and prompts.refuses(.{ .bytes = t })) return noteRefused();
    if (q_n + t.len + 2 > q_mem.len) return ui.note("too much is queued: not sent yet", .{});
    q_mem[q_n] = kind;
    @memcpy(q_mem[q_n + 1 ..][0..t.len], t);
    q_mem[q_n + 1 + t.len] = 0;
    q_n += t.len + 2;
    draft_n = 0;
    ui.draft_changed = true;
    showQueue();
}

const diff_script =
    \\
    \\{ git rev-parse --git-dir >/dev/null || exit 0
    \\git --no-pager diff --ignore-submodules=all $(git rev-parse -q --verify HEAD || git hash-object -t tree /dev/null)
    \\mapfile -d '' -t new < <(git ls-files --others --exclude-standard -z)
    \\if [ ${#new[@]} -gt 10 ] && mkdir -m 700 -- "$folder" 2>/dev/null; then
    \\  trap 'rm -rf -- "$folder"' EXIT
    \\  readable=() others=()
    \\  for f in "${new[@]}"; do
    \\    if [[ $f != */ && ( -L $f || -f $f && -r $f ) ]]; then readable+=("$f"); else others+=("$f"); fi
    \\  done
    \\  if (
    \\    objects=$(realpath "$(git rev-parse --git-path objects)")
    \\    export GIT_INDEX_FILE="$folder/index" GIT_OBJECT_DIRECTORY="$folder/objects" GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" GIT_LITERAL_PATHSPECS=1
    \\    mkdir "$folder/objects" && printf '%s\0' "${readable[@]}" >"$folder/new" &&
    \\      git -c core.splitIndex=false add -N --pathspec-from-file="$folder/new" --pathspec-file-nul &&
    \\      git --no-pager diff --ignore-submodules=all --relative >"$folder/diff" 2>&1
    \\  ) 2>/dev/null; then cat "$folder/diff"; new=("${others[@]}"); fi
    \\fi
    \\[ ${#new[@]} = 0 ] || printf '%s\0' "${new[@]}" | xargs -0 -n1 git --no-pager diff --no-index -- /dev/null
    \\}
;

fn shellWord(b: *Buf, s: []const u8) void {
    b.byte('\'');
    for (s) |ch| if (ch == '\'') b.add("'\\''") else b.byte(ch);
    b.byte('\'');
}

/// /diff: every change git sees, new files included, colored.
fn showDiff() void {
    // The output goes through a descriptor to a file where commands cannot reach it, created
    // O_EXCL: a link planted at its name is not written through.
    // --ignore-submodules: git would run `git status` inside a repository a command made in the
    // project and added (a gitlink), with that repository's own config. ownGit keeps that in a
    // sandbox; with AWL_SANDBOX=off this is all there is.
    var pb: [600]u8 = undefined;
    const path = sandbox.scratch(&pb, "diff.txt") orelse return;
    var tb: [600]u8 = undefined;
    const folder = sandbox.scratch(&tb, "diff.d") orelse return;
    _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    const w = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true }, 0o600) catch return; // not CLOEXEC: the command writes to it
    var c = Buf.init(16 << 10);
    defer c.free();
    c.add("folder=");
    shellWord(&c, folder);
    c.add(diff_script);
    c.print(" >&{d} 2>&1\x00", .{w});
    var o = Buf.init(64 << 10);
    defer o.free();
    _ = tools.ownGit(c.items()[0 .. c.len - 1 :0], &o) catch {
        c.len = 0;
        c.add("rm -rf -- ");
        shellWord(&c, folder);
        c.byte(0);
        _ = tools.ownGit(c.items()[0 .. c.len - 1 :0], &o) catch {};
    };
    sys.close(w);
    var d = Buf.init(64 << 20);
    defer d.free();
    const f = sys.open(path, .{ .CLOEXEC = true, .NOFOLLOW = true }, 0) catch return;
    while (true) {
        const dst = d.extend(1 << 16);
        const got = sys.read(f, dst) catch 0;
        d.truncate(d.len - (dst.len - got));
        if (got == 0) break;
    }
    sys.close(f);
    _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    const text = std.mem.trimEnd(u8, d.items(), "\n");
    if (text.len == 0) return if (std.mem.startsWith(u8, o.items(), "awl: ")) ui.note("/diff: {s}", .{ui.eachLine(o.items())}) else ui.note("no changes", .{}); // "awl: the sandbox did not start: …"
    if (std.mem.startsWith(u8, text, "fatal: not a git repository")) return ui.note("no git repository here: /diff has nothing to compare with", .{});
    if (std.mem.startsWith(u8, text, "fatal:")) return ui.note("{s}", .{text[0..@min(text.len, 200)]});
    // Reserved, not resident: short colored lines can grow many times over.
    var b = Buf.init(d.len * 16 + 4096);
    defer b.free();
    var it = std.mem.splitScalar(u8, text, '\n');
    var files: usize = 0;
    var added: usize = 0;
    var removed: usize = 0;
    var in_hunk = false;
    while (it.next()) |l| {
        const kind = diffKind(&in_hunk, l);
        switch (kind) {
            .file => files += 1,
            .add => added += 1,
            .del => removed += 1,
            else => {},
        }
        if (kind == .hunk) { // the @@ range in the accent, the enclosing function after it muted
            const end = if (std.mem.indexOfPos(u8, l, 2, "@@")) |i| i + 2 else l.len;
            b.add(ui.accent());
            shownLine(&b, l[0..end]);
            b.add(ui.muted());
            shownLine(&b, l[end..]);
        } else {
            b.add(switch (kind) {
                .file => if (ui.color) "\x1b[1m" else "",
                .meta => ui.muted(),
                .add => ui.green(),
                .del => ui.red(),
                .hunk, .context => "",
            });
            shownLine(&b, l);
        }
        b.add(ui.plain());
        b.byte('\n');
    }
    b.truncate(b.len - 1);
    ui.raw(b.items());
    ui.note("{d} file{s} changed · {s}+{d}{s} {s}-{d}{s}", .{ files, if (files == 1) "" else "s", ui.asIs(ui.sty(.ok)), added, ui.asIs(ui.muted()), ui.asIs(ui.sty(.bad)), removed, ui.asIs(ui.muted()) });
}

const DiffKind = enum { file, meta, hunk, add, del, context };

/// One line of git diff output. Inside a hunk `--- x` is a removed line and
/// `+++ x` an added one, not file headers.
fn diffKind(in_hunk: *bool, l: []const u8) DiffKind {
    const st = std.mem.startsWith;
    if (st(u8, l, "diff --git")) {
        in_hunk.* = false;
        return .file;
    }
    if (st(u8, l, "@@")) {
        in_hunk.* = true;
        return .hunk;
    }
    if (!in_hunk.*) return .meta;
    return switch (if (l.len > 0) l[0] else ' ') {
        '+' => .add,
        '-' => .del,
        '\\' => .meta,
        else => .context,
    };
}

/// A diff line as text: control bytes from file contents (an escape sequence
/// in a changed file, say) show as ^X instead of reaching the terminal.
fn shownLine(b: *Buf, l: []const u8) void {
    var i: usize = 0;
    while (i < l.len) : (i += 1) {
        const c = l[i];
        if ((c < 0x20 and c != '\t') or c == 0x7f) {
            b.byte('^');
            b.byte(c ^ 0x40);
        } else if (c == 0xC2 and i + 1 < l.len and l[i + 1] >= 0x80 and l[i + 1] <= 0x9F) {
            b.byte('^'); // a C1 control (U+0080..U+009F), e.g. the one-byte CSI
            b.byte('?');
            i += 1;
        } else if (c < 0x80) b.byte(c) else {
            const k = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (i + k <= l.len and std.unicode.utf8ValidateSlice(l[i .. i + k])) {
                b.add(l[i .. i + k]);
                i += k - 1;
            } else b.byte('?');
        }
    }
}

test "diffKind tells headers from changed lines that look like them" {
    var h = false;
    const lines = [_][]const u8{ "diff --git a/x b/x", "index 1..2 100644", "--- a/x", "+++ b/x", "@@ -1,3 +1,3 @@ fn f", " keep", "--- removed dashes", "+++ added pluses", "\\ No newline at end of file", "diff --git a/y b/y", "--- a/y" };
    const want = [_]DiffKind{ .file, .meta, .meta, .meta, .hunk, .context, .del, .add, .meta, .file, .meta };
    for (lines, want) |l, w| try std.testing.expectEqual(w, diffKind(&h, l));
}

test "shownLine makes control bytes visible" {
    var b = Buf.init(64);
    defer b.free();
    shownLine(&b, "a\x1b[2Jb\tc\x7f\xc2\x9b2J\xc2\xa0");
    try std.testing.expectEqualStrings("a^[[2Jb\tc^?^?2J\xc2\xa0", b.items());
    b.reset();
    shownLine(&b, "a\xffb\x9b2J\u{1f600}\xe6");
    try std.testing.expectEqualStrings("a?b?2J\u{1f600}?", b.items());
}

fn noteRefused() void {
    prompts.skill_refusal.add("; not sent (/help lists the skills)");
    agent.noteText(&prompts.skill_refusal);
}

fn startsCommand(text: []const u8) bool {
    if (text[0] != '/') return false;
    return prompts.mentionAt(text, 0) == null or commandWins(text);
}

fn isNamed(table: []const Cmd, name: []const u8) bool {
    for (table) |c| {
        if (std.mem.eql(u8, c.name[1..], name)) return true;
        for (c.also) |alias| if (std.mem.eql(u8, alias[1..], name)) return true;
    }
    return false;
}

test "commandOf: every command by each of its names, and with words only where it takes them" {
    for (&commands) |*c| {
        try std.testing.expectEqual(c, commandOf(c.name).?);
        for (c.also) |other| try std.testing.expectEqual(c, commandOf(other).?);
        var b: [64]u8 = undefined;
        for ([_]u8{ ' ', '\t' }) |sep| {
            const found = commandOf(try std.fmt.bufPrint(&b, "{s}{c}word", .{ c.name, sep }));
            const takes = if (sep == ' ') c.takes != .nothing else c.takes == .words_after_tab;
            try std.testing.expectEqual(if (takes) c else null, found);
        }
        try std.testing.expectEqual(null, commandOf(try std.fmt.bufPrint(&b, "{s}x", .{c.name})));
    }
    for ([_][]const u8{ "", "/", "help", "/online now", "/copy  code", "/undo 2" }) |no| try std.testing.expectEqual(null, commandOf(no));
}

test "isNamed: a command's name and its aliases, not a name in its description" {
    const table = [_]Cmd{.{ .name = "/diff", .also = &.{"/changes"}, .desc = "changes, as /tidy shows them (also /clean)", .run = cmdDiff }};
    for ([_][]const u8{ "diff", "changes" }) |name| try std.testing.expect(isNamed(&table, name));
    for ([_][]const u8{ "tidy", "clean", "dif", "" }) |name| try std.testing.expect(!isNamed(&table, name));
    for ([_][]const u8{ "new", "clear", "online", "offline", "quit", "exit" }) |name| try std.testing.expect(isNamed(&commands, name));
}

fn commandWins(text: []const u8) bool {
    const word = text[0 .. std.mem.indexOfAny(u8, text, " \t\n") orelse text.len];
    if (word.len < 2 or word[0] != '/' or std.mem.startsWith(u8, word[1..], "skill:")) return false;
    if (isNamed(&commands, word[1..])) return true;
    var saved = Buf.init(1 << 20);
    defer saved.free();
    return prompts.load(agent.projectRoot(session.start_cwd), word[1..], &saved);
}

/// `/name args` for a prompt command (prompts.zig): its text, filled in, in `out`.
/// "/word" or "/word args" with a plain word: a command that does not exist, not a path like
/// /etc/hosts or /tmp/x.py that the user meant as text.
fn looksLikeCommand(text: []const u8) bool {
    const word = text[1 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
    if (word.len == 0 or word.len > 32) return false;
    for (word) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

test "looksLikeCommand: a bare word is one, a path is not" {
    try std.testing.expect(looksLikeCommand("/comand"));
    try std.testing.expect(looksLikeCommand("/resum x"));
    try std.testing.expect(!looksLikeCommand("/etc/hosts has a bug"));
    try std.testing.expect(!looksLikeCommand("/tmp/x.py"));
    try std.testing.expect(!looksLikeCommand("/"));
}

/// Append a prompt-history entry, 0-terminated; an entry that does not fit whole is left out
/// (a truncated entry without its 0 would break the ↑ walk).
fn histPush(h: *Buf, t: []const u8) void {
    const before = h.len;
    h.add(t);
    if (h.len - before < t.len or h.full()) h.truncate(before) else h.byte(0);
}

fn promptCommand(marked_text: marked.Text, dst: *Buf) bool {
    const text = marked_text.bytes;
    const name = text[1 .. std.mem.indexOfAny(u8, text, " \t\n") orelse text.len];
    const root = agent.projectRoot(session.start_cwd);
    var d = Buf.init(4096);
    defer d.free();
    const kind = (prompts.expandLine(root, marked_text, dst, &d) catch {
        noteRefused();
        dst.reset();
        if (editor) |ed| ed.keep(text);
        return true;
    }) orelse return false;
    if (kind == .skill and !std.mem.startsWith(u8, name, "skill:") and commandWins(text)) {
        dst.reset();
        return false;
    }
    // One line on what is about to happen; the prompt itself waits behind /expand. A project's
    // prompt file is untrusted: its description is shown with control bytes made visible, and
    // /expand prints the prompt through putSafe.
    var desc = Buf.init(256);
    defer desc.free();
    if (kind == .builtin and std.mem.eql(u8, name, "init")) {
        var pb: [4200]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/AGENTS.md", .{root}) catch "";
        desc.add(if (sys.exists(p)) "update AGENTS.md (it exists)" else "write AGENTS.md (creates it)");
    } else shownLine(&desc, if (d.len > 0) d.items()[0..@min(d.len, 120)] else if (kind == .skill) "a skill" else "a saved prompt");
    const lines = std.mem.count(u8, dst.items(), "\n") + 1;
    var lb: [32]u8 = undefined;
    const n = if (lines > 1) std.fmt.bufPrint(&lb, " · {d} lines", .{lines}) catch "" else "";
    ui.note("/{s} · {s}{s} · /expand shows the prompt", .{ name, desc.items(), n });
    ui.keepPrompt(dst.items());
    return true;
}

/// `!cmd`: run it, show the output, and pass both to the model with the next message.
fn shell(cmd: []const u8) void {
    const c = std.mem.trim(u8, cmd, " ");
    if (c.len == 0) return;
    var zb = Buf.init(c.len + 1);
    defer zb.free();
    zb.add(c);
    zb.byte(0);
    var o = Buf.init(64 << 10);
    defer o.free();
    const t = sys.wallMs();
    const t0 = sys.nowNs();
    ui.startCommand();
    sys.tick = &shellTick;
    defer {
        sys.tick = null;
        ui.endTurn();
    }
    ui.userTool(c);
    const ok = tools.userShell(zb.items()[0..c.len :0], &o) catch false;
    if (session.event(.shell, t)) |w| {
        w.print(",\"ms\":{d},\"ok\":{}", .{ @max(0, sys.wallMs() - t), ok });
        session.eventEnd();
    }
    agent.withhold(&o);
    ui.toolOutput(o.items(), ok, (sys.nowNs() - t0) / std.time.ns_per_ms);
    if (agent.pending_note.len > 0) agent.pending_note.add("\n");
    agent.pending_note.print("[The user ran `{s}` in the shell:\n{s}\n]", .{ c, std.mem.trimEnd(u8, o.items(), "\n") });
}

/// Ctrl-V: the clipboard's image, held for the next message; its `[image N]` marker (in `mb`), or
/// null with a note saying why (no image there: the terminal's paste keys, for text).
fn pasteImage(mb: *[16]u8, int: bool) ?[]const u8 {
    var b = Buf.init(image.max_bytes + 1);
    defer b.free();
    var why: []const u8 = "";
    if (!image.clipboard(&b, &why, int)) {
        ui.note("{s} · {s}", .{ why, paste_hint });
        return null;
    }
    return holdImage(b.items(), "the clipboard image", mb);
}

/// Hold image `bytes` for the next message: its marker, or null with a note.
fn holdImage(bytes: []const u8, what: []const u8, mb: *[16]u8) ?[]const u8 {
    const n = image.add(bytes) catch |e| {
        switch (e) {
            error.NotImage => ui.note("{s} is not a PNG, JPEG, WebP or GIF image", .{what}),
            error.TooLarge => ui.note("{s} is over {d} MB: too large to send", .{ what, image.max_bytes >> 20 }),
            error.TooMany => ui.note("at most {d} images per message", .{image.max_images}),
        }
        return null;
    };
    const m = image.marker(n, mb);
    ui.note("{s} attached as {s} ({d} KB); the model needs vision to see it", .{ what, m, (bytes.len + 1023) / 1024 });
    return m;
}

/// `@path` words: append each small text file to the message, so the model has it now; an image
/// file goes with it as an image.
fn attach(text: marked.Text, msg: *Buf) void {
    const bytes = text.bytes;
    var plain_path = Buf.init(bytes.len);
    defer plain_path.free();
    var at: usize = 0;
    var n: usize = 0;
    while (n < 16) {
        const start = std.mem.indexOfNonePos(u8, bytes, at, marked.blanks) orelse return;
        at = std.mem.indexOfAnyPos(u8, bytes, start, marked.blanks) orelse bytes.len;
        if (bytes[start] != '@') continue;
        const close = if (std.mem.startsWith(u8, bytes[start + 1 ..], "\"")) std.mem.indexOfScalarPos(u8, bytes, start + 2, '"') else null;
        plain_path.reset();
        (marked.Text{ .bytes = if (close) |c| bytes[start + 2 .. c] else bytes[start + 1 .. at] }).addPlain(&plain_path);
        const w = if (close == null) std.mem.trimEnd(u8, plain_path.items(), not_in_path) else plain_path.items();
        if (close) |c| at = c + 1;
        if (w.len == 0) continue;
        if (sandbox.userHidden(w)) {
            ui.note("@{s}: hidden by AWL_SANDBOX_HIDE; not attached", .{w});
            continue;
        }
        if (isImagePath(w)) {
            var mb: [16]u8 = undefined;
            if (holdImageFile(w, &mb)) |m| {
                msg.print("\n\n{s} is {s}", .{ m, w });
                n += 1;
            }
            continue;
        }
        var fb: [32 << 10]u8 = undefined;
        const body = sys.readFile(w, &fb) catch continue; // not a file: leave the word as text
        if (body.len == fb.len or std.mem.indexOfScalar(u8, body, 0) != null) {
            ui.note("@{s}: too large or binary to attach; {s}", .{ w, if (w[0] == '/' and sandbox.hidden(w)) "the sandbox hides it from the model" else "the model can read it" });
            continue;
        }
        var kept = Buf.init(body.len + 512);
        defer kept.free();
        kept.add(body);
        agent.withhold(&kept);
        const k = kept.items();
        msg.print("\n\n<file path=\"{s}\">\n{s}{s}</file>", .{ w, k, if (k.len > 0 and k[k.len - 1] != '\n') "\n" else "" });
        tools.files_read.note(w);
        ui.note("attached {s} ({d} lines)", .{ w, std.mem.count(u8, body, "\n") });
        n += 1;
    }
}

const not_in_path = ".,;:!?)\"'";

fn holdImageFile(path: []const u8, mb: *[16]u8) ?[]const u8 {
    var ib = Buf.init(image.max_bytes + 1);
    defer ib.free();
    const bytes = sys.readFile(path, ib.extend(image.max_bytes + 1)) catch return null;
    return holdImage(bytes, path, mb);
}

fn attachDropped(line: marked.Line) bool {
    const start = line.pasteAt();
    if (start == line.cur.*) return false;
    const pasted = line.text[start + 1 .. line.cur.*];
    if (pasted.len > 3 * 4096 or line.text[0] == '!' or (start > 0 and commandWins(line.text[0..start]))) return false;
    if (start > 0 and std.mem.indexOfScalar(u8, marked.blanks, line.text[start - 1]) == null) return false;
    var whole = Buf.init(pasted.len);
    defer whole.free();
    (marked.Text{ .bytes = pasted }).addPlain(&whole);
    const dropped = std.mem.trim(u8, whole.items(), " \n");
    var pb: [4096]u8 = undefined;
    const path = if (isFile(dropped)) dropped else unquoted(dropped, &pb) orelse return false;
    if (!marked.takes(path) or !isFile(path)) return false;
    if (sandbox.heldBack(path)) {
        ui.note("{s}: hidden from the model; not attached", .{path});
        return false;
    }
    var mb: [16]u8 = undefined;
    if (isImagePath(path)) {
        const m = holdImageFile(path, &mb) orelse return false;
        line.cut(start, line.cur.*);
        return line.put(m, .typed) and line.put(" ", .typed);
    }
    const blank = std.mem.indexOfAny(u8, path, " \t\n") != null;
    const quote = if (blank or std.mem.indexOfScalar(u8, not_in_path, path[path.len - 1]) != null) "\"" else "";
    if (quote.len > 0 and std.mem.indexOfScalar(u8, path, '"') != null) return false;
    line.cut(start, line.cur.*);
    return line.put("@", .typed) and line.put(quote, .typed) and line.put(path, if (blank) .pasted else .typed) and line.put(quote, .typed) and line.put(" ", .typed);
}

fn keepAsFile(line: marked.Line) void {
    const at = line.itemBeside() orelse return;
    var whole = Buf.init(at[1] - at[0]);
    defer whole.free();
    (marked.Text{ .bytes = line.text[at[0]..at[1]] }).addPlain(&whole);
    var pb: [64]u8 = undefined;
    const path = tools.keepText(whole.items(), &pb) orelse return ui.note("cannot write a file in /tmp; the text stays in the prompt", .{});
    var name = Buf.init(4096);
    defer name.free();
    name.add("[pasted text · ");
    marked.addSize(whole.items(), &name);
    name.print(" · in the file {s}, read it in parts]", .{path});
    line.cut(at[0], at[1]);
    _ = line.put(name.items(), .typed);
    ui.draft_changed = true;
}

fn isFile(path: []const u8) bool {
    if (path.len == 0 or path.len >= 4096 or path[0] != '/') return false;
    var zb: [4096]u8 = undefined;
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, path), 0, .{ .TYPE = true }, &st)) == .SUCCESS and linux.S.ISREG(st.mode);
}

fn unquoted(dropped: []const u8, b: *[4096]u8) ?[]const u8 {
    const scheme = "file://";
    if (dropped.len > b.len) return null;
    if (std.mem.startsWith(u8, dropped, scheme)) {
        const encoded = b[0 .. dropped.len - scheme.len];
        @memcpy(encoded, dropped[scheme.len..]);
        return std.Uri.percentDecodeInPlace(encoded);
    }
    var n: usize = 0;
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < dropped.len) : (i += 1) {
        var c = dropped[i];
        if (quote == 0 and (c == ' ' or c == '\t' or c == '\n')) return null;
        if (c == quote or (quote == 0 and (c == '\'' or c == '"'))) {
            quote = if (quote == 0) c else 0;
            continue;
        }
        if (c == '\\' and quote != '\'' and i + 1 < dropped.len) {
            i += 1;
            c = dropped[i];
        }
        b[n] = c;
        n += 1;
    }
    return b[0..n];
}

test "a dropped path as terminals write it, and what is not one path" {
    var b: [4096]u8 = undefined;
    for ([_][2]?[]const u8{
        .{ "/tmp/a\\ b.txt", "/tmp/a b.txt" },
        .{ "/tmp/it\\'s\\ \\\"q\\\".txt", "/tmp/it's \"q\".txt" },
        .{ "'/tmp/it'\\''s \"q\".txt'", "/tmp/it's \"q\".txt" },
        .{ "\"/tmp/a b\"", "/tmp/a b" },
        .{ "file:///tmp/my%20shot.png", "/tmp/my shot.png" },
        .{ "/tmp/a /tmp/b", null },
        .{ "/tmp/a\n/tmp/b", null },
    }) |c| try std.testing.expectEqualDeep(c[1], unquoted(c[0].?, &b));
}

fn isImagePath(w: []const u8) bool {
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif" }) |e| {
        if (w.len > e.len and std.ascii.endsWithIgnoreCase(w, e)) return true;
    }
    return false;
}

fn filesBack(files: usize) void {
    glance.undone(@import("undo.zig").newest());
    agents.write();
    const w = session.event(.undo, sys.wallMs()) orelse return;
    w.print(",\"files\":{d}", .{files});
    glance.now().add(w, .over);
    session.eventEnd();
}

/// Returns null if `text` is not a known command, true to quit.
fn command(text: []const u8, marked_text: marked.Text) ?bool {
    const c = commandOf(text) orelse return null;
    return c.run(text, marked_text);
}

fn commandOf(text: []const u8) ?*const Cmd {
    for (&commands) |*c| {
        if (std.mem.eql(u8, text, c.name)) return c;
        for (c.also) |other| if (std.mem.eql(u8, text, other)) return c;
        if (c.takes == .nothing or text.len <= c.name.len or !std.mem.startsWith(u8, text, c.name)) continue;
        if (text[c.name.len] == ' ' or (c.takes == .words_after_tab and text[c.name.len] == '\t')) return c;
    }
    return null;
}

fn losesUnsavedEnd() bool {
    const asks = session.asksBeforeLosingItsEnd();
    if (asks) ui.note("not done: the end of this conversation is not saved (the disk is full), and leaving it now would lose it; make room and try again, or do it again at once to leave without it", .{});
    return asks;
}

fn cmdNew(_: []const u8, _: marked.Text) bool {
    if (losesUnsavedEnd()) return false;
    agent.clear();
    tools.endPrefixes();
    ui.clearPlan();
    session.restart();
    ui.note("new conversation", .{});
    if (tools.mode == .plan) agent.mode_note = planNote();
    return false;
}

fn cmdResume(text: []const u8, _: marked.Text) bool {
    var ents: [40]session.Entry = undefined;
    const l = session.list(session.start_cwd, &ents);
    var arg = std.mem.trim(u8, text[7..], " ");
    var nb: [8]u8 = undefined;
    if (arg.len == 0 and editor != null) {
        if (l.len == 0) {
            ui.note("no saved sessions for this folder", .{});
            return false;
        }
        const k = resumePicker(l) orelse return false;
        arg = std.fmt.bufPrint(&nb, "{d}", .{k + 1}) catch return false;
    }
    if (arg.len == 0) {
        if (l.len == 0) {
            ui.note("no saved sessions for this folder", .{});
            return false;
        }
        for (l, 1..) |*e, k| {
            var ab: [32]u8 = undefined;
            var named = Buf.init(4096);
            defer named.free();
            addNamed(&named, e, 400);
            ui.note("{d:>2}  {s:<10}  {s}", .{ k, e.age(&ab), named.items() });
        }
        ui.note("/resume N to open one", .{});
    } else {
        const k = std.fmt.parseInt(usize, arg, 10) catch 0;
        if (k == 0 or k > l.len) {
            ui.note("no session {s}; /resume lists them", .{arg});
            return false;
        }
        var pb: [512]u8 = undefined;
        const p = session.pathOf(&l[k - 1], &pb) orelse return false;
        openSession(p, .saved);
    }
    return false;
}

fn cmdFork(text: []const u8, marked_text: marked.Text) bool {
    if (text.len > "/fork".len) {
        ui.note("/fork takes no words: fork first, then send them", .{});
        if (editor) |e| e.keep(marked_text.bytes);
        return false;
    }
    var pb: [600]u8 = undefined;
    const p = dash.fork(session.path, &pb) catch |e| {
        ui.note("{s}", .{session.whyNoFork(e)});
        return false;
    };
    openSession(p, .forked_here);
    return false;
}

fn cmdCopy(text: []const u8, _: marked.Text) bool {
    const all = ui.reply.items();
    const t = if (text.len > 5) ui.lastCodeBlock(all) orelse "" else std.mem.trim(u8, all, "\n");
    if (t.len == 0) {
        ui.note("{s}", .{if (text.len > 5) "no code block in the last reply" else "nothing to copy yet"});
    } else {
        copy(t);
    }
    return false;
}

fn cmdUndo(_: []const u8, _: marked.Text) bool {
    var o = Buf.init(4 << 20);
    defer o.free();
    const n = tools.undoLast(&o);
    const list = std.mem.trimEnd(u8, o.items(), "\n");
    if (@import("undo.zig").nothing_there) {
        ui.note("nothing to undo{s}{s}{s}", .{ if (@import("undo.zig").elsewhere()) " in this conversation" else "", ui.asIs(if (list.len > 0) "\n" else ""), ui.eachLine(list) });
    } else {
        const earlier = @import("undo.zig").earlier_turn;
        ui.note("{s}{s}{s}", .{ ui.eachLine(list), ui.asIs(if (earlier.len > 0) "\nthis undid an earlier turn, not the last one: " else ""), earlier });
        if (n == 0) return false;
        filesBack(n);
        agent.pending_note.print("[The user ran /undo. Your file changes from {s} were reverted:\n{s}\nA file it calls restored is as it was before that turn; you may not be able to open the copies it names.]", .{ if (earlier.len > 0) "an earlier turn, not from the last one," else "the newest turn that changed files", list });
    }
    return false;
}

fn cmdMode(text: []const u8, _: marked.Text) bool {
    const arg = std.mem.trim(u8, text[5..], " ");
    if (arg.len == 0) {
        ui.note("mode: {s} · Shift-Tab cycles it", .{tools.modeName(tools.mode)});
        modeList();
    } else userMode(tools.parseMode(arg) orelse {
        ui.note("unknown mode: {s}", .{arg});
        modeList();
        return false;
    });
    return false;
}

fn cmdPlan(_: []const u8, _: marked.Text) bool {
    if (tools.mode != .plan) {
        userMode(.plan);
        return false;
    }
    var plan = Buf.init(4 * propose.max_bytes);
    defer plan.free();
    if (propose.readKept(&plan) == .read) showPlan(plan.items()) else ui.note("mode: Plan · no plan yet · /plan TASK sends a task to plan", .{});
    return false;
}

fn planTask(text: []const u8) ?[]const u8 {
    const word = "/plan";
    if (!std.mem.startsWith(u8, text, word) or text.len == word.len or std.mem.indexOfScalar(u8, " \t\n", text[word.len]) == null) return null;
    const task = std.mem.trim(u8, text[word.len..], " \t\n");
    return if (task.len == 0) null else task;
}

test "planTask: what follows /plan, on one line or more, and nothing for another word" {
    const t = std.testing;
    try t.expectEqualStrings("add a flag", planTask("/plan add a flag").?);
    try t.expectEqualStrings("one\ntwo", planTask("/plan\n one\ntwo ").?);
    for ([_][]const u8{ "/plan", "/plan  ", "/planner x", "plan x", "/pla" }) |no| try t.expectEqual(null, planTask(no));
}

fn cmdApprove(text: []const u8, _: marked.Text) bool {
    approveCommand(std.mem.trim(u8, text["/approve".len..], " "));
    return false;
}

fn cmdNetwork(text: []const u8, _: marked.Text) bool {
    const eq = std.mem.eql;
    networkCommand(if (eq(u8, text, "/online")) "on" else if (eq(u8, text, "/offline")) "off" else std.mem.trim(u8, text[8..], " "));
    return false;
}

fn cmdModel(text: []const u8, _: marked.Text) bool {
    const arg = std.mem.trim(u8, text[6..], " ");
    if (arg.len == 0 and editor != null) {
        modelPicker();
        return false;
    }
    if (arg.len > 0) switchModel(arg, 0, null) else ui.note("model: {s}  (/model NAME to switch)", .{agent.cfg.model});
    return false;
}

fn cmdEffort(text: []const u8, marked_text: marked.Text) bool {
    const arg = std.mem.trim(u8, text[7..], " ");
    if (std.mem.indexOfAny(u8, arg, "\r\n") != null) {
        const back = if (editor) |e| e.preset == 0 else false;
        ui.note("/effort takes one level, on a line of its own · not sent, {s}", .{if (back) "your text is back in the prompt" else "↑ has your text"});
        if (editor) |e| e.keep(marked_text.bytes);
        return false;
    }
    effortCommand(arg);
    return false;
}

fn cmdAdvisor(text: []const u8, _: marked.Text) bool {
    var o = Buf.init(16 << 10);
    defer o.free();
    tools.advisorCommand(std.mem.trim(u8, text[8..], " "), &o);
    ui.note("{s}", .{ui.eachLine(o.items())});
    return false;
}

fn cmdCompact(_: []const u8, _: marked.Text) bool {
    if (listing.cancelledInWait()) ui.note("interrupted; nothing was compacted", .{}) else if (!agent.compactNow()) ui.note("nothing to compact yet", .{});
    return false;
}

fn cmdUsage(_: []const u8, _: marked.Text) bool {
    var o = Buf.init(256 << 10);
    defer o.free();
    agent.usagePanel(&o, sys.termCols());
    bgUsage(&o);
    ui.note("{s}", .{ui.eachLine(o.items())});
    return false;
}

fn cmdContext(_: []const u8, _: marked.Text) bool {
    var o = Buf.init(64 << 10);
    defer o.free();
    o.print("context: {d:.1}k", .{@as(f64, @floatFromInt(agent.ctxTokens())) / 1000});
    if (agent.ctx_limit > 0) o.print(" of {d}k ({d}%)", .{ agent.ctx_limit / 1000, agent.ctxTokens() * 100 / agent.ctx_limit });
    o.print(" · {d} messages · system prompt + tools {d:.1} KB · mode {s}", .{ agent.n_msgs, @as(f64, @floatFromInt(agent.systemBytes())) / 1024, tools.modeName(tools.mode) });
    if (!std.mem.eql(u8, agent.profile, "none")) o.print(" · profile {s}", .{agent.profile});
    agent.promptReport(&o);
    agent.usageReport(&o);
    if (tools.files_changed.n > 0) {
        o.add("\nchanged: ");
        for (0..tools.files_changed.n) |i| o.print("{s}{s}", .{ if (i > 0) ", " else "", fit.row(tools.files_changed.buf[i][0..tools.files_changed.len[i]], 512) });
    }
    if (tools.files_read.n > 0) {
        o.add("\nread: ");
        for (0..tools.files_read.n) |i| o.print("{s}{s}", .{ if (i > 0) ", " else "", fit.row(tools.files_read.buf[i][0..tools.files_read.len[i]], 512) });
    }
    ui.note("{s}", .{ui.eachLine(o.items())});
    return false;
}

fn cmdDiff(_: []const u8, _: marked.Text) bool {
    showDiff();
    return false;
}

fn cmdRewind(_: []const u8, _: marked.Text) bool {
    if (editor) |e| {
        if (e.preset > 0) histPush(&e.hist, e.text[0..e.preset]);
        e.len = e.preset;
        e.rewind();
        e.preset = e.len;
    } else ui.note("/rewind needs a terminal", .{});
    return false;
}

fn cmdAgy(text: []const u8, _: marked.Text) bool {
    const eq = std.mem.eql;
    const arg = std.mem.trim(u8, text[4..], " \t");
    var o = Buf.init(64 << 10);
    defer o.free();
    if (arg.len == 0) {
        tools.agyInfo(&o);
    } else if (eq(u8, arg, "model") or std.mem.startsWith(u8, arg, "model ") or std.mem.startsWith(u8, arg, "model\t")) {
        tools.agyModel(std.mem.trim(u8, arg[5..], " \t"), &o);
    } else o.print("unknown: /agy {s} (/agy, or /agy model [NAME])", .{arg});
    ui.note("{s}", .{ui.eachLine(std.mem.trimEnd(u8, o.items(), "\n"))});
    return false;
}

fn cmdQuota(text: []const u8, _: marked.Text) bool {
    const eq = std.mem.eql;
    const quota = @import("quota.zig");
    const arg = std.mem.trim(u8, text[6..], " \t");
    var o = Buf.init(1 << 20);
    defer o.free();
    if (eq(u8, arg, "doctor")) {
        _ = quota.doctor(&o) catch o.add("[interrupted]");
    } else if (std.meta.stringToEnum(quota.Window, if (arg.len == 0) "7d" else arg)) |w| {
        _ = quota.panel(w, &o) catch o.add("[interrupted]");
    } else o.print("unknown: /quota {s} (/quota [24h|7d|30d], or /quota doctor)", .{arg});
    ui.note("{s}", .{ui.eachLine(std.mem.trimEnd(u8, o.items(), "\n"))});
    return false;
}

fn cmdMcp(_: []const u8, _: marked.Text) bool {
    const mcp = @import("mcp.zig");
    _ = mcp.ready();
    var o = Buf.init(64 << 10);
    defer o.free();
    mcp.info(&o);
    ui.note("{s}", .{ui.eachLine(o.items())});
    return false;
}

fn cmdAgents(_: []const u8, _: marked.Text) bool {
    if (editor) |e| e.dashboard() else ui.note("/agents needs a terminal", .{});
    return false;
}

fn cmdBg(_: []const u8, marked_text: marked.Text) bool {
    const task = marked.Text{ .bytes = std.mem.trim(u8, marked_text.bytes[3..], " ") };
    if (task.bytes.len == 0) {
        ui.note("/bg TASK starts a background agent on TASK in this folder; ← shows it", .{});
        return false;
    }
    if (prompts.refuses(task)) {
        noteRefused();
        if (editor) |ed| ed.keep(marked_text.bytes);
    } else if (agents.spawn(task, null, agent.cfg.model, @tagName(tools.mode))) {
        ui.note("◆ background agent started · ← to watch it", .{});
        agent.noteSkills();
        watch_until = sys.nowNs() + 15 * std.time.ns_per_s;
    } else ui.err("could not start a background agent", .{});
    return false;
}

fn cmdFull(_: []const u8, _: marked.Text) bool {
    if (screen.on) leaveFull() else {
        enterFull();
        ui.note("full screen · PgUp/PgDn or the wheel scroll · a click opens a tool call · drag copies, Shift-drag selects · /full again to leave", .{});
    }
    return false;
}

fn cmdExpand(text: []const u8, _: marked.Text) bool {
    ui.expand(std.fmt.parseInt(usize, std.mem.trim(u8, text[7..], " "), 10) catch 0);
    return false;
}

fn cmdThink(text: []const u8, _: marked.Text) bool {
    const eq = std.mem.eql;
    const arg = std.mem.trim(u8, text[6..], " ");
    if (eq(u8, arg, "last")) {
        ui.showThoughts();
    } else if (std.meta.stringToEnum(ui.ThinkView, arg)) |v| {
        ui.setThink(v);
        ui.think_chosen = true;
        ui.note("thinking {s}", .{@tagName(v)});
    } else ui.note("thinking {s} · /think off, peek or full · Ctrl-O cycles the view, thinking with it · /think last shows the last turn's thoughts", .{@tagName(ui.think_view)});
    return false;
}

fn cmdView(text: []const u8, _: marked.Text) bool {
    const arg = std.mem.trim(u8, text[5..], " ");
    if (std.meta.stringToEnum(ui.View, arg)) |v| {
        ui.setView(v);
        ui.note("view {s}{s}", .{ ui.viewName(v), if (screen.on) "" else ", from here on" });
    } else ui.note("view {s} · /view compact, normal, detailed or behind (the scenes) · Ctrl-O cycles them", .{ui.viewName(ui.view)});
    return false;
}

fn cmdTheme(_: []const u8, _: marked.Text) bool {
    ui.loadTheme();
    ui.note("theme reloaded", .{});
    return false;
}

fn cmdHelp(_: []const u8, _: marked.Text) bool {
    var pb: [4096]u8 = undefined;
    const spath = ui.homeShort(session.path, &pb);
    var pl = Buf.init(1 << 16);
    defer pl.free();
    prompts.list(agent.projectRoot(session.start_cwd), &pl);
    var o = Buf.init(64 << 10);
    defer o.free();
    helpText(&o, sys.termCols(), pl.items(), spath);
    ui.raw(o.items());
    return false;
}

fn cmdUpdate(_: []const u8, _: marked.Text) bool {
    if (tools.jobsRunning() > 0) {
        ui.note("background work is still running, and a restart would end it: /update again once it is done", .{});
        return false;
    }
    ui.note("looking for a newer awl… (Ctrl-C stops it)", .{});
    var said = Buf.init(16 << 10);
    defer said.free();
    const outcome = update.install(&said, .{ .restart = .{
        .file = if (agent.n_msgs > 1 and session.path.len > 0) session.path else null,
        .model = agent.cfg.model,
        .effort = agent.sessionEffort(),
        .mode = @tagName(tools.mode),
        .approve_safe = tools.approve_safe,
        .net = sandbox.net,
        .full = screen.on,
        .trusted = @import("skills.zig").project_trusted,
    } });
    ui.note("{s}", .{said.items()});
    return outcome == .restarting;
}

fn cmdQuit(_: []const u8, _: marked.Text) bool {
    return true;
}

fn recap() void {
    var prompt_ = Buf.init(1 << 20);
    defer prompt_.free();
    var reply = Buf.init(4 << 20);
    defer reply.free();
    agent.lastExchange(&prompt_, &reply);
    const t = std.mem.trim(u8, promptText(prompt_.items()), " \n");
    if (t.len > 0) ui.userEchoOfBefore(.{ .bytes = t });
    if (reply.len > 0) ui.content(reply.items());
    ui.endMessage();
}

pub fn planNote() []const u8 {
    return if (tools.interactive) "[Plan mode is on: files are read-only. First read the code the task touches, and use the question tool when the user's answer would change the plan. Then call propose_plan with the whole plan: the user approves it, edits it or says what to change, and once it is approved you carry it out. A question that needs no change is just answered.]" else "[Plan mode is on: files are read-only. Investigate, then propose a plan; the user will switch modes to let you carry it out.]";
}

/// The user picks the mode (/mode, Shift-Tab): the model hears of it with the next message.
pub fn changeMode(m: tools.Mode) void {
    tools.setMode(m, "user");
    agent.mode_note = switch (tools.mode) {
        .plan => planNote(),
        .ask => "[Mode is now supervised: you may change files and run commands; each one needs the user's approval.]",
        .edits => "[Mode is now auto-accept edits: you may change files; each command needs the user's approval.]",
        .auto => "[Mode is now auto: you may change files and run commands.]",
        .full => "[Mode is now full access: you may change files and run commands; a command with network: true runs without asking.]",
    };
}

fn userMode(m: tools.Mode) void {
    changeMode(m);
    ui.note("mode: {s}", .{tools.modeName(tools.mode)});
    if (m != .ask) personalNote();
}

fn personalNote() void {
    var b = Buf.init(2048);
    defer b.free();
    @import("personal.zig").warning(&b);
    if (b.len > 0) ui.warn("{s}", .{b.items()});
}

/// /mode's list: the name, the AWL_MODE value, and what each mode allows.
fn modeList() void {
    var o = Buf.init(4096);
    defer o.free();
    o.add("modes (/mode NAME; Shift-Tab cycles all but Full access):");
    for (std.enums.values(tools.Mode)) |md| o.print("\n  {s} ({s}): {s}", .{ tools.modeName(md), @tagName(md), tools.modeDesc(md) });
    ui.note("{s}", .{ui.eachLine(o.items())});
}

/// /network [on|off] (and /online, /offline): the host network for the session's commands. The user
/// types it, so it is their approval; nothing the model writes reaches here. AWL_NETWORK=off wins.
fn networkCommand(arg: []const u8) void {
    const sx = @import("sandbox.zig");
    if (sx.no_net) return ui.note("AWL_NETWORK=off: commands cannot use the network in this session, and nobody can approve it", .{});
    if (!sx.on) return ui.note("{s}", .{if (sx.missing) "no bwrap: commands are refused" else "no sandbox (AWL_SANDBOX=off): commands already reach the network"});
    const on = std.mem.eql(u8, arg, "on");
    if (!on and !std.mem.eql(u8, arg, "off")) {
        if (arg.len > 0) ui.note("/network on or /network off", .{});
        return ui.note("network: {s} · /network on|off", .{if (sx.net) "on, commands reach the host network" else "off, a command that needs it asks you"});
    }
    if (on == sx.net) return ui.note("network: already {s}", .{arg});
    const ended = tools.setNetwork(on);
    if (agent.pending_note.len > 0) agent.pending_note.add("\n");
    agent.pending_note.add(if (on) "[The user turned the network on for this session: your commands reach the host network without asking (in plan mode they stay offline).]" else "[The user turned the network off: commands are offline again; one with network: true asks the user.]");
    if (ended > 0) agent.pending_note.print("\n[The sandbox restarted for it, which ended your {d} background job{s}; start again what you still need.]", .{ ended, if (ended == 1) "" else "s" });
    ui.note("network {s}{s}", .{ if (on) "on: commands reach the host network without asking · /network off ends it" else "off: commands are offline", if (ended > 0) " · the sandbox restarted, ending its background jobs" else "" });
}

fn approveCommand(arg: []const u8) void {
    const sx = @import("sandbox.zig");
    const idle: []const u8 = if (!sx.on) " · it does nothing without the sandbox" else if (tools.mode == .plan) " · not in Plan mode" else "";
    const on = tools.parseApprove(arg) orelse {
        if (arg.len > 0) ui.note("/approve safe or /approve off", .{});
        return ui.note("approve: {s}{s} · /approve safe|off", .{ if (tools.approve_safe) "safe, commands awl knows to destroy nothing run without asking" else "off, the mode alone decides what asks", if (tools.approve_safe) idle else "" });
    };
    if (on == tools.approve_safe) return ui.note("approve: already {s}", .{if (on) "safe" else "off"});
    tools.approve_safe = on;
    if (agent.pending_note.len > 0) agent.pending_note.add("\n");
    agent.pending_note.add(if (on) "[The user turned on /approve safe. " ++ tools.approve_hint ++ "]" else "[The user turned /approve safe off: the mode alone decides again which commands ask.]");
    ui.note("approve {s}{s}", .{ if (on) "safe: reads, builds and commits run without asking, reads with curl with the network too · where the mode asks, every git, gh and go command and every install with the network still does, and so does what can destroy or publish · /approve off ends it" else "off: the mode alone decides what asks", if (on) idle else "" });
    if (on) personalNote();
}

/// Shift-Tab (ESC [ Z): Supervised → Auto-accept edits → Auto → Plan → Supervised. It never enters
/// Full access (only /mode full or AWL_MODE=full do); from Full access it goes to Supervised.
/// Each tool call reads the mode, so it works mid-turn too.
fn cycleMode() void {
    changeMode(switch (tools.mode) {
        .ask => .edits,
        .edits => .auto,
        .auto => .plan,
        .plan, .full => .ask,
    });
    const named = statusNamesMode();
    const warns = @import("personal.zig").place != null and (tools.mode == .edits or tools.mode == .auto);
    if (named and !warns) return;
    if (!ui.busy) if (editor) |ed| ed.aside();
    if (!named) ui.note("mode: {s}", .{tools.modeName(tools.mode)});
    if (warns) personalNote();
}

fn statusNamesMode() bool {
    if (!statusOn() or (ui.busy and !(ui.color and ui.has_prompt))) return false;
    var b = Buf.init(4096);
    defer b.free();
    footer(&b, @as(usize, sys.termCols()) -| 1);
    return foot_names_mode;
}

var esc_armed: u64 = 0; // when Esc was pressed at an empty prompt (a second one rewinds)

/// A user message as typed: without a leading [note] and the attached files.
fn promptText(t0: []const u8) []const u8 {
    var t = t0;
    if (std.mem.startsWith(u8, t, "[")) if (std.mem.indexOf(u8, t, "]\n\n")) |k| {
        t = t[k + 3 ..];
    };
    if (std.mem.indexOf(u8, t, "\n\n<file path=\"")) |k| t = t[0..k];
    return t;
}

fn promptAt(i: usize, room: []u8, into: *Buf) marked.Text {
    const prompt_ = agent.promptOf(i);
    if (prompt_.bytes.len == 0) return prompts.asPasted(promptText(agents.userText(agent.message(i), room)), into);
    into.add(prompt_.bytes);
    return .{ .bytes = into.items() };
}

/// Continue the session at `p` here (the current one stays saved). Refused while another
/// awl (a background agent, or a TUI in another terminal) has it open.
fn openSession(p: []const u8, how: enum { saved, forked, forked_here }) void {
    if (agents.busyElsewhere(p)) |o| {
        ui.note("that session is in use by {s} (pid {d}); ← shows it", .{ if (o.kind == .bg) "a background agent" else "awl in another terminal", o.pid });
        return;
    }
    var bb: [4500]u8 = undefined; // locked by an awl that keeps no status file (awl -p)
    // the conversation open here is locked by this awl itself, and close below lets it go
    if (!std.mem.eql(u8, p, session.path) and session.locked(p)) return ui.note("{s}", .{session.busyNote(p, &bb)});
    if (how == .forked_here) if (session.goOnIn(p)) {
        tools.endPrefixes();
        return ui.note("forked · /resume has the original · both use the same project files", .{});
    } else |e| return if (e == error.Busy) ui.note("{s}", .{session.busyNote(p, &bb)}) else ui.err("cannot open {s}", .{p});
    if (losesUnsavedEnd()) return;
    var ob: [512]u8 = undefined; // the conversation to go back to if `p` cannot be opened
    const old = ob[0..session.path.len];
    @memcpy(old, session.path);
    agent.clear();
    tools.endPrefixes();
    ui.clearPlan();
    session.close();
    const n = agent.resume_(p) catch |e| {
        // Busy: its writer took the lock after the check above
        if (e == error.Busy) ui.note("{s}", .{session.busyNote(p, &bb)}) else ui.err("cannot read {s}", .{p});
        if (old.len == 0) session.restart() else _ = agent.resume_(old) catch session.restart();
        return;
    };
    sayResumed(p, n);
    if (session.filled > 0) ui.note("{d} call(s) had no result (awl was stopped while they ran): the model is told they may have run in part", .{session.filled});
    recap();
    if (how != .saved) ui.note("forked · /resume has the original · both use the same project files", .{});
}

pub fn sayResumed(p: []const u8, n: usize) void {
    var tb: [160]u8 = undefined;
    var sb: [16384]u8 = undefined;
    var fb: [160]u8 = undefined;
    const title = agents.titleOf(p, &tb, &sb);
    const from = agents.forkOf(p, title, &fb);
    ui.note("resumed {d} message{s} · {s}{s}{s}", .{ n, if (n == 1) "" else "s", fit.row(title, tb.len), if (from.len > 0) " · " else "", fit.row(from, fb.len) });
}

// ---- background agents, seen from the prompt ----

var agent_sum: agents.Summary = .{};
var jobs_seen: usize = 0; // shell jobs at the last poll
var watch_until: u64 = 0; // poll often for a while after starting an agent
var last_poll: u64 = 0;
var modal = false; // a picker or the dashboard owns the screen: no notes now

fn watching() bool {
    return agent_sum.running + agent_sum.waiting + tools.shellJobs() > 0 or sys.nowNs() < watch_until;
}

/// Read the agents' status files; print a note for each one that finished or needs an
/// answer. True when the status line changed (or a note was printed).
fn pollAgents() bool {
    _ = tellRest();
    return pollAgentsAs(false);
}

fn tellRest() bool {
    const back = tellAgain();
    const wakes = tools.agentsRunning() > 0 and if (editor) |e| e.wakeable() else false;
    if (!dash.busy) herdr.report(if (wakes or tools.agentsAtWork()) .working else .idle);
    return back;
}

fn tellAgain() bool {
    const was_away = terminal.away;
    const back = terminal.continued and terminal.regained();
    if (back) takeUp(was_away or lentToShell()) else if (terminal.away and !was_away) takenOver();
    if (back) herdr.repeat() else herdr.retry();
    return back;
}

fn takenOver() void {
    play = null;
    ui.scene = null;
    if (editor) |e| {
        e.up = false;
        e.row = 0;
    }
    ui.takenOver(terminal.away);
}

fn lentToShell() bool {
    defer terminal.suspended = false;
    var now: linux.termios = undefined;
    if (terminal.suspended or linux.errno(linux.ioctl(sys.stdin, linux.T.CGETS, @intFromPtr(&now))) != .SUCCESS) return true;
    return !std.meta.eql(now.lflag, mode_set.lflag) or !std.meta.eql(now.iflag, mode_set.iflag);
}

fn takeUp(lent: bool) void {
    if (lent or screen.on) picker_lost_its_place = true;
    if (lent) takenOver();
    setMode(mode_signals);
    if (editor != null) out("\x1b[?1004h");
    if (screen.on or dash.on or callview.on) terminal.enterAlt(out);
    if (screen.on or callview.on) out(screen.mouse_on);
    out(vector.hide());
    if (lent) out("\x1b[?25h");
    setTitle(title_mark);
    if (!dash_busy) ui.hold(false);
    if (dash.on) dash.again() else if (callview.on) callview.again() else ui.tick();
}

fn shellTick() void {
    _ = tellAgain();
    ui.tick();
}

/// `quiet`: just catch up (the dashboard already showed what changed).
fn pollAgentsAs(quiet: bool) bool {
    last_poll = sys.nowNs();
    var evb: [8]agents.Event = undefined;
    var r = agents.poll(&evb, null);
    const n_jobs = tools.shellJobs();
    const changed = r.sum.running != agent_sum.running or r.sum.waiting != agent_sum.waiting or n_jobs != jobs_seen;
    jobs_seen = n_jobs;
    agent_sum = r.sum;
    var db: [400]u8 = undefined;
    const d = session.dirPath(&db) orelse return changed;
    const news = !quiet and r.events.len > 0;
    while (r.events.len > 0) : (r = agents.poll(&evb, null)) for (r.events) |*e| {
        if (quiet) break;
        var pb: [600]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.jsonl", .{ d, e.name_b[0..e.name_n] }) catch continue;
        var tb: [160]u8 = undefined;
        var sb: [16384]u8 = undefined;
        const t = fit.row(agents.titleOf(p, &tb, &sb), 50);
        switch (e.state) {
            .waiting => ui.note("{s}? agent “{s}” needs your approval · ← to answer{s}", .{ ui.asIs(ui.yellow()), t, ui.asIs(ui.plain()) }),
            .done => ui.note("{s}✓ agent “{s}” finished · ← to see it{s}", .{ ui.asIs(ui.green()), t, ui.asIs(ui.plain()) }),
            .failed, .timed_out => {
                const fin = agents.finalOf(p, true);
                const what = if (fin.state == .timed_out) "timed out" else if (fin.why_n > 0) "failed" else "ended unexpectedly";
                ui.note("{s}✗ agent “{s}” {s}{s}{s} · ← to see it{s}", .{ ui.asIs(ui.red()), t, what, if (fin.why_n > 0) ": " else "", fit.row(fin.why(), 100), ui.asIs(ui.plain()) });
            },
            .stopped => ui.note("■ agent “{s}” stopped", .{t}),
            else => {},
        }
    };
    return changed or news;
}

/// While a turn runs: the rows for its subagents and the background agents, once a second.
var kids_at: u64 = 0;
fn pollKids() void {
    if (sys.nowNs() -| kids_at < std.time.ns_per_s) return;
    kids_at = sys.nowNs();
    dash.pollKids(agent_sum.running + agent_sum.waiting > 0 or sys.nowNs() < watch_until);
}

/// Wait for a dashboard key, or for a session-directory event. False: timeout or inotify
/// (the view refreshes). Copy on select still runs through `sys.event`.
fn dashWait(ms: i32) sys.Error!bool {
    const ino = dash.waitFd();
    const deadline = sys.nowNs() + @as(u64, @intCast(@max(ms, 0))) * std.time.ns_per_ms;
    while (true) {
        var p = [4]linux.pollfd{
            .{ .fd = terminal.fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
            sys.eventPoll(),
            .{ .fd = ino, .events = linux.POLL.IN, .revents = 0 },
        };
        const left: i32 = if (ms < 0) -1 else @intCast(std.math.divCeil(u64, deadline -| sys.nowNs(), std.time.ns_per_ms) catch 0);
        const n = sys.check(sys.poll(&p, 4, left)) catch |e| {
            if (e == error.Interrupted) continue;
            return e;
        };
        if (n == 0) return false;
        if (p[2].revents != 0) _ = sys.runEvent();
        if (p[1].revents != 0) {
            sys.drainSignals();
            return error.Interrupted;
        }
        if (p[0].revents != 0) return true;
        if (p[3].revents != 0) return false;
    }
}

/// The dashboard reads keys through the editor's input buffer.
fn dashKey(ms: i32) dash.Key {
    const ed = editor orelse return .eof;
    _ = tellRest();
    if (paste.left.len > 0) return pastedKey();
    if (ed.in_i == ed.in_n) {
        const slice = if (terminal.continued) @min(ms, 250) else ms;
        const ready = if (dash.waitFd() < 0) http.wait(terminal.fd, slice) catch return .eof else dashWait(slice) catch return .eof;
        if (!ready) return .none;
    }
    const c = ed.byte() orelse return .eof;
    if (ed.pasting) {
        paste.left = paste.feed(c) orelse {
            ed.pasting = false;
            return .paste_end;
        };
        return if (paste.left.len == 0) .none else pastedKey();
    }
    switch (c) {
        27 => {
            const c2 = ed.peekSoon() orelse return .esc;
            if (c2 == 27) { // Esc Esc: two keys
                ed.in_i -= 1;
                return if (ed.pasteNext()) .none else .esc;
            }
            if (c2 != '[' and c2 != 'O') return .none; // Alt-x: not used here
            var seq: [16]u8 = undefined;
            var k: usize = 0;
            while (ed.byte()) |x| {
                if (x == 27) {
                    ed.in_i -= 1;
                    return .none;
                }
                if (k < seq.len) seq[k] = x;
                k += 1;
                if (x >= 0x40 and x <= 0x7e) break;
            }
            const sq = seq[0..@min(k, seq.len)];
            const eq = std.mem.eql;
            if (mouseOf(sq)) |m| return .{ .mouse = m };
            if (eq(u8, sq, "A")) return .up;
            if (eq(u8, sq, "B")) return .down;
            if (eq(u8, sq, "C")) return .right;
            if (eq(u8, sq, "D")) return .left;
            if (eq(u8, sq, "H") or eq(u8, sq, "1~")) return .home;
            if (eq(u8, sq, "F") or eq(u8, sq, "4~")) return .end;
            if (eq(u8, sq, "5~")) return .pgup;
            if (eq(u8, sq, "6~")) return .pgdn;
            if (eq(u8, sq, "3~")) return .del;
            if (eq(u8, sq, "200~")) {
                ed.pasting = true;
                return .paste_start;
            }
            if (eq(u8, sq, "I") or eq(u8, sq, "O")) agents.setFocused(sq[0] == 'I');
            return .none;
        },
        '\r' => return if (ed.burst()) .none else .enter,
        '\t' => return .tab,
        127, 8 => return .back,
        else => return if (c < 32) .{ .ctrl = c } else .{ .char = c },
    }
}

fn mouseOf(s: []const u8) ?dash.Mouse {
    if (s.len < 2 or s[0] != '<') return null;
    var it = std.mem.splitScalar(u8, s[1 .. s.len - 1], ';');
    return .{
        .button = std.fmt.parseInt(u8, it.next() orelse "", 10) catch 255,
        .x = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0,
        .y = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0,
        .up = s[s.len - 1] == 'm',
    };
}

fn pastedKey() dash.Key {
    const c = paste.left[0];
    paste.left = paste.left[1..];
    return if (c == '\n') .enter else .{ .char = c };
}

// ---- pickers: a filtered list chosen with the arrow keys ----

var editor: ?*Editor = null; // set in the interactive prompt; pickers read keys through it

const max_items = tools.max_files;

fn lower(c: u8) u8 {
    return std.ascii.toLower(c);
}

/// 4: the last path part of `s` starts with `q`; 3: contains it; 2: `s` contains it;
/// 1: its letters appear in order; 0: no match. Case is ignored.
fn score(s: []const u8, q: []const u8) u3 {
    if (q.len == 0) return 4;
    const base = if (std.mem.lastIndexOfScalar(u8, s, '/')) |i| s[i + 1 ..] else s;
    if (std.ascii.startsWithIgnoreCase(base, q)) return 4;
    if (std.ascii.indexOfIgnoreCase(base, q) != null) return 3;
    if (std.ascii.indexOfIgnoreCase(s, q) != null) return 2;
    var j: usize = 0;
    for (s) |c| {
        if (j < q.len and lower(c) == lower(q[j])) j += 1;
    }
    return if (j == q.len) 1 else 0;
}

/// Show `items` under `title`; typing filters, ↑↓ (or Tab, Ctrl-N/P) move, Enter picks,
/// Esc or Ctrl-C cancels. Returns the index into `items`. Draws where the cursor is and
/// erases itself before returning. `start`: the item selected first (with no query);
/// `paths`: among equal matches, shorter paths first.
/// `match`: what typing filters on, when that is not the whole row (a command's name, not its description).
const PickOpts = struct { start: usize = 0, paths: bool = false, match: ?[]const []const u8 = null };

var picker_lost_its_place = false;

fn pick(title: []const u8, items: []const []const u8, query: []const u8, opts: PickOpts) ?usize {
    const ed = editor orelse return null;
    if (items.len == 0) return null;
    setMode(false);
    defer setMode(true);
    if (!screen.on) ui.gap();
    modal = true;
    defer modal = false;
    var q: [128]u8 = undefined;
    var qn = @min(query.len, q.len);
    @memcpy(q[0..qn], query[0..qn]);
    var shown: [max_items]u16 = undefined;
    var sc: [max_items]u3 = undefined;
    var sel: usize = if (query.len == 0) @min(opts.start, items.len - 1) else 0;
    var top: usize = 0;
    var cur_row: usize = 0; // the cursor's row in the drawn block (the query line)
    var drawn = false;
    var b = Buf.init(64 << 10);
    defer b.free();
    picker_lost_its_place = screen.on;
    while (true) {
        if (picker_lost_its_place) {
            picker_lost_its_place = false;
            drawn = false;
            if (screen.on) { // room at the foot of the screen
                const top_row = @as(usize, sys.termRows()) -| @min(@as(usize, 12), @as(usize, sys.termRows()) -| 2);
                b.reset();
                b.print("\x1b[{d};1H\x1b[J\x1b[?25h", .{top_row});
                out(b.items());
            }
        }
        // filter: name matches first, then path matches, then in-order letter matches
        var n: usize = 0;
        const all = items[0..@min(items.len, max_items)];
        for (opts.match orelse all, 0..) |it, i| sc[i] = score(it, q[0..qn]);
        for ([_]u3{ 4, 3, 2, 1 }) |want| {
            const tier = n;
            for (all, 0..) |_, i| if (sc[i] == want) {
                shown[n] = @intCast(i);
                n += 1;
            };
            if (opts.paths and qn > 0) { // src/calc.py before src/__pycache__/calc.cpython-314.pyc
                const C = struct {
                    fn lt(its: []const []const u8, x: u16, y: u16) bool {
                        return its[x].len < its[y].len or (its[x].len == its[y].len and x < y);
                    }
                };
                std.sort.pdq(u16, shown[tier..n], all, C.lt);
            }
        }
        sel = @min(sel, n -| 1);
        const vis = @min(@as(usize, 10), @max(@as(usize, sys.termRows()) -| 4, 1));
        if (sel < top) top = sel;
        if (sel >= top + vis) top = sel + 1 - vis;
        const w = @as(usize, sys.termCols()) -| 3;
        b.reset();
        if (drawn and cur_row > 0) b.print("\x1b[{d}A", .{cur_row});
        b.add("\r\x1b[J");
        // the title stays on one row (the redraw counts on it): cut to the width
        var tb: [512]u8 = undefined;
        var more_b: [32]u8 = undefined;
        const more = if (n > top + vis) std.fmt.bufPrint(&more_b, " · {d} more below", .{n - top - vis}) catch "" else "";
        var head = std.fmt.bufPrint(&tb, "{s} · {d} of {d} · ↑↓ Enter · Esc{s}", .{ title, n, items.len, more }) catch title;
        if (colsOf(head) > w + 2) head = std.fmt.bufPrint(&tb, "{s} · {d} of {d}{s}", .{ title, n, items.len, more }) catch title; // narrow: the count before the keys
        b.print("{s}{s}{s}\r\n", .{ ui.muted(), fit.row(head, w + 2), ui.plain() });
        b.print("{s}› {s}", .{ ui.accent(), ui.plain() });
        const q_cols = fit.addTyped(&b, q[0..qn]);
        var row: usize = 1;
        for (shown[top..@min(n, top + vis)], top..) |ix, k| {
            const it = fit.row(items[ix], w);
            if (k == sel) b.print("\r\n{s}▸ {s}{s}", .{ ui.accent(), it, ui.plain() }) else b.print("\r\n{s}  {s}{s}", .{ ui.muted(), it, ui.plain() });
            row += 1;
        }
        if (n == 0) {
            b.print("\r\n{s}  no match{s}", .{ ui.muted(), ui.plain() });
            row += 1;
        }
        // park the cursor after the query
        if (row > 1) b.print("\x1b[{d}A", .{row - 1});
        b.print("\r\x1b[{d}C", .{2 + q_cols});
        cur_row = 1;
        drawn = true;
        out(b.items());

        const c = ed.byte() orelse 3;
        var pick_it = false;
        var cancel = false;
        if (ed.pasting) { // pasted text filters; nothing in it picks or cancels
            if (paste.feed(c)) |t| {
                for (t) |x| if (x >= 32 and qn < q.len) {
                    q[qn] = x;
                    qn += 1;
                };
            } else ed.pasting = false;
            sel = 0;
            top = 0;
            continue;
        }
        switch (c) {
            '\r' => pick_it = !ed.burst(),
            3, 7 => cancel = true, // Ctrl-C, Ctrl-G
            '\t', 14 => sel += 1, // Tab, Ctrl-N
            16 => sel -|= 1, // Ctrl-P
            127, 8 => while (qn > 0) {
                qn -= 1;
                if ((q[qn] & 0xC0) != 0x80) break;
            },
            21 => qn = 0, // Ctrl-U
            27 => {
                const c2 = ed.peekSoon() orelse 0;
                if (c2 == 27) ed.in_i -= 1;
                if (c2 != '[' and c2 != 'O') {
                    cancel = !ed.pasteNext();
                } else {
                    var seq: [8]u8 = undefined;
                    var k: usize = 0;
                    while (ed.byte()) |x| {
                        if (x == 27) {
                            ed.in_i -= 1;
                            break;
                        }
                        if (k < seq.len) seq[k] = x;
                        k += 1;
                        if (x >= 0x40 and x <= 0x7e) break;
                    }
                    const sq = seq[0..@min(k, seq.len)];
                    if (std.mem.eql(u8, sq, "200~")) ed.pasting = true //
                    else if (std.mem.eql(u8, sq, "A") or std.mem.eql(u8, sq, "Z")) sel -|= 1 // ↑, Shift-Tab
                    else if (std.mem.eql(u8, sq, "B")) sel += 1 //
                    else if (std.mem.eql(u8, sq, "5~")) sel -|= vis //
                    else if (std.mem.eql(u8, sq, "6~")) sel += vis;
                }
            },
            else => if (c >= 32 and qn < q.len) {
                q[qn] = c;
                qn += 1;
                sel = 0;
                top = 0;
            },
        }
        if (pick_it or cancel) {
            b.reset();
            if (cur_row > 0) b.print("\x1b[{d}A", .{cur_row});
            b.add("\r\x1b[J");
            out(b.items());
            if (cancel or n == 0) return null;
            return shown[sel];
        }
    }
}

/// /resume without a number: choose from this folder's sessions.
fn addNamed(o: *Buf, e: *const session.Entry, w: usize) void {
    var tb: [200]u8 = undefined;
    const from = fit.row(e.fork(), w / 2);
    const tags = std.fmt.bufPrint(&tb, "{s}{s}{s}{s}", .{ if (from.len > 0) "  (" else "", from, if (from.len > 0) ")" else "", if (std.mem.eql(u8, e.file(), std.fs.path.basename(session.path))) "  (this one)" else "" }) catch "";
    o.add(fit.row(e.prompt(), w -| colsOf(tags)));
    o.add(tags);
}

fn resumePicker(l: []session.Entry) ?usize {
    var text = Buf.init(64 << 10);
    defer text.free();
    var names: [64][]const u8 = undefined;
    var ends: [64]usize = undefined;
    for (l, 0..) |*e, k| {
        var ab: [32]u8 = undefined;
        text.print("{s:<11} ", .{e.age(&ab)});
        addNamed(&text, e, @as(usize, sys.termCols()) -| 15);
        ends[k] = text.len;
    }
    var start: usize = 0;
    for (l, 0..) |_, k| {
        names[k] = text.items()[start..ends[k]];
        start = ends[k];
    }
    return pick("resume a conversation from this folder", names[0..l.len], "", .{});
}

/// /model without a name (and Ctrl-P without AWL_MODELS): choose from the server's list.
fn modelPicker() void {
    var ids = Buf.init(1 << 20);
    defer ids.free();
    var infos: [1024]llm.ModelInfo = undefined;
    const l = llm.models(agent.cfg, &ids, &infos) catch return ui.note("could not list models at {s}", .{agent.cfg.url.host});
    if (l.len < 2) return ui.note("model: {s} (the only one the server lists; /model NAME sets another)", .{agent.cfg.model});
    var text = Buf.init(1 << 20);
    defer text.free();
    var names: [1024][]const u8 = undefined;
    var ends: [1024]usize = undefined;
    var cur: usize = 0;
    for (l, 0..) |m, k| {
        text.add(m.id);
        if (m.ctx > 0) text.print("  {d}k", .{m.ctx / 1000});
        if (std.mem.eql(u8, m.id, agent.cfg.model)) {
            text.add("  (current)");
            cur = k;
        }
        ends[k] = text.len;
    }
    var start: usize = 0;
    for (l, 0..) |_, k| {
        names[k] = text.items()[start..ends[k]];
        start = ends[k];
    }
    const k = pick("switch model", names[0..l.len], "", .{ .start = cur }) orelse return;
    switchModel(l[k].id, l[k].ctx, l[k].vision);
}

/// Switch model. `ctx` 0: ask the server for this model's window (kept as is when it
/// does not say) and whether it takes images, so trimming, compaction and read follow the new model.
fn switchModel(id: []const u8, ctx: u64, vision: ?bool) void {
    const stopped = listing.cancelledInWait();
    agent.setModel(id);
    if (ctx > 0) {
        agent.setWindow(ctx);
        agent.listedVision(vision);
    } else {
        var ids = Buf.init(1 << 20);
        defer ids.free();
        var infos: [1024]llm.ModelInfo = undefined;
        const l: []const llm.ModelInfo = if (stopped) &.{} else llm.models(agent.cfg, &ids, &infos) catch &.{};
        for (l) |m| if (std.mem.eql(u8, m.id, agent.cfg.model)) {
            if (m.ctx > 0) agent.setWindow(m.ctx);
            agent.listedVision(m.vision);
        };
    }
    ui.note("model: {s}", .{agent.cfg.model});
}

fn effortCommand(arg: []const u8) void {
    if (arg.len == 0) return effortNote();
    if (std.mem.indexOfAny(u8, arg, " \t") != null) return ui.note("/effort takes one level: /effort LEVEL, /effort off, or /effort default", .{});
    if (std.mem.eql(u8, arg, "default")) {
        _ = agent.setEffort(null);
        return effortNote();
    }
    if (!agent.setEffort(arg)) return ui.note("effort too long: /effort LEVEL (256 characters at most)", .{});
    effortNote();
}

fn effortNote() void {
    const info = agent.effortInfo();
    const sent = info.sent orelse "none";
    var why = Buf.init(4096);
    defer why.free();
    if (info.refused) |level| {
        why.print(", but the server refused {s}", .{if (info.set != null and std.mem.eql(u8, info.set.?, level)) "it" else level});
    } else if (info.set) |s| if (s.len > 0 and !std.mem.eql(u8, s, "off") and !std.mem.eql(u8, s, info.sent orelse "")) {
        if (info.sent == null) {
            why.add(", not sent: it has a quote or backslash");
        } else {
            why.add(", but this model does not take it; it takes only ");
            for (info.takes, 1..) |level, i| why.print("{s}{s}", .{ if (i == 1) "" else if (i == info.takes.len) " and " else ", ", level });
        }
    };
    const named = !std.mem.eql(u8, agent.profile, "none") and !std.mem.eql(u8, agent.profile, "off") and !std.mem.eql(u8, agent.profile, "file");
    switch (info.source) {
        .session => ui.note("effort: {s} (/effort {s} for this session{s}) · /effort LEVEL changes it, /effort default returns", .{ sent, info.set.?, why.items() }),
        .flag => ui.note("effort: {s} (--effort {s}{s}) · /effort LEVEL overrides it for this session", .{ sent, info.set.?, why.items() }),
        .env => ui.note("effort: {s} (AWL_REASONING={s}{s}) · /effort LEVEL overrides it for this session", .{ sent, info.set.?, why.items() }),
        .default => ui.note("effort: {s} ({s}{s}{s}) · /effort LEVEL sets it for this session", .{ sent, if (named) agent.profile else "default", if (named) " profile" else "", why.items() }),
    }
}

/// Ctrl-P: the next model in AWL_MODELS (comma-separated), or the model picker.
fn cycleModel() void {
    const list = sys.getenv("AWL_MODELS") orelse return modelPicker();
    var it = std.mem.tokenizeScalar(u8, list, ',');
    var first: ?[]const u8 = null;
    var take_next = false;
    while (it.next()) |m0| {
        const m = std.mem.trim(u8, m0, " ");
        if (first == null) first = m;
        if (take_next) return switchModel(m, 0, null);
        take_next = std.mem.eql(u8, m, agent.cfg.model);
    }
    if (first) |m| switchModel(m, 0, null);
}

test "picker ranking" {
    try std.testing.expectEqual(@as(u3, 4), score("src/tui.zig", "TUI"));
    try std.testing.expectEqual(@as(u3, 3), score("src/my_tui.zig", "tui"));
    try std.testing.expectEqual(@as(u3, 2), score("tui/main.zig", "tui"));
    try std.testing.expectEqual(@as(u3, 1), score("tests/unit/i.py", "tui"));
    try std.testing.expectEqual(@as(u3, 0), score("README.md", "tui"));
    try std.testing.expectEqual(@as(u3, 4), score("anything", ""));
}

/// The built-in commands, in the order /help and the Tab picker show them. `arg` in [] is optional.
const Cmd = struct {
    name: []const u8,
    also: []const []const u8 = &.{},
    arg: []const u8 = "",
    desc: []const u8,
    takes: enum { nothing, words, words_after_tab } = .nothing,
    run: *const fn (text: []const u8, marked_text: marked.Text) bool,
};
const commands = [_]Cmd{
    .{ .name = "/help", .desc = "this list", .run = cmdHelp },
    .{ .name = "/new", .also = &.{"/clear"}, .desc = "new conversation (also /clear)", .run = cmdNew },
    .{ .name = "/resume", .arg = "[N]", .desc = "open a saved conversation", .takes = .words, .run = cmdResume },
    .{ .name = "/rewind", .desc = "go back to an earlier prompt", .run = cmdRewind },
    .{ .name = "/fork", .desc = "go on in a copy, keep this one", .takes = .words, .run = cmdFork },
    .{ .name = "/diff", .desc = "show the uncommitted changes", .run = cmdDiff },
    .{ .name = "/agents", .desc = "agents & sessions (same as ←)", .run = cmdAgents },
    .{ .name = "/bg", .arg = "TASK", .desc = "background agent on TASK", .takes = .words, .run = cmdBg },
    .{ .name = "/model", .arg = "[NAME]", .desc = "switch model", .takes = .words, .run = cmdModel },
    .{ .name = "/effort", .arg = "[LEVEL]", .desc = "reasoning effort, this session", .takes = .words, .run = cmdEffort },
    .{ .name = "/advisor", .arg = "[NAME]", .desc = "model the advisor asks; on, off", .takes = .words, .run = cmdAdvisor },
    .{ .name = "/mode", .arg = "[MODE]", .desc = "how much awl asks before acting", .takes = .words, .run = cmdMode },
    .{ .name = "/plan", .arg = "[TASK]", .desc = "Plan mode: plan first, then ask", .takes = .words, .run = cmdPlan },
    .{ .name = "/approve", .arg = "[safe]", .desc = "run safe commands unasked; off", .takes = .words, .run = cmdApprove },
    .{ .name = "/network", .also = &.{ "/online", "/offline" }, .desc = "on/off (also /online, /offline)", .takes = .words, .run = cmdNetwork },
    .{ .name = "/undo", .desc = "undo the last turn's file edits", .run = cmdUndo },
    .{ .name = "/copy", .desc = "copy the last reply", .run = cmdCopy },
    .{ .name = "/copy code", .desc = "copy its last code block", .run = cmdCopy },
    .{ .name = "/expand", .arg = "[N]", .desc = "last output or prompt in full", .takes = .words, .run = cmdExpand },
    .{ .name = "/view", .arg = "[NAME]", .desc = "how much of the work shows", .takes = .words, .run = cmdView },
    .{ .name = "/think", .arg = "[VIEW]", .desc = "thinking: off, peek, full, last", .takes = .words, .run = cmdThink },
    .{ .name = "/context", .desc = "context use and files touched", .run = cmdContext },
    .{ .name = "/usage", .desc = "tokens by request and by turn", .run = cmdUsage },
    .{ .name = "/agy", .arg = "[model]", .desc = "agy: signed in, quota, model", .takes = .words_after_tab, .run = cmdAgy },
    .{ .name = "/quota", .arg = "[doctor]", .desc = "accounts: used and left", .takes = .words, .run = cmdQuota },
    .{ .name = "/mcp", .desc = "MCP servers and their tools", .run = cmdMcp },
    .{ .name = "/compact", .desc = "summarize to free up context", .run = cmdCompact },
    .{ .name = "/full", .desc = "full-screen mode on or off", .run = cmdFull },
    .{ .name = "/theme", .desc = "reload the theme colors", .run = cmdTheme },
    .{ .name = "/update", .desc = "install the latest awl, restart", .run = cmdUpdate },
    .{ .name = "/quit", .also = &.{"/exit"}, .desc = "leave awl (also /exit, Ctrl-D)", .run = cmdQuit },
};

/// The built-in command a mistyped `word` most likely meant: one it begins, or one a letter or
/// two away ("/hlep", "/contxt"); null when nothing is close.
fn nearCommand(word: []const u8) ?[]const u8 {
    if (word.len < 3 or word.len > 16) return null;
    for (commands) |c| if (std.mem.startsWith(u8, c.name, word)) return c.name;
    var best: ?[]const u8 = null;
    var best_d: usize = 3;
    for (commands) |c| {
        // edit distance, one row at a time
        var row: [17]usize = undefined;
        for (0..word.len + 1) |j| row[j] = j;
        for (c.name, 1..) |ch, i| {
            var diag = row[0];
            row[0] = i;
            for (word, 1..) |wc, j| {
                const up = row[j];
                row[j] = @min(@min(up, row[j - 1]) + 1, diag + @intFromBool(ch != wc));
                diag = up;
            }
        }
        const d = row[word.len];
        if (d < best_d and d * 2 < c.name.len) {
            best = c.name;
            best_d = d;
        }
    }
    return best;
}

test "nearCommand: a typo finds its command, other words find none" {
    try std.testing.expectEqualStrings("/help", nearCommand("/hlep").?);
    try std.testing.expectEqualStrings("/context", nearCommand("/contxt").?);
    try std.testing.expectEqualStrings("/resume", nearCommand("/res").?);
    try std.testing.expectEqualStrings("/model", nearCommand("/models").?);
    try std.testing.expect(nearCommand("/frobnicate") == null);
    try std.testing.expect(nearCommand("/x") == null);
    try std.testing.expect(nearCommand("/bar") == null);
}

const Offer = struct { name: []const u8, desc: []const u8 = "", skill: ?usize = null, skill_prefixed: bool = false };

const max_offers = 1024;

fn offerTakesArg(offer: Offer) bool {
    if (offer.skill != null) return true;
    for (commands) |c| {
        if (std.mem.eql(u8, c.name[1..], offer.name)) return c.arg.len > 0;
        for (c.also) |a| if (std.mem.eql(u8, a[1..], offer.name)) return c.arg.len > 0;
    }
    return true;
}

fn isPrompt(prompt_list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, prompt_list, '\n');
    while (it.next()) |l| {
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        if (tab > 0 and std.mem.eql(u8, l[1..tab], name)) return true;
    }
    return false;
}

fn isWhole(offer: Offer, typed: []const u8) bool {
    if (!offer.skill_prefixed) return std.mem.eql(u8, offer.name, typed);
    return std.mem.startsWith(u8, typed, skill_prefix) and std.mem.eql(u8, offer.name, typed[skill_prefix.len..]);
}

const skill_prefix = "skill:";

fn offerLen(offer: Offer) usize {
    return offer.name.len + if (offer.skill_prefixed) skill_prefix.len else 0;
}

fn commandOffers(builtins: []const Cmd, prompt_list: []const u8, skill_list: []const skills.Skill, typed: []const u8, found: []Offer) []const Offer {
    var n: usize = 0;
    const push = struct {
        fn push(dest: []Offer, cnt: *usize, offer: Offer) void {
            if (cnt.* < dest.len) {
                dest[cnt.*] = offer;
                cnt.* += 1;
            }
        }
    }.push;
    const starts = std.mem.startsWith;
    for (builtins) |c| {
        if (starts(u8, c.name[1..], typed)) {
            push(found, &n, .{ .name = c.name[1..], .desc = c.desc });
        } else for (c.also) |a| if (starts(u8, a[1..], typed)) push(found, &n, .{ .name = a[1..], .desc = c.desc });
    }
    var it = std.mem.splitScalar(u8, prompt_list, '\n');
    while (it.next()) |l| {
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        const name = l[0..tab];
        if (!starts(u8, name, "/") or starts(u8, name, "/" ++ skill_prefix) or !starts(u8, name[1..], typed) or isNamed(builtins, name[1..])) continue;
        push(found, &n, .{ .name = name[1..], .desc = l[tab + 1 ..] });
    }
    for (skill_list, 0..) |sk, k| if (starts(u8, sk.name, typed)) {
        push(found, &n, .{ .name = sk.name, .desc = sk.desc, .skill = k, .skill_prefixed = isNamed(builtins, sk.name) or isPrompt(prompt_list, sk.name) });
    };
    if (typed.len >= 2) for (skill_list, 0..) |sk, k| {
        if (starts(u8, sk.name, typed)) continue;
        if (starts(u8, skill_prefix, typed) or (starts(u8, typed, skill_prefix) and starts(u8, sk.name, typed[skill_prefix.len..])))
            push(found, &n, .{ .name = sk.name, .desc = sk.desc, .skill = k, .skill_prefixed = true });
    };
    for (found[0..n], 0..) |offer, i| if (isWhole(offer, typed)) {
        std.mem.copyBackwards(Offer, found[1 .. i + 1], found[0..i]);
        found[0] = offer;
        break;
    };
    return found[0..n];
}

test "commandOffers: built-ins, prompt commands and skills, by prefix, a whole name first" {
    const builtins = [_]Cmd{
        .{ .name = "/help", .desc = "this list", .run = cmdHelp },
        .{ .name = "/new", .also = &.{"/clear"}, .desc = "new conversation (also /clear)", .run = cmdNew },
        .{ .name = "/model", .arg = "[NAME]", .desc = "switch model", .run = cmdModel },
        .{ .name = "/mode", .arg = "[MODE]", .desc = "how much awl asks", .run = cmdMode },
        .{ .name = "/compact", .desc = "summarize to free up context", .run = cmdCompact },
        .{ .name = "/copy", .desc = "copy the last reply", .run = cmdCopy },
    };
    const prompts_list = "/review\treview the uncommitted changes\n/clear\tprompt named clear\n/tdd-all\tall of it\n/tidy\ta prompt\n/skill:tdd\tdescription of tdd\n";
    const skill_list = [_]skills.Skill{
        .{ .name = "tdd", .desc = "about tdd", .path = "/s/tdd/SKILL.md", .id = .{ 1, 1 } },
        .{ .name = "tidy", .desc = "about tidy", .path = "/s/tidy/SKILL.md", .id = .{ 1, 2 } },
        .{ .name = "clear", .desc = "about clear", .path = "/s/clear/SKILL.md", .id = .{ 1, 3 } },
        .{ .name = "sketch", .desc = "about sketch", .path = "/s/sketch/SKILL.md", .id = .{ 1, 4 } },
    };
    var found: [32]Offer = undefined;
    for ([_]struct { typed: []const u8, want: []const []const u8 }{
        .{ .typed = "", .want = &.{ "help", "new", "model", "mode", "compact", "copy", "review", "tdd-all", "tidy", "tdd", "skill:tidy", "skill:clear", "sketch" } },
        .{ .typed = "n", .want = &.{"new"} },
        .{ .typed = "c", .want = &.{ "clear", "compact", "copy", "skill:clear" } },
        .{ .typed = "clear", .want = &.{ "clear", "skill:clear" } },
        .{ .typed = "co", .want = &.{ "compact", "copy" } },
        .{ .typed = "mod", .want = &.{ "model", "mode" } },
        .{ .typed = "mode", .want = &.{ "mode", "model" } },
        .{ .typed = "tdd", .want = &.{ "tdd", "tdd-all" } },
        .{ .typed = "tidy", .want = &.{ "tidy", "skill:tidy" } },
        .{ .typed = "s", .want = &.{"sketch"} },
        .{ .typed = "sk", .want = &.{ "sketch", "skill:tdd", "skill:tidy", "skill:clear" } },
        .{ .typed = "skill:", .want = &.{ "skill:tdd", "skill:tidy", "skill:clear", "skill:sketch" } },
        .{ .typed = "skill:tid", .want = &.{"skill:tidy"} },
        .{ .typed = "x", .want = &.{} },
    }) |c| {
        const got = commandOffers(&builtins, prompts_list, &skill_list, c.typed, &found);
        try std.testing.expectEqual(c.want.len, got.len);
        for (got, c.want) |o, w| {
            try std.testing.expectEqual(std.mem.startsWith(u8, w, skill_prefix), o.skill_prefixed);
            try std.testing.expectEqualStrings(if (o.skill_prefixed) w[skill_prefix.len..] else w, o.name);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), commandOffers(&builtins, prompts_list, &skill_list, "", found[0..2]).len);
    try std.testing.expect(!offerTakesArg(.{ .name = "help" }) and !offerTakesArg(.{ .name = "new" }) and !offerTakesArg(.{ .name = "clear" }) and offerTakesArg(.{ .name = "resume" }));
    try std.testing.expect(offerTakesArg(.{ .name = "review" }) and offerTakesArg(.{ .name = "tdd", .skill = 0 }));
}

/// The keys /help lists: what to press, what it does.
const help_keys = [_][2][]const u8{
    .{ "Enter", "send; while it works, queue a message for its next step" },
    .{ "Shift-Enter, Ctrl-J", "new line" },
    .{ "↑ ↓, Ctrl-R", "earlier prompts; Ctrl-R: those containing what you typed" },
    .{ "Tab", "complete; after / or @, pick one; opens a long paste" },
    .{ "/SKILL", "use a skill anywhere; / lists commands or skills" },
    .{ "Shift-Tab", "next mode, as /mode lists them (also while it works)" },
    .{ "Esc, Ctrl-C", "stop the turn; what you typed or queued comes back" },
    .{ "Ctrl-C, Ctrl-D", "Ctrl-C clears the line, twice quits; Ctrl-D quits" },
    .{ "Esc Esc", "at an empty prompt: rewind to an earlier prompt" },
    .{ "←", "empty prompt, or while it works: agents & sessions" },
    .{ "Ctrl-P", "switch model" },
    .{ "Ctrl-O", "next view: compact, normal, detailed, behind the scenes" },
    .{ "Ctrl-X, Ctrl-T", "Ctrl-X: the last tool call, whole; Ctrl-T: the checklist" },
    .{ "Ctrl-G, Ctrl-L", "Ctrl-G: the prompt in $EDITOR; Ctrl-L clears the screen" },
    .{ "@file", "attach a file or an image (Ctrl-V: the clipboard's)" },
    .{ "!ls", "runs ls in the shell (any command after !); the model sees its output" },
};

const help_marks = [_][2][]const u8{
    .{ "●", "the answer" },
    .{ "✓", "a command that worked" },
    .{ "·", "something read or looked up" },
    .{ "±", "a file changed" },
    .{ "+", "a file made" },
    .{ "►", "running now" },
    .{ "&", "runs in the background; its own row says how it ends" },
    .{ "✗", "failed; the lines that say why follow" },
    .{ "■", "not run, or stopped" },
    .{ "?", "a question to you" },
    .{ "!", "a warning, or a request to the model that failed" },
};

fn pad(b: *Buf, n: usize) void {
    for (0..n) |_| b.byte(' ');
}

fn colsOf(s: []const u8) usize {
    return fit.cols(s);
}

/// `text` in muted, word-wrapped to `room` columns; later lines start after `hang` spaces.
fn helpWrap(b: *Buf, text: []const u8, hang: usize, room: usize) void {
    var used: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    b.add(ui.muted());
    while (it.next()) |word| {
        const wc = colsOf(word);
        if (used > 0 and used + 1 + wc > room) {
            b.byte('\n');
            pad(b, hang);
            b.add(ui.muted());
            used = 0;
        }
        if (used > 0) {
            b.byte(' ');
            used += 1;
        }
        b.add(word);
        used += wc;
    }
}

/// One /help row: `left` (and `arg`) in the text color, padded to `lw` columns, then `desc`.
fn helpCell(b: *Buf, left: []const u8, arg: []const u8, lw: usize, desc: []const u8, room: usize) void {
    b.add(ui.sty(.text));
    b.add(left);
    var used = colsOf(left);
    if (arg.len > 0) {
        b.print(" {s}{s}", .{ ui.muted(), arg });
        used += 1 + colsOf(arg);
    }
    pad(b, @max(lw -| used, 1)); // a longer name still ends before its description
    helpWrap(b, desc, 2 + lw, room);
}

fn helpHead(b: *Buf, title: []const u8) void {
    if (b.len > 0) b.byte('\n');
    b.print("{s}{s}{s}{s}{s}\n", .{ ui.plain(), ui.accent(), if (ui.color) "\x1b[1m" else "", title, ui.plain() });
}

/// /help: keys and commands, each on its own row with what it does, laid out for `w` columns.
/// `prompt_list`: "/name\tdescription" lines (prompts.list); `spath`: the session file (a path to
/// copy: it is left whole, on the last row).
fn helpText(b: *Buf, w: usize, prompt_list: []const u8, spath: []const u8) void {
    const kw = 19;
    const room = @max(w -| (2 + kw + 1), 20);
    helpHead(b, "keys");
    for (help_keys) |k| {
        b.add("  ");
        helpCell(b, k[0], "", kw, k[1], room);
        b.byte('\n');
    }
    helpHead(b, "marks");
    for (help_marks) |k| {
        b.add("  ");
        helpCell(b, k[0], "", kw, k[1], room);
        b.byte('\n');
    }
    helpHead(b, "commands");
    var cw: usize = 0;
    var dw: usize = 0;
    for (commands) |c| {
        cw = @max(cw, colsOf(c.name) + @as(usize, if (c.arg.len > 0) 1 + colsOf(c.arg) else 0) + 1);
        dw = @max(dw, colsOf(c.desc));
    }
    if (w > 2 + 2 * (cw + dw) + 3) { // two columns, read downwards
        const half = (commands.len + 1) / 2;
        for (0..half) |i| {
            b.add("  ");
            helpCell(b, commands[i].name, commands[i].arg, cw, commands[i].desc, dw);
            if (i + half < commands.len) {
                const c = commands[i + half];
                pad(b, dw - colsOf(commands[i].desc) + 3);
                helpCell(b, c.name, c.arg, cw, c.desc, dw);
            }
            b.byte('\n');
        }
    } else for (commands) |c| {
        b.add("  ");
        helpCell(b, c.name, c.arg, cw, c.desc, @max(w -| (2 + cw + 1), 20));
        b.byte('\n');
    }
    helpHead(b, "prompt commands");
    var pw: usize = cw;
    var it = std.mem.splitScalar(u8, prompt_list, '\n');
    while (it.next()) |l| pw = @max(pw, @min(colsOf(l[0 .. std.mem.indexOfScalar(u8, l, '\t') orelse 0]) + 2, 30));
    it.reset();
    while (it.next()) |l| {
        const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
        b.add("  ");
        helpCell(b, l[0..tab], "", pw, l[tab + 1 ..], @max(w -| (2 + pw + 1), 20));
        b.byte('\n');
    }
    b.add("  ");
    helpWrap(b, "your own: ~/.config/awl/prompts/NAME.md or .agents/prompts/NAME.md ($ARGUMENTS fills in)", 2, @max(w -| 3, 20));
    b.print("\n\n{s}session {s}", .{ ui.muted(), spath });
}

test "/help: every command described, nothing wider than the terminal" {
    for (commands) |c| try std.testing.expect(c.desc.len > 0 and c.name[0] == '/');
    for ([_]usize{ 60, 80, 99, 100, 160 }) |w| {
        var b = Buf.init(64 << 10);
        defer b.free();
        helpText(&b, w, "/review\treview the uncommitted changes (reads only)\n/init\twrite an AGENTS.md for this project\n", "~/.local/state/awl/sessions/20261212-055535-64096.jsonl");
        var it = std.mem.splitScalar(u8, b.items(), '\n');
        var rows: usize = 0;
        while (it.next()) |l| : (rows += 1) try std.testing.expect(colsOf(l) < w or std.mem.startsWith(u8, l, "session "));
        for (commands) |c| try std.testing.expect(std.mem.indexOf(u8, b.items(), c.desc) != null or w < 80); // under 80 a description may wrap
        for (help_keys ++ help_marks) |k| try std.testing.expect(std.mem.indexOf(u8, b.items(), k[0]) != null);
        try std.testing.expect(std.mem.indexOf(u8, b.items(), "  /init           write an AGENTS.md") != null);
        const help_row = b.items()[std.mem.indexOf(u8, b.items(), "  /help ").?..];
        const two_up = std.mem.indexOf(u8, help_row[0..std.mem.indexOfScalar(u8, help_row, '\n').?], "this list   ") != null;
        try std.testing.expectEqual(w >= 100, two_up); // a second column of commands from 100 columns
        if (w == 80) try std.testing.expect(std.mem.indexOf(u8, b.items(), "  /resume [N]     open a saved conversation\n") != null);
        if (w >= 80) try std.testing.expect(rows - help_marks.len - 2 <= if (w >= 100) @as(usize, 42) else 59);
    }
}

fn plainLine(text: []const u8) enum { quit, done, send } {
    if (text[0] != '/') return .send;
    if (std.mem.eql(u8, text, "/")) {
        noteBareSlash();
        return .done;
    }
    if (command(text, .{ .bytes = text })) |quit| return if (quit) .quit else .done;
    var expanded = Buf.init(8 << 20);
    defer expanded.free();
    if (promptCommand(.{ .bytes = text }, &expanded)) {
        if (expanded.len == 0) return .done;
        agent.user(expanded.items(), agent.no_prompt);
        agent.noteSkills();
        _ = agent.run();
        return .done;
    }
    if (!looksLikeCommand(text)) return .send;
    noteUnknown(text);
    return .done;
}

/// Piped stdin: one prompt per line.
fn plain() u8 {
    var buf = Buf.init(16 << 20);
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(sys.stdin, &chunk) catch 0;
        buf.add(marked.enter(chunk[0..n], .typed).bytes);
        while (std.mem.indexOfScalar(u8, buf.items(), '\n') orelse (if (n == 0 and buf.len > 0) buf.len else null)) |i| {
            const text = std.mem.trim(u8, buf.items()[0..i], " \t\r");
            if (text.len > 0) {
                const task = planTask(text);
                if (task != null and tools.mode != .plan) userMode(.plan);
                switch (if (task != null) .send else plainLine(text)) {
                    .quit => return 0,
                    .done => {},
                    .send => {
                        agent.user(task orelse text, agent.no_prompt);
                        _ = agent.run();
                    },
                }
            }
            const rest = buf.items()[@min(i + 1, buf.len)..];
            std.mem.copyForwards(u8, buf.items()[0..rest.len], rest);
            buf.truncate(rest.len);
        }
        if (n == 0) return 0;
    }
}

/// AWL_DEBUG_KEYS=<file>: append every raw input chunk (escaped) so a keyboard or paste problem shows exactly what the terminal sent.
pub var keylog_path: ?[]const u8 = null;
var keylog_fd: ?sys.fd_t = null;
var keylog_t0: u64 = 0;
var keylog_buf = Buf.init(1 << 16);
fn keylog(bytes: []const u8) void {
    const path = keylog_path orelse return;
    if (keylog_fd == null) {
        keylog_fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600) catch {
            keylog_path = null;
            return;
        };
        keylog_t0 = sys.nowNs();
    }
    const hex = "0123456789abcdef";
    keylog_buf.truncate(0);
    keylog_buf.print("+{d}ms n={d} ", .{ (sys.nowNs() - keylog_t0) / std.time.ns_per_ms, bytes.len });
    for (bytes) |c| switch (c) {
        0x1b => keylog_buf.add("\\e"),
        '\r' => keylog_buf.add("\\r"),
        '\n' => keylog_buf.add("\\n"),
        '\\' => keylog_buf.add("\\\\"),
        0x20...0x5b, 0x5d...0x7e => keylog_buf.byte(c),
        else => {
            keylog_buf.add("\\x");
            keylog_buf.byte(hex[c >> 4]);
            keylog_buf.byte(hex[c & 15]);
        },
    };
    keylog_buf.byte('\n');
    sys.writeAll(keylog_fd.?, keylog_buf.items()) catch {};
}

const prompt = " › ";
const indent = "   ";
const offer_rows = 6;
const least_menu_rows = 5;

// Big buffers cost nothing in the binary or until touched (text_mem: see bigBuffersLazy).
var text_mem: *[input_cap]u8 = undefined;
var in_mem: [4096]u8 = undefined;

const Editor = struct {
    text: *[input_cap]u8 = undefined, // text_mem
    dropped: usize = 0, // bytes of the current paste that did not fit
    len: usize = 0,
    cur: usize = 0,
    row: usize = 0, // terminal row of the cursor, relative to the prompt's first row
    opened: marked.Opened = .{},
    hist: Buf = Buf.init(4 << 20), // entries separated by 0
    hpos: ?usize = null, // byte offset of the history entry being shown
    changed: Buf = Buf.init(4 * input_cap),
    found: bool = false,
    pasting: bool = false,
    last_cr: bool = false,
    ctrl_c: bool = false,
    in: *[4096]u8 = &in_mem,
    in_n: usize = 0,
    in_i: usize = 0,
    preset: usize = 0, // text[0..preset] starts the next prompt (type-ahead left over)
    search_q: [256]u8 = undefined,
    search_n: ?usize = null, // Ctrl-R query length while searching
    search_pos: usize = 0, // search continues in hist before this offset
    foot: bool = true, // draw the status line under the input
    offering: bool = false,
    offer_at: usize = 0,
    offer_typed: bool = false,
    offer_moved: bool = false,
    offer_leading: bool = false,
    offer_burst: bool = false,
    offered: usize = 0,
    up: bool = false,
    pad: usize = 0,
    drawn_w: usize = 80,
    above: [256]u16 = undefined,
    at_col: usize = 0,

    fn upNow(self: *const Editor) usize {
        const w: usize = sys.termCols();
        if (w >= self.drawn_w or self.row > self.above.len) return self.row;
        var n: usize = if (ui.rowsNow(w + 1, w) > 1) self.at_col / @max(w, 1) else 0;
        for (self.above[0..self.row]) |c| n += ui.rowsNow(c, w);
        return @min(n, sys.termRows() -| 1);
    }

    fn byte(self: *Editor) ?u8 {
        while (self.in_i == self.in_n) {
            // A Ctrl-C pressed just as a turn ended arrives as SIGINT: treat it as the key.
            if (screen.on) { // full screen: redraw when the window changes size
                var lost = resizes;
                while (!(http.wait(terminal.fd, 250) catch return 3)) {
                    if (self.woken()) return null;
                    if (tellRest()) break;
                    selcopy.expire();
                    sys.event_fd = selcopy.pollFd();
                    var redraw = sys.termRows() != full_size[0] or sys.termCols() != full_size[1];
                    if (!modal and lost != resizes) {
                        lost = resizes;
                        redraw = true;
                    }
                    if (!modal and watching() and sys.nowNs() -| last_poll > std.time.ns_per_s) redraw = pollAgents() or redraw;
                    if (redraw) fullDraw();
                }
            } else while (true) {
                const ms: i32 = if (owlDue()) |due| due else if (self.wakeable()) 500 else if (!modal and (watching() or sys.nowNs() < ui.sel_until)) 1000 else if (selcopy.busy()) 1000 else -1;
                if (http.wait(terminal.fd, if (terminal.continued) 250 else if (ms < 0 and herdr.waits()) 1000 else ms) catch return 3) break;
                if (owlDue() != null) {
                    owlTick();
                    continue;
                }
                if (self.woken()) return null;
                if (tellRest()) break;
                selcopy.expire(); // a selection still being read after 5 s is dropped
                sys.event_fd = selcopy.pollFd();
                if (modal or ms < 0) continue;
                // a background agent finished or needs an answer: a note above the prompt
                self.aside();
                _ = pollAgents();
                self.render();
            }
            _ = tellAgain();
            if (!self.fill()) return null;
            if (owlDue() != null and !modal and play.?.frame() > play.?.was) owlTick();
        }
        self.in_i += 1;
        return self.in[self.in_i - 1];
    }

    fn fill(self: *Editor) bool {
        look.graphics_said = false;
        const colors = look.waiting;
        const n = terminal.read(self.in);
        self.in_i = 0;
        self.in_n = if (n == 1 and self.in[0] == 0 and look.graphics_said and !colors) 0 else n;
        owlAnswer();
        return n > 0;
    }

    /// At an empty prompt with background jobs or agents running, the wait wakes to look for one that finished.
    fn wakeable(self: *Editor) bool {
        return self.len == 0 and !modal and !self.pasting and tools.jobsRunning() > 0;
    }

    /// One finished: its notice is in wake_note, and read() returns so the model hears it at once
    /// (a draft being typed keeps it for the next prompt instead, as agent.user does).
    fn woken(self: *Editor) bool {
        if (!self.wakeable()) return false;
        tools.reapJobs(&wake_note, false);
        return wake_note.len > 0;
    }

    /// See inBurst: more input is right behind the byte just read.
    fn burst(self: *Editor) bool {
        while (self.in_i == self.in_n and terminal.wait(burst_ms)) if (!self.fill()) return false;
        while (self.in_i < self.in_n and self.in[self.in_i] == 0) self.in_i += 1;
        return self.in_i < self.in_n and inBurst(self.in[self.in_i..self.in_n], 0);
    }

    /// Next byte if one is already buffered or arrives within 30 ms (to split ESC from Alt-x).
    fn peekSoon(self: *Editor) ?u8 {
        while (self.in_i == self.in_n) {
            if (look.lone_esc or !(http.wait(terminal.fd, 30) catch false) or !self.fill()) return null;
        }
        return self.byte();
    }

    fn putBack(self: *Editor) void {
        terminal.putBack(self.in[self.in_i..self.in_n]);
        self.in_n = 0;
        self.in_i = 0;
    }

    fn pasteNext(self: *Editor) bool {
        return std.mem.startsWith(u8, self.in[self.in_i..self.in_n], terminal.paste_start);
    }

    fn read(self: *Editor) ?[]const u8 {
        self.len = self.preset;
        self.cur = self.preset;
        self.preset = 0;
        self.offering = false;
        prompts.invalidateCache();
        self.row = 0;
        self.hpos = null;
        self.changed.reset();
        self.found = false;
        self.foot = true;
        ui.themeTick();
        branch = gitBranch(&branch_b);
        if (sys.getenv("AWL_STATUS")) |v| status_items = v;
        _ = pollAgents();
        setTitle(if (agent_sum.waiting > 0) "?" else "");
        self.render();
        if (play) |*p| if (p.up(self, p.low) != null) {
            p.t0 = sys.nowNs();
            ui.scene = &owlEnd;
        } else {
            play = null;
        };
        while (true) {
            const c = self.byte() orelse {
                if (wake_note.len == 0) return null;
                self.leave();
                return "";
            };
            if (c == 0 and !self.pasting) {
                if (self.in_i == self.in_n) self.render();
                continue;
            }
            if (self.pasting) {
                self.takePaste(c);
                if (self.in_i == self.in_n and !terminal.wait(0)) self.render();
                continue;
            }
            if (c != 3) self.ctrl_c = false;
            if (c != 18) self.search_n = null;
            if (c != 27) esc_armed = 0;
            const after_cr = self.last_cr; // "\r\n" in an unbracketed paste is one newline
            self.last_cr = false;
            switch (c) {
                '\r' => {
                    if (self.burst()) { // pasted, not pressed
                        self.insert("\n");
                        self.last_cr = true;
                        continue;
                    }
                    if (self.enterTakes()) {
                        self.render();
                        continue;
                    }
                    self.cur = self.len;
                    self.leave();
                    const t = self.text[0..self.len];
                    if (std.mem.trim(u8, t, " \n").len > 0) {
                        histPush(&self.hist, t);
                        session.appendHistory(.{ .bytes = t });
                    }
                    return t;
                },
                '\n' => if (!after_cr) self.insert("\n"),
                3 => { // Ctrl-C
                    if (self.len > 0) {
                        self.len = 0;
                        self.cur = 0;
                    } else if (self.ctrl_c) {
                        self.leave();
                        return null;
                    } else {
                        self.ctrl_c = true;
                        self.cur = 0;
                        self.leave();
                        ui.note("Ctrl-C again to quit", .{});
                        self.row = 0;
                    }
                },
                4 => if (self.len == 0) {
                    self.leave();
                    return null;
                } else self.delete(),
                1 => self.cur = self.lineStart(),
                5 => self.cur = self.lineEnd(),
                21 => { // Ctrl-U: kill to line start
                    const s = self.lineStart();
                    self.cut(s, self.cur);
                },
                11 => self.cut(self.cur, self.lineEnd()), // Ctrl-K
                23 => { // Ctrl-W: delete word back
                    var s = self.cur;
                    while (s > 0 and self.text[s - 1] == ' ') s -= 1;
                    const word = marked.wordStart(self.text[0..self.len], s);
                    self.cut(if (word == s) self.prev(s) else word, self.cur);
                },
                18 => self.search(), // Ctrl-R
                6 => keepAsFile(self.input()),
                7 => self.externalEditor(), // Ctrl-G
                20 => { // Ctrl-T: show or hide the model's checklist
                    self.aside();
                    if (ui.togglePlan()) {
                        if (!ui.showPlan()) ui.note("tasks shown while the model works (none yet)", .{});
                    } else ui.note("tasks hidden · Ctrl-T shows them", .{});
                },
                22 => { // Ctrl-V: an image on the clipboard; text pastes with the terminal's own keys
                    var mb: [16]u8 = undefined;
                    setMode(true);
                    const got = pasteImage(&mb, true);
                    setMode(false);
                    if (got) |m| {
                        self.insert(m);
                        self.insert(" ");
                    } else self.aside();
                },
                16 => { // Ctrl-P: next favorite model (AWL_MODELS) or the model picker
                    self.aside();
                    cycleModel();
                },
                '\t' => if (self.burst()) self.insert("\t") else self.complete(),
                15 => ui.cycleView(), // Ctrl-O: how much of the work shows, now and in later turns (the status line names it)
                24 => {
                    if (callview.newest() == 0) self.aside();
                    wantNewest();
                    self.openCall();
                },
                12 => { // Ctrl-L
                    out(vector.hide());
                    owlOff();
                    out("\x1b[H\x1b[2J");
                    rewrap.forget();
                    self.up = false;
                    ui.floor = 0;
                    ui.above = .blank;
                },
                127, 8 => if (self.cur > 0) {
                    const s = self.prev(self.cur);
                    self.cut(s, self.cur);
                },
                27 => self.escape(),
                else => if (c >= 32 or c == '\t') {
                    if (c == '/') {
                        self.offering = sys.termRows() >= least_menu_rows and (self.in_n == 1 or self.cur == 0);
                        self.offer_typed = true;
                        self.offer_burst = self.in_i < self.in_n;
                    } else if (self.in_n == 1) self.offer_burst = false;
                    self.insert(&[_]u8{c});
                    // take the rest of a UTF-8 sequence in one go
                    const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
                    var k: usize = 1;
                    while (k < n) : (k += 1) {
                        const next_byte = self.peekSoon() orelse break;
                        if (next_byte & 0xC0 != 0x80) {
                            self.in_i -= 1;
                            break;
                        }
                        self.insert(&[_]u8{next_byte});
                    }
                },
            }
            if (self.in_i == self.in_n) self.render(); // batch redraws (pastes)
        }
    }

    fn escape(self: *Editor) void {
        const c = self.peekSoon() orelse return self.loneEsc();
        if (c == 27) {
            self.in_i -= 1;
            return;
        }
        if (c == '\r') return self.insert("\n"); // Alt-Enter
        if (c != '[' and c != 'O') return;
        var seq: [16]u8 = undefined;
        var n: usize = 0;
        while (self.byte()) |b| {
            if (b == 27) {
                self.in_i -= 1;
                return;
            }
            if (n < seq.len) seq[n] = b;
            n += 1;
            if (b >= 0x40 and b <= 0x7e) break;
        }
        const s = seq[0..@min(n, seq.len)];
        const eq = std.mem.eql;
        if (scrollKey(s)) return self.openCall();
        if (eq(u8, s, "200~")) {
            self.pasting = true;
            self.dropped = 0;
            startPaste(self.input());
        } //
        else if (eq(u8, s, "D")) (if (self.len == 0) self.dashboard() else {
            self.cur = self.prev(self.cur);
        }) //
        else if (eq(u8, s, "C")) self.cur = self.next(self.cur) //
        else if (eq(u8, s, "H") or eq(u8, s, "1~")) self.cur = self.lineStart() //
        else if (eq(u8, s, "F") or eq(u8, s, "4~")) self.cur = self.lineEnd() //
        else if (eq(u8, s, "3~")) self.delete() //
        else if (eq(u8, s, "I")) agents.setFocused(true) //
        else if (eq(u8, s, "O")) agents.setFocused(false) //
        else if (eq(u8, s, "Z")) {
            esc_armed = 0;
            cycleMode();
        } //
        else if (eq(u8, s, "A")) (if (self.offers() > 0) {
            self.offer_at -|= 1;
            self.offer_moved = true;
        } else self.history(-1)) //
        else if (eq(u8, s, "B")) (if (self.offers() > 0) {
            self.offer_at = @min(self.offer_at + 1, self.offers() - 1);
            self.offer_moved = true;
        } else self.history(1));
    }

    /// Esc at an empty prompt arms rewind (the status line says so); a second Esc opens it.
    fn loneEsc(self: *Editor) void {
        self.offering = false;
        if (self.len > 0) return;
        const now = sys.nowNs();
        if (esc_armed != 0 and now -| esc_armed < 2 * std.time.ns_per_s) {
            esc_armed = 0;
            return self.rewind();
        }
        esc_armed = now;
    }

    /// Esc Esc or /rewind: go back to before an earlier prompt of this conversation. The
    /// conversation as it was is kept as its own session; files changed since can be put
    /// back; the prompt returns to the input line, to edit and send again.
    fn rewind(self: *Editor) void {
        var idx: [512]usize = undefined;
        const um = agent.userMessages(&idx);
        if (um.len == 0) return ui.note("nothing to rewind yet", .{});
        var text = Buf.init(1 << 20);
        defer text.free();
        var names: [512][]const u8 = undefined;
        var ends: [512]usize = undefined;
        var body = Buf.init(4 << 20);
        defer body.free();
        const bb = body.extend(4 << 20);
        for (0..um.len) |k| {
            var typed = Buf.init(4 << 20);
            defer typed.free();
            var shown = Buf.init(4 << 20);
            defer shown.free();
            promptAt(um[um.len - 1 - k], bb, &typed).addPlain(&shown);
            const t = shown.items();
            const line = std.mem.trim(u8, t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len], " ");
            text.print("{s}{s}", .{ fit.row(line, @as(usize, sys.termCols()) -| 20), if (k == 0) "  (last)" else "" });
            ends[k] = text.len;
        }
        var start: usize = 0;
        for (0..um.len) |k| {
            names[k] = text.items()[start..ends[k]];
            start = ends[k];
        }
        self.aside();
        const k = pick("rewind to before this prompt", names[0..um.len], "", .{}) orelse return;
        const i = um[um.len - 1 - k];
        const turn = agent.turnFrom(i);
        var put_back = false;
        const changed = turn > 0 and @import("undo.zig").newest() >= turn;
        if (changed) {
            const opts = [_][]const u8{ "conversation and files: put back the files changed since", "conversation only: files stay as they are now" };
            put_back = (pick("rewind", &opts, "", .{}) orelse return) == 0;
        }
        var typed = Buf.init(4 << 20);
        defer typed.free();
        const prompt_text = promptAt(i, bb, &typed).bytes;
        const saved = session.fd >= 0;
        if (!session.savedWhole() and saved) return ui.note("not rewound: the end of this conversation is not saved (the disk is full), and a rewind would lose it; make room and try again", .{});
        // the conversation as it was stays, as its own session
        var ob: [600]u8 = undefined;
        const old = ob[0..session.path.len];
        @memcpy(old, session.path);
        var tb: [160]u8 = undefined;
        var sb: [16384]u8 = undefined;
        const named = agents.titleOf(old, &tb, &sb);
        const title = std.mem.cutSuffix(u8, named, " (before rewind)") orelse named;
        agents.nameCopy(old, old, " (before rewind)");
        const deleted = session.originalDeleted();
        const original = agent.originalWorkedFrom(i) and (turn == 0 or (put_back and !(deleted and @import("undo.zig").ofDeleted(turn))));
        agent.restartSessionAt(i);
        agent.rewind(i);
        ui.clearPlan();
        if (put_back) {
            var o = Buf.init(4 << 20);
            defer o.free();
            const n = tools.undoFrom(turn, &o);
            if (n > 0) filesBack(n);
            ui.note("{s}put back {d} file{s}", .{ ui.eachLine(o.items()), n, if (n == 1) "" else "s" });
        } else if (turn > 0) {
            agent.pending_note.print("[The user rewound the conversation to here. Files you changed after this point were kept as they are now; read before you edit.]", .{});
            var o = Buf.init(1 << 20);
            defer o.free();
            if (!changed) @import("undo.zig").notUndone(turn, &o);
            if (o.len > 0) ui.note("{s}", .{ui.asIs(std.mem.trimEnd(u8, o.items(), "\n"))});
        }
        if (original) {
            ui.note("not put back: what the original conversation changed after this point, before the fork ({s})", .{if (deleted) "that conversation is deleted" else "/undo it there"});
            agent.pending_note.print("[The user rewound the conversation to here{s}. Files that the conversation it was forked from changed after this point were kept as they are now; read before you edit.]", .{if (put_back) ", and the files changed in it since the fork were put back" else ""});
        }
        if (saved) ui.note("rewound · the conversation before it is kept in ← as “{s} (before rewind)”", .{fit.row(title, 40)}) else ui.note("rewound · the conversation before it is not kept: it was never saved", .{});
        const n = @min(prompt_text.len, self.text.len);
        @memcpy(self.text[0..n], prompt_text[0..n]);
        self.len = n;
        self.cur = n;
        self.row = 0;
        if (screen.on) fullDraw();
    }

    /// Ctrl-G: write the prompt in $VISUAL / $EDITOR (vi if neither is set).
    fn externalEditor(self: *Editor) void {
        // Where commands cannot reach it (a background job could swap a file in /tmp for a
        // link while the editor is open), created fresh and never through a link.
        var pb: [600]u8 = undefined;
        const path = sandbox.scratch(&pb, "prompt.md") orelse return;
        _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
        const f = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch return ui.note("cannot write {s}", .{path});
        var before = Buf.init(self.len + 1);
        defer before.free();
        self.whole().addPlain(&before);
        sys.writeAll(f, before.items()) catch {};
        sys.close(f);
        defer _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
        self.aside();
        if (runEditor(path, "prompt", false)) {
            const g = sys.open(path, .{ .CLOEXEC = true }, 0) catch return;
            defer sys.close(g);
            var edited = Buf.init(self.text.len);
            defer edited.free();
            while (edited.len < self.text.len) {
                const room = edited.extend(@min(1 << 16, self.text.len - edited.len));
                const r = sys.read(g, room) catch 0;
                edited.truncate(edited.len - (room.len - r));
                if (r == 0) break;
            }
            self.takeEdited(edited.items(), before.items());
        }
        self.row = 0;
        if (screen.on) fullDraw();
    }

    fn whole(self: *Editor) marked.Text {
        return .{ .bytes = self.text[0..self.len] };
    }

    fn takeEdited(self: *Editor, edited: []const u8, before: []const u8) void {
        const new = std.mem.trimEnd(u8, edited, "\n ");
        const held_paste = self.whole().hasPasted();
        self.cur = self.len;
        if (std.mem.eql(u8, new, std.mem.trimEnd(u8, before, "\n "))) return;
        self.offering = false;
        var kept = Buf.init(8 * new.len + 1);
        defer kept.free();
        self.whole().addEdited(new, &kept);
        self.len = @min(kept.len, self.text.len);
        self.cur = self.len;
        @memcpy(self.text[0..self.len], kept.items()[0..self.len]);
        if (held_paste and self.whole().hasPasted()) ui.note("edited with pasted text in it: nothing in it runs, loads or attaches; type or pick a name now to use it", .{});
    }

    /// ← at an empty prompt (or /agents): the agents & sessions view.
    fn dashboard(self: *Editor) void {
        self.aside();
        if (!screen.on) ui.gap();
        modal = true;
        const a = dash.run(&dashKey);
        modal = false;
        switch (a) {
            .close => {},
            .open => |p| openSession(p, .saved),
            .forked => |p| openSession(p, .forked),
            .forked_here => |p| openSession(p, .forked_here),
        }
        watch_until = sys.nowNs() + 15 * std.time.ns_per_s; // an agent may have been started
        _ = pollAgentsAs(true);
        self.row = 0;
        if (screen.on) fullDraw();
    }

    fn openCall(self: *Editor) void {
        const id = want_call;
        want_call = 0;
        if (id == 0) return;
        self.aside();
        if (!callview.show(id)) return ui.note(call_gone, .{});
        modal = true;
        callview.open();
        callview.loop(&dashKey);
        callview.close();
        modal = false;
        self.row = 0;
        if (screen.on) fullDraw();
    }

    /// The view opened during a turn is still up after it: keys now come the usual way.
    fn resumeDash(self: *Editor) void {
        const a: dash.Action = if (callview.on) blk: {
            callview.loop(&dashKey);
            callview.close();
            break :blk .close;
        } else blk: {
            defer dash.close();
            break :blk dash.loop(&dashKey);
        };
        dash_busy = false;
        modal = false;
        ui.hold(false);
        switch (a) {
            .close => {},
            .open, .forked, .forked_here => |p| if (q_n > 0) ui.note("not opened: what you queued here runs first; open it again after that", .{}) else openSession(p, switch (a) {
                .forked => .forked,
                .forked_here => .forked_here,
                else => .saved,
            }),
        }
        watch_until = sys.nowNs() + 15 * std.time.ns_per_s;
        _ = pollAgentsAs(true);
        self.row = 0;
        if (screen.on) fullDraw();
    }

    fn takePaste(self: *Editor, first: u8) void {
        var got = Buf.init(2 * self.in.len);
        defer got.free();
        var c = first;
        while (paste.feed(c)) |t| {
            got.add(t);
            if (self.in_i == self.in_n) return self.insertFrom(.pasted, got.items());
            c = self.in[self.in_i];
            self.in_i += 1;
        }
        self.insertFrom(.pasted, got.items());
        self.pasteEnd();
    }

    fn pasteEnd(self: *Editor) void {
        self.pasting = false;
        self.offering = false;
        endPaste(self.input());
        noteDropped(&self.dropped);
    }

    fn insert(self: *Editor, s: []const u8) void {
        self.insertFrom(.typed, s);
    }

    fn insertPath(self: *Editor, path: []const u8, source: marked.Source) void {
        self.insertFrom(if (std.mem.indexOfAny(u8, path, " \t\r\n") != null) .pasted else source, path);
    }

    fn insertFrom(self: *Editor, source: marked.Source, s: []const u8) void {
        const fits = @min(s.len, self.text.len - self.len);
        self.dropChoice();
        _ = self.input().put(s[0..fits], source);
        self.dropped += s.len - fits;
    }

    fn input(self: *Editor) marked.Line {
        return .{ .text = self.text, .len = &self.len, .cur = &self.cur, .opened = &self.opened };
    }

    fn dropChoice(self: *Editor) void {
        self.offer_moved = false;
        self.offer_at = 0;
    }

    fn cut(self: *Editor, a: usize, b: usize) void {
        self.dropChoice();
        self.input().cut(a, b);
    }

    fn delete(self: *Editor) void {
        if (self.cur < self.len) self.cut(self.cur, self.next(self.cur));
    }

    fn prev(self: *Editor, i: usize) usize {
        return marked.before(self.text[0..self.len], i);
    }
    fn next(self: *Editor, i: usize) usize {
        return marked.after(self.text[0..self.len], i);
    }
    fn lineStart(self: *Editor) usize {
        var i = self.cur;
        while (i > 0 and self.text[i - 1] != '\n') i = self.prev(i);
        return i;
    }
    fn lineEnd(self: *Editor) usize {
        var i = self.cur;
        while (i < self.len and self.text[i] != '\n') i = self.next(i);
        return i;
    }

    /// Tab after `@part`: complete a file or directory name; list the choices when several.
    fn complete(self: *Editor) void {
        if (self.input().toggleItem()) return;
        const s = marked.wordStart(self.text[0..self.len], self.cur);
        var shown = Buf.init(self.cur - s);
        defer shown.free();
        (marked.Text{ .bytes = self.text[s..self.cur] }).addPlain(&shown);
        const word = shown.items();
        if (s == 0 and word.len > 0 and word[0] == '/') {
            if (self.offering and (word.len > 1 or self.offer_moved) and self.takeOffer(.typed)) return;
            return self.completeCommand(word);
        }
        if (word.len > 0 and word[0] == '/') {
            const was_open = self.offering;
            if (!was_open) {
                self.offer_typed = false;
                self.offer_moved = false;
            }
            self.offering = true;
            if (self.offers() == 0) {
                self.offering = was_open;
            } else {
                if (was_open or self.offers() == 1) _ = self.takeOffer(if (was_open) .typed else marked.sourceOf(self.text[s]));
                return;
            }
        }
        if (word.len == 0 or word[0] != '@') return self.insert("\t");
        const p = word[1..];
        const slash = std.mem.lastIndexOfScalar(u8, p, '/');
        const dir = if (slash) |i| p[0 .. i + 1] else "";
        const base = if (slash) |i| p[i + 1 ..] else p;
        const dfd = sys.open(if (dir.len > 0) dir else ".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch {
            if (!self.filePicker(s, p)) out("\x07");
            return;
        };
        defer sys.close(dfd);
        var names: [4096]u8 = undefined; // matches, each followed by '/' (directory) or ' '
        var nn: usize = 0;
        var ends: [256]u16 = undefined; // end of each match in `names` (after its mark)
        var count: usize = 0;
        var common: []const u8 = "";
        var b: [8192]u8 align(8) = undefined;
        while (true) {
            const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
            if (got == 0) break;
            var off: usize = 0;
            while (off < got) {
                const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
                off += e.reclen;
                const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
                if (!std.mem.startsWith(u8, name, base) or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                if (name[0] == '.' and (base.len == 0 or base[0] != '.')) continue;
                if (count > 0) common = common[0..commonLen(common, name)];
                if (nn + name.len + 1 > names.len or count == ends.len) continue;
                const start = nn;
                @memcpy(names[nn .. nn + name.len], name);
                nn += name.len;
                names[nn] = if (e.type == linux.DT.DIR) '/' else ' ';
                nn += 1;
                if (count == 0) common = names[start .. start + name.len];
                ends[count] = @intCast(nn);
                count += 1;
            }
        }
        if (count == 0) {
            if (!self.filePicker(s, p)) out("\x07");
            return;
        }
        if (count == 1) {
            self.insertPath(names[base.len..nn], marked.sourceOf(self.text[s]));
            return;
        }
        if (common.len > base.len) return self.insertFrom(marked.sourceOf(self.text[s]), common[base.len..]);
        // several choices and nothing to add: pick from the project's files
        if (self.filePicker(s, p)) return;
        if (self.row > 0) out(std.fmt.bufPrint(&b, "\x1b[{d}A", .{self.row}) catch "");
        out("\r\x1b[J");
        self.row = 0;
        var list = Buf.init(nn * 2 + 64);
        defer list.free();
        var from: usize = 0;
        for (ends[0..count], 0..) |end, k| {
            if (k == 40) {
                list.print("… {d} more", .{count - k});
                break;
            }
            const e = names[from..end];
            list.add(fit.row(if (e[e.len - 1] == '/') e else e[0 .. e.len - 1], 512)); // keep '/' on directories
            list.add("  ");
            from = end;
        }
        ui.note("{s}", .{list.items()});
    }

    /// The project's files (fd), filtered by what follows the @; the choice replaces
    /// the word at `s`. False when fd is missing (the caller lists the folder instead).
    fn filePicker(self: *Editor, s: usize, typed: []const u8) bool {
        var o = Buf.init(64 << 20);
        defer o.free();
        if (!tools.listFiles(&o)) return false;
        var names = Buf.init((max_items + 1) * @sizeOf([]const u8));
        defer names.free();
        var it = std.mem.splitScalar(u8, o.items(), 0);
        var n: usize = 0;
        while (it.next()) |l| {
            if (l.len == 0 or l[0] == '[' or std.mem.eql(u8, l, "no files found") or std.mem.indexOf(u8, l, "\n[… ") != null) continue;
            const slot = names.extend(@sizeOf([]const u8));
            if (slot.len < @sizeOf([]const u8)) break;
            @as(*align(1) []const u8, @ptrCast(slot.ptr)).* = if (std.mem.startsWith(u8, l, "./")) l[2..] else l;
            n += 1;
        }
        const list = @as([*]align(1) const []const u8, @ptrCast(names.items().ptr))[0..n];
        var q: [128]u8 = undefined;
        const qn = @min(typed.len, q.len);
        @memcpy(q[0..qn], typed[0..qn]); // the picker draws over the prompt; keep a copy
        var al: [max_items][]const u8 = undefined;
        const k = @min(n, al.len);
        for (list[0..k], 0..) |x, i| al[i] = x;
        self.aside();
        const choice = pick(if (n <= max_items) "attach a file" else std.fmt.comptimePrint("attach a file (only {d} are listed)", .{max_items}), al[0..k], q[0..qn], .{ .paths = true }) orelse return true;
        const path = al[choice];
        self.cut(s, self.cur);
        self.insert("@");
        self.insertPath(path, .typed);
        self.insert(" ");
        return true;
    }

    /// Tab after "/x" at the start: complete a command, or pick one.
    fn completeCommand(self: *Editor, word: []const u8) void {
        // the built-in commands, then prompt commands with their descriptions
        var pl = Buf.init(1 << 16);
        defer pl.free();
        prompts.list(agent.projectRoot(session.start_cwd), &pl);
        var names: [commands.len + 128][]const u8 = undefined;
        var labels: [commands.len + 128][]const u8 = undefined;
        var lb = Buf.init(1 << 16);
        defer lb.free();
        var n: usize = 0;
        var ends: [commands.len + 128]usize = undefined;
        for (commands) |c| {
            names[n] = c.name;
            lb.print("{s:<12} {s}", .{ c.name, c.desc });
            ends[n] = lb.len;
            n += 1;
        }
        var it = std.mem.splitScalar(u8, pl.items(), '\n');
        while (it.next()) |l| {
            const tab = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
            if (n == names.len) break;
            names[n] = l[0..tab];
            lb.print("{s:<12} {s}", .{ l[0..tab], l[tab + 1 ..] });
            ends[n] = lb.len;
            n += 1;
        }
        var start: usize = 0;
        for (0..n) |k| {
            labels[k] = lb.items()[start..ends[k]];
            start = ends[k];
        }
        var only: ?[]const u8 = null;
        var count: usize = 0;
        for (names[0..n]) |c| if (std.mem.startsWith(u8, c, word)) {
            only = c;
            count += 1;
        };
        const choice = if (count == 1) only.? else blk: {
            var q: [64]u8 = undefined;
            const qn = @min(word.len, q.len);
            @memcpy(q[0..qn], word[0..qn]);
            self.aside();
            const k = pick("commands", labels[0..n], q[0..qn], .{ .match = names[0..n] }) orelse return;
            break :blk names[k];
        };
        const source = if (count == 1) marked.sourceOf(self.text[0]) else .typed;
        self.cut(0, self.cur);
        self.insertFrom(source, choice);
        if (offerTakesArg(.{ .name = choice[1..] })) self.insert(" ");
    }

    fn keep(self: *Editor, text: []const u8) void {
        if (self.preset > 0) return;
        std.mem.copyForwards(u8, self.text[0..text.len], text);
        self.preset = text.len;
    }

    fn offers(self: *Editor) usize {
        var found: [max_offers]Offer = undefined;
        return self.offerList(&found).len;
    }

    fn offerList(self: *Editor, found: []Offer) []const Offer {
        if (!self.offering or !self.foot) return found[0..0];
        var folded = Buf.init(8 * self.len);
        defer folded.free();
        const cur = self.whole().addFolded(self.cur, &folded);
        const text = folded.items();
        const start = prompts.wordStart(text[0..cur]);
        if (start == cur or !marked.isSlash(text[start]) or text[0] == '!' or (cur < text.len and !prompts.isBlank(text[cur])) or (self.offer_typed and marked.isPastedSlash(text[start]))) {
            self.offer_leading = false;
            return found[0..0];
        }
        if (prompts.inCode(text, start)) {
            self.offer_leading = false;
            return found[0..0];
        }
        if (start == 0) {
            self.offer_leading = true;
            return commandOffers(&commands, prompts.cachedList(agent.projectRoot(session.start_cwd)), skills.all(), text[1..cur], found);
        }
        self.offer_leading = false;
        var skill_found: [skills.capacity]u16 = undefined;
        const matches = prompts.skillsStarting(.{ .bytes = text }, cur, self.offer_typed, &skill_found);
        const n = @min(matches.len, found.len);
        for (matches[0..n], found[0..n]) |k, *offer| {
            const sk = skills.all()[k];
            offer.* = .{ .name = sk.name, .desc = sk.desc, .skill = k };
        }
        return found[0..n];
    }

    fn enterFills(self: *Editor, list: []const Offer) bool {
        if (list.len == 0) return false;
        const typed = self.text[prompts.wordStart(self.text[0..self.cur])..self.cur];
        if (typed.len == 0 or isWhole(list[@min(self.offer_at, list.len - 1)], typed[1..])) return false;
        if (self.offer_moved or self.bareSlash()) return true;
        return self.offer_typed and !self.offer_burst and typed.len > 1;
    }

    fn bareSlash(self: *const Editor) bool {
        return self.offer_leading and self.cur == 1;
    }

    fn enterTakes(self: *Editor) bool {
        var found: [max_offers]Offer = undefined;
        return self.enterFills(self.offerList(&found)) and self.takeOffer(.typed);
    }

    fn takeOffer(self: *Editor, source: marked.Source) bool {
        var found: [max_offers]Offer = undefined;
        const list = self.offerList(&found);
        if (list.len == 0) return false;
        const offer = list[@min(self.offer_at, list.len - 1)];
        self.cut(prompts.wordStart(self.text[0..self.cur]), self.cur);
        self.insertFrom(source, "/");
        if (offer.skill_prefixed) self.insertFrom(source, skill_prefix);
        self.insertFrom(source, offer.name);
        if (self.cur == self.len and offerTakesArg(offer)) self.insert(" ");
        self.offering = false;
        return true;
    }

    fn offerRows(self: *Editor, b: *Buf, w: usize) void {
        var found: [max_offers]Offer = undefined;
        const list = self.offerList(&found);
        if (list.len == 0) return;
        self.offer_at = @min(self.offer_at, list.len - 1);
        const room = @min(offer_rows, @as(usize, sys.termRows()) / 3);
        const first = (self.offer_at + 1) -| room;
        var name_cols: usize = 18;
        for (list) |offer| name_cols = @max(name_cols, @min(offerLen(offer) + 2, 28));
        for (list[first..@min(list.len, first + room)], first..) |offer, i| {
            var line = Buf.init(4096);
            defer line.free();
            const picked = i == self.offer_at;
            line.add(if (picked) "▸ /" else "  /");
            if (offer.skill_prefixed) line.add(skill_prefix);
            line.add(offer.name);
            pad(&line, @max(name_cols -| offerLen(offer), 2));
            line.add(offer.desc);
            offerRow(b, if (picked) ui.accent() else ui.muted(), line.items(), w);
        }
        var foot = Buf.init(128);
        defer foot.free();
        const keys = if (self.bareSlash() and !self.offer_moved) "Enter fills in · Tab lists all" else if (self.enterFills(list)) "Tab or Enter fills in" else "Tab fills in";
        foot.print("  {s} · ↑↓ · {s} · Esc closes", .{ if (self.offer_leading) "commands" else "skills", keys });
        offerRow(b, ui.muted(), foot.items(), w);
    }

    fn offerRow(b: *Buf, color: []const u8, text: []const u8, w: usize) void {
        b.add("\r\n");
        b.add(color);
        b.add(fit.row(text, w -| 1));
        b.add(ui.plain());
    }

    fn commonLen(a: []const u8, b: []const u8) usize {
        var i: usize = 0;
        while (i < a.len and i < b.len and a[i] == b[i]) i += 1;
        return i;
    }

    /// Ctrl-R: the newest history entry containing what was typed; again for older ones.
    fn search(self: *Editor) void {
        self.offering = false;
        const h = self.hist.items();
        if (self.search_n == null) {
            const q = std.mem.trim(u8, self.text[0..self.len], " \n");
            const k = @min(q.len, self.search_q.len);
            @memcpy(self.search_q[0..k], q[0..k]);
            self.search_n = k;
            self.search_pos = h.len;
        }
        var query = Buf.init(self.search_q.len);
        defer query.free();
        (marked.Text{ .bytes = self.search_q[0..self.search_n.?] }).addPlain(&query);
        const q = query.items();
        var shown = Buf.init(input_cap);
        defer shown.free();
        var end = self.search_pos; // entries are "text\0"; walk back from `end`
        while (end > 0) {
            const stop = end - 1; // the 0 ending this entry
            const start = if (std.mem.lastIndexOfScalar(u8, h[0..stop], 0)) |i| i + 1 else 0;
            const e = self.textAt(start);
            end = start;
            shown.reset();
            (marked.Text{ .bytes = e }).addPlain(&shown);
            if (std.mem.indexOf(u8, shown.items(), q) != null and !std.mem.eql(u8, e, self.text[0..self.len])) {
                self.goTo(start);
                self.found = true;
                self.search_pos = start;
                return;
            }
        }
        out("\x07"); // no older match
    }

    /// Walk history entries (newest last). dir -1 = older, +1 = newer.
    fn history(self: *Editor, dir: i2) void {
        self.offering = false;
        const h = self.hist.items();
        const pos = self.hpos orelse h.len;
        const back = self.found and dir > 0;
        self.found = false;
        if (dir < 0) {
            if (pos == 0) return;
            const end = pos - 1; // the 0 terminating the previous entry
            self.goTo(if (std.mem.lastIndexOfScalar(u8, h[0..end], 0)) |i| i + 1 else 0);
        } else if (self.hpos != null) {
            const end = std.mem.indexOfScalarPos(u8, h, pos, 0).? + 1;
            self.goTo(if (back or end >= h.len) being_written else end);
        }
    }

    const being_written = std.math.maxInt(usize);

    fn textAt(self: *const Editor, pos: usize) []const u8 {
        const h = self.hist.items();
        var t = if (pos == being_written) "" else h[pos..std.mem.indexOfScalarPos(u8, h, pos, 0).?];
        var rest: []const u8 = self.changed.items();
        while (rest.len > 0) {
            const head = std.mem.bytesToValue([2]usize, rest[0..@sizeOf([2]usize)]);
            const text = rest[@sizeOf([2]usize)..][0..head[1]];
            if (head[0] == pos) t = text;
            rest = rest[@sizeOf([2]usize) + text.len ..];
        }
        return t;
    }

    fn goTo(self: *Editor, pos: usize) void {
        const from = self.hpos orelse being_written;
        const old = self.text[0..self.len];
        if (!std.mem.eql(u8, old, self.textAt(from)) and (old.len > 0 or from == being_written)) {
            if (self.changed.cap - self.changed.len < @sizeOf([2]usize) + old.len) return out("\x07");
            self.changed.add(std.mem.asBytes(&[2]usize{ from, old.len }));
            self.changed.add(old);
        }
        const t = self.textAt(pos);
        @memcpy(self.text[0..t.len], t);
        self.len = t.len;
        self.cur = t.len;
        self.hpos = if (pos == being_written) null else pos;
    }

    /// Redraw the prompt in place and park the cursor. Input taller than the screen
    /// shows a window around the cursor (a cursor-up past the top would spill copies
    /// into the scrollback); Ctrl-G opens all of it in $EDITOR, and sending it prints it.
    /// Take the prompt off the screen so something can print in its place; the next
    /// render draws it again below.
    fn aside(self: *Editor) void {
        if (screen.on) return; // the picker places itself; notes go to the conversation
        var b = Buf.init(256);
        defer b.free();
        ui.sceneEnd();
        if (self.up) {
            ui.clearUp(&b, self.upNow());
            out(b.items());
        } else ui.takeDown();
        self.row = 0;
        self.up = false;
    }

    fn leave(self: *Editor) void {
        if (screen.on) { // the message joins the conversation; the input box empties
            self.foot = false;
            if (std.mem.trim(u8, self.text[0..self.len], " \n").len > 0) ui.userEcho(self.whole());
            ui.drawNow();
            return;
        }
        self.aside();
        if (std.mem.trim(u8, self.text[0..self.len], " \n").len > 0) ui.userEcho(self.whole());
    }

    fn render(self: *Editor) void {
        if (terminal.away) return;
        if (screen.on) {
            if (!self.up) ui.gap();
            self.up = true;
            return fullDraw();
        }
        const w: usize = sys.termCols();
        const foot = self.foot and statusOn();
        var offered = Buf.init(64 << 10);
        defer offered.free();
        self.offerRows(&offered, w);
        const offered_rows = std.mem.count(u8, offered.items(), "\r\n");
        const under = offered_rows + @intFromBool(foot);
        const least_rows: usize = if (offered_rows > 0) std.math.clamp(@as(usize, sys.termRows()) -| under, 2, 3) else 3;
        const max_rows: usize = @max(@as(usize, sys.termRows()) -| (3 + under), least_rows);
        var folded = Buf.init(8 * self.len);
        defer folded.free();
        const shown = self.view(&folded);
        const all = shown.layout(w, 0, 0, null);
        var lo: usize = 0;
        var hi: usize = all.rows;
        if (all.rows > max_rows) { // window ending at the cursor's row or later
            hi = @min(all.rows, @max(all.cur_row + 1, max_rows - 1));
            lo = hi - (max_rows - 1);
        }
        var b = Buf.init(self.len * 8 + 4096);
        defer b.free();
        const drawn = hi - lo + @intFromBool(lo > 0) + @intFromBool(foot);
        if (play) |*p| {
            if (p.t0 != 0 and p.up(self, @max(p.low, drawn + offered_rows)) == null) ui.sceneEnd() else p.low = @max(p.low, drawn + offered_rows);
        }
        const room = @as(usize, sys.termRows()) -| (drawn + @max(offered_rows, 1));
        var framed = false;
        if (self.up) {
            const over = Still.room() orelse 0;
            framed = over > 0;
            if (framed) b.add("\x1b[?2026h");
            if (!framed or !ui.layOutAgain(&b, self.row, over)) ui.clearUp(&b, self.upNow());
        } else {
            self.pad = @max(@intFromBool(ui.above != .blank), ui.floor -| drawn);
            ui.takeDownIn(&b);
        }
        const blanks = @min(self.pad, room);
        const text_at = b.len;
        for (0..blanks) |_| b.add("\r\n");
        if (lo > 0) b.print("{s}  ↑ {d} more lines · Ctrl-G shows all{s}\r\n", .{ ui.muted(), lo, ui.plain() });
        const r = shown.layout(w, lo, hi, &b);
        const top: usize = @intFromBool(lo > 0); // the header row
        var last = hi - 1 - lo + top; // screen row (from the prompt top) where output ended
        const cur = r.cur_row - lo + top + blanks;
        last += blanks;
        var rows = std.mem.splitSequence(u8, b.items()[text_at..], "\r\n");
        for (self.above[0..@min(cur, self.above.len)]) |*c| c.* = @intCast(@min(ui.cellsOf(rows.next() orelse ""), 9999));
        self.drawn_w = w;
        self.at_col = r.cur_col;
        b.add(offered.items());
        last += offered_rows;
        if (foot) {
            b.add("\r\n\x1b[K");
            footer(&b, w -| 1);
            last += 1;
        }
        if (last > cur) b.print("\x1b[{d}A", .{last - cur});
        b.add("\r");
        if (r.cur_col > 0) b.print("\x1b[{d}C", .{r.cur_col});
        self.row = cur;
        self.up = true;
        ui.floor = last + 1 - offered_rows;
        self.offered = offered_rows;
        if (framed) b.add("\x1b[?2026l");
        sys.show(sys.stdout, b.items());
        Still.drawn();
    }

    const Layout = struct { rows: usize, cur_row: usize, cur_col: usize };

    fn wordCols(s: []const u8, max: usize) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len and n < max and s[i] != ' ' and s[i] != '\n' and s[i] != '\t') {
            const p = fit.typed(s, i);
            if (p.cols == 2) return @max(n, p.cols);
            n += p.cols;
            i += p.len;
        }
        return n;
    }

    /// Walk the text as the terminal will wrap it. Rows in [lo, hi) are written to `b`
    /// (hi == 0 writes nothing). Returns the row count and the cursor position.
    const View = struct {
        text: []const u8,
        cur: usize,

        fn layout(self: View, w: usize, lo: usize, hi: usize, b: ?*Buf) Layout {
            return layoutOf(self.text, self.cur, w, lo, hi, b);
        }
    };

    fn view(self: *Editor, folded: *Buf) View {
        if (!self.whole().hasItem()) return .{ .text = self.text[0..self.len], .cur = self.cur };
        const cur = self.whole().addFolded(self.cur, folded);
        return .{ .text = folded.items(), .cur = cur };
    }

    const Words = struct { len: usize = 0, cols: usize = 0 };

    fn wholeWords(text: []const u8, room: usize) Words {
        var end = Words{};
        var i: usize = 0;
        var n: usize = 0;
        while (i < text.len and n < room) : (n += 1) {
            const c = text[i];
            i += switch (c) {
                '\n' => return .{ .len = i, .cols = n },
                ' ', '!'...'~' => 1,
                0xC3...0xCB, 0xCE...0xD3 => if (i + 1 < text.len and text[i + 1] & 0xC0 == 0x80) 2 else return end,
                else => if (marked.sourceOf(c) == .typed) return end else 1,
            };
            if (c == ' ') end = .{ .len = i, .cols = n + 1 };
        }
        return if (i == text.len) .{ .len = i, .cols = n } else end;
    }

    fn layoutOf(text: []const u8, cur: usize, w: usize, lo: usize, hi: usize, b: ?*Buf) Layout {
        var row: usize = 0;
        var col: usize = indent.len;
        var res = Layout{ .rows = 1, .cur_row = 0, .cur_col = indent.len };
        const show = struct {
            fn in(r: usize, l: usize, h: usize) bool {
                return r >= l and r < h;
            }
        }.in;
        if (b) |o| if (show(0, lo, hi)) {
            o.add(ui.accent());
            o.add(prompt);
            o.add(ui.plain());
        };
        var painter = prompts.Painter{ .names = .{ .text = text }, .accent = ui.accent(), .after = "" };
        if (hi == 0 or (std.mem.startsWith(u8, text, "!") and std.mem.indexOfScalar(u8, text, '\n') == null)) {
            painter.names.at = text.len;
        } else if (commandWins(text)) painter.names.at = 1;
        var i: usize = 0;
        while (i <= text.len) {
            if (b) |o| if (show(row, lo, hi)) painter.at(i, o);
            if (i == cur) {
                res.cur_row = row;
                res.cur_col = col;
            }
            if (i == text.len) break;
            const c = text[i];
            if (c == '\n') {
                row += 1;
                col = indent.len;
                if (b) |o| if (show(row, lo, hi)) o.add(if (row > lo) "\r\n" ++ indent else indent);
                i += 1;
                continue;
            }
            if ((b == null or !show(row, lo, hi)) and (i == 0 or text[i - 1] == ' ' or text[i - 1] == '\n')) {
                const n = wholeWords(text[i..], w -| (col + 1));
                if (n.len > 0 and (cur <= i or cur >= i + n.len)) {
                    i += n.len;
                    col += n.cols;
                    continue;
                }
            }
            const p = fit.typed(text, i);
            const n = p.len;
            const cw = p.cols;
            const from = if (i > 0 and c != ' ' and text[i - 1] == ' ') wordCols(text[i..], w) else cw;
            if (c == ' ' and col + 1 >= w) {
                i += 1;
                continue;
            }
            if (col > indent.len and (col + cw >= w or (col + from >= w and from + indent.len < w))) {
                row += 1;
                col = indent.len;
                if (b) |o| if (show(row, lo, hi)) o.add(if (row > lo) "\r\n" ++ indent else indent);
                if (i == cur) {
                    res.cur_row = row;
                    res.cur_col = col;
                }
            }
            if (b) |o| if (show(row, lo, hi)) o.add(p.show orelse text[i .. i + n]);
            i += n;
            col += cw;
        }
        if (painter.on) b.?.add(ui.plain());
        res.rows = row + 1;
        return res;
    }
};

test "layout: a word of Greek or Cyrillic letters is counted whole, as an ASCII word is" {
    const Words = Editor.Words;
    try std.testing.expectEqual(Words{ .len = 11, .cols = 11 }, Editor.wholeWords("the server ", 40));
    try std.testing.expectEqual(Words{ .len = 25, .cols = 13 }, Editor.wholeWords("сервер падает", 40));
    try std.testing.expectEqual(Words{ .len = 13, .cols = 7 }, Editor.wholeWords("сервер падает", 12));
    try std.testing.expectEqual(Words{ .len = 11, .cols = 6 }, Editor.wholeWords("λόγος \u{301}", 40));
    try std.testing.expectEqual(Words{ .len = 3, .cols = 2 }, Editor.wholeWords("é \xd0", 40));
    try std.testing.expectEqual(Words{ .len = 3, .cols = 2 }, Editor.wholeWords("é 漢字", 40));
}

test "layout: rows that are only counted come out as rows that are drawn" {
    var random = std.Random.DefaultPrng.init(239);
    const r = random.random();
    const parts = [_][]const u8{ "a", "word", "/path/to", " ", " ", "  ", "\n", "\t", "é", "漢字", "\xff\xfe\xfd", "\x1b", "=" ** 30, "слово", "λόγος", "и\u{301}", "\xd0", "ж" ** 30 };
    var text = Buf.init(4096);
    defer text.free();
    var drawn = Buf.init(1 << 16);
    defer drawn.free();
    for (0..4000) |_| {
        text.reset();
        for (0..r.uintLessThan(usize, 40)) |_| text.add(parts[r.uintLessThan(usize, parts.len)]);
        const cur = r.uintAtMost(usize, text.len);
        const w = r.intRangeAtMost(usize, 5, 60);
        drawn.reset();
        const all = Editor.layoutOf(text.items(), cur, w, 0, std.math.maxInt(usize), &drawn);
        try std.testing.expectEqual(all, Editor.layoutOf(text.items(), cur, w, 0, 0, null));
        drawn.reset();
        try std.testing.expectEqual(all, Editor.layoutOf(text.items(), cur, w, all.cur_row, all.cur_row + 1, &drawn));
    }
}
