# VibeLang Zig pilot for zevm

The [manifest](../vibelang-zig.json) describes 4 regions on [the baseline](https://github.com/evmts/zevm/tree/bcc90c63414968bef9b3086daf9df37a6ba8ae1e). Each declaration expands into the existing Zig at the specified lines. This is an opt-in experiment. The ordinary build still uses the tracked Zig directly.

## Reproduce

Use Python 3.9+ and a checkout of [VibeLang Zig at 41eb0f7f](https://github.com/smithersai/vibelang-zig/tree/41eb0f7f1dfc2427eae6dc1be5583203c5cd0396). Access to the toolkit is required. Set `KIT` to that checkout and run these commands at the root of this project.

```sh
export PYTHONPATH="$KIT"
python3 -m vibelang_zig check vibelang-zig.json
python3 -m vibelang_zig recover vibelang-zig.json
python3 -m vibelang_zig render vibelang-zig.json src/telemetry.zig | cmp - src/telemetry.zig
(cd "$KIT" && npm ci --ignore-scripts)
python3 -m vibelang_zig measure vibelang-zig.json | node "$KIT/count.cjs"
```

## Evidence

- `src/telemetry.zig` passed Zig 0.15.2 `ast-check`.
- `src/metrics_render.zig` passed Zig 0.17.1 `ast-check`.

Both forward and reverse passes reproduced the sampled code byte for byte. A repeat pass gave the same declarations. The checks cover syntax and generation. Run the normal project tests before switching a build to generated code.

| o200k_base tokens | Raw | Without source comments |
| --- | ---: | ---: |
| Original regions | 1189 | 1189 |
| Unique declaration files | 154 | 154 |
| Project manifest | 308 | 308 |

The authored input including the manifest uses **727 fewer tokens**. Counts use js-tiktoken 1.0.21. They exclude these notes, tooling, prompts and generated output. Checking both representations into this branch increases repository size.

## Checks and next test

- Forms with uniqueness checks — stage, span.
- Reference checks — span.name→stage.

Use distinct durations for all 16 stages and verify both saturated accumulation and seconds output. Check that nested stages are never summed twice.

To roll back the experiment, remove `vibelang-zig.json` and this pilot directory. No project build changes are needed.
