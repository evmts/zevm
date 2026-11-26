//! Compatibility shim adapting ZEVM's shared `primitives` module (from `../voltaire`)
//! to the module surface expected by `../guillotine`.
//!
//! Every core type (`Address`, `Hardfork`, `AccessList`, `Authorization`, `Uint`, etc.)
//! is re-exported directly from `primitives` with zero duplication so types are identical
//! across ZEVM, `guillotine-mini`, and `guillotine`.

const std = @import("std");
const primitives = @import("primitives");

pub const Address = primitives.Address;
pub const Hex = primitives.Hex;
pub const Rlp = primitives.Rlp;
pub const Abi = primitives.Abi;
pub const AbiEncoding = primitives.AbiEncoding;
pub const Numeric = primitives.Numeric;
pub const Uint = primitives.Uint;
pub const State = primitives.State;
pub const StorageKey = primitives.StorageKey;
pub const Transaction = primitives.Transaction;
pub const AccessList = primitives.AccessList;
pub const Authorization = primitives.Authorization;
pub const EventLog = primitives.EventLog;
pub const Bytecode = primitives.Bytecode;
pub const Opcode = primitives.Opcode;
pub const OpcodeInfo = primitives.OpcodeInfo;
pub const logs = primitives.logs;
pub const Siwe = primitives.Siwe;
pub const Hardfork = primitives.Hardfork;
pub const ForkTransition = primitives.ForkTransition;
pub const Trie = primitives.Trie;
pub const ZERO_ADDRESS = primitives.ZERO_ADDRESS;
pub const EMPTY_CODE_HASH = primitives.EMPTY_CODE_HASH;
pub const EMPTY_TRIE_ROOT = primitives.EMPTY_TRIE_ROOT;
pub const crypto = primitives.crypto;

/// Re-exports `primitives.GasConstants` plus the handful of constants present in
/// Guillotine's vendored Voltaire that are not yet in `../voltaire`.
pub const GasConstants = struct {
    const base = primitives.GasConstants;

    pub const GasQuickStep = base.GasQuickStep;
    pub const GasFastestStep = base.GasFastestStep;
    pub const GasFastStep = base.GasFastStep;
    pub const GasMidStep = base.GasMidStep;
    pub const GasSlowStep = base.GasSlowStep;
    pub const GasExtStep = base.GasExtStep;
    pub const Keccak256Gas = base.Keccak256Gas;
    pub const Keccak256WordGas = base.Keccak256WordGas;
    pub const SloadGas = base.SloadGas;
    pub const ColdSloadCost = base.ColdSloadCost;
    pub const ColdAccountAccessCost = base.ColdAccountAccessCost;
    pub const WarmStorageReadCost = base.WarmStorageReadCost;
    pub const GasWarmStorageRead: u64 = base.WarmStorageReadCost;
    pub const SstoreSentryGas = base.SstoreSentryGas;
    pub const SstoreSetGas = base.SstoreSetGas;
    pub const SstoreResetGas = base.SstoreResetGas;
    pub const SstoreClearGas = base.SstoreClearGas;
    pub const SstoreRefundGas = base.SstoreRefundGas;
    pub const JumpdestGas = base.JumpdestGas;
    pub const LogGas = base.LogGas;
    pub const LogDataGas = base.LogDataGas;
    pub const LogTopicGas = base.LogTopicGas;
    pub const CreateGas = base.CreateGas;
    pub const CreateDataGas = base.CreateDataGas;
    pub const InitcodeWordGas = base.InitcodeWordGas;
    pub const CallGas = base.CallGas;
    pub const CallStipend = base.CallStipend;
    pub const CallValueTransferGas = base.CallValueTransferGas;
    pub const CallNewAccountGas = base.CallNewAccountGas;
    pub const SelfdestructGas = base.SelfdestructGas;
    pub const SelfdestructRefundGas = base.SelfdestructRefundGas;
    pub const CopyGas = base.CopyGas;
    pub const MemoryGas = base.MemoryGas;
    pub const QuadCoeffDiv = base.QuadCoeffDiv;
    pub const TLoadGas = base.TLoadGas;
    pub const TStoreGas = base.TStoreGas;
    pub const TxGas = base.TxGas;
    pub const TxGasContractCreation = base.TxGasContractCreation;
    pub const TxDataZeroGas = base.TxDataZeroGas;
    pub const TxDataNonZeroGas = base.TxDataNonZeroGas;
    pub const TxDataNonZeroGasPreIstanbul: u64 = 68;
    pub const TxDataNonZeroGasMultiplier: u64 = base.TxDataNonZeroGas / base.TxDataZeroGas;
    pub const TxDataNonZeroGasMultiplierPreIstanbul: u64 = TxDataNonZeroGasPreIstanbul / base.TxDataZeroGas;
    pub const TxDataFloorTokenGas: u64 = 10;
    pub const CALL_BASE_COST = base.CALL_BASE_COST;
    pub const CALL_COLD_ACCOUNT_COST = base.CALL_COLD_ACCOUNT_COST;
    pub const CALL_VALUE_TRANSFER_COST = base.CALL_VALUE_TRANSFER_COST;
    pub const CALL_NEW_ACCOUNT_COST = base.CALL_NEW_ACCOUNT_COST;
    pub const CALL_GAS_RETENTION_DIVISOR = base.CALL_GAS_RETENTION_DIVISOR;
    pub const CallCodeCost = base.CallCodeCost;
    pub const StaticCallCost = base.StaticCallCost;
    pub const MaxCodeSize = base.MaxCodeSize;
    pub const MaxInitcodeSize = base.MaxInitcodeSize;
    pub const memoryGasCost = base.memoryGasCost;
    pub const sstoreGasCost = base.sstoreGasCost;
};

/// Re-exports `primitives.Blob` plus parameterized EIP-4844/EIP-7892 blob gas helpers
/// used by Guillotine's `eips.zig`.
pub const Blob = struct {
    const base = primitives.Blob;

    pub const FIELD_ELEMENTS_PER_BLOB = base.FIELD_ELEMENTS_PER_BLOB;
    pub const BYTES_PER_FIELD_ELEMENT = base.BYTES_PER_FIELD_ELEMENT;
    pub const BYTES_PER_BLOB = base.BYTES_PER_BLOB;
    pub const MAX_BLOBS_PER_TRANSACTION = base.MAX_BLOBS_PER_TRANSACTION;
    pub const BLOB_COMMITMENT_VERSION_KZG = base.BLOB_COMMITMENT_VERSION_KZG;
    pub const BLOB_BASE_FEE_UPDATE_FRACTION = base.BLOB_BASE_FEE_UPDATE_FRACTION;
    pub const TARGET_BLOB_GAS_PER_BLOCK_CANCUN: u64 = 393_216;
    pub const MAX_BLOB_GAS_PER_BLOCK_CANCUN: u64 = 786_432;
    pub const BLOB_BASE_FEE_UPDATE_FRACTION_CANCUN: u64 = 3_338_477;
    pub const TARGET_BLOB_GAS_PER_BLOCK_PRAGUE: u64 = 786_432;
    pub const MAX_BLOB_GAS_PER_BLOCK_PRAGUE: u64 = 1_179_648;
    pub const BLOB_BASE_FEE_UPDATE_FRACTION_PRAGUE: u64 = 5_007_716;
    pub const MIN_BLOB_BASE_FEE = base.MIN_BLOB_BASE_FEE;
    pub const BLOB_GAS_PER_BLOB = base.BLOB_GAS_PER_BLOB;
    pub const BlobError = base.BlobError;
    pub const VersionedHash = base.VersionedHash;
    pub const isValidVersionedHash = base.isValidVersionedHash;
    pub const calculateBlobGasPrice = base.calculateBlobGasPrice;
    pub const calculateExcessBlobGas = base.calculateExcessBlobGas;

    pub fn calculateBlobGasPriceWithFractionU256(excess_blob_gas: u64, update_fraction: u64) u256 {
        return fakeExponential(MIN_BLOB_BASE_FEE, excess_blob_gas, update_fraction);
    }

    pub fn calculateBlobGasPriceWithFraction(excess_blob_gas: u64, update_fraction: u64) u64 {
        const price = calculateBlobGasPriceWithFractionU256(excess_blob_gas, update_fraction);
        if (price > std.math.maxInt(u64)) return std.math.maxInt(u64);
        return @intCast(price);
    }

    fn fakeExponential(factor: u64, numerator: u64, denominator: u64) u256 {
        var i: u256 = 1;
        var output: u256 = 0;
        var numerator_accum: u256 = @as(u256, factor) * @as(u256, denominator);
        const num_u256: u256 = numerator;
        const den_u256: u256 = denominator;
        while (numerator_accum > 0) {
            output +|= numerator_accum;
            numerator_accum = (numerator_accum *| num_u256) / (den_u256 *| i);
            i += 1;
        }
        return output / den_u256;
    }
};
