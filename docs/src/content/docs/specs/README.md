---
title: "ZEVM Specs Index"
description: "Find the ZEVM product requirements and JSON-RPC contract alongside supporting design notes."
---

# ZEVM Specs Index

## Normative contract

The ZEVM normative product/API contract is defined only by:

1. `docs/specs/prd.md`
2. `docs/specs/json-rpc-contract.md`

If wording differs, `json-rpc-contract.md` is authoritative for API-level tuples and payloads.

## Active non-normative traceability maps

- `docs/specs/page-ownership.md`: public docs traceability ledger mapping each public page to its authoritative source docs and required normative anchors
- `docs/specs/mintlify-docs-plan.md`: structure-level maintenance plan aligned to docs navigation and synchronized with `page-ownership.md`

## Supporting docs

- `docs/specs/internal/*`: non-normative summaries that explain the normative contract
- `docs/specs/embedded-node.md`: embedded execution node semantics behind the `zevm_node_*` C ABI and the npm bindings
- `docs/specs/docs-first-process.md`: process and review gate for keeping docs coherent
- `docs/specs/maintainer-decisions.md`: historical decision log (non-normative)
