# PORT-4299: one Windows x64 addon for every JavaScript host

`@evmts/zevm-win32-x64-msvc` 0.2.0 loads in one situation: the program is named `node.exe` and the PC has the Visual C++ redistributable. This experiment rewrites the published addon so it loads in Node.js, Electron, Bun, Deno, and single-file `.exe` apps on Windows without that redistributable.

## Cause

| Import in the published addon | Effect |
| --- | --- |
| `node.exe`, bound at load time | Windows looks for a module with that exact name. In `electron.exe`, `deno.exe`, or a packaged `my-app.exe` it finds none, and the load fails. If `node.exe` is on `PATH`, Windows maps a second, uninitialised copy, and the first Node-API call can crash the program. |
| `VCRUNTIME140.dll` | Windows does not include it, and Node.js, Electron, Bun, and Deno do not import it. |

## Change

`graft.mjs` edits the built addon. The addon's own code is unchanged.

- `host_bind.c` runs when the host registers the addon. It finds the Node-API functions in the running program and writes them into the import slots the addon already uses. It never loads another module, and it throws if a function is missing.
- The six VC runtime functions come from the `api-ms-win-crt-*` libraries in Windows 10 and 11.

## Run

Requires Node.js 22 or newer, `clang`, and `lld-link`. The graft step runs on any operating system.

```sh
npm pack @evmts/zevm-win32-x64-msvc@0.2.0 && tar xzf evmts-zevm-win32-x64-msvc-0.2.0.tgz
node graft.mjs inspect package/zevm.node          # exits 1 and lists the two problems
node graft.mjs graft package/zevm.node zevm.node
node graft.mjs inspect zevm.node                  # exits 0
```

Test and compare on a Windows x64 PC (PowerShell, one line each):

```powershell
$env:ZEVM_ADDON="package\zevm.node"; $env:ZEVM_HOST=(Get-Command node).Source; node --test test.mjs
node hosts.mjs --rounds 9 --json results.json --host node=C:\path\node.exe --host renamed=C:\path\myapp.exe --host electron=C:\path\electron.exe --host bun=C:\path\bun.exe --host deno=C:\path\deno.exe --addon published=package\zevm.node --addon grafted=zevm.node
```

Run it twice: once with `node.exe` on `PATH`, and once in Windows Sandbox, which has no Visual C++ redistributable. On Linux, add `--runner /path/to/wine64` (and set `ZEVM_RUNNER` for the tests). `WINEDLLOVERRIDES="vcruntime140="` hides Wine's copy of the redistributable.

Every row checks results against values computed separately in JavaScript, then prints a digest. All working hosts must print the same digest.

## Single-file app

Put the grafted `zevm.node` next to `demo.cjs`, then either:

```sh
bun build --compile --target=bun-windows-x64 demo.cjs --outfile zevm-demo.exe
```

or use Node.js [single executable applications](https://nodejs.org/api/single-executable-applications.html) with `{"main":"demo.cjs","output":"sea.blob","assets":{"zevm.node":"zevm.node"}}`.

## Limits

- Results so far come from Wine 9.0, not Windows. Wine reproduces the import rules, but its timings are not Windows timings.
- Electron ran in its Node mode (`ELECTRON_RUN_AS_NODE=1`), not from a window.
- The tool accepts x64 only, and refuses signed addons and addons built with Control Flow Guard. Sign after grafting.
- The addon still needs a host that allows native addons. Where policy blocks them, `zevm.wasm` is the alternative, without the Engine API or background mining.
