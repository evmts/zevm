// Zero-dependency Ethereum primitives for cross-client Engine API benchmarking:
// Keccak-256, RLP, secp256k1 EIP-1559 (type 2) tx signing, Engine API JWT HS256,
// and deterministic EVM benchmark contract bytecode builders.

import crypto from 'node:crypto';

// --- Keccak-256 (Ethereum 0x01 domain separator) ---
const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];
// RHO offsets indexed by [x + 5*y]
const RHO = [
  0,  1, 62, 28, 27,
  36, 44,  6, 55, 20,
  3, 10, 43, 25, 39,
  41, 45, 15, 21,  8,
  18,  2, 61, 56, 14,
];
const MASK64 = (1n << 64n) - 1n;
const rotl64 = (x, s) => s === 0 ? x : ((x << BigInt(s)) | (x >> BigInt(64 - s))) & MASK64;

function keccakF1600(st) {
  const c = new BigUint64Array(5);
  const d = new BigUint64Array(5);
  const b = new BigUint64Array(25);
  for (let r = 0; r < 24; r++) {
    for (let x = 0; x < 5; x++) c[x] = st[x] ^ st[x + 5] ^ st[x + 10] ^ st[x + 15] ^ st[x + 20];
    for (let x = 0; x < 5; x++) d[x] = c[(x + 4) % 5] ^ rotl64(c[(x + 1) % 5], 1);
    for (let i = 0; i < 25; i++) st[i] ^= d[i % 5];
    for (let y = 0; y < 5; y++) {
      for (let x = 0; x < 5; x++) {
        b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl64(st[x + 5 * y], RHO[x + 5 * y]);
      }
    }
    for (let y = 0; y < 25; y += 5) {
      for (let x = 0; x < 5; x++) {
        st[y + x] = b[y + x] ^ ((~b[y + ((x + 1) % 5)] & MASK64) & b[y + ((x + 2) % 5)]);
      }
    }
    st[0] ^= RC[r];
  }
}

export function keccak256(bytes) {
  const rate = 136;
  const st = new BigUint64Array(25);
  const block = new Uint8Array(rate);
  let off = 0;
  while (off + rate <= bytes.length) {
    for (let i = 0; i < 17; i++) {
      let v = 0n;
      for (let j = 0; j < 8; j++) v |= BigInt(bytes[off + i * 8 + j]) << BigInt(j * 8);
      st[i] ^= v;
    }
    keccakF1600(st);
    off += rate;
  }
  const rem = bytes.length - off;
  block.set(bytes.subarray(off));
  block[rem] = 0x01;
  block[rate - 1] |= 0x80;
  for (let i = 0; i < 17; i++) {
    let v = 0n;
    for (let j = 0; j < 8; j++) v |= BigInt(block[i * 8 + j]) << BigInt(j * 8);
    st[i] ^= v;
  }
  keccakF1600(st);
  const out = Buffer.alloc(32);
  for (let i = 0; i < 4; i++) {
    let v = st[i];
    for (let j = 0; j < 8; j++) out[i * 8 + j] = Number((v >> BigInt(j * 8)) & 0xffn);
  }
  return out;
}

// --- RLP Encoding ---
export function bigIntToMinBytes(n) {
  if (n === 0n) return Buffer.alloc(0);
  let hex = n.toString(16);
  if (hex.length % 2) hex = '0' + hex;
  return Buffer.from(hex, 'hex');
}

export function rlpEncode(item) {
  if (Array.isArray(item)) {
    const parts = item.map(rlpEncode);
    const payload = Buffer.concat(parts);
    return Buffer.concat([rlpLen(payload.length, 0xc0), payload]);
  }
  const buf = typeof item === 'bigint' || typeof item === 'number'
    ? bigIntToMinBytes(BigInt(item))
    : typeof item === 'string'
      ? Buffer.from(item.startsWith('0x') ? item.slice(2) : item, 'hex')
      : Buffer.from(item);
  if (buf.length === 1 && buf[0] < 0x80) return buf;
  return Buffer.concat([rlpLen(buf.length, 0x80), buf]);
}

function rlpLen(len, offset) {
  if (len < 56) return Buffer.from([offset + len]);
  const lb = bigIntToMinBytes(BigInt(len));
  return Buffer.concat([Buffer.from([offset + 55 + lb.length]), lb]);
}

// --- secp256k1 (pure BigInt with Jacobian point ops + RFC6979-style deterministic k) ---
const P = 0xfffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2fn;
const N = 0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141n;
const HALF_N = N >> 1n;
const GX = 0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798n;
const GY = 0x483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8n;

const mod = (a, m) => ((a % m) + m) % m;
function modInv(a, m) {
  let [t, nt] = [0n, 1n];
  let [r, nr] = [m, mod(a, m)];
  while (nr !== 0n) {
    const q = r / nr;
    [t, nt] = [nt, t - q * nt];
    [r, nr] = [nr, r - q * nr];
  }
  return t < 0n ? t + m : t;
}

function jacDouble(p) {
  if (p[2] === 0n || p[1] === 0n) return [0n, 1n, 0n];
  const [x1, y1, z1] = p;
  const a = mod(x1 * x1, P);
  const b = mod(y1 * y1, P);
  const c = mod(b * b, P);
  const d = mod(4n * x1 * b, P);
  const e = mod(3n * a, P);
  const f = mod(e * e, P);
  const x3 = mod(f - 2n * d, P);
  const y3 = mod(e * (d - x3) - 8n * c, P);
  const z3 = mod(2n * y1 * z1, P);
  return [x3, y3, z3];
}

function jacAddMixed(p, qx, qy) {
  if (p[2] === 0n) return [qx, qy, 1n];
  const [x1, y1, z1] = p;
  const z1z1 = mod(z1 * z1, P);
  const u2 = mod(qx * z1z1, P);
  const s2 = mod(qy * z1 * z1z1, P);
  const h = mod(u2 - x1, P);
  const r = mod(s2 - y1, P);
  if (h === 0n) return r === 0n ? jacDouble(p) : [0n, 1n, 0n];
  const hh = mod(h * h, P);
  const hhh = mod(h * hh, P);
  const v = mod(x1 * hh, P);
  const x3 = mod(r * r - hhh - 2n * v, P);
  const y3 = mod(r * (v - x3) - y1 * hhh, P);
  const z3 = mod(z1 * h, P);
  return [x3, y3, z3];
}

// Precompute 4-bit windowed table for G so signing 1,000+ txs is fast (~1ms/tx in JS)
const G_TABLE = (() => {
  const tbl = new Array(64);
  let base = [GX, GY, 1n];
  for (let i = 0; i < 64; i++) {
    const row = new Array(16);
    row[0] = null;
    let acc = [0n, 1n, 0n];
    const bx = mod(base[0] * modInv(mod(base[2] * base[2], P), P), P);
    const by = mod(base[1] * modInv(mod(base[2] * base[2] * base[2], P), P), P);
    for (let j = 1; j < 16; j++) {
      acc = jacAddMixed(acc, bx, by);
      const zi = modInv(acc[2], P);
      const zi2 = mod(zi * zi, P);
      row[j] = [mod(acc[0] * zi2, P), mod(acc[1] * zi2 * zi, P)];
    }
    tbl[i] = row;
    for (let k = 0; k < 4; k++) base = jacDouble(base);
  }
  return tbl;
})();

function mulG(k) {
  let acc = [0n, 1n, 0n];
  let rem = mod(k, N);
  for (let i = 0; i < 64 && rem > 0n; i++) {
    const nib = Number(rem & 0xfn);
    if (nib !== 0) {
      const pt = G_TABLE[i][nib];
      acc = jacAddMixed(acc, pt[0], pt[1]);
    }
    rem >>= 4n;
  }
  const zi = modInv(acc[2], P);
  const zi2 = mod(zi * zi, P);
  return [mod(acc[0] * zi2, P), mod(acc[1] * zi2 * zi, P)];
}

export function privKeyToAddress(privKeyBigInt) {
  const [px, py] = mulG(privKeyBigInt);
  const pub = Buffer.concat([
    Buffer.from(px.toString(16).padStart(64, '0'), 'hex'),
    Buffer.from(py.toString(16).padStart(64, '0'), 'hex'),
  ]);
  return '0x' + keccak256(pub).subarray(12).toString('hex');
}

export function signDigest(privKeyBigInt, digestBuf) {
  const z = BigInt('0x' + digestBuf.toString('hex'));
  const privBuf = Buffer.from(privKeyBigInt.toString(16).padStart(64, '0'), 'hex');
  for (let counter = 0; counter < 16; counter++) {
    const kBuf = crypto.createHmac('sha256', privBuf)
      .update(digestBuf)
      .update(Buffer.from([counter]))
      .digest();
    const k = mod(BigInt('0x' + kBuf.toString('hex')), N - 1n) + 1n;
    const [rx, ry] = mulG(k);
    const r = mod(rx, N);
    if (r === 0n) continue;
    let s = mod(modInv(k, N) * (z + r * privKeyBigInt), N);
    if (s === 0n) continue;
    let yParity = Number(ry & 1n) ^ (rx >= N ? 1 : 0);
    if (s > HALF_N) {
      s = N - s;
      yParity ^= 1;
    }
    return { r, s, yParity };
  }
  throw new Error('Failed to sign digest');
}

export function signEip1559Tx({
  chainId,
  nonce,
  maxPriorityFeePerGas,
  maxFeePerGas,
  gasLimit,
  to,
  value = 0n,
  data = '0x',
  accessList = [],
  privKey,
}) {
  const unsignedFields = [
    BigInt(chainId),
    BigInt(nonce),
    BigInt(maxPriorityFeePerGas),
    BigInt(maxFeePerGas),
    BigInt(gasLimit),
    to ? Buffer.from(to.slice(2), 'hex') : Buffer.alloc(0),
    BigInt(value),
    Buffer.from(data.startsWith('0x') ? data.slice(2) : data, 'hex'),
    accessList,
  ];
  const unsignedPayload = Buffer.concat([Buffer.from([0x02]), rlpEncode(unsignedFields)]);
  const sigHash = keccak256(unsignedPayload);
  const { r, s, yParity } = signDigest(privKey, sigHash);
  const signedFields = [...unsignedFields, BigInt(yParity), r, s];
  const raw = Buffer.concat([Buffer.from([0x02]), rlpEncode(signedFields)]);
  return '0x' + raw.toString('hex');
}

// --- Engine API JWT HS256 ---
export function makeEngineJwt(secretHex) {
  const header = Buffer.from(JSON.stringify({ alg: 'HS256', typ: 'JWT' })).toString('base64url');
  const payload = Buffer.from(JSON.stringify({ iat: Math.floor(Date.now() / 1000) })).toString('base64url');
  const sig = crypto
    .createHmac('sha256', Buffer.from(secretHex.replace(/^0x/, ''), 'hex'))
    .update(`${header}.${payload}`)
    .digest('base64url');
  return `${header}.${payload}.${sig}`;
}

// --- Deterministic EVM Benchmark Contract Bytecode Builders ---
// Every contract takes clean 32-byte ABI words in calldata and executes real EVM work.
class Asm {
  constructor() { this.b = []; }
  op(...xs) { this.b.push(...xs); return this; }
  push1(v) { this.b.push(0x60, v & 0xff); return this; }
  push2(v) { this.b.push(0x61, (v >> 8) & 0xff, v & 0xff); return this; }
  push4(v) { this.b.push(0x63, (v >>> 24) & 0xff, (v >>> 16) & 0xff, (v >>> 8) & 0xff, v & 0xff); return this; }
  push32(hex64) {
    this.b.push(0x7f, ...Buffer.from(hex64.replace(/^0x/, '').padStart(64, '0'), 'hex'));
    return this;
  }
  pc() { return this.b.length; }
  hex() { return '0x' + Buffer.from(this.b).toString('hex'); }
}

// 1. Compute-heavy ALU + KECCAK256 loop: calldata[0..32] = iterations.
// Each iter: acc = keccak256(acc, i); acc = (acc * 0x100000001b3 + i) ^ (acc >> 7);
export function buildComputeLoopCode() {
  const a = new Asm();
  // stack: [n = calldataload(0), acc = 1]
  a.push1(0x00).op(0x35); // CALLDATALOAD(0) -> n
  a.push1(0x01);          // acc = 1
  const loopPc = a.pc();
  a.op(0x5b);             // JUMPDEST
  // if n == 0 break
  a.op(0x81, 0x15);       // DUP2 (n), ISZERO
  const jDonePos = a.pc() + 1;
  a.push2(0x0000).op(0x57); // PUSH2 done, JUMPI
  // MSTORE(0, acc), MSTORE(32, n), acc = SHA3(0, 64)
  a.op(0x80).push1(0x00).op(0x52); // DUP1, PUSH1 0, MSTORE
  a.op(0x81).push1(0x20).op(0x52); // DUP2, PUSH1 32, MSTORE
  a.push1(0x40).push1(0x00).op(0x20); // PUSH1 64, PUSH1 0, KECCAK256 -> [n, old_acc, hash]
  // ALU mix: (hash * 0x100000001b3 + old_acc) ^ (hash >> 7)
  a.op(0x80).push1(0x07).op(0x1c); // DUP1, PUSH1 7, SHR -> [n, old_acc, hash, shifted]
  a.op(0x91);                      // SWAP2 -> [n, shifted, hash, old_acc]
  a.op(0x90);                      // SWAP1 -> [n, shifted, old_acc, hash]
  a.push4(0x01000193).op(0x02);    // MUL
  a.op(0x01);                      // ADD -> [n, shifted, mixed]
  a.op(0x18);                      // XOR -> [n, new_acc]
  // n = n - 1
  a.op(0x90).push1(0x01).op(0x90).op(0x03).op(0x90); // SWAP1, PUSH1 1, SWAP1, SUB, SWAP1 -> [n-1, new_acc]
  a.push2(loopPc).op(0x56); // JUMP loop
  const donePc = a.pc();
  a.op(0x5b); // JUMPDEST done
  a.push1(0x00).op(0x52); // MSTORE(0, acc)
  a.push1(0x20).push1(0x00).op(0xf3); // RETURN(0, 32)
  a.b[jDonePos] = (donePc >> 8) & 0xff;
  a.b[jDonePos + 1] = donePc & 0xff;
  return a.hex();
}

// 2. Real ERC-20 transfer(address to, uint256 amount) + balanceOf(address):
// Storage slot for balance[addr] = addr (direct mapping key for minimal deployment, standard SLOAD/SUB/SSTORE/SLOAD/ADD/SSTORE + LOG3 Transfer!)
// Selector 0xa9059cbb = transfer(address,uint256); 0x70a08231 = balanceOf(address)
export function buildErc20Code() {
  const TRANSFER_TOPIC = 'ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef';
  const a = new Asm();
  // sel = calldataload(0) >> 224
  a.push1(0x00).op(0x35).push1(0xe0).op(0x1c);
  a.op(0x80).push4(0xa9059cbb).op(0x14); // eq transfer
  const jTransferPos = a.pc() + 1;
  a.push2(0x0000).op(0x57);
  // balanceOf(address)
  a.push1(0x04).op(0x35).op(0x54); // SLOAD(arg0)
  a.push1(0x00).op(0x52).push1(0x20).push1(0x00).op(0xf3); // RETURN 32

  const transferPc = a.pc();
  a.op(0x5b); // JUMPDEST transfer
  a.op(0x50); // POP sel
  // from = CALLER, to = calldataload(4), amount = calldataload(36)
  a.push1(0x24).op(0x35); // amount
  a.push1(0x04).op(0x35); // to
  a.op(0x33);             // from -> stack: [amount, to, from]
  // fromBal = SLOAD(from)
  a.op(0x80).op(0x54);    // [amount, to, from, fromBal]
  // newFromBal = fromBal - amount (revert if fromBal < amount)
  a.op(0x83).op(0x81).op(0x10); // DUP4(amount), DUP2(fromBal), LT -> fromBal < amount
  const jRevertPos = a.pc() + 1;
  a.push2(0x0000).op(0x57);
  a.op(0x83).op(0x90).op(0x03); // DUP4(amount), SWAP1, SUB -> [amount, to, from, fromBal - amount]
  a.op(0x81).op(0x55);          // DUP2(from), SSTORE -> SSTORE(from, newFromBal); stack: [amount, to, from]
  // toBal = SLOAD(to) + amount; SSTORE(to, newToBal)
  a.op(0x81).op(0x54);          // [amount, to, from, toBal]
  a.op(0x83).op(0x01);          // [amount, to, from, toBal + amount]
  a.op(0x82).op(0x55);          // SSTORE(to, newToBal); stack: [amount, to, from]
  // LOG3(0, 32, TRANSFER_TOPIC, from, to) with amount in mem[0..32]
  a.op(0x82).push1(0x00).op(0x52); // MSTORE(0, amount)
  // stack needed for LOG3: [offset=0, size=32, topic0, topic1=from, topic2=to] (offset on top)
  a.op(0x81); // DUP2(to)
  a.op(0x81); // DUP2(from)
  a.push32(TRANSFER_TOPIC);
  a.push1(0x20).push1(0x00).op(0xa3); // LOG3
  // return true (1)
  a.push1(0x01).push1(0x00).op(0x52).push1(0x20).push1(0x00).op(0xf3);

  const revertPc = a.pc();
  a.op(0x5b).push1(0x00).push1(0x00).op(0xfd); // REVERT(0,0)

  a.b[jTransferPos] = (transferPc >> 8) & 0xff;
  a.b[jTransferPos + 1] = transferPc & 0xff;
  a.b[jRevertPos] = (revertPc >> 8) & 0xff;
  a.b[jRevertPos + 1] = revertPc & 0xff;
  return a.hex();
}

// 3. Cold Storage Expansion: calldata = (startSlot, count). Writes SSTORE(slot, slot ^ 0xdeadbeef) for count slots.
export function buildColdStorageCode() {
  const a = new Asm();
  a.push1(0x00).op(0x35); // startSlot
  a.push1(0x20).op(0x35); // count -> stack: [slot, count]
  const loopPc = a.pc();
  a.op(0x5b);
  a.op(0x80, 0x15); // DUP1(count), ISZERO
  const jDonePos = a.pc() + 1;
  a.push2(0x0000).op(0x57);
  // SSTORE(slot, slot | 1)
  a.op(0x81).push4(0xdeadbeef).op(0x18).op(0x82).op(0x55); // DUP2(slot), PUSH4, XOR, DUP3(slot), SSTORE
  // count -= 1, slot += 1
  a.push1(0x01).op(0x90).op(0x03); // count - 1
  a.op(0x90).push1(0x01).op(0x01).op(0x90); // slot + 1
  a.push2(loopPc).op(0x56);
  const donePc = a.pc();
  a.op(0x5b).op(0x00); // STOP
  a.b[jDonePos] = (donePc >> 8) & 0xff;
  a.b[jDonePos + 1] = donePc & 0xff;
  return a.hex();
}

// 4. Generic Precompile Loop (UNCACHED / DISTINCT INPUTS PER ITERATION):
// calldata = (precompileAddr, iters, mutateOffsetBytes, inputBytes...)
// Copies inputBytes (calldatasize - 96) to memory[0..], and on EVERY iteration
// increments the 32-byte word at `mutateOffsetBytes` by 1 so no client can memoize inputs!
export function buildPrecompileLoopCode() {
  const a = new Asm();
  // len = calldatasize - 96; calldatacopy(0, 96, len)
  a.push1(0x60).op(0x36).op(0x03); // len = calldatasize - 96
  a.op(0x80).push1(0x60).push1(0x00).op(0x37); // CALLDATACOPY(0, 96, len)
  a.push1(0x40).op(0x35); // mutateOff
  a.push1(0x00).op(0x35); // addr
  a.push1(0x20).op(0x35); // iters -> stack: [len, mutateOff, addr, iters]
  const loopPc = a.pc();
  a.op(0x5b);
  a.op(0x80, 0x15); // DUP1(iters), ISZERO
  const jDonePos = a.pc() + 1;
  a.push2(0x0000).op(0x57);
  // Mutate memory[mutateOff] += 1 (distinct input every call!)
  a.op(0x82).op(0x51).push1(0x01).op(0x01).op(0x83).op(0x52); // MSTORE(mutateOff, MLOAD(mutateOff) + 1)
  // STATICCALL(gas, addr, argOffset=0, argSize=len, retOffset=0x400, retSize=0x40)
  // Stack before: [len, mutateOff, addr, iters] -> len=DUP4, addr=DUP2
  a.push1(0x40).push2(0x0400).op(0x85).push1(0x00).op(0x85).op(0x5a).op(0xfa);
  // Check success != 0 (otherwise revert)
  a.op(0x15);
  const jFailPos = a.pc() + 1;
  a.push2(0x0000).op(0x57);
  // iters -= 1
  a.push1(0x01).op(0x90).op(0x03);
  a.push2(loopPc).op(0x56);
  const donePc = a.pc();
  a.op(0x5b).push1(0x40).push2(0x0400).op(0xf3); // RETURN(0x400, 0x40)
  const failPc = a.pc();
  a.op(0x5b).push1(0x00).push1(0x00).op(0xfd); // REVERT
  a.b[jDonePos] = (donePc >> 8) & 0xff;
  a.b[jDonePos + 1] = donePc & 0xff;
  a.b[jFailPos] = (failPc >> 8) & 0xff;
  a.b[jFailPos + 1] = failPc & 0xff;
  return a.hex();
}

export function u256Hex(v) {
  return BigInt(v).toString(16).padStart(64, '0');
}
export function addrWordHex(addr) {
  return addr.replace(/^0x/, '').toLowerCase().padStart(64, '0');
}
