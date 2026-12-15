//! zig build release: strip.zig LINKED OUT DEBUG. OUT is LINKED cut after its last loaded byte,
//! with no section headers: the bytes the kernel maps, nothing else. DEBUG is LINKED itself
//! (symbols, DWARF, .debug_frame), so a release core unwinds with `gdb awl-linux-<arch>.debug core`.
//! One link gives both files: a second build with strip = true differs in code (std keeps debug
//! helpers when not stripped), and Zig 0.16's objcopy cannot strip an ELF.
//! The link's GNU build-id is a zero placeholder; both files get the first 16 bytes of the
//! SHA-256 of OUT with that id zeroed. A linker's own id hashes DEBUG too, which holds build
//! paths, so OUT would differ between machines. ELF64 little-endian only, the two release targets.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    const elf = try cwd.readFileAlloc(io, args[1], init.arena.allocator(), .limited(1 << 30));
    const end = try loadedEnd(elf);
    const id = try buildId(elf[0..end]);
    if (!std.mem.allEqual(u8, id, 0)) return error.BuildIdNotPlaceholder;
    var sh: [0x40]u8 = undefined;
    @memcpy(&sh, elf[0..0x40]);
    @memset(elf[0x28..0x30], 0); // e_shoff
    @memset(elf[0x3c..0x40], 0); // e_shnum, e_shstrndx
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(elf[0..end], &digest, .{});
    @memcpy(id, digest[0..id.len]);
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = elf[0..end], .flags = .{ .permissions = .executable_file } });
    @memcpy(elf[0..0x40], &sh);
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = elf, .flags = .{ .permissions = .executable_file } });
}

/// The end of the last PT_LOAD's file bytes. Fails if an allocated section lies past it.
fn loadedEnd(elf: []const u8) !usize {
    if (elf.len < 64 or !std.mem.eql(u8, elf[0..6], "\x7fELF\x02\x01")) return error.NotElf64LittleEndian;
    const phoff = rd(u64, elf, 0x20);
    const phentsize = rd(u16, elf, 0x36);
    var end: u64 = 0;
    for (0..rd(u16, elf, 0x38)) |i| {
        const ph = phoff + i * phentsize;
        if (rd(u32, elf, ph) == 1) end = @max(end, rd(u64, elf, ph + 8) + rd(u64, elf, ph + 32)); // PT_LOAD: p_offset + p_filesz
    }
    const shoff = rd(u64, elf, 0x28);
    const shentsize = rd(u16, elf, 0x3a);
    for (0..rd(u16, elf, 0x3c)) |i| {
        const sh = shoff + i * shentsize;
        const alloc = rd(u64, elf, sh + 8) & 2 != 0; // SHF_ALLOC
        const nobits = rd(u32, elf, sh + 4) == 8; // SHT_NOBITS
        if (alloc and !nobits and rd(u64, elf, sh + 24) + rd(u64, elf, sh + 32) > end) return error.AllocatedSectionPastLoad;
    }
    return end;
}

/// The descriptor of the NT_GNU_BUILD_ID note in a PT_NOTE segment.
fn buildId(elf: []u8) ![]u8 {
    const phoff = rd(u64, elf, 0x20);
    const phentsize = rd(u16, elf, 0x36);
    for (0..rd(u16, elf, 0x38)) |i| {
        const ph = phoff + i * phentsize;
        if (rd(u32, elf, ph) != 4) continue; // PT_NOTE
        var n = rd(u64, elf, ph + 8);
        const stop = n + rd(u64, elf, ph + 32);
        while (n + 12 <= stop) {
            const namesz = rd(u32, elf, n);
            const descsz = rd(u32, elf, n + 4);
            const name = n + 12;
            const desc = name + std.mem.alignForward(u64, namesz, 4);
            if (rd(u32, elf, n + 8) == 3 and namesz == 4 and std.mem.eql(u8, elf[name..][0..4], "GNU\x00"))
                return elf[desc..][0..descsz];
            n = desc + std.mem.alignForward(u64, descsz, 4);
        }
    }
    return error.NoBuildId;
}

fn rd(comptime T: type, elf: []const u8, off: u64) T {
    return std.mem.readInt(T, elf[off..][0..@sizeOf(T)], .little);
}
