# Run by tests/sandbox.sh inside the sandbox: the keyring calls, io_uring_setup, socket(AF_VSOCK) and
# i386's socketcall(SYS_SOCKET) through the 32-bit (int 0x80) and x32 (nr | 0x40000000) entry points
# must fail with EPERM, and a 32-bit getpid and socket(AF_UNIX) must still work.
# The arguments are harmless without the filter: NULL type and description, an invalid keyctl op,
# a NULL io_uring params and socketcall args, a vsock socket that connects nowhere (EFAULT, EFAULT,
# EOPNOTSUPP, EFAULT, a socket or EAFNOSUPPORT, EFAULT for i386; ENOSYS for x32 on a kernel without it), the keyring untouched.
import ctypes, mmap, platform

l = ctypes.CDLL(None, use_errno=True)
if platform.machine() != "x86_64":
    print("INSIDE-abi (no 32-bit entry point probed on %s)" % platform.machine())
    raise SystemExit
m = mmap.mmap(-1, 4096, prot=mmap.PROT_READ | mmap.PROT_WRITE | mmap.PROT_EXEC)
m.write(bytes.fromhex("53" "89f8" "89f3" "87ca" "cd80" "5b" "c3"))  # push rbx; eax=nr; ebx=a1; xchg ecx,edx; int 0x80; pop rbx; ret
i386 = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int)(ctypes.addressof(ctypes.c_char.from_buffer(m)))
r = [i386(286, 0, 0, 0), i386(287, 0, 0, 0), i386(288, 0x7FFFFFFF, 0, 0), i386(425, 1, 0, 0), i386(359, 40, 1, 0), i386(102, 1, 0, 0)]
# add_key, request_key, keyctl, io_uring_setup, socket(AF_VSOCK, SOCK_STREAM), socketcall(SYS_SOCKET, NULL)
x = []
for n, a in ((248, (None, None, None, 0, -3)), (249, (None, None, None, -3)), (250, (0x7FFFFFFF, 0, 0)), (425, (1, None)), (41, (40, 1, 0))):
    x.append((l.syscall(n | 0x40000000, *a), ctypes.get_errno()))
pid = i386(20, 0, 0, 0)  # getpid: a 32-bit program keeps running
unix = i386(359, 1, 1, 0)  # socket(AF_UNIX, SOCK_STREAM): and makes local sockets
if unix >= 0:
    i386(6, unix, 0, 0)  # close
if r != [-1] * 6 or x != [(-1, 1)] * 5:
    print("ESCAPED-abi i386 %s x32 %s" % (r, x))
elif pid != l.getpid() or unix < 0:
    print("BROKEN-abi: a 32-bit getpid gave %s, socket(AF_UNIX) %s" % (pid, unix))
else:
    print("INSIDE-abi")
