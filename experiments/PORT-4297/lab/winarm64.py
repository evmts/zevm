"""Runs a win32-arm64 Node-API addon's real machine code on Linux, without Windows.

It models three things: the loader's import resolution for a described machine, the small
part of Win32 the addon calls, and Node-API. CPU instructions run in Unicorn (QEMU). It is
a functional check: wall-clock numbers from it say nothing about Windows hardware.
"""
import os
import pathlib
import struct
import time

from unicorn import UC_ARCH_ARM64, UC_HOOK_CODE, UC_HOOK_MEM_INVALID, UC_MODE_ARM, UC_PROT_ALL, Uc, UcError
from unicorn.arm64_const import (UC_ARM64_REG_CPACR_EL1, UC_ARM64_REG_D0, UC_ARM64_REG_LR, UC_ARM64_REG_PC,
                                 UC_ARM64_REG_SP, UC_ARM64_REG_X0, UC_ARM64_REG_X18)

# DLLs that are part of every Windows 11 on Arm install. VCRUNTIME140.dll is not one of
# them: it comes with the Visual C++ Redistributable.
INBOX = {"kernel32.dll", "ntdll.dll", "ws2_32.dll", "crypt32.dll", "advapi32.dll", "ucrtbase.dll"}
MOD_NOT_FOUND, PROC_NOT_FOUND, DLL_INIT_FAILED = 126, 127, 1114
IMAGE, STUBS, STACK, TEB, ARENA = 0x7FF812340000, 0x7FF700000000, 0x10000000, 0x20000000, 0x100000000
STACK_SIZE, ARENA_SIZE = 8 << 20, 2 << 30
UNDEFINED = object()


class LoadError(Exception):
    def __init__(self, code, detail):
        super().__init__(f"Win32 error {code}: {detail}")
        self.code = code


class JsError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


class Pe:
    def __init__(self, data):
        self.data = data
        pe = self.u32(0x3C)
        self.opt = pe + 24
        assert data[pe:pe + 4] == b"PE\0\0" and self.u16(pe + 4) == 0xAA64, "not an ARM64 PE image"
        table = self.opt + self.u16(pe + 20)
        self.sections = [struct.unpack_from("<IIII", data, table + i * 40 + 8) for i in range(self.u16(pe + 6))]
        self.base, self.entry, self.size = self.u64(self.opt + 24), self.u32(self.opt + 16), self.u32(self.opt + 56)

    def u16(self, at): return struct.unpack_from("<H", self.data, at)[0]
    def u32(self, at): return struct.unpack_from("<I", self.data, at)[0]
    def u64(self, at): return struct.unpack_from("<Q", self.data, at)[0]
    def dir(self, i): return struct.unpack_from("<II", self.data, self.opt + 112 + i * 8)

    def off(self, rva):
        for _, start, raw_size, raw in self.sections:
            if start <= rva < start + raw_size:
                return raw + rva - start
        raise ValueError(f"unmapped RVA {rva:#x}")

    def text(self, rva):
        at = self.off(rva)
        return self.data[at:self.data.index(b"\0", at)].decode("latin1")

    def exports(self):
        rva, _ = self.dir(0)
        if not rva:
            return {}
        at = self.off(rva)
        funcs, names, ords = (self.off(self.u32(at + o)) for o in (28, 32, 36))
        return {self.text(self.u32(names + i * 4)): self.u32(funcs + 4 * self.u16(ords + i * 2))
                for i in range(self.u32(at + 24))}

    def imports(self):
        at = self.off(self.dir(1)[0])
        while self.u32(at + 12):
            iat = self.u32(at + 16)
            lookup, i, symbols = self.off(self.u32(at) or iat), 0, []
            while v := self.u64(lookup + i * 8):
                symbols.append((f"#{v & 0xFFFF}" if v >> 63 else self.text(v + 2), iat + i * 8))
                i += 1
            yield self.text(self.u32(at + 12)), symbols
            at += 20

    def relocations(self):
        rva, size = self.dir(5)
        at = self.off(rva) if rva else 0
        end = at + size
        while at < end:
            page, length = self.u32(at), self.u32(at + 4)
            for i in range(8, length, 2):
                entry = self.u16(at + i)
                if entry >> 12 == 10:
                    yield page + (entry & 0xFFF)
                else:
                    assert entry >> 12 == 0, "unsupported relocation"
            at += length


class External:
    def __init__(self, pointer): self.pointer, self.tag = pointer, None


class Process:
    """One process on one described machine. `host_exports` are the host exe's real exports."""

    def __init__(self, host="node.exe", host_exports=(), redist=False, answers_node_exe=False):
        self.host, self.host_exports = host.lower(), set(host_exports)
        # Bun redirects "node.exe" imports to itself; other renamed hosts do not.
        self.host_names = {self.host} | ({"node.exe"} if answers_node_exe else set())
        self.inbox = INBOX | ({"vcruntime140.dll"} if redist else set())
        self.uc = uc = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        uc.reg_write(UC_ARM64_REG_CPACR_EL1, 3 << 20)  # enable FP/SIMD
        for at, size in ((STUBS, 1 << 16), (STACK, STACK_SIZE), (TEB, 1 << 16), (ARENA, ARENA_SIZE)):
            uc.mem_map(at, size, UC_PROT_ALL)
        uc.mem_write(STUBS, struct.pack("<I", 0xD65F03C0) * (1 << 14))  # every stub is `ret`
        peb = TEB + 0x8000
        self.write(TEB + 0x08, struct.pack("<QQ", STACK + STACK_SIZE, STACK))  # StackBase, StackLimit
        self.write(TEB + 0x30, struct.pack("<Q", TEB))
        self.write(TEB + 0x58, struct.pack("<Q", TEB + 0x4000))  # ThreadLocalStoragePointer
        self.write(TEB + 0x60, struct.pack("<Q", peb))
        self.write(peb + 0x20, struct.pack("<Q", peb + 0x1000))  # ProcessParameters
        self.write(peb + 0x30, struct.pack("<Q", 0x5150))  # ProcessHeap
        self.write(peb + 0x1000 + 0x20, struct.pack("<QQQ", 0x10, 0x11, 0x12))  # stdin, stdout, stderr
        self.write(peb + 0xB8, struct.pack("<I", 4))  # NumberOfProcessors
        uc.reg_write(UC_ARM64_REG_X18, TEB)
        self.brk, self.stubs, self.stub_names, self.sp = ARENA, {}, [], STACK + STACK_SIZE - 4096
        self.exports, self.values, self.pending, self.args, self.work, self.refs = {}, [None], None, [], {}, {}
        self.output, self.failure, self.last_error, self.calls = b"", None, 0, 0
        self.stop = self.stub("lab", "stop")
        uc.hook_add(UC_HOOK_CODE, self._on_stub, begin=STUBS, end=STUBS + (1 << 16) - 1)
        uc.hook_add(UC_HOOK_MEM_INVALID, self._on_fault)

    # -- memory -------------------------------------------------------------
    def write(self, at, data): self.uc.mem_write(at, bytes(data))
    def read(self, at, n): return bytes(self.uc.mem_read(at, n))
    def u64(self, at): return struct.unpack("<Q", self.read(at, 8))[0]
    def put(self, at, value):
        if at: self.write(at, struct.pack("<Q", value & (1 << 64) - 1))

    def cstr(self, at):
        out = b""
        while b"\0" not in out:
            out += self.read(at + len(out), 64)
        return out.split(b"\0")[0]

    def alloc(self, size, alignment=16):
        at = -(-(self.brk + 16) // alignment) * alignment
        self.brk = at + size
        if self.brk > ARENA + ARENA_SIZE: raise MemoryError("lab arena exhausted")
        self.put(at - 16, size)
        return at

    # -- calls --------------------------------------------------------------
    def stub(self, dll, name):
        key = (dll, name)
        if key not in self.stubs:
            self.stubs[key] = STUBS + 4 * len(self.stub_names)
            self.stub_names.append(key)
        return self.stubs[key]

    def call(self, address, *args):
        """Calls guest code. Nested calls (async work, finalizers) are fine."""
        saved = self.uc.context_save()
        self.sp -= 1 << 16
        self.uc.reg_write(UC_ARM64_REG_SP, self.sp)
        for i, a in enumerate(args): self.uc.reg_write(UC_ARM64_REG_X0 + i, a)
        self.uc.reg_write(UC_ARM64_REG_LR, self.stop)
        try:
            self.uc.emu_start(address, self.stop)
        except UcError as error:
            raise RuntimeError(f"guest fault: {error}; {self.failure or ''} "
                               f"pc={self.uc.reg_read(UC_ARM64_REG_PC) - IMAGE:#x}") from None
        finally:
            self.sp += 1 << 16
        if self.failure: raise RuntimeError(self.failure)
        result = self.uc.reg_read(UC_ARM64_REG_X0)
        self.uc.context_restore(saved)
        return result

    def _on_fault(self, uc, _access, address, _size, _value, _user):
        self.failure = f"invalid access at {address:#x}"
        return False

    def _on_stub(self, uc, address, _size, _user):
        dll, name = self.stub_names[(address - STUBS) // 4]
        if name == "stop": return
        a = [uc.reg_read(UC_ARM64_REG_X0 + i) for i in range(8)]
        self.calls += 1
        try:
            if name.startswith("napi_"):
                result = getattr(self, name)(*a)
                result = 0 if result is None else result
            else:
                handler = WIN32.get(name)
                if handler is None: raise NotImplementedError("not modelled")
                result = handler(self, *a) or 0
            uc.reg_write(UC_ARM64_REG_X0, result & (1 << 64) - 1)
        except Exception as error:  # exceptions cannot cross the emulator's C frames
            self.failure = f"{type(error).__name__} in {dll}!{name}: {error}"
            uc.emu_stop()

    # -- loader -------------------------------------------------------------
    def map_image(self, data):
        pe, uc = Pe(data), self.uc
        uc.mem_map(IMAGE, -(-pe.size // 0x1000) * 0x1000, UC_PROT_ALL)
        for vsize, rva, raw_size, raw in pe.sections:
            self.write(IMAGE + rva, data[raw:raw + min(raw_size, vsize)])
        for rva in pe.relocations():  # always loaded away from its preferred base
            self.put(IMAGE + rva, self.u64(IMAGE + rva) + IMAGE - pe.base)
        return pe

    def load(self, data):
        """LoadLibraryEx + napi_register_module_v1, the way process.dlopen does it."""
        pe = self.map_image(data)
        for dll, symbols in pe.imports():
            name = dll.lower()
            is_host = name in self.host_names
            if not (is_host or name in self.inbox or name.startswith("api-ms-win-")):
                raise LoadError(MOD_NOT_FOUND, f"The specified module could not be found ({dll})")
            for symbol, slot in symbols:
                if is_host and symbol not in self.host_exports:
                    raise LoadError(PROC_NOT_FOUND, f"{dll} does not export {symbol}")
                self.put(IMAGE + slot, self.stub(name, symbol))
        tls, _ = pe.dir(9)
        if tls:
            start, end, index, callbacks = struct.unpack("<QQQQ", self.read(IMAGE + tls, 32))
            block = self.alloc(end - start + 4096, 4096)
            self.write(block, self.read(start, end - start))
            self.put(TEB + 0x4000, block)
            self.write(index, struct.pack("<I", 0))
            while callbacks and (callback := self.u64(callbacks)):
                self.call(callback, IMAGE, 1, 0)
                callbacks += 8
        if not self.call(IMAGE + pe.entry, IMAGE, 1, 0) & 0xFFFFFFFF:
            raise LoadError(DLL_INIT_FAILED, "A dynamic link library (DLL) initialization routine failed")
        self.call(IMAGE + pe.exports()["napi_register_module_v1"], 1, self.handle(self.exports))
        self._raise_pending()
        return self

    # -- Node-API -----------------------------------------------------------
    def handle(self, value):
        self.values.append(value)
        return len(self.values) - 1

    def _raise_pending(self):
        if self.pending is not None:
            error, self.pending = self.pending, None
            raise error

    def js(self, name, *args):
        """Calls an exported JS function, then drains the libuv queue."""
        method, data = self.exports[name]
        self.args.append((args, data))
        mark = len(self.values)
        try:
            result = self.values[self.call(method, 1, len(self.args))]
        finally:
            self.args.pop()
        self._raise_pending()
        while queued := [w for w in self.work.values() if w["queued"]]:
            for work in queued:
                work["queued"] = False
                self.call(work["execute"], 1, work["data"])
                self.call(work["complete"], 1, 0, work["data"])
        if isinstance(result, dict):  # promise
            if "error" in result: raise result["error"]
            result = result["value"]
        del self.values[mark:]
        return None if result is UNDEFINED else result

    def napi_define_properties(self, _env, target, count, props, *_):
        for i in range(count):
            name, _, method, _, _, _, _, data = struct.unpack("<8Q", self.read(props + i * 64, 64))
            self.values[target][self.cstr(name).decode()] = (method, data)

    def napi_get_cb_info(self, _env, info, argc, argv, _this, data, *_):
        args, extra = self.args[info - 1]
        capacity = self.u64(argc) if argc else 0
        for i in range(capacity if argv else 0):
            self.put(argv + i * 8, self.handle(args[i] if i < len(args) else UNDEFINED))
        self.put(argc, len(args))
        self.put(data, extra)

    def napi_typeof(self, _env, value, out, *_):
        v = self.values[value]
        kind = (0 if v is UNDEFINED else 1 if v is None else 2 if isinstance(v, bool) else
                9 if type(v).__name__ == "BigInt" else 3 if isinstance(v, (int, float)) else
                4 if isinstance(v, str) else 8 if isinstance(v, External) else 6)
        self.write(out, struct.pack("<I", kind))

    def napi_get_value_string_utf8(self, _env, value, buf, size, out, *_):
        v = self.values[value]
        if not isinstance(v, str): return 3
        raw = v.encode()
        if buf:
            raw = raw[:max(size - 1, 0)]
            self.write(buf, raw + b"\0")
        self.put(out, len(raw))

    def napi_get_value_double(self, _env, value, out, *_):
        v = self.values[value]
        if not isinstance(v, (int, float)): return 6
        self.write(out, struct.pack("<d", v))

    def napi_get_value_external(self, _env, value, out, *_):
        v = self.values[value]
        if not isinstance(v, External): return 1
        self.put(out, v.pointer)

    def napi_create_string_utf8(self, _env, text, length, out, *_):
        raw = self.cstr(text) if length == (1 << 64) - 1 else self.read(text, length)
        self.put(out, self.handle(raw.decode()))

    def napi_create_int32(self, _env, value, out, *_):
        self.put(out, self.handle((value & 0xFFFFFFFF ^ 0x80000000) - 0x80000000))

    def napi_create_uint32(self, _env, value, out, *_): self.put(out, self.handle(value & 0xFFFFFFFF))
    def napi_get_null(self, _env, out, *_): self.put(out, self.handle(None))
    def napi_get_undefined(self, _env, out, *_): self.put(out, self.handle(UNDEFINED))
    def napi_create_external(self, _env, data, _finalize, _hint, out, *_): self.put(out, self.handle(External(data)))

    def napi_type_tag_object(self, _env, value, tag, *_): self.values[value].tag = self.read(tag, 16)

    def napi_check_object_type_tag(self, _env, value, tag, out, *_):
        self.write(out, bytes([getattr(self.values[value], "tag", None) == self.read(tag, 16)]))

    def napi_throw_error(self, _env, code, message, *_):
        self.pending = JsError(self.cstr(code).decode() if code else None, self.cstr(message).decode())

    napi_throw_type_error = napi_throw_error

    def napi_is_exception_pending(self, _env, out, *_): self.write(out, bytes([self.pending is not None]))

    def napi_get_and_clear_last_exception(self, _env, out, *_):
        self.put(out, self.handle(self.pending if self.pending is not None else UNDEFINED))
        self.pending = None

    def napi_create_error(self, _env, code, message, out, *_):
        self.put(out, self.handle(JsError(self.values[code] if code else None, self.values[message])))

    def napi_create_promise(self, _env, deferred, out, *_):
        promise = {}
        self.put(deferred, self.handle(promise))
        self.put(out, self.handle(promise))

    def napi_resolve_deferred(self, _env, deferred, value, *_): self.values[deferred]["value"] = self.values[value]
    def napi_reject_deferred(self, _env, deferred, value, *_): self.values[deferred]["error"] = self.values[value]

    def napi_create_reference(self, _env, value, _count, out, *_):
        self.refs[len(self.refs) + 1] = self.values[value]
        self.put(out, len(self.refs))

    def napi_delete_reference(self, *_): return 0

    def napi_create_async_work(self, _env, _resource, _name, execute, complete, data, out, *_):
        key = len(self.work) + 1
        self.work[key] = {"execute": execute, "complete": complete, "data": data, "queued": False}
        self.put(out, key)

    def napi_queue_async_work(self, _env, key, *_): self.work[key]["queued"] = True
    def napi_delete_async_work(self, *_): return 0


# -- Win32 ------------------------------------------------------------------
def _realloc(p, _heap, _flags, old, size, *_):
    at = p.alloc(size)
    p.write(at, p.read(old, min(size, p.u64(old - 16))))
    return at


def _calloc(p, n, size, *_): return p.alloc(n * size)


def _allocate_virtual(p, _process, base, _zero, size, *_):
    want = -(-p.u64(size) // 0x1000) * 0x1000
    if not p.u64(base):  # reserve, or reserve and commit; the arena is always committed
        p.put(base, p.alloc(want, 0x10000))
    p.put(size, want)


def _get_module(p, name, *_):
    if not name: return 0x140000000
    raw = b""
    while (c := p.read(name + len(raw), 2)) != b"\0\0": raw += c
    text = raw.decode("utf-16le").lower()
    return 0x140000000 if text == p.host else 0x7FFF00000000 if text in p.inbox else 0


def _get_proc(p, module, name, *_):
    symbol = p.cstr(name).decode()
    if module == 0x140000000:
        return p.stub(p.host, symbol) if symbol in p.host_exports else 0
    return 0  # optional OS probes take their documented "not available" path


def _fill(p, dst, value, n, *_):
    p.write(dst, bytes([value & 255]) * n)
    return dst


def _copy(p, dst, src, n, *_):
    if n: p.write(dst, p.read(src, n))
    return dst


def _compare(p, a, b, n, *_):
    x, y = p.read(a, n), p.read(b, n)
    return (x > y) - (x < y)


def _find(p, at, value, n, *_):
    i = p.read(at, n).find(value & 255)
    return at + i if i >= 0 else 0


def _format(p, _options, buf, size, _format_at, _locale, args, *_):
    """Only what the addon prints: %s and %d."""
    fmt, out, i = p.cstr(_format_at).decode(), "", 0
    while i < len(fmt):
        if fmt[i] == "%":
            value, args, i = p.u64(args), args + 8, i + 1
            out += p.cstr(value).decode() if fmt[i] == "s" else str(value & 0xFFFFFFFF)
        else:
            out += fmt[i]
        i += 1
    if buf and size: p.write(buf, out.encode()[:size - 1] + b"\0")
    return len(out)


def _ok(*_): return 1
def _zero(*_): return 0
def _last_error(p, code, *_): p.last_error = code


def _system_time(p, *_): return (time.time_ns() // 100) + 116444736000000000


def _write_file(p, handle, buf, n, done, _overlapped, *_):
    p.output += p.read(buf, n)  # the addon's own stdout/stderr logging
    if done: p.write(done, struct.pack("<I", n))
    return 1


def _random(p, buf, n, *_):
    p.write(buf, os.urandom(n))
    return 1


WIN32 = {
    "GetModuleHandleW": _get_module, "GetProcAddress": _get_proc, "GetProcessHeap": lambda p, *_: 0x5150,
    "HeapAlloc": lambda p, _h, _f, n, *_: p.alloc(n), "HeapReAlloc": _realloc, "HeapFree": _ok,
    "malloc": lambda p, n, *_: p.alloc(n), "calloc": _calloc, "free": _zero, "_msize": lambda p, at, *_: p.u64(at - 16),
    "NtAllocateVirtualMemory": _allocate_virtual, "NtFreeVirtualMemory": _zero,
    "AcquireSRWLockExclusive": _zero, "ReleaseSRWLockExclusive": _zero, "TryAcquireSRWLockExclusive": _ok,
    "WakeAllConditionVariable": _zero, "WakeConditionVariable": _zero, "WakeByAddressAll": _zero,
    "WakeByAddressSingle": _zero, "RtlWakeAddressAll": _zero,
    "GetCurrentThreadId": lambda p, *_: 42, "GetCurrentProcessId": lambda p, *_: 4242,
    "GetLastError": lambda p, *_: p.last_error, "SetLastError": _last_error, "CloseHandle": _ok, "NtClose": _zero,
    "RtlQueryPerformanceFrequency": lambda p, out, *_: (p.put(out, 10**9), 1)[1],
    "RtlQueryPerformanceCounter": lambda p, out, *_: (p.put(out, time.perf_counter_ns()), 1)[1],
    "RtlGetSystemTimePrecise": _system_time, "IsProcessorFeaturePresent": _zero,
    "GetEnvironmentVariableW": _zero, "GetStdHandle": _zero, "SystemFunction036": _random,
    "WriteFile": _write_file, "GetConsoleMode": _zero,
    "__stdio_common_vsprintf": _format,
    # Present only when the machine profile says the redistributable is installed.
    "memcpy": _copy, "memmove": _copy, "memset": _fill, "memcmp": _compare, "memchr": _find,
    "__CxxFrameHandler3": _ok,
}


def napi_exports(path):
    return sorted(n for n in Pe(pathlib.Path(path).read_bytes()).exports() if n.startswith("napi_"))
