//! Keeps a light node current without operator action: follows the verified
//! head in the background, rotates execution endpoints after a failed read,
//! and re-syncs from the last verified checkpoint after `status = "error"`.
//!
//! Nothing here trusts an endpoint. Recovery and fallback only choose which
//! endpoint is asked. Every response passes the normal consensus and proof
//! verification before it changes runtime state.
const std = @import("std");
const runtime = @import("node/runtime.zig");
const light_endpoints = @import("light_endpoints.zig");
const light_subscriptions = @import("light_subscriptions.zig");
const log = @import("log.zig");

/// Interval between background head checks. The engine contacts the beacon
/// endpoint at most once per slot unless the previous attempt failed.
pub const FOLLOW_POLL_MS: u64 = 1_000;
const STOP_POLL_MS: u64 = 100;

/// Moves light execution reads to the next configured endpoint after `err`.
/// Returns true when the caller should repeat the request: `err` is an
/// upstream or verification failure and `attempt` has not yet covered every
/// endpoint. The caller holds the runtime lock.
pub fn retryOnNextProofEndpoint(rt: *runtime.NodeRuntime, err: anyerror, attempt: usize) bool {
    const light = if (rt.light) |*state| state else return false;
    // An injected resolver receives the endpoint list whole and has no fallback.
    if (light.proof_source.resolver != null) return false;
    const total = light_endpoints.count(light.proof_source.url);
    if (attempt + 1 >= total or !light_endpoints.isProofEndpointFailure(err)) return false;
    const previous = light.proof_source.active % total;
    light.proof_source.active = (previous + 1) % total;
    log.warn(.consensus_sync, "execution endpoint failover error={s} from_index={} to_index={} endpoints={}", .{
        @errorName(err),
        previous,
        light.proof_source.active,
        total,
    });
    return true;
}

/// Checkpoint a recovery sync bootstraps from: the latest verified finalized
/// root when one exists, otherwise the startup checkpoint.
fn recoveryCheckpoint(light: *const runtime.LightModeState) [32]u8 {
    if (light.engine.has_verified_store) {
        if (light.engine.lastCheckpoint()) |verified| return verified;
    }
    return light.startup_checkpoint;
}

/// Re-runs consensus sync when light status is `error` and the bounded
/// backoff has elapsed. The verified store is replaced only by a fully
/// verified new one. Returns true when the node recovered. The caller holds
/// the runtime lock.
pub fn recoverIfDue(rt: *runtime.NodeRuntime) bool {
    const light = if (rt.light) |*state| state else return false;
    if (light.effectiveStatus() != .err) return false;
    const now = light.engine.nowUnixSeconds();
    if (!light.recovery.due(now)) return false;

    var engine = light.engine;
    engine.sync(rt.allocator, recoveryCheckpoint(light), .{ .source = "recovery" }) catch |err| {
        light.engine.active_endpoint = engine.active_endpoint;
        const delay = light.recovery.recordFailure(now);
        log.warn(.consensus_sync, "light_sync_recovery_failed error={s} failures={} retry_in_seconds={}", .{
            @errorName(err),
            light.recovery.failures,
            delay,
        });
        return false;
    };
    std.debug.assert(engine.has_verified_store and engine.status == .synced);

    const failures = light.recovery.failures;
    const previous_head = light.optimisticHead();
    light.engine = engine;
    light.safe_slot = light.finalizedSlot();
    rt.head_block_number = light.engine.store.optimistic_header.execution.block_number;
    light.recordCurrentHeads(rt.allocator) catch |err| {
        log.warn(.consensus_sync, "light_sync_recovery_head_record_failed error={s}", .{@errorName(err)});
    };
    light.persistLatestCheckpoint(rt.allocator);
    light.recovery.reset();
    log.info(.consensus_sync, "light_sync_recovered failed_attempts={} head_block_number={} safe_slot={}", .{
        failures,
        rt.head_block_number,
        light.safe_slot,
    });
    light_subscriptions.publishAdvance(rt, previous_head);
    return true;
}

/// One background step: recover from `error` when due, then advance the
/// verified head. Advancing publishes subscription notifications and
/// persists a newly finalized checkpoint. The caller holds the runtime lock.
pub fn tick(rt: *runtime.NodeRuntime, advance_backoff: *light_endpoints.Backoff) void {
    const light = if (rt.light) |*state| state else return;
    if (!light.ready()) {
        // Attempts recovery when due and emits status transition events.
        rt.refreshLightSyncForStatus();
        return;
    }
    const now = light.engine.nowUnixSeconds();
    if (!advance_backoff.due(now)) return;
    rt.advanceLightSync() catch |err| {
        const delay = advance_backoff.recordFailure(now);
        log.debug(.consensus_sync, "light_follow_advance_failed error={s} retry_in_seconds={}", .{
            @errorName(err),
            delay,
        });
        return;
    };
    advance_backoff.reset();
}

/// Background follow loop. Runs on the light sync task after the startup
/// sync until a stop is requested. Hosts whose scheduler cannot sleep
/// (browser, manual test schedulers) advance on request instead.
pub fn run(rt: *runtime.NodeRuntime) void {
    const scheduler = rt.platform.scheduler orelse return;
    if (scheduler.vtable.sleepMs == null) return;
    {
        rt.runtime_mutex.lock();
        defer rt.runtime_mutex.unlock();
        const light = if (rt.light) |*state| state else return;
        if (!light.advance_on_request) return;
    }
    log.info(.consensus_sync, "light_follow_started poll_ms={}", .{FOLLOW_POLL_MS});
    var advance_backoff: light_endpoints.Backoff = .{};
    while (sleepUnlessStopped(rt, scheduler, FOLLOW_POLL_MS)) {
        // Never block on the lock: shutdown joins this task while holding it.
        if (!rt.runtime_mutex.tryLock()) continue;
        defer rt.runtime_mutex.unlock();
        if (rt.light_sync_stop_requested.load(.seq_cst)) break;
        tick(rt, &advance_backoff);
    }
    log.info(.consensus_sync, "light_follow_stopped", .{});
}

fn sleepUnlessStopped(rt: *runtime.NodeRuntime, scheduler: anytype, total_ms: u64) bool {
    var remaining = total_ms;
    while (remaining > 0) {
        if (rt.light_sync_stop_requested.load(.seq_cst)) return false;
        const slice: u64 = @min(remaining, STOP_POLL_MS);
        scheduler.sleepMs(slice);
        remaining -= slice;
    }
    return !rt.light_sync_stop_requested.load(.seq_cst);
}

test {
    _ = @import("light_follow_test.zig");
}
