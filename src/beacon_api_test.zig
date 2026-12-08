const std = @import("std");
const beacon_api = @import("beacon_api.zig");

/// Write a full LightClientHeader JSON object (beacon + execution + a
/// 4-element execution_branch) to `json_writer`. Reused by the Electra/Deneb
/// finality-update regression tests below so they only have to vary the
/// surrounding finality_branch length.
fn writeLightClientHeaderJson(json_writer: anytype) !void {
    const beacon_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x01)));
    const execution_hash = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x04)));
    const execution_fee_recipient = beacon_api.bytesToHex(20, @as([20]u8, @splat(0x05)));
    const execution_logs_bloom = beacon_api.bytesToHex(256, @as([256]u8, @splat(0x08)));
    const execution_branch = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x0d)));

    try json_writer.writeAll("{\"beacon\":{\"slot\":\"8000000\",\"proposer_index\":\"123\",\"parent_root\":\"");
    try json_writer.writeAll(beacon_root[0..]);
    try json_writer.writeAll("\",\"state_root\":\"");
    try json_writer.writeAll(beacon_root[0..]);
    try json_writer.writeAll("\",\"body_root\":\"");
    try json_writer.writeAll(beacon_root[0..]);
    try json_writer.writeAll("\"},\"execution\":{\"parent_hash\":\"");
    try json_writer.writeAll(execution_hash[0..]);
    try json_writer.writeAll("\",\"fee_recipient\":\"");
    try json_writer.writeAll(execution_fee_recipient[0..]);
    try json_writer.writeAll("\",\"state_root\":\"");
    try json_writer.writeAll(execution_hash[0..]);
    try json_writer.writeAll("\",\"receipts_root\":\"");
    try json_writer.writeAll(execution_hash[0..]);
    try json_writer.writeAll("\",\"logs_bloom\":\"");
    try json_writer.writeAll(execution_logs_bloom[0..]);
    try json_writer.writeAll("\",\"prev_randao\":\"");
    try json_writer.writeAll(execution_hash[0..]);
    try json_writer.writeAll("\",\"block_number\":\"9000000\",\"gas_limit\":\"30000000\",\"gas_used\":\"12000000\",\"timestamp\":\"1700000000\",\"base_fee_per_gas\":\"1000000000\",\"block_hash\":\"");
    try json_writer.writeAll(execution_hash[0..]);
    try json_writer.writeAll("\",\"transactions_root\":\"");
    try json_writer.writeAll(execution_hash[0..]);
    try json_writer.writeAll("\",\"withdrawals_root\":\"");
    try json_writer.writeAll(execution_hash[0..]);
    try json_writer.writeAll("\",\"blob_gas_used\":\"0\",\"excess_blob_gas\":\"0\"},\"execution_branch\":[\"");
    try json_writer.writeAll(execution_branch[0..]);
    try json_writer.writeAll("\",\"");
    try json_writer.writeAll(execution_branch[0..]);
    try json_writer.writeAll("\",\"");
    try json_writer.writeAll(execution_branch[0..]);
    try json_writer.writeAll("\",\"");
    try json_writer.writeAll(execution_branch[0..]);
    try json_writer.writeAll("\"]}");
}

/// Write a finality_update JSON response (optionally versioned) whose
/// finality_branch contains `finality_branch_len` 32-byte elements.
fn writeFinalityUpdateJson(
    json_writer: anytype,
    version: ?[]const u8,
    finality_branch_len: usize,
) !void {
    const finality_element = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x77)));
    const sync_committee_bits_hex = beacon_api.bytesToHex(64, @as([64]u8, @splat(0xaa)));
    const sync_committee_signature_hex = beacon_api.bytesToHex(96, @as([96]u8, @splat(0xbb)));

    try json_writer.writeAll("{");
    if (version) |v| {
        try json_writer.writeAll("\"version\":\"");
        try json_writer.writeAll(v);
        try json_writer.writeAll("\",");
    }
    try json_writer.writeAll("\"data\":{\"attested_header\":");
    try writeLightClientHeaderJson(json_writer);
    try json_writer.writeAll(",\"finalized_header\":");
    try writeLightClientHeaderJson(json_writer);
    try json_writer.writeAll(",\"finality_branch\":[");
    var i: usize = 0;
    while (i < finality_branch_len) : (i += 1) {
        if (i != 0) try json_writer.writeAll(",");
        try json_writer.writeAll("\"");
        try json_writer.writeAll(finality_element[0..]);
        try json_writer.writeAll("\"");
    }
    try json_writer.writeAll("],\"sync_aggregate\":{\"sync_committee_bits\":\"");
    try json_writer.writeAll(sync_committee_bits_hex[0..]);
    try json_writer.writeAll("\",\"sync_committee_signature\":\"");
    try json_writer.writeAll(sync_committee_signature_hex[0..]);
    try json_writer.writeAll("\"},\"signature_slot\":\"8000001\"}}");
}

test "hexToBytes parses 20/32/48/96 byte values" {
    const value_20 = @as([20]u8, @splat(0x11));
    const value_20_hex = beacon_api.bytesToHex(20, value_20);
    const parsed_20 = try beacon_api.hexToBytes(20, value_20_hex[0..]);
    try std.testing.expectEqualSlices(u8, &value_20, &parsed_20);

    const value_32 = @as([32]u8, @splat(0x22));
    const value_32_hex = beacon_api.bytesToHex(32, value_32);
    const parsed_32 = try beacon_api.hexToBytes(32, value_32_hex[0..]);
    try std.testing.expectEqualSlices(u8, &value_32, &parsed_32);

    const value_48 = @as([48]u8, @splat(0x33));
    const value_48_hex = beacon_api.bytesToHex(48, value_48);
    const parsed_48 = try beacon_api.hexToBytes(48, value_48_hex[0..]);
    try std.testing.expectEqualSlices(u8, &value_48, &parsed_48);

    const value_96 = @as([96]u8, @splat(0x44));
    const value_96_hex = beacon_api.bytesToHex(96, value_96);
    const parsed_96 = try beacon_api.hexToBytes(96, value_96_hex[0..]);
    try std.testing.expectEqualSlices(u8, &value_96, &parsed_96);
}

test "parseU64 parses valid and edge decimal strings" {
    try std.testing.expectEqual(@as(u64, 0), try beacon_api.parseU64("0"));
    try std.testing.expectEqual(@as(u64, 42), try beacon_api.parseU64("42"));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), try beacon_api.parseU64("18446744073709551615"));
    try std.testing.expectError(error.InvalidDecimalValue, beacon_api.parseU64("18446744073709551616"));
}

test "bytesToHex encodes to 0x-prefixed lowercase string" {
    const bytes = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const encoded = beacon_api.bytesToHex(4, bytes);
    try std.testing.expectEqualStrings("0xdeadbeef", encoded[0..]);
}

test "url building for genesis header bootstrap updates finality and optimistic endpoints" {
    const client = beacon_api.BeaconApi{
        .endpoint_url = "https://ethereum.operationsolarstorm.org/",
    };

    const checkpoint = @as([32]u8, @splat(0xaa));
    const checkpoint_hex = beacon_api.bytesToHex(32, checkpoint);

    const genesis_url = try client.buildGenesisUrl(std.testing.allocator);
    defer std.testing.allocator.free(genesis_url);
    try std.testing.expectEqualStrings(
        "https://ethereum.operationsolarstorm.org/eth/v1/beacon/genesis",
        genesis_url,
    );

    const header_url = try client.buildHeaderUrl(std.testing.allocator, checkpoint);
    defer std.testing.allocator.free(header_url);
    const expected_header_url = try std.fmt.allocPrint(
        std.testing.allocator,
        "https://ethereum.operationsolarstorm.org/eth/v1/beacon/headers/{s}",
        .{checkpoint_hex[0..]},
    );
    defer std.testing.allocator.free(expected_header_url);
    try std.testing.expectEqualStrings(expected_header_url, header_url);

    const bootstrap_url = try client.buildBootstrapUrl(std.testing.allocator, checkpoint);
    defer std.testing.allocator.free(bootstrap_url);
    const expected_bootstrap_url = try std.fmt.allocPrint(
        std.testing.allocator,
        "https://ethereum.operationsolarstorm.org/eth/v1/beacon/light_client/bootstrap/{s}",
        .{checkpoint_hex[0..]},
    );
    defer std.testing.allocator.free(expected_bootstrap_url);
    try std.testing.expectEqualStrings(expected_bootstrap_url, bootstrap_url);

    const updates_url = try client.buildUpdatesUrl(std.testing.allocator, 1234, 16);
    defer std.testing.allocator.free(updates_url);
    try std.testing.expectEqualStrings(
        "https://ethereum.operationsolarstorm.org/eth/v1/beacon/light_client/updates?start_period=1234&count=16",
        updates_url,
    );

    const finality_url = try client.buildFinalityUpdateUrl(std.testing.allocator);
    defer std.testing.allocator.free(finality_url);
    try std.testing.expectEqualStrings(
        "https://ethereum.operationsolarstorm.org/eth/v1/beacon/light_client/finality_update",
        finality_url,
    );

    const optimistic_url = try client.buildOptimisticUpdateUrl(std.testing.allocator);
    defer std.testing.allocator.free(optimistic_url);
    try std.testing.expectEqualStrings(
        "https://ethereum.operationsolarstorm.org/eth/v1/beacon/light_client/optimistic_update",
        optimistic_url,
    );
}

test "parse genesis and header responses" {
    const root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x4b)));
    const header_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0xaa)));

    var genesis_json = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer genesis_json.deinit();
    try genesis_json.writer.writeAll("{\"data\":{\"genesis_time\":\"1606824023\",\"genesis_validators_root\":\"");
    try genesis_json.writer.writeAll(root[0..]);
    try genesis_json.writer.writeAll("\"}}");
    const genesis_body = try genesis_json.toOwnedSlice();
    defer std.testing.allocator.free(genesis_body);

    const genesis = try beacon_api.parseGenesisResponse(std.testing.allocator, genesis_body);
    try std.testing.expectEqual(@as(u64, 1_606_824_023), genesis.genesis_time);
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0x4b))), &genesis.genesis_validators_root);

    var header_json = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer header_json.deinit();
    try header_json.writer.writeAll("{\"data\":{\"root\":\"");
    try header_json.writer.writeAll(header_root[0..]);
    try header_json.writer.writeAll("\",\"header\":{\"message\":{\"slot\":\"12345\"}}}}");
    const header_body = try header_json.toOwnedSlice();
    defer std.testing.allocator.free(header_body);

    const header = try beacon_api.parseHeaderResponse(std.testing.allocator, header_body);
    try std.testing.expectEqual(@as(u64, 12_345), header.slot);
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0xaa))), &header.root);
}

test "parse genesis and header responses reject malformed startup payloads" {
    try std.testing.expectError(
        error.InvalidDecimalValue,
        beacon_api.parseGenesisResponse(
            std.testing.allocator,
            "{\"data\":{\"genesis_time\":\"not-a-number\",\"genesis_validators_root\":\"0x0000000000000000000000000000000000000000000000000000000000000000\"}}",
        ),
    );

    try std.testing.expectError(
        error.MissingJsonField,
        beacon_api.parseGenesisResponse(
            std.testing.allocator,
            "{\"data\":{\"genesis_time\":\"1606824023\"}}",
        ),
    );

    try std.testing.expectError(
        error.InvalidHexValue,
        beacon_api.parseHeaderResponse(
            std.testing.allocator,
            "{\"data\":{\"root\":\"0xzz00000000000000000000000000000000000000000000000000000000000000\",\"header\":{\"message\":{\"slot\":\"1\"}}}}",
        ),
    );

    try std.testing.expectError(
        error.InvalidDecimalValue,
        beacon_api.parseHeaderResponse(
            std.testing.allocator,
            "{\"data\":{\"root\":\"0x0000000000000000000000000000000000000000000000000000000000000000\",\"header\":{\"message\":{\"slot\":\"not-a-number\"}}}}",
        ),
    );
}

test "parse optimistic update json response" {
    const beacon_parent_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x01)));
    const beacon_state_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x02)));
    const beacon_body_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x03)));

    const execution_parent_hash = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x04)));
    const execution_fee_recipient = beacon_api.bytesToHex(20, @as([20]u8, @splat(0x05)));
    const execution_state_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x06)));
    const execution_receipts_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x07)));
    const execution_logs_bloom = beacon_api.bytesToHex(256, @as([256]u8, @splat(0x08)));
    const execution_prev_randao = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x09)));
    const execution_block_hash = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x0a)));
    const execution_transactions_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x0b)));
    const execution_withdrawals_root = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x0c)));

    const execution_branch_0 = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x0d)));
    const execution_branch_1 = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x0e)));
    const execution_branch_2 = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x0f)));
    const execution_branch_3 = beacon_api.bytesToHex(32, @as([32]u8, @splat(0x10)));

    const sync_committee_bits = @as([64]u8, @splat(0xaa));
    const sync_committee_bits_hex = beacon_api.bytesToHex(64, sync_committee_bits);
    const sync_committee_signature = @as([96]u8, @splat(0xbb));
    const sync_committee_signature_hex = beacon_api.bytesToHex(96, sync_committee_signature);

    var json_builder = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer json_builder.deinit();
    const json_writer = &json_builder.writer;

    try json_writer.writeAll("{\"data\":{\"attested_header\":{\"beacon\":{\"slot\":\"8000000\",\"proposer_index\":\"123\",\"parent_root\":\"");
    try json_writer.writeAll(beacon_parent_root[0..]);
    try json_writer.writeAll("\",\"state_root\":\"");
    try json_writer.writeAll(beacon_state_root[0..]);
    try json_writer.writeAll("\",\"body_root\":\"");
    try json_writer.writeAll(beacon_body_root[0..]);
    try json_writer.writeAll("\"},\"execution\":{\"parent_hash\":\"");
    try json_writer.writeAll(execution_parent_hash[0..]);
    try json_writer.writeAll("\",\"fee_recipient\":\"");
    try json_writer.writeAll(execution_fee_recipient[0..]);
    try json_writer.writeAll("\",\"state_root\":\"");
    try json_writer.writeAll(execution_state_root[0..]);
    try json_writer.writeAll("\",\"receipts_root\":\"");
    try json_writer.writeAll(execution_receipts_root[0..]);
    try json_writer.writeAll("\",\"logs_bloom\":\"");
    try json_writer.writeAll(execution_logs_bloom[0..]);
    try json_writer.writeAll("\",\"prev_randao\":\"");
    try json_writer.writeAll(execution_prev_randao[0..]);
    try json_writer.writeAll("\",\"block_number\":\"9000000\",\"gas_limit\":\"30000000\",\"gas_used\":\"12000000\",\"timestamp\":\"1700000000\",\"base_fee_per_gas\":\"1000000000\",\"block_hash\":\"");
    try json_writer.writeAll(execution_block_hash[0..]);
    try json_writer.writeAll("\",\"transactions_root\":\"");
    try json_writer.writeAll(execution_transactions_root[0..]);
    try json_writer.writeAll("\",\"withdrawals_root\":\"");
    try json_writer.writeAll(execution_withdrawals_root[0..]);
    try json_writer.writeAll("\",\"blob_gas_used\":\"0\",\"excess_blob_gas\":\"0\"},\"execution_branch\":[\"");
    try json_writer.writeAll(execution_branch_0[0..]);
    try json_writer.writeAll("\",\"");
    try json_writer.writeAll(execution_branch_1[0..]);
    try json_writer.writeAll("\",\"");
    try json_writer.writeAll(execution_branch_2[0..]);
    try json_writer.writeAll("\",\"");
    try json_writer.writeAll(execution_branch_3[0..]);
    try json_writer.writeAll("\"]},\"sync_aggregate\":{\"sync_committee_bits\":\"");
    try json_writer.writeAll(sync_committee_bits_hex[0..]);
    try json_writer.writeAll("\",\"sync_committee_signature\":\"");
    try json_writer.writeAll(sync_committee_signature_hex[0..]);
    try json_writer.writeAll("\"},\"signature_slot\":\"8000001\"}}");

    const json_fixture = try json_builder.toOwnedSlice();
    defer std.testing.allocator.free(json_fixture);

    const optimistic_update = try beacon_api.parseOptimisticUpdateResponse(std.testing.allocator, json_fixture);
    try std.testing.expectEqual(@as(u64, 8_000_000), optimistic_update.attested_header.beacon.slot);
    try std.testing.expectEqual(@as(u64, 123), optimistic_update.attested_header.beacon.proposer_index);
    try std.testing.expectEqual(@as(u64, 8_000_001), optimistic_update.signature_slot);
    try std.testing.expectEqualSlices(u8, &sync_committee_bits, &optimistic_update.sync_committee_bits);
    try std.testing.expectEqualSlices(u8, &sync_committee_signature, &optimistic_update.sync_committee_signature);
}

// Regression for finding #5: the light-client parsers previously hard-coded
// pre-Electra branch lengths (parseBranch(6) for finality), so an Electra
// finality_update with a 7-element finality_branch failed with
// InvalidArrayLength. The Deneb case (6 elements) must still parse, and the
// Electra case (7 elements, selected via the "version" field) must now parse.
test "parseFinalityUpdate accepts Deneb (6) and Electra (7) finality branches" {
    // Deneb: 6-element finality branch, no explicit version (defaults to deneb).
    {
        var json_builder = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer json_builder.deinit();
        try writeFinalityUpdateJson(&json_builder.writer, null, 6);
        const json_fixture = try json_builder.toOwnedSlice();
        defer std.testing.allocator.free(json_fixture);

        const finality_update = try beacon_api.parseFinalityUpdateResponse(std.testing.allocator, json_fixture);
        try std.testing.expectEqual(@as(usize, 6), finality_update.finalityBranch().len);
        try std.testing.expectEqual(@as(u64, 8_000_001), finality_update.signature_slot);
    }

    // Electra: 7-element finality branch, selected via the version field.
    {
        var json_builder = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer json_builder.deinit();
        try writeFinalityUpdateJson(&json_builder.writer, "electra", 7);
        const json_fixture = try json_builder.toOwnedSlice();
        defer std.testing.allocator.free(json_fixture);

        const finality_update = try beacon_api.parseFinalityUpdateResponse(std.testing.allocator, json_fixture);
        try std.testing.expectEqual(@as(usize, 7), finality_update.finalityBranch().len);
    }
}

// Regression for finding #5: a Deneb response carrying an Electra-sized
// (7-element) finality branch, or vice versa, must be rejected so the wrong
// gindex/depth is never used during verification.
test "parseFinalityUpdate rejects branch length that mismatches the fork" {
    // Deneb fork but Electra-sized (7) branch -> InvalidArrayLength.
    {
        var json_builder = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer json_builder.deinit();
        try writeFinalityUpdateJson(&json_builder.writer, "deneb", 7);
        const json_fixture = try json_builder.toOwnedSlice();
        defer std.testing.allocator.free(json_fixture);

        try std.testing.expectError(
            error.InvalidArrayLength,
            beacon_api.parseFinalityUpdateResponse(std.testing.allocator, json_fixture),
        );
    }

    // Electra fork but pre-Electra-sized (6) branch -> InvalidArrayLength.
    {
        var json_builder = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer json_builder.deinit();
        try writeFinalityUpdateJson(&json_builder.writer, "electra", 6);
        const json_fixture = try json_builder.toOwnedSlice();
        defer std.testing.allocator.free(json_fixture);

        try std.testing.expectError(
            error.InvalidArrayLength,
            beacon_api.parseFinalityUpdateResponse(std.testing.allocator, json_fixture),
        );
    }
}

test "versioned responses reject non-string version fields with InvalidJsonType" {
    try std.testing.expectError(
        error.InvalidJsonType,
        beacon_api.parseFinalityUpdateResponseWithFork(std.testing.allocator, "{\"version\":123,\"data\":{}}", null),
    );
    try std.testing.expectError(
        error.InvalidJsonType,
        beacon_api.parseOptimisticUpdateResponseWithFork(std.testing.allocator, "{\"version\":true,\"data\":{}}", null),
    );
    try std.testing.expectError(
        error.InvalidJsonType,
        beacon_api.parseBootstrapResponseWithFork(std.testing.allocator, "{\"version\":null,\"data\":{}}", null),
    );
    try std.testing.expectError(
        error.InvalidJsonType,
        beacon_api.parseUpdatesResponseWithFork(std.testing.allocator, "[{\"version\":123,\"data\":{}}]", null),
    );
}
