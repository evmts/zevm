# How far the portability experiments got

These are prototypes. On December 25, 2026 the macOS arm64 run used the published `@evmts/zevm@0.2.0` and its matching Darwin arm64 addon.

| Prototype | On this host | Still needs its target environment |
|---|---|---|
| 4066, runnable documentation | 10 passed | Check the release package on each supported platform |
| 4289, export and resume a development network | 12 passed | Repeat across different machines |
| 4292, start from a prepared chain | 10 passed, 1 skipped | FreeBSD x64 |
| 4293, WebAssembly fallback | 8 passed, 1 skipped | Linux arm64 ELF and glibc compatibility |
| 4295, branch a running node | Unverified | Linux x64 copy-on-write host |
| 4297, Windows on Arm loader | 6 passed in open-node.test.mjs | Native Windows on Arm |
| 4299, cross-runtime Windows addon | Unverified | Windows x64 across hosts |

The Linux loader test originally tried to parse a macOS binary as ELF on every host. On non-Linux machines it now requires an explicit explanation, a working portable node and the expected chain ID. The Linux assertions remain intact. Neither this behavior nor a passing simulation on macOS establishes that native loading works on Windows, FreeBSD or Linux.
