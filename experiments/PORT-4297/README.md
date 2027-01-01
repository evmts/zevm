# PORT-4297: ZEVM that starts on any Windows on Arm machine

Target: `npm/platforms/win32-arm64-msvc`. Status: experiment, nothing here is wired into the build.

## The problem

`npm install @evmts/zevm` succeeds on Windows on Arm, but the published 0.2.0 addon has two
load-time dependencies that the install does not provide:

- `VCRUNTIME140.dll`, from the Visual C++ Redistributable. The official arm64 `node.exe` and
  `bun.exe` do not import it, so having a working runtime does not mean having the DLL.
- A process module named `node.exe`. A renamed Node, a single-executable app or another
  Node-API host has a different name.

When either is missing, Windows returns error 126 and the import throws. The package gives no
other way to run, although the parent package already ships a WebAssembly runtime.

## What this adds

1. `bridge/` grafts a small ARM64 runtime into a finished `zevm.node`. The result finds Node-API
   in whichever process loads it and needs no redistributable. It needs clang and lld-link, not a
   Windows SDK, and works on the addon already on npm. The file name, exports and code are unchanged.
2. `loader/open-node.mjs` uses the addon if Windows loads it, and otherwise the WebAssembly runtime.
   It reports which engine runs and why, and refuses to fall back when persistence was requested.
3. `lab/` runs the real ARM64 machine code of a Windows addon on Linux, with a modelled
   loader, Win32 subset and Node-API. It checks behaviour, not speed.

## Try it

Run from this directory, with `$ADDON` a win32-arm64 `zevm.node` and `$APP` a directory that has
`@evmts/zevm` installed. The lab needs `pip install unicorn==2.1.4` and Windows arm64 copies of
`node.exe` (npm `node-win-arm64@22.24.0`) and `bun.exe` (npm `@oven/bun-windows-aarch64@1.5.0`).

```sh
sh bridge/build.sh out
node bridge/bind.mjs "$ADDON" out/bridge.dll out/zevm.node
node test/reference.mjs "$APP" out
python lab/check.py --original "$ADDON" --bound out/zevm.node --bridge out/bridge.dll \
  --node node.exe --bun bun.exe --workload out/requests.jsonl --reference out/responses.json
ZEVM_ADDON="$ADDON" ZEVM_BRIDGE=out/bridge.dll node --test test/bind.test.mjs
ZEVM_APP="$APP" node --test test/open-node.test.mjs
```

## Still to run on Windows 11 on Arm

Nothing here has run on Windows. On a clean arm64 machine with arm64 Node 22, in PowerShell:

```powershell
npm install @evmts/zevm@0.2.0
node bench\bench.mjs --app . --addon bound=out\zevm.node --runs 30
copy (Get-Command node).Source my-app.exe
.\my-app.exe bench\bench.mjs --app . --addon bound=out\zevm.node --runs 30
```

Repeat after installing the arm64 Visual C++ Redistributable, which lets the original addon load
and gives the speed comparison. The report records whether `vcruntime140.dll` is in System32.

## Limits

- The lab assumes `VCRUNTIME140.dll` is absent from a clean install. Other software often installs it.
- Bind before signing. A signed addon is refused.
- The bridge covers the 30 Node-API functions 0.2.0 imports. `bind.mjs` stops with their names if an
  addon needs others (0.1.0 needs `napi_get_value_int32`); add them to `NAPI_FUNCTIONS`.
- The memory routines have not been timed against Microsoft's.
- Linking the C runtime statically and delay-loading `node.exe` in `build.zig` should give the same
  result for both dependencies. It needs a Windows toolchain to build and verify.
