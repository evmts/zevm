"""Instrument the x86-64 code generator in a disposable Linux ZEVM checkout."""
import json
from pathlib import Path

build = Path("build.zig")
source = build.read_text()
start = source.index("fn addZevmCli(")
end = source.index("const BrowserReactorOptions", start)
strip = "            .strip = if (optimize == .ReleaseFast or optimize == .ReleaseSmall) true else null,"
section = source[start:end]
if section.count(strip) != 1:
    raise ValueError("unexpected CLI build definition")
section = section.replace(strip, "            .strip = false,\n            .omit_frame_pointer = false,")
source = source[:start] + section + source[end:]

jit_files = '        if (std.mem.startsWith(u8, entry.path, "jit/"))'
if source.count(jit_files) != 1:
    raise ValueError("expected the Linux x86-64 JIT compatibility patch")
signature = "fn buildX86_64(code: []const u8, an: *analysis.Analysis, cg: *x86_64_codegen.Codegen) AssembleError!?Built {"
clock = """fn benchmarkClockNs(comptime cpu: bool) u64 {
    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(if (cpu) .THREAD_CPUTIME_ID else .MONOTONIC, &ts) != 0)
        @panic("benchmark clock unavailable");
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

"""
measure = r"""
    const wall_start = benchmarkClockNs(false);
    const cpu_start = benchmarkClockNs(true);
    defer {
        const elapsed = benchmarkClockNs(true) - cpu_start;
        const wall_end = benchmarkClockNs(false);
        std.debug.print("ZEVM_BENCH_CODEGEN user_and_kernel_cpu_ns={d} code_bytes={d} tid={d} start_ns={d} end_ns={d}\\n",
            .{ elapsed, code.len, std.os.linux.gettid(), wall_start, wall_end });
    }
"""
measure = measure.replace(r"\\n", r"\n")
compiler = '        if (std.mem.eql(u8, entry.path, "jit/compiler.zig")) {\n'
compiler += f"            cur = std.mem.replaceOwned(u8, b.allocator, cur, {json.dumps(signature)}, {json.dumps(clock + signature + measure)}) "
compiler += 'catch @panic("OOM");\n            changed = true;\n        }\n'
build.write_text(source.replace(jit_files, compiler + jit_files))
