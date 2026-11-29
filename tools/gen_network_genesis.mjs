#!/usr/bin/env node
// Generates the embedded genesis allocations for `--network mainnet|sepolia|hoodi`.
//
// Source: go-ethereum `core/genesis_alloc.go` (RLP inside Go string literals),
// pinned to GETH_VERSION. Output: `src/network_presets/<network>.alloc.rlp`.
//
// Usage:
//   node tools/gen_network_genesis.mjs            # rewrite the blobs
//   node tools/gen_network_genesis.mjs --check    # regenerate and compare, write nothing
//   node tools/gen_network_genesis.mjs --geth <go-ethereum source dir>
//
// The go-ethereum directory defaults to $ZEVM_GETH_SRC, then to the Go module
// cache ($GOMODCACHE or ~/go/pkg/mod). Nothing here touches the network.
//
// Blob format: one canonical RLP list of accounts sorted by address. Each
// account is a list of five byte strings:
//   address   20 bytes
//   balance   big-endian, no leading zero byte (empty for zero)
//   nonce     big-endian, no leading zero byte (empty for zero)
//   code      runtime bytecode (empty for none)
//   slots     slot_count * 64 bytes: 32-byte key then 32-byte value, sorted by key

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const GETH_VERSION = "v1.17.10";
const NETWORKS = [
  { name: "mainnet", constant: "mainnetAllocData" },
  { name: "sepolia", constant: "sepoliaAllocData" },
  { name: "hoodi", constant: "hoodiAllocData" },
];

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const outDir = join(repoRoot, "src", "network_presets");

function fail(message) {
  process.stderr.write(`gen_network_genesis: ${message}\n`);
  process.exit(1);
}

function parseArgs(argv) {
  const options = { check: false, geth: null };
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--check") options.check = true;
    else if (argv[i] === "--geth" && i + 1 < argv.length) options.geth = argv[(i += 1)];
    else fail(`unknown argument ${argv[i]}`);
  }
  return options;
}

function gethDir(options) {
  if (options.geth) return resolve(options.geth);
  if (process.env.ZEVM_GETH_SRC) return resolve(process.env.ZEVM_GETH_SRC);
  const cache = process.env.GOMODCACHE || join(homedir(), "go", "pkg", "mod");
  return join(cache, "github.com", "ethereum", `go-ethereum@${GETH_VERSION}`);
}

function utf8(codePoint) {
  return Buffer.from(String.fromCodePoint(codePoint), "utf8");
}

const SIMPLE_ESCAPES = { a: 7, b: 8, f: 12, n: 10, r: 13, t: 9, v: 11, "\\": 92, '"': 34, "'": 39 };

// Decodes the body of a Go interpreted string literal into raw bytes.
// `source` is the file's bytes; `start` is the index after the opening quote.
function decodeGoString(source, start) {
  const out = [];
  let i = start;
  const hex = (length) => {
    const value = Number.parseInt(source.toString("latin1", i, i + length), 16);
    if (Number.isNaN(value)) fail(`bad escape at byte ${i}`);
    i += length;
    return value;
  };
  while (i < source.length) {
    const byte = source[i];
    if (byte === 0x22) return Buffer.from(out);
    if (byte !== 0x5c) {
      out.push(byte);
      i += 1;
      continue;
    }
    const kind = String.fromCharCode(source[i + 1]);
    i += 2;
    if (kind === "x") out.push(hex(2));
    else if (kind === "u") out.push(...utf8(hex(4)));
    else if (kind === "U") out.push(...utf8(hex(8)));
    else if (kind >= "0" && kind <= "7") {
      i -= 1;
      out.push(Number.parseInt(source.toString("latin1", i, i + 3), 8));
      i += 3;
    } else if (kind in SIMPLE_ESCAPES) out.push(SIMPLE_ESCAPES[kind]);
    else fail(`unsupported Go escape \\${kind}`);
  }
  return fail("unterminated Go string literal");
}

function readAllocRlp(source, constant) {
  const marker = Buffer.from(`const ${constant} = "`, "latin1");
  const at = source.indexOf(marker);
  if (at < 0) fail(`constant ${constant} not found`);
  return decodeGoString(source, at + marker.length);
}

// Decodes one RLP item at `offset`; returns `{ item, next }` where item is a
// Buffer (string) or an array (list).
function rlpDecode(data, offset) {
  const prefix = data[offset];
  if (prefix < 0x80) return { item: data.subarray(offset, offset + 1), next: offset + 1 };
  const isList = prefix >= 0xc0;
  const base = isList ? 0xc0 : 0x80;
  let length = prefix - base;
  let payload = offset + 1;
  if (length > 55) {
    const lengthBytes = length - 55;
    length = Number(BigInt(`0x${data.toString("hex", payload, payload + lengthBytes)}`));
    payload += lengthBytes;
  }
  const end = payload + length;
  if (end > data.length) fail("RLP item overruns input");
  if (!isList) return { item: data.subarray(payload, end), next: end };
  const items = [];
  let cursor = payload;
  while (cursor < end) {
    const decoded = rlpDecode(data, cursor);
    items.push(decoded.item);
    cursor = decoded.next;
  }
  return { item: items, next: end };
}

function leftPad(bytes, size) {
  if (bytes.length > size) fail(`value longer than ${size} bytes`);
  return Buffer.concat([Buffer.alloc(size - bytes.length), bytes]);
}

function stripLeadingZeros(bytes) {
  let start = 0;
  while (start < bytes.length && bytes[start] === 0) start += 1;
  return bytes.subarray(start);
}

function decodeAccounts(rlp) {
  const { item, next } = rlpDecode(rlp, 0);
  if (next !== rlp.length || !Array.isArray(item)) fail("alloc RLP is not one list");
  const accounts = item.map((entry) => {
    const [address, balance, misc] = entry;
    const account = { address: leftPad(address, 20), balance: stripLeadingZeros(balance), nonce: 0n, code: null, slots: [] };
    if (misc !== undefined) {
      const [nonce, code, slots] = misc;
      account.nonce = nonce.length === 0 ? 0n : BigInt(`0x${nonce.toString("hex")}`);
      account.code = code.length === 0 ? null : code;
      account.slots = (slots ?? []).map(([key, value]) => ({ key: leftPad(key, 32), value: leftPad(value, 32) }));
      account.slots.sort((a, b) => Buffer.compare(a.key, b.key));
    }
    return account;
  });
  accounts.sort((a, b) => Buffer.compare(a.address, b.address));
  for (let i = 1; i < accounts.length; i += 1) {
    if (accounts[i].address.equals(accounts[i - 1].address)) fail("duplicate address in alloc");
  }
  return accounts;
}

function rlpLength(length, base) {
  if (length <= 55) return Buffer.from([base + length]);
  const hex = length.toString(16);
  const bytes = Buffer.from(hex.length % 2 === 0 ? hex : `0${hex}`, "hex");
  return Buffer.concat([Buffer.from([base + 55 + bytes.length]), bytes]);
}

function rlpString(bytes) {
  if (bytes.length === 1 && bytes[0] < 0x80) return Buffer.from(bytes);
  return Buffer.concat([rlpLength(bytes.length, 0x80), bytes]);
}

function rlpList(items) {
  const payload = Buffer.concat(items);
  return Buffer.concat([rlpLength(payload.length, 0xc0), payload]);
}

function bigEndian(value) {
  if (value === 0n) return Buffer.alloc(0);
  const hex = value.toString(16);
  return Buffer.from(hex.length % 2 === 0 ? hex : `0${hex}`, "hex");
}

function encodeBlob(accounts) {
  return rlpList(
    accounts.map((account) =>
      rlpList([
        rlpString(account.address),
        rlpString(account.balance),
        rlpString(bigEndian(account.nonce)),
        rlpString(account.code ?? Buffer.alloc(0)),
        rlpString(Buffer.concat(account.slots.flatMap((slot) => [slot.key, slot.value]))),
      ]),
    ),
  );
}

function main() {
  const options = parseArgs(process.argv.slice(2));
  const allocPath = join(gethDir(options), "core", "genesis_alloc.go");
  if (!existsSync(allocPath)) fail(`go-ethereum ${GETH_VERSION} source not found at ${allocPath}; pass --geth <dir>`);
  const source = readFileSync(allocPath);
  let stale = 0;
  for (const network of NETWORKS) {
    const accounts = decodeAccounts(readAllocRlp(source, network.constant));
    const blob = encodeBlob(accounts);
    const outPath = join(outDir, `${network.name}.alloc.rlp`);
    const current = existsSync(outPath) ? readFileSync(outPath) : null;
    const same = current !== null && current.equals(blob);
    const state = same ? "up to date" : options.check ? "STALE" : "written";
    process.stdout.write(`${network.name}: accounts=${accounts.length} bytes=${blob.length} ${state}\n`);
    if (same) continue;
    if (options.check) {
      stale += 1;
      continue;
    }
    mkdirSync(outDir, { recursive: true });
    writeFileSync(outPath, blob);
  }
  if (stale > 0) fail(`${stale} blob(s) differ from go-ethereum ${GETH_VERSION}; run without --check`);
}

main();
