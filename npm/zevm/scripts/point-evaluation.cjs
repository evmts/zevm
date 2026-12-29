const assert = require('node:assert/strict');

// EIP-4844 point evaluation (0x0a). The native addon and the WASM reactor both run this file.
// The reactor loads its KZG setup on the first call.
module.exports = (send) => {
  const call = (data) => JSON.parse(send(JSON.stringify({
    jsonrpc: '2.0', id: 1, method: 'eth_call', params: [{ to: '0x' + '0a'.padStart(40, '0'), data }, 'latest'],
  })));
  // The commitment to the zero polynomial is the point at infinity, and so is every proof.
  const infinity = 'c0' + '00'.repeat(47);
  const input = (y) => '0x010657f37554c781402a22917dee2f75def7ab966d7b770905398eba3c444014' +
    '11'.repeat(32) + y.padStart(64, '0') + infinity + infinity;
  for (let i = 0; i < 2; i++) {
    const valid = call(input('0'));
    assert.equal(valid.error, undefined, valid.error?.message);
    // FIELD_ELEMENTS_PER_BLOB and BLS_MODULUS.
    assert.equal(valid.result, '0x' + '1000'.padStart(64, '0') +
      '73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001');
    assert.ok(call(input('1')).error, 'a false claim must fail');
  }
};
