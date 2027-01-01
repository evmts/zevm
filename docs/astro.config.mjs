import { satteri } from "@astrojs/markdown-satteri";
import { docsLinks } from "./docs-links.mjs";
import { defineConfig } from "astro/config";
import starlight from "@astrojs/starlight";

export default defineConfig({
  site: "https://zevm.sh",
  base: "/docs",
  markdown: { processor: satteri({ hastPlugins: [docsLinks] }) },
  integrations: [
    starlight({
      title: "ZEVM",
      head: [
        { tag: "meta", attrs: { property: "og:image", content: "https://zevm.sh/docs/social.png" } },
        { tag: "meta", attrs: { property: "og:image:type", content: "image/png" } },
        { tag: "meta", attrs: { property: "og:image:width", content: "1200" } },
        { tag: "meta", attrs: { property: "og:image:height", content: "630" } },
        { tag: "meta", attrs: { property: "og:image:alt", content: "ZEVM — Ethereum execution in Zig" } },
        { tag: "meta", attrs: { name: "twitter:image", content: "https://zevm.sh/docs/social.png" } },
        { tag: "meta", attrs: { name: "twitter:image:alt", content: "ZEVM — Ethereum execution in Zig" } },
      ],
      favicon: "/favicon.svg",
      logo: {
        src: "./public/favicon.svg",
        alt: "ZEVM",
      },
      social: [
        {
          icon: "github",
          label: "GitHub",
          href: "https://github.com/evmts/zevm",
        },
      ],
      customCss: ["./src/styles/starlight.css"],
      sidebar: [
        {
          label: "Overview",
          items: [
            { label: "ZEVM", slug: "index" },
            { label: "Benchmarks", slug: "reference/benchmarks" },
            { label: "Formal Verification & Fuzzing", slug: "concepts/formal-verification-and-fuzzing" },
            { label: "Canonical Specs", slug: "reference/canonical-specs" },
            { label: "Specs And Process", slug: "reference/specs-and-process" },
            { label: "CI And Release Gates", slug: "reference/ci-and-release-gates" },
            { label: "Changeset Review Artifact", slug: "reference/changeset-review" },
            { label: "Smithers Cloud Factory", slug: "reference/smithers-factory" },
            { label: "Release Metadata Runbook", slug: "reference/release-metadata-runbook" },
          ],
        },
        {
          label: "Quickstart",
          items: [
            { label: "Installation", slug: "quickstart/installation" },
            { label: "Run A Full Node", slug: "quickstart/run-full-node" },
            { label: "Observability, Tracing & Shadow Diff", slug: "quickstart/observability-and-shadow-diff" },
            { label: "Native MCP Server & Agent Skill", slug: "quickstart/mcp-and-agent-skill" },
            { label: "Run Light Mode", slug: "quickstart/run-light-mode" },
            { label: "Run Trusted Mode", slug: "quickstart/run-trusted-mode" },
            { label: "Forked Dev Node", slug: "quickstart/forked-dev-node" },
            { label: "Troubleshooting", slug: "quickstart/troubleshooting" },
          ],
        },
        {
          label: "Concepts",
          items: [
            { label: "Full Node Architecture", slug: "concepts/full-node" },
            { label: "Multi-Chain (20 Chains)", slug: "concepts/multi-chain" },
            { label: "Runtime Modes", slug: "concepts/runtime-modes" },
            { label: "Storage And Sync Architecture", slug: "concepts/storage-and-sync" },
            { label: "P2P Sync", slug: "concepts/p2p-sync" },
            { label: "Trusted Mode", slug: "concepts/trusted-mode" },
            { label: "Light Mode", slug: "concepts/light-mode" },
            { label: "State Fork And Snapshots", slug: "concepts/state-fork-and-snapshots" },
            { label: "Method Support By Mode", slug: "concepts/method-support-by-mode" },
            { label: "Post-Quantum & Hegotá", slug: "concepts/post-quantum" },
            { label: "The Tevm Stack", slug: "concepts/tevm-stack" },
            { label: "Architecture And Upstream Ownership", slug: "concepts/architecture-and-upstream-ownership" },
          ],
        },
        {
          label: "Configuration Reference",
          items: [
            { label: "Overview", slug: "reference/configuration/overview" },
            { label: "Full Node", slug: "reference/configuration/full-node" },
            { label: "Trusted Mode", slug: "reference/configuration/trusted-mode" },
            { label: "Light Mode", slug: "reference/configuration/light-mode" },
          ],
        },
        {
          label: "Library Reference",
          items: [
            { label: "C ABI", slug: "reference/library/c-abi" },
            { label: "Database", slug: "reference/library/database" },
            { label: "Execution Library", slug: "reference/library/execution-library" },
            { label: "Genesis And Chain Import", slug: "reference/library/genesis-and-chain-import" },
          ],
        },
        {
          label: "JSON-RPC Reference",
          items: [
            { label: "Overview", slug: "reference/json-rpc/overview" },
            { label: "Core Reads", slug: "reference/json-rpc/core-reads" },
            { label: "Managed Dev Wallet", slug: "reference/json-rpc/managed-dev-wallet" },
            { label: "Simulation", slug: "reference/json-rpc/simulation" },
            { label: "Transactions And Mining", slug: "reference/json-rpc/transactions-and-mining" },
            { label: "Blocks, Receipts, And Logs", slug: "reference/json-rpc/blocks-receipts-and-logs" },
            { label: "ZEVM Controls", slug: "reference/json-rpc/dev-controls" },
            { label: "Verified Light-Mode Reads", slug: "reference/json-rpc/verified-light-mode-reads" },
            { label: "Unsupported And Deferred", slug: "reference/json-rpc/unsupported-and-deferred" },
          ],
        },
      ],
    }),
  ],
});
