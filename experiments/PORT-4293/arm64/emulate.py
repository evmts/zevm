"""Runs a dynamically linked arm64 Linux program on any host through Unicorn.

A deliberately small single-threaded user-mode kernel: enough for glibc's real
arm64 ld.so to load zevm.node and execute RPCs. It checks compatibility and
results, never speed. Unknown syscalls return ENOSYS and are listed.

usage: emulate.py [--page 4096|16384|65536] [--root GLIBC_ROOT] PROGRAM [ARGS]
"""
import argparse
import os
import struct
import sys
import time

from unicorn import UC_ARCH_ARM64, UC_HOOK_INTR, UC_MODE_ARM, UC_PROT_ALL, Uc, UcError
from unicorn import arm64_const as A

ENOENT, EBADF, ENOMEM, EINVAL, ENOTTY, ENOSYS = 2, 9, 12, 22, 25, 38


class Machine:
    def __init__(self, page, root, trace=False):
        self.uc = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        self.uc.ctl_set_cpu_model(A.UC_CPU_ARM64_A72)
        self.page, self.root, self.exit_code, self.unknown = page, root, None, {}
        self.mapped = set()
        self.next = 0x7000000000
        self.brk = self.brk_start = 0x5000000000
        self.uc.reg_write(A.UC_ARM64_REG_CPACR_EL1, 3 << 20)
        self.uc.hook_add(UC_HOOK_INTR, self.interrupt)

    def up(self, n):
        return (n + self.page - 1) & -self.page

    def runs(self, start, size, present):
        """Contiguous page runs in the range that are (or are not) mapped."""
        first = None
        end = self.up(start + size)
        for at in range(start & -self.page, end, self.page):
            if (at in self.mapped) == present:
                first = at if first is None else first
            elif first is not None:
                yield first, at - first
                first = None
        if first is not None:
            yield first, end - first

    def map(self, start, size):
        for at, length in list(self.runs(start, size, False)):
            self.uc.mem_map(at, length, UC_PROT_ALL)
            self.mapped.update(range(at, at + length, self.page))

    def unmap(self, start, size):
        for at, length in list(self.runs(start, size, True)):
            self.uc.mem_unmap(at, length)
            self.mapped.difference_update(range(at, at + length, self.page))

    def string(self, at):
        out = bytearray()
        while (c := self.uc.mem_read(at, 1)[0]):
            out.append(c)
            at += 1
        return out.decode()

    def host_path(self, path):
        inside = self.root + path if self.root else path
        return inside if os.path.exists(inside) else path

    def load(self, path, base):
        data = open(path, "rb").read()
        if data[:6] != b"\x7fELF\x02\x01" or struct.unpack_from("<H", data, 18)[0] != 183:
            raise SystemExit(f"{path} is not an arm64 ELF file")
        etype = struct.unpack_from("<H", data, 16)[0]
        entry, phoff = struct.unpack_from("<QQ", data, 24)
        size, count = struct.unpack_from("<HH", data, 54)
        base = base if etype == 3 else 0
        interp, phdr = None, 0
        for i in range(count):
            kind, _, offset, vaddr, _, filesz, memsz, _ = struct.unpack_from("<IIQQQQQQ", data, phoff + i * size)
            if kind == 1:
                self.map(base + vaddr, memsz)
                self.uc.mem_write(base + vaddr, data[offset:offset + filesz])
                if offset <= phoff < offset + filesz:
                    phdr = base + vaddr + phoff - offset
            elif kind == 3:
                interp = data[offset:offset + filesz].rstrip(b"\0").decode()
        return base, base + entry, phdr, size, count, interp

    def start(self, argv):
        base, entry, phdr, phent, phnum, interp = self.load(argv[0], 0x400000000)
        ibase, pc = 0, entry
        if interp:
            ibase, pc, *_ = self.load(self.host_path(interp), 0x600000000)
        top, size = 0x7F0000000000, 8 << 20
        self.map(top - size, size)
        at = top - 64
        self.uc.mem_write(at, os.urandom(16))
        random = at
        pointers = []
        for text in argv + ["LANG=C"]:
            raw = text.encode() + b"\0"
            at -= len(raw)
            self.uc.mem_write(at, raw)
            pointers.append(at)
        aux = [3, phdr, 4, phent, 5, phnum, 6, self.page, 7, ibase, 9, entry, 11, 0, 12, 0, 13, 0, 14, 0,
               16, 0x3, 17, 100, 23, 0, 25, random, 0, 0]  # HWCAP: FP and ASIMD only, the ARMv8.0 baseline.
        words = [len(argv), *pointers[:-1], 0, pointers[-1], 0, *aux]
        sp = (at - 8 * len(words)) & -16
        self.uc.mem_write(sp, struct.pack(f"<{len(words)}Q", *words))
        self.uc.reg_write(A.UC_ARM64_REG_SP, sp)
        try:
            self.uc.emu_start(pc, 0)
        except UcError as error:
            at = self.uc.reg_read(A.UC_ARM64_REG_PC)
            print(f"emulation stopped at {at:#x}: {error}", file=sys.stderr)
            return 125
        return self.exit_code

    def interrupt(self, uc, number, _):
        if number != 2:
            print(f"CPU exception {number} at {uc.reg_read(A.UC_ARM64_REG_PC):#x}", file=sys.stderr)
            self.exit_code = 132
            return uc.emu_stop()
        call = uc.reg_read(A.UC_ARM64_REG_X8)
        args = [uc.reg_read(A.UC_ARM64_REG_X0 + i) for i in range(6)]
        handler = getattr(self, f"sys_{call}", None)
        try:
            result = handler(*args) if handler else None
        except OSError as error:
            result = -error.errno
        if result is None:
            self.unknown[call] = self.unknown.get(call, 0) + 1
            result = -ENOSYS
        uc.reg_write(A.UC_ARM64_REG_X0, result & (2**64 - 1))

    def write(self, fd, data):
        return os.write(fd, bytes(data))

    def stat_bytes(self, s):
        return struct.pack("<QQIIIIQQqiiqQQQQQQII", s.st_dev, s.st_ino, s.st_mode, s.st_nlink, 0, 0, 0, 0,
                           s.st_size, 4096, 0, s.st_blocks, int(s.st_atime), 0, int(s.st_mtime), 0, int(s.st_ctime), 0, 0, 0)

    # Numbers are the generic Linux table used by arm64.
    def sys_56(self, _d, path, flags, _m, *_):  # openat, read-only
        if flags & 3:
            return -EINVAL
        return os.open(self.host_path(self.string(path)), os.O_RDONLY)

    def sys_57(self, fd, *_):
        if fd > 2:
            os.close(fd)
        return 0

    def sys_62(self, fd, offset, whence, *_):
        return os.lseek(fd, offset - (1 << 64) if offset >> 63 else offset, whence)

    def sys_63(self, fd, buffer, count, *_):
        data = os.read(fd, count)
        self.uc.mem_write(buffer, data)
        return len(data)

    def sys_67(self, fd, buffer, count, offset, *_):
        data = os.pread(fd, count, offset)
        self.uc.mem_write(buffer, data)
        return len(data)

    def sys_64(self, fd, buffer, count, *_):
        return self.write(fd, self.uc.mem_read(buffer, count)) if fd in (1, 2) else -EBADF

    def sys_66(self, fd, vectors, count, *_):
        total = 0
        for i in range(count):
            base, size = struct.unpack("<QQ", self.uc.mem_read(vectors + 16 * i, 16))
            if size:
                total += self.sys_64(fd, base, size)
        return total

    def sys_79(self, dfd, path, out, _f, *_):  # newfstatat
        name = self.string(path)
        info = os.stat(self.host_path(name)) if name else os.fstat(dfd)
        self.uc.mem_write(out, self.stat_bytes(info))
        return 0

    def sys_80(self, fd, out, *_):
        self.uc.mem_write(out, self.stat_bytes(os.fstat(fd)))
        return 0

    def sys_93(self, code, *_):
        self.exit_code = code & 255
        self.uc.emu_stop()
        return 0

    sys_94 = sys_93

    def sys_113(self, clock, out, *_):
        now = time.time_ns() if clock in (0, 5) else time.monotonic_ns()
        self.uc.mem_write(out, struct.pack("<QQ", now // 10**9, now % 10**9))
        return 0

    def sys_160(self, out, *_):  # uname
        fields = [b"Linux", b"emulated", b"5.10.0", b"#1", b"aarch64", b""]
        self.uc.mem_write(out, b"".join(f.ljust(65, b"\0") for f in fields))
        return 0

    def sys_214(self, target, *_):
        if target >= self.brk_start:
            self.map(self.brk, max(0, target - self.brk))
            self.brk = target
        return self.brk

    def sys_222(self, hint, size, _prot, flags, fd, offset):
        if size == 0 or offset % self.page:
            return -EINVAL
        fixed = flags & 0x10
        if fixed and hint % self.page:
            return -EINVAL
        at = hint
        if not fixed:
            at, self.next = self.next, self.next + self.up(size) + self.page
        for start, length in list(self.runs(at, size, True)):
            self.uc.mem_write(start, bytes(length))  # MAP_FIXED over live pages
        self.map(at, size)
        if not flags & 0x20:
            self.uc.mem_write(at, os.pread(fd, size, offset))
        return at

    def sys_215(self, at, size, *_):
        self.unmap(at, size)
        return 0

    def sys_216(self, at, old, new, flags, *_):  # mremap
        if self.up(new) <= self.up(old):
            self.unmap(at + self.up(new), self.up(old) - self.up(new))
            return at
        if not flags & 1:
            return -ENOMEM
        data = bytes(self.uc.mem_read(at, old))
        moved = self.sys_222(0, new, 3, 0x22, 0, 0)
        self.uc.mem_write(moved, data)
        self.unmap(at, old)
        return moved

    def sys_226(self, at, _size, _prot, *_):  # mprotect: alignment is what differs by page size
        return -EINVAL if at % self.page else 0

    def sys_278(self, out, count, *_):
        self.uc.mem_write(out, os.urandom(count))
        return count

    def sys_29(self, *_):
        return -ENOTTY

    def sys_96(self, *_):
        return 4242

    sys_172 = sys_178 = sys_96

    def zero(self, *_):
        return 0

    # exit-robust list, futex wake, sigaction, sigprocmask, madvise, prlimit, close-range style no-ops
    sys_99 = sys_98 = sys_134 = sys_135 = sys_233 = zero

    def sys_123(self, _pid, size, mask, *_):  # sched_getaffinity: one CPU
        self.uc.mem_write(mask, b"\1" + bytes(min(size, 8) - 1))
        return min(size, 8)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--page", type=int, default=4096, choices=(4096, 16384, 65536))
    parser.add_argument("--root", default="")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    machine = Machine(options.page, options.root)
    code = machine.start(options.command)
    if machine.unknown:
        print(f"unimplemented syscalls (number: count): {machine.unknown}", file=sys.stderr)
    sys.exit(code)
