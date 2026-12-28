/**
 * Multi-audience Smithers Cloud homepage declaration for evmts/zevm
 * (https://smithers.sh/evmts/zevm).
 *
 * Projected into `.smithers/home.json` by `//.smithers:home-write` and
 * validated by `//.smithers:home-check`.
 *
 * Audiences:
 * - `maintainer`: Today command center (New branch, Issues/PRs, TODO stack, Runs, Flows, Maintainer surfaces)
 * - `contributor`: Contributor workbench for contributors with a repository role (`contributors: "role"`)
 * - `everyone`: Instant pre-clone product showcase and public coding factory landing page
 *
 * Copy discipline: no HTML, no em dashes, no semicolons, and no `markdown` blocks
 * so the page paints immediately before cloning.
 */
export const home = {
  docs: "https://zevm.sh/docs/llms.txt",
  contributors: "role",
  sections: [
    {
      title: "Today",
      audience: "maintainer",
      blocks: [
        {
          type: "action",
          flow: "branch.new",
          title: "New branch",
          key: "b",
        },
        {
          type: "issues",
          title: "Issues and pull requests",
        },
        {
          type: "stack",
          title: "TODO stack",
        },
        {
          type: "runs",
          title: "Recent factory runs",
        },
        {
          type: "flows",
          title: "Maintainer flows",
        },
        {
          type: "links",
          title: "Maintainer surfaces",
          links: [
            { label: "Factory Dashboard", url: "https://smithers.sh/evmts/zevm/-/factory" },
            { label: "Engineering Wiki", url: "https://smithers.sh/evmts/zevm/-/wiki" },
            { label: "Lighthouse Audit Report", url: "https://zevm.sh/docs/audit/" },
            { label: "Changeset Review Showcase", url: "https://zevm.sh/docs/review/" },
            { label: "Guillotine Review Showcase", url: "https://zevm.sh/docs/review/guillotine/" },
            { label: "Docs Index (llms.txt)", url: "https://zevm.sh/docs/llms.txt" },
            { label: "Cloud MCP Endpoint", url: "https://smithers.sh/evmts/zevm/mcp" },
            { label: "GitHub Actions", url: "https://github.com/evmts/zevm/actions" },
          ],
        },
      ],
    },
    {
      title: "Contribute",
      audience: "contributor",
      blocks: [
        {
          type: "code",
          title: "Local setup, incremental CI, and Lighthouse backpressure",
          language: "sh",
          code: "bash tools/checkout-native.sh\nzig build --fetch\nscripts/smthrs ci '//...'\nnode tools/audit_report.mjs --run\n# Attach your agent via one-time-use Smithers Cloud MCP auth:\nnode tools/sandbox_auth.mjs --mode attach",
        },
        {
          type: "cards",
          title: "How contributions and trust work",
          cards: [
            {
              label: "Untrusted encouraged",
              title: "Run freely on your machine or fork",
              text: "Non-maintainers are encouraged to run tests, fuzzers, and Uphill audits locally. Trunk cache writes and required merge gates stay isolated to controlled sandboxes.",
            },
            {
              label: "Repro first",
              title: "Start with a failing fixture or test",
              text: "Add the smallest failing Zig unit test, execution-apis transcript, or Lean property before changing production code.",
            },
            {
              label: "Lighthouse backpressure",
              title: "Keep every audit score moving up",
              text: "Run uphill and node tools/audit_report.mjs to check safety, style, verification, conformance, docs, and factory hygiene before opening a change.",
            },
            {
              label: "Independent review",
              title: "Review changes before merging",
              text: "Agents interact over https://smithers.sh/evmts/zevm/mcp using one-time-use attach tokens. An independent AI reviewer such as Fable can review changes before an authorized merge.",
            },
          ],
        },
        {
          type: "links",
          title: "Contributor workspace",
          links: [
            { label: "Issues", url: "https://smithers.sh/evmts/zevm/issues" },
            { label: "Pull requests", url: "https://smithers.sh/evmts/zevm/pulls" },
            { label: "Project Wiki", url: "https://smithers.sh/evmts/zevm/-/wiki" },
            { label: "Lighthouse Backpressure Audit", url: "https://zevm.sh/docs/audit/" },
            { label: "Qualification Map", url: "https://github.com/evmts/zevm/tree/main/docs/specs/qualification" },
            { label: "MCP Endpoint", url: "https://smithers.sh/evmts/zevm/mcp" },
          ],
        },
      ],
    },
    {
      audience: "everyone",
      blocks: [
        {
          type: "hero",
          title: "ZEVM",
          tagline: "Zig Ethereum full client and proof-backed light client with Guillotine EVM, FlatDB+PathTrie+LSM storage, 4-layer formal verification, and 116 fuzz targets.",
          text: "Powered by pinned Voltaire cryptography, full Guillotine execution, and a Nethermind-inspired zero-RAM storage engine with C ABI, Node-API, and browser WASM, verified continuously on Smithers Cloud.",
          install: "npm install @evmts/zevm",
          actions: [
            { label: "Read Docs", url: "https://zevm.sh/docs" },
            { label: "Benchmarks", url: "https://zevm.sh/docs/reference/benchmarks/" },
            { label: "Changeset Review", url: "https://zevm.sh/docs/review/" },
            { label: "Backpressure Audit", url: "https://zevm.sh/docs/audit/" },
            { label: "GitHub Mirror", url: "https://github.com/evmts/zevm" },
          ],
          announcement: {
            label: "Full client flat_lsm: 100% Cancun+Prague, 214 Lean + 77 SMT + 28 IR proofs, 116 fuzz targets, 163ms cold restart",
            url: "https://zevm.sh/docs/reference/benchmarks/",
          },
        },
        {
          type: "code",
          title: "Embed ZEVM in Node.js (zero JS EVM)",
          file: "node.mjs",
          language: "js",
          code: "import { NativeNode } from \"@evmts/zevm\"\n\nconst node = new NativeNode({ chain_id: 31337 })\ntry {\n  const chainId = node.rpc(JSON.stringify({\n    jsonrpc: \"2.0\",\n    id: 1,\n    method: \"eth_chainId\",\n    params: []\n  }))\n  console.log(chainId)\n} finally {\n  node.close()\n}",
        },
        {
          type: "stats",
          stats: [
            { value: "100% (37,724)", label: "Cancun + Prague GeneralStateTests" },
            { value: "18,444 / 18,444", label: "External-verify + Hive rpc-compat" },
            { value: "4-Layer Proofs", label: "214 Lean 4 + 77 SMT + 28 LLVM IR" },
            { value: "116 Targets", label: "Fuzz targets + 348k havoc iters" },
            { value: "163 ms Restart", label: "67x faster cold reopen than Nethermind" },
            { value: "11 Platforms", label: "macOS, Linux, FreeBSD, Windows + WASM" },
          ],
        },
        {
          type: "cards",
          title: "Why ZEVM",
          cards: [
            {
              label: "Trusted mode",
              title: "Local dev and fork node",
              text: "Deterministic accounts, snapshots, mining controls, Hardhat console.log capture, ExEx event streams, and rebase forks.",
            },
            {
              label: "Light mode",
              title: "Proof-backed consensus reads",
              text: "Beacon sync-committee BLS verification and MPT state proofs anchored to baked checkpoints for Mainnet, Sepolia, Holesky, and Hoodi.",
            },
            {
              label: "Fusaka & Osaka",
              title: "Modern hardfork coverage",
              text: "EIP-7951 P256VERIFY, EIP-7825 gas cap, EIP-7934 block size cap, EIP-7892 BPO blobs, EIP-7918 reserve, EIP-7594 PeerDAS, and EIP-7910 eth_config.",
            },
            {
              label: "Formal verification",
              title: "4-layer proofs and 116 fuzz targets",
              text: "214 zero-sorry Lean 4 theorems (110k diff-fuzz), 77 Bitwuzla+Z3 SMT proofs with 46 SHA-256 source pins, 28 ReleaseFast LLVM 20 IR proofs, and 348k havoc iterations.",
            },
            {
              label: "Embeddable",
              title: "C ABI, Node-API, and Browser WASM",
              text: "Call one verified Zig engine from C, Rust, Go, Node.js, or browsers through include/zevm.h and @evmts/zevm.",
            },
            {
              label: "Smithers Factory",
              title: "Public backpressure and shared cache",
              text: "Incremental smthrs CI backed by build.smithers.sh, public Lighthouse audit reports, Obsidian wiki, and authenticated MCP.",
            },
          ],
        },
        {
          type: "cards",
          title: "The Tevm Stack & Bindings",
          cards: [
            {
              label: "npm",
              title: "@evmts/zevm",
              text: "Prebuilt native N-API addons for 11 targets plus browser WASM backend with zero JavaScript EVM dependencies.",
              url: "https://www.npmjs.com/package/@evmts/zevm",
            },
            {
              label: "Primitives",
              title: "Voltaire (evmts/voltaire)",
              text: "Pinned Zig Ethereum primitives, StateBackend, RLP, ABI, Keccak, secp256k1, BLS12-381, BN254, and KZG cryptography.",
              url: "https://voltaire.tevm.sh",
            },
            {
              label: "EVM Engines",
              title: "Guillotine & guillotine-mini",
              text: "Full Guillotine (default 64-bit native EVM) and spec-first guillotine-mini (WASM and opcode tracing) behind src/evm_backend.zig.",
              url: "https://guillotine.tevm.sh",
            },
            {
              label: "Python / Ape",
              title: "evmts/ape-zevm",
              text: "ApeWorX Python provider plugin connecting Ape contracts and tests to ZEVM execution, flat_lsm storage, and fork workflows.",
              url: "https://github.com/evmts/ape-zevm",
            },
            {
              label: "TypeScript & Apps",
              title: "Tevm, tevm-effect & Stax",
              text: "TypeScript Ethereum nodes and local-first full-stack Ethereum app framework built on ZEVM and Voltaire.",
              url: "https://tevm.sh",
            },
            {
              label: "C Header",
              title: "include/zevm.h",
              text: "Stable C ABI for embedding trusted dev nodes and verified light clients in any host language.",
              url: "https://github.com/evmts/zevm/blob/main/include/zevm.h",
            },
          ],
        },
        {
          type: "releases",
          title: "Releases",
          releases: [
            {
              name: "v0.3.0",
              url: "https://github.com/evmts/zevm/blob/main/CHANGELOG.md",
              date: "2026-12-10",
              summary: "Guillotine default 64-bit EVM, flat_lsm full-node storage, PathTrie, eth/69 + snap/1, 20-chain execution profiles, createFullClient, crash recovery, and 4-layer formal proofs.",
            },
            {
              name: "v0.2.0",
              url: "https://github.com/evmts/zevm/blob/main/CHANGELOG.md",
              date: "2026-12-06",
              summary: "Light-client-only zevm-light.wasm, light-mode eth_subscribe and eth_feeHistory, RPC URL fallback lists, and Prague/Osaka system contracts in dev genesis.",
            },
            {
              name: "v0.1.0",
              url: "https://github.com/evmts/zevm/blob/main/CHANGELOG.md",
              date: "2026-11-26",
              summary: "Native Zig replacement for EthereumJS with Osaka/Fusaka EIPs, ExEx, rebase fork, Lean 4 spec, and 11-platform N-API + WASM.",
            },
            {
              name: "v0.0.0",
              url: "https://www.npmjs.com/package/@evmts/zevm/v/0.0.0",
              date: "2026-05-25",
              summary: "Initial TypeScript and EthereumJS wrapper package (superseded by native Zig 0.1.0).",
            },
          ],
          more: {
            label: "Full changelog",
            url: "https://github.com/evmts/zevm/blob/main/CHANGELOG.md",
          },
        },
        {
          type: "flows",
          title: "Run or inspect a ZEVM flow",
        },
      ],
    },
  ],
};
