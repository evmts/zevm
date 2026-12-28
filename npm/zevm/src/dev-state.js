// Node-only, account-level fixtures. No executable code is run during import:
// the native loader receives only the validated ZEVM account dump.
import { createHash } from "node:crypto";
import { isDeepStrictEqual } from "node:util";

const FORMAT = "zevm-dev-state-v1";
const MAX_BYTES = 8 * 1024 * 1024;
const WORD = /^0x[0-9a-f]{64}$/;
const ADDRESS = /^0x[0-9a-f]{40}$/;
const BALANCE = /^0x(?:0|[1-9a-f][0-9a-f]{0,63})$/;
const NONCE = /^0x(?:0|[1-9a-f][0-9a-f]{0,15})$/;

function check(condition, message = "Invalid ZEVM dev state") {
  if (!condition) throw new Error(message);
}

function object(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function fields(value, names) {
  check(object(value) && Object.keys(value).length === names.length && names.every(name => Object.hasOwn(value, name)));
}

function parse(text) {
  try {
    return JSON.parse(text);
  } catch {
    throw new Error("Invalid ZEVM dev state JSON");
  }
}

function call(node, method, params = []) {
  const response = JSON.parse(node.rpc(JSON.stringify({ jsonrpc: "2.0", id: 1, method, params })));
  check(response && !response.error && Object.hasOwn(response, "result"), `ZEVM dev state: ${method} failed`);
  return response.result;
}

function validateState(state) {
  fields(state, ["version", "accounts"]);
  check(state.version === 1 && object(state.accounts));
  for (const [address, account] of Object.entries(state.accounts)) {
    check(ADDRESS.test(address));
    fields(account, ["balance", "nonce", "code", "storage"]);
    check(typeof account.balance === "string" && BALANCE.test(account.balance));
    check(typeof account.nonce === "string" && NONCE.test(account.nonce));
    check(typeof account.code === "string" && account.code.length % 2 === 0 && /^0x[0-9a-f]*$/.test(account.code));
    check(object(account.storage));
    for (const [slot, value] of Object.entries(account.storage)) {
      check(WORD.test(slot) && typeof value === "string" && WORD.test(value));
    }
  }
}

function configOf(node) {
  const info = call(node, "zevm_nodeInfo");
  check(info.fork?.enabled === false, "Cannot export a forked ZEVM node");
  check(info.mining?.type === "auto", "ZEVM dev state requires automatic mining");
  const pool = call(node, "txpool_status");
  check(pool.pending === "0x0" && pool.queued === "0x0", "Mine or clear pending transactions before exporting");
  return { chainId: Number(info.chainId), hardfork: info.hardFork, postQuantum: info.postQuantum };
}

function validateConfig(config) {
  fields(config, ["chainId", "hardfork", "postQuantum"]);
  check(Number.isSafeInteger(config.chainId) && config.chainId > 0);
  check(typeof config.hardfork === "string" && /^[a-z][a-z0-9_]{0,63}$/.test(config.hardfork));
  fields(config.postQuantum, ["enableEip8141", "enablePqPrecompiles"]);
  check(typeof config.postQuantum.enableEip8141 === "boolean" && typeof config.postQuantum.enablePqPrecompiles === "boolean");
}

function dump(node) {
  const hex = call(node, "zevm_dumpState");
  check(typeof hex === "string" && hex.length <= 2 * MAX_BYTES + 2, "ZEVM dev state exceeds 8 MiB");
  check(hex.length % 2 === 0 && /^0x[0-9a-f]+$/.test(hex));
  const state = parse(Buffer.from(hex.slice(2), "hex").toString("utf8"));
  validateState(state);
  return state;
}

function encode(payload) {
  // Detect damage in both the configuration and the accounts. This is not a signature.
  const checksum = createHash("sha256").update(JSON.stringify(payload)).digest("hex");
  return JSON.stringify({ payload, checksum });
}

export function exportDevState(node, version, abi) {
  const config = configOf(node);
  validateConfig(config);
  const state = dump(node);
  // Native dumps sort addresses but iterate storage hash maps. Sort the
  // fixed-width slot keys only on export so older v1 checksums still verify.
  for (const account of Object.values(state.accounts)) {
    const { storage } = account;
    const slots = Object.keys(storage);
    if (slots.length < 2) continue;
    account.storage = {};
    for (const slot of slots.sort()) account.storage[slot] = storage[slot];
  }
  const text = encode({ format: FORMAT, version, abi, config, state });
  check(Buffer.byteLength(text) <= MAX_BYTES, "ZEVM dev state exceeds 8 MiB");
  return text;
}

export function openDevState(text, version, abi, create) {
  if (typeof text !== "string") throw new TypeError("Expected ZEVM dev state as a UTF-8 string");
  check(Buffer.byteLength(text) <= MAX_BYTES, "ZEVM dev state exceeds 8 MiB");
  const image = parse(text);
  fields(image, ["payload", "checksum"]);
  fields(image.payload, ["format", "version", "abi", "config", "state"]);
  const { payload } = image;
  check(payload.format === FORMAT && payload.version === version && payload.abi === abi,
    "Incompatible ZEVM dev state format, version or ABI");
  validateConfig(payload.config);
  validateState(payload.state);
  // Require our exact encoding. This rejects duplicate keys and trailing data too.
  check(encode(payload) === text, "Corrupt ZEVM dev state");

  const node = create(payload.config);
  try {
    check(isDeepStrictEqual(configOf(node), payload.config), "Incompatible ZEVM dev configuration");
    const bytes = Buffer.from(JSON.stringify(payload.state));
    check(call(node, "zevm_loadState", ["0x" + bytes.toString("hex")]) === true);
    check(isDeepStrictEqual(dump(node), payload.state), "ZEVM dev state did not round-trip");
    return node;
  } catch (error) {
    node.close();
    throw error;
  }
}
