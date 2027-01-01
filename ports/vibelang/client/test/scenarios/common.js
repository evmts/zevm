export const A = ["0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "0x70997970c51812dc3a010c7d01b50e0d17dc79c8", "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc", "0x90f79bf6eb2c4f870365e785982e1f101e93b906"]
export const X = "0x00000000000000000000000000000000000c0de1"
export const h = (n) => "0x" + BigInt(n).toString(16)
export const word = (n) => "0x" + BigInt(n).toString(16).padStart(64, "0")
// sstore(calldata[0:32], calldata[32:64]); log2(caller, slot, data=value); return value
export const STORE = "0x6020356000355560203560005260003533600160206000a26020600060003960206000f3"
/** Init code that returns `code`. */
export const deployer = (code) => { const c = code.slice(2), n = (c.length / 2).toString(16).padStart(2, "0"); return "0x60" + n + "80600b6000396000f3" + c }
export const setCall = (k, v) => "0x" + word(k).slice(2) + word(v).slice(2)
