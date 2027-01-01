// Makes the Windows x64 addon load in any process that exports Node-API, on a
// Windows install without the Visual C++ redistributable.
//
//   node graft.mjs inspect <zevm.node>
//   node graft.mjs graft <zevm.node> <output.node> [--crt-only]
//
// `graft` needs clang and lld-link; it runs on Linux, macOS, or Windows.
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { Pe } from "./pe.mjs";

const here = dirname(fileURLToPath(import.meta.url));

// Windows 10 and 11 (Node 22's minimum) ship these inside the operating system.
const IN_BOX = /^(kernel32|ntdll|ws2_32|crypt32|advapi32|bcrypt|bcryptprimitives|userenv|dbghelp|user32|api-ms-win-(crt|core)-[a-z0-9-]+)\.dll$/i;
// The same functions, exported by the Universal C Runtime API sets.
const CRT = "api-ms-win-crt-private-l1-1-0.dll";
const VCRUNTIME = {
  __CxxFrameHandler3: CRT, memchr: CRT, memcmp: CRT, memcpy: CRT, memmove: CRT,
  memset: "api-ms-win-crt-string-l1-1-0.dll",
};
const HOST = /^node\.exe$/i;

export function inspect(bytes) {
  const pe = new Pe(bytes);
  const problems = [];
  for (const { dll } of pe.imports()) {
    if (/\.exe$/i.test(dll)) problems.push(`loads only when the running program is named ${dll}`);
    else if (!IN_BOX.test(dll)) problems.push(`needs ${dll}, which Windows does not include`);
  }
  if (!pe.exports().napi_register_module_v1) problems.push("exports no napi_register_module_v1");
  return problems;
}

function buildShim(rva) {
  const dir = mkdtempSync(join(process.env.TMPDIR || process.env.TEMP || ".", "zevm-graft-"));
  const obj = join(dir, "host_bind.obj"), dll = join(dir, "host_bind.dll");
  execFileSync("clang", ["--target=x86_64-pc-windows-msvc", "-c", "-O2", "-Wall", "-Wextra", "-Werror", "-ffreestanding", "-fasynchronous-unwind-tables",
    "-fno-stack-protector", "-mno-stack-arg-probe", join(here, "host_bind.c"), "-o", obj], { stdio: "inherit" });
  execFileSync("lld-link", ["/dll", "/noentry", "/nodefaultlib", "/merge:.rdata=.text", "/Brepro", `/out:${dll}`, obj], { stdio: "inherit" });
  const shim = new Pe(readFileSync(dll));
  if (shim.imports().length) throw new Error("host_bind.c must not import anything");
  if (shim.sections.some((s) => s.name === ".reloc")) throw new Error("host_bind.c must be position independent");
  return { shim, delta: rva - shim.sections[0].rva };
}

export function graft(input, { crtOnly = false } = {}) {
  let pe = new Pe(Buffer.from(input));
  const imports = pe.imports();
  const host = imports.find((entry) => HOST.test(entry.dll));
  const init = pe.exports().napi_register_module_v1;
  if (!init) throw new Error("not a Node-API addon: exports no napi_register_module_v1");
  if (!host) throw new Error("addon does not import node.exe: already grafted?");
  if (pe.directory(4).rva) throw new Error("addon is signed: graft before signing");
  if (pe.bytes.readUInt16LE(pe.optional + 70) & 0x4000) throw new Error("addon uses Control Flow Guard, which this tool does not extend");
  const foreign = host.entries.filter((entry) => !/^(napi|node_api)_/.test(entry.name));
  if (foreign.length) throw new Error(`addon needs more than Node-API: ${foreign.map((e) => e.name).join(", ")}`);
  const slotOf = (name) => {
    const slot = imports.flatMap((m) => (/^kernel32\.dll$/i.test(m.dll) ? m.entries : [])).find((e) => e.name === name)?.slot;
    if (!slot) throw new Error(`addon does not import ${name}`);
    return slot;
  };

  const added = [];
  let next = pe.imageEnd;
  const place = (section) => {
    added.push({ rva: next, ...section });
    next = Math.ceil(((section.rva ?? next) + Math.max(section.size, 1)) / pe.sectionAlignment) * pe.sectionAlignment;
  };

  let unwind = Buffer.alloc(0), entry;
  if (!crtOnly) {
    const { shim, delta } = buildShim(next);
    const { zevm_host_cfg: cfg, zevm_host_init: start } = shim.exports();
    [cfg.rva + delta, slotOf("GetModuleHandleW"), slotOf("GetProcAddress"), init.rva, host.thunk, host.lookup, host.entries.length]
      .forEach((value, i) => shim.bytes.writeUInt32LE(value, shim.offset(cfg.rva + i * 4)));
    entry = start.rva + delta;
    // Functions keep their stack-unwind records, so crash dumps stay readable.
    const { rva, size } = shim.directory(3);
    if (!size) throw new Error("host_bind.c compiled without unwind records");
    unwind = Buffer.from(shim.slice(rva, size));
    for (let i = 0; i < size; i += 4) unwind.writeUInt32LE(unwind.readUInt32LE(i) + delta, i);
    for (const s of shim.sections.filter((s) => s.name !== ".pdata")) {
      const raw = shim.bytes.subarray(s.raw, s.raw + Math.min(s.rawSize, s.size));
      place({ name: s.name === ".text" ? ".zhost" : ".zhostd", rva: s.rva + delta, size: s.size, data: raw, flags: s.flags });
    }
  }

  // Tables: the import list without node.exe and VCRUNTIME140, then .pdata.
  // Import slots stay where they are, so no addon code changes.
  const runs = [];
  for (const module of imports) {
    if (module === host && !crtOnly) continue;
    if (!/^vcruntime140\.dll$/i.test(module.dll)) { runs.push(module); continue; }
    for (const item of module.entries) {
      const dll = VCRUNTIME[item.name];
      if (!dll) throw new Error(`no in-box replacement for VCRUNTIME140 ${item.name}`);
      if (runs.at(-1)?.dll === dll && runs.at(-1).moved) runs.at(-1).entries.push(item);
      else runs.push({ dll, moved: true, thunk: item.slot, entries: [item] });
    }
  }
  const tables = next;
  const moved = runs.filter((run) => run.moved);
  let cursor = (runs.length + 1) * 20;
  const importSize = cursor;
  cursor = Math.ceil(cursor / 8) * 8;
  for (const run of moved) { run.lookup = tables + cursor; cursor += (run.entries.length + 1) * 8; }
  for (const run of moved) { run.nameRva = tables + cursor; cursor += run.dll.length + 1; }
  cursor = Math.ceil(cursor / 4) * 4;
  const old = pe.directory(3);
  const unwindAt = cursor;
  const data = Buffer.alloc(cursor + (unwind.length ? old.size + unwind.length : 0));
  runs.forEach((run, i) => [run.lookup, 0, 0, run.nameRva, run.thunk].forEach((v, j) => data.writeUInt32LE(v, i * 20 + j * 4)));
  for (const run of moved) {
    run.entries.forEach((item, i) => data.writeBigUInt64LE(item.value, run.lookup - tables + i * 8));
    data.write(run.dll, run.nameRva - tables, "latin1");
  }
  if (unwind.length) { pe.slice(old.rva, old.size).copy(data, unwindAt); unwind.copy(data, unwindAt + old.size); }
  place({ name: ".zhostr", size: data.length, data, flags: 0x40000040 });

  pe = pe.append(added);
  pe.setDirectory(1, tables, importSize);
  if (unwind.length) pe.setDirectory(3, tables + unwindAt, old.size + unwind.length);
  if (entry) pe.bytes.writeUInt32LE(entry, init.at);
  return pe.bytes;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [command, source, output, flag] = process.argv.slice(2);
  if (command === "inspect" && source) {
    const problems = inspect(readFileSync(source));
    for (const problem of problems) console.error(`${source}: ${problem}`);
    if (!problems.length) console.log(`${source}: loads in any Node-API host on stock Windows 10 or 11`);
    process.exitCode = problems.length ? 1 : 0;
  } else if (command === "graft" && source && output) {
    if (existsSync(output) && resolve(output) === resolve(source)) throw new Error("write the grafted addon to a new file");
    const result = graft(readFileSync(source), { crtOnly: flag === "--crt-only" });
    writeFileSync(output, result);
    console.log(`${output}: ${result.length} bytes`);
  } else {
    console.error("usage: node graft.mjs inspect <addon> | graft <addon> <output> [--crt-only]");
    process.exitCode = 2;
  }
}
