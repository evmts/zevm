"""Add Linux per-thread CPU accounting to a disposable copy of the pinned Guillotine block benchmark."""
from pathlib import Path
p = Path("src/jit/compiler.zig")
s = p.read_text()
needle = "fn buildX86_64(code: []const u8, an: *analysis.Analysis, cg: *x86_64_codegen.Codegen) AssembleError!?Built {"
assert s.count(needle) == 1
s = s.replace(needle, '''extern "c" fn zevmBenchRecordCodegen(ns: u64) void;

fn compilerCpu() u64 {
    const stamp = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .cpu_thread);
    return @intCast(@max(stamp.nanoseconds, 0));
}

''' + needle + '''
    const compiler_start = compilerCpu();
    defer zevmBenchRecordCodegen(compilerCpu() - compiler_start);
''')
p.write_text(s)
p = Path("bench/blocks/main.zig")
s = p.read_text()
needle = "pub fn cpuNs(io: std.Io) u64 {"
assert s.count(needle) == 1
s = s.replace(needle, '''var codegen_cpu = std.atomic.Value(u64).init(0);
var codegen_calls = std.atomic.Value(u64).init(0);
export fn zevmBenchRecordCodegen(ns: u64) void {
    _ = codegen_cpu.fetchAdd(ns, .monotonic);
    _ = codegen_calls.fetchAdd(1, .monotonic);
}

''' + needle)
needle = "    const split_idx = bundle.blocks.len / 2;"
assert s.count(needle)==1
s = s.replace(needle,'''    if (comptime @TypeOf(vm.*).JitBridge != void) {
        if (vm.jit_bridge.cache) |*cache| cache.waitIdle();
    }
    const before_codegen = codegen_cpu.load(.monotonic);
    const before_calls = codegen_calls.load(.monotonic);
''' + needle)
needle = '    const t_end = nowNs(io);\n    const elapsed_ns = t_end -| t0;'
assert s.count(needle) == 1
s=s.replace(needle, '''    if (comptime @TypeOf(vm.*).JitBridge != void) {
        if (vm.jit_bridge.cache) |*cache| cache.waitIdle();
    }
''' + needle + '''
    const process_cpu = cpuNs(io) -| cpu0;
    try stderr.interface.print("ZEVM_CPU_PASS {d} {d} {d} {d}\\n", .{elapsed_ns, process_cpu, codegen_cpu.load(.monotonic) - before_codegen, codegen_calls.load(.monotonic) - before_calls});
    try stderr.interface.flush();
''').replace('.cpu_ns = cpuNs(io) -| cpu0,','.cpu_ns = process_cpu,')
p.write_text(s)
