// Validate the complete proof independently of either client's implementation.
import assert from "node:assert/strict"
import { MerklePatriciaTrie, verifyMPTWithMerkleProof } from "@ethereumjs/mpt"
import { keccak_256 } from "@noble/hashes/sha3.js"
import { RLP } from "@ethereumjs/rlp"

const trie = new MerklePatriciaTrie({ useKeyHashing: true })
const bytes = (x) => Uint8Array.from(Buffer.from(x.slice(2), "hex"))
const integer = (x) => x.length === 0 ? 0n : BigInt("0x" + Buffer.from(x).toString("hex"))

export async function checkProof(block, address, result) {
  assert.equal(result.address.toLowerCase(), address.toLowerCase())
  const encoded = await verifyMPTWithMerkleProof(trie, bytes(block.stateRoot), bytes(address), result.accountProof.map(bytes))
  if (encoded === null) {
    assert.equal(BigInt(result.nonce), 0n)
    assert.equal(BigInt(result.balance), 0n)
    for (const p of result.storageProof) assert.equal(BigInt(p.value), 0n)
    return
  }
  const [nonce, balance, storage, code] = RLP.decode(encoded)
  assert.equal(integer(nonce), BigInt(result.nonce))
  assert.equal(integer(balance), BigInt(result.balance))
  assert.deepEqual(storage, bytes(result.storageHash))
  assert.deepEqual(code, bytes(result.codeHash))
  for (const p of result.storageProof) {
    // With an empty storage trie the absence proof consists of zero nodes.
    if (p.proof.length === 0) {
      assert.deepEqual(storage, keccak_256(RLP.encode(new Uint8Array())))
      assert.equal(BigInt(p.value), 0n)
      continue
    }
    const key = bytes("0x" + BigInt(p.key).toString(16).padStart(64, "0"))
    const raw = await verifyMPTWithMerkleProof(trie, storage, key, p.proof.map(bytes))
    assert.equal(raw === null ? 0n : integer(RLP.decode(raw)), BigInt(p.value))
  }
}
