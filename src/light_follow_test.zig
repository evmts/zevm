//! Checkpoint persistence, endpoint fallback and automatic recovery against
//! the in-process fixture chain.
const std = @import("std");
const native_io = @import("platform/native/io.zig");
const fixture = @import("light_fixture_test.zig");
const follow = @import("light_follow.zig");
const checkpoint = @import("checkpoint.zig");
const dispatcher = @import("rpc/dispatcher.zig");
const dispatch_wiring = @import("rpc/dispatch_wiring.zig");
const platform = @import("platform/root.zig");
const j = @import("light_query_json.zig");

fn tmpPath(tmp: *std.testing.TmpDir) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/checkpoints", .{tmp.sub_path});
}

test "light sync persists each verified finalized checkpoint and a restart resumes from it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(&tmp);
    defer std.testing.allocator.free(dir);
    const store = platform.native.store.FsCheckpointStore.store();
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    const startup = chain.checkpoint();

    {
        var rt = try fixture.initRuntime(&chain, .{
            .checkpoint = startup,
            .checkpoint_dir = dir,
            .checkpoint_store = store,
        });
        defer rt.deinit();
        try std.testing.expect(!checkpoint.checkpointExists(dir));
        try rt.startLightSync();
        try std.testing.expectEqual(startup, try checkpoint.loadCheckpoint(std.testing.allocator, dir));

        // A finality update the endpoint cannot prove must not reach disk.
        try chain.finalizeHead();
        chain.endpoint("beacon.test", .lying);
        try std.testing.expect(std.meta.isError(rt.advanceLightSync()));
        try std.testing.expectEqual(startup, try checkpoint.loadCheckpoint(std.testing.allocator, dir));

        chain.endpoint("beacon.test", .healthy);
        try rt.advanceLightSync();
        try std.testing.expect(!std.mem.eql(u8, &startup, &chain.checkpoint()));
        try std.testing.expectEqual(chain.checkpoint(), rt.lightLastCheckpoint().?);
        try std.testing.expectEqual(chain.checkpoint(), try checkpoint.loadCheckpoint(std.testing.allocator, dir));
    }

    // No explicit checkpoint: the persisted root wins over the baked default.
    var resumed = try fixture.initRuntime(&chain, .{ .checkpoint_dir = dir, .checkpoint_store = store });
    defer resumed.deinit();
    try std.testing.expectEqualStrings("persisted", resumed.lightCheckpointSource().?.name());
    try std.testing.expectEqual(chain.checkpoint(), resumed.light.?.startup_checkpoint);
    try resumed.startLightSync();
    try std.testing.expect(resumed.isLightReady());
    try std.testing.expectEqual(chain.headNumber(), resumed.head_block_number);

    // An explicit checkpoint still outranks the persisted one.
    var explicit = try fixture.initRuntime(&chain, .{
        .checkpoint = startup,
        .checkpoint_dir = dir,
        .checkpoint_store = store,
    });
    defer explicit.deinit();
    try std.testing.expectEqualStrings("explicit", explicit.lightCheckpointSource().?.name());
    try std.testing.expectEqual(startup, explicit.light.?.startup_checkpoint);
}

test "consensus sync fails over between beacon endpoints and never accepts an unverified answer" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    chain.endpoint("beacon-a.test", .down);
    chain.endpoint("beacon-b.test", .healthy);
    var rt = try fixture.initRuntime(&chain, .{
        .consensus = "http://beacon-a.test, http://beacon-b.test",
        .checkpoint = chain.checkpoint(),
    });
    defer rt.deinit();

    try rt.startLightSync();
    try std.testing.expect(rt.isLightReady());
    try std.testing.expectEqual(@as(usize, 1), rt.light.?.engine.active_endpoint);
    try std.testing.expectEqual(@as(usize, 1), chain.requests("beacon-a.test"));

    // The working endpoint stays active, so the dead one is not asked again.
    try chain.addEmptyBlock();
    try rt.advanceLightSync();
    try std.testing.expectEqual(@as(usize, 1), chain.requests("beacon-a.test"));
    try std.testing.expectEqual(chain.headNumber(), rt.head_block_number);

    // The active endpoint starts lying: its update fails verification and the
    // first endpoint, healthy again, supplies the verified head.
    chain.endpoint("beacon-a.test", .healthy);
    chain.endpoint("beacon-b.test", .lying);
    try chain.addEmptyBlock();
    try rt.advanceLightSync();
    try std.testing.expectEqual(@as(usize, 0), rt.light.?.engine.active_endpoint);
    try std.testing.expectEqual(chain.headNumber(), rt.head_block_number);

    // Every endpoint failing keeps the last verified head and stays ready.
    chain.endpoint("beacon-a.test", .down);
    const verified = rt.head_block_number;
    try chain.addEmptyBlock();
    try std.testing.expect(std.meta.isError(rt.advanceLightSync()));
    try std.testing.expectEqual(verified, rt.head_block_number);
    try std.testing.expect(rt.isLightReady());
}

test "light advance keeps published heads coherent when optimistic fetch fails after finality" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    try rt.startLightSync();

    const finalized = rt.lightFinalizedSlot();
    const head = rt.head_block_number;
    try chain.finalizeHead();
    chain.endpoint("/light_client/optimistic_update", .down);
    try std.testing.expect(std.meta.isError(rt.advanceLightSync()));
    try std.testing.expect(rt.isLightReady());
    try std.testing.expectEqual(finalized, rt.lightFinalizedSlot());
    try std.testing.expectEqual(finalized, rt.lightSafeSlot());
    try std.testing.expectEqual(head, rt.head_block_number);

    chain.endpoint("/light_client/optimistic_update", .healthy);
    try rt.advanceLightSync();
    try std.testing.expect(rt.lightFinalizedSlot() > finalized);
    try std.testing.expectEqual(rt.lightFinalizedSlot(), rt.lightSafeSlot());
    try std.testing.expectEqual(chain.headNumber(), rt.head_block_number);
}

test "light reads fail over between execution endpoints and verify every answer" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    chain.endpoint("execution-a.test", .lying);
    chain.endpoint("execution-b.test", .healthy);
    var rt = try fixture.initRuntime(&chain, .{
        .execution = "http://execution-a.test,http://execution-b.test",
        .checkpoint = chain.checkpoint(),
    });
    defer rt.deinit();
    try rt.startLightSync();
    var handlers: dispatcher.HandlerRegistry = .{};
    dispatch_wiring.install(&handlers, &rt);

    var response = try fixture.call(&handlers, "eth_getBlockByNumber", "[\"latest\",false]");
    defer response.deinit(std.testing.allocator);
    try std.testing.expect(response.error_value == null);
    try std.testing.expectEqual(chain.headHash(), try j.fixed(32, try j.field(response.result.?, "hash")));
    try std.testing.expectEqual(@as(usize, 1), chain.requests("execution-a.test"));
    try std.testing.expectEqual(@as(usize, 1), rt.light.?.proof_source.active);

    // With every endpoint lying the read fails closed with a proof error.
    chain.endpoint("execution-b.test", .lying);
    var failed = try fixture.call(&handlers, "eth_getBlockByNumber", "[\"latest\",false]");
    defer failed.deinit(std.testing.allocator);
    try std.testing.expectEqual(dispatcher.RuntimeErrorCode.PROOF_VERIFY_FAILED, failed.error_value.?.code);

    // A caller-input error is returned at once without asking another endpoint.
    const before = chain.requests("execution-a.test") + chain.requests("execution-b.test");
    var invalid = try fixture.call(&handlers, "eth_getBlockByNumber", "[\"latest\"]");
    defer invalid.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, -32602), invalid.error_value.?.code);
    try std.testing.expectEqual(before, chain.requests("execution-a.test") + chain.requests("execution-b.test"));
}

test "light status error recovers automatically with bounded backoff" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    chain.endpoint("beacon.test", .down);
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint(), .advance_on_request = true });
    defer rt.deinit();

    try std.testing.expect(std.meta.isError(rt.startLightSync()));
    try std.testing.expectEqualStrings("err", @tagName(rt.lightStatus()));
    const after_startup = chain.requests("beacon.test");

    // The first status poll retries at once, fails, and schedules a retry.
    rt.refreshLightSyncForStatus();
    try std.testing.expectEqual(after_startup + 1, chain.requests("beacon.test"));
    try std.testing.expectEqual(@as(u32, 1), rt.light.?.recovery.failures);
    // Polls inside the backoff window do not contact the endpoint.
    rt.refreshLightSyncForStatus();
    try rt.refreshLightSyncForRequest();
    try std.testing.expectEqual(after_startup + 1, chain.requests("beacon.test"));

    // The window doubles after each failure.
    chain.advanceClock(1);
    rt.refreshLightSyncForStatus();
    try std.testing.expectEqual(after_startup + 2, chain.requests("beacon.test"));
    chain.advanceClock(1);
    rt.refreshLightSyncForStatus();
    try std.testing.expectEqual(after_startup + 2, chain.requests("beacon.test"));

    // Once the endpoint answers again the node recovers without a restart.
    chain.endpoint("beacon.test", .healthy);
    chain.advanceClock(1);
    rt.refreshLightSyncForStatus();
    try std.testing.expectEqualStrings("synced", @tagName(rt.lightStatus()));
    try std.testing.expect(rt.isLightReady());
    try std.testing.expectEqual(chain.headNumber(), rt.head_block_number);
    try std.testing.expectEqual(@as(u32, 0), rt.light.?.recovery.failures);
}

test "a synced node that reaches error re-syncs from its last verified checkpoint" {
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    var rt = try fixture.initRuntime(&chain, .{ .checkpoint = chain.checkpoint() });
    defer rt.deinit();
    try rt.startLightSync();
    try chain.finalizeHead();
    try rt.advanceLightSync();
    const verified = rt.lightLastCheckpoint().?;
    try std.testing.expectEqual(chain.checkpoint(), verified);

    // Incoherent head slots report `error` and stop serving reads.
    rt.light.?.safe_slot = 0;
    try std.testing.expectEqualStrings("err", @tagName(rt.lightStatus()));
    try std.testing.expect(follow.recoverIfDue(&rt));
    try std.testing.expect(rt.isLightReady());
    try std.testing.expectEqual(verified, rt.lightLastCheckpoint().?);
    try std.testing.expectEqual(chain.headNumber(), rt.head_block_number);
    // A healthy node is left alone.
    try std.testing.expect(!follow.recoverIfDue(&rt));
}

test "background follow advances the head, persists finality and recovers after an outage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpPath(&tmp);
    defer std.testing.allocator.free(dir);
    var chain: fixture.Chain = undefined;
    try chain.init(std.testing.allocator);
    defer chain.deinit();
    var rt = try fixture.initRuntime(&chain, .{
        .checkpoint = chain.checkpoint(),
        .checkpoint_dir = dir,
        .checkpoint_store = platform.native.store.FsCheckpointStore.store(),
        .scheduler = platform.native.scheduler.NativeScheduler.stateless(),
        .advance_on_request = true,
    });
    defer rt.deinit();
    try rt.startBackgroundServices();
    try waitForHead(&rt, chain.headNumber());

    try chain.finalizeHead();
    try waitForHead(&rt, chain.headNumber());
    try std.testing.expectEqual(chain.checkpoint(), try checkpoint.loadCheckpoint(std.testing.allocator, dir));

    // An outage keeps the verified head. The loop catches up afterwards.
    chain.endpoint("beacon.test", .down);
    try chain.addEmptyBlock();
    native_io.sleep(1500 * std.time.ns_per_ms);
    try std.testing.expect(headNumber(&rt) < chain.headNumber());
    chain.endpoint("beacon.test", .healthy);
    chain.advanceClock(follow_backoff_ceiling_seconds);
    try waitForHead(&rt, chain.headNumber());
}

const follow_backoff_ceiling_seconds: u64 = 60;

fn headNumber(rt: *@import("node/runtime.zig").NodeRuntime) u64 {
    rt.runtime_mutex.lock();
    defer rt.runtime_mutex.unlock();
    return if (rt.isLightReady()) rt.head_block_number else 0;
}

fn waitForHead(rt: *@import("node/runtime.zig").NodeRuntime, number: u64) !void {
    var waited: usize = 0;
    while (headNumber(rt) != number and waited < 1000) : (waited += 1) native_io.sleep(10 * std.time.ns_per_ms);
    try std.testing.expectEqual(number, headNumber(rt));
}
