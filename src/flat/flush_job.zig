//! One two-phase flush of the canonical chain `persisted -> target`.
//!
//! Pure OS-free module (`std.fs` and `std.Thread` forbidden).
//!
//! ```text
//! foreground              any thread (one writer)        foreground
//! FlatDb.beginFlush  -->  stage(): read pre-images  -->  FlatDb publishes:
//!   pins the chain        commit(): one atomic batch       floor, cache, layers
//! ```
//!
//! A job owns its arena and scratch buffer and reads the pinned layers and the
//! KV store only, so `run` may execute off the foreground thread. The layers on
//! `chain` are immutable and `FlatDb` frees none of them before it publishes or
//! abandons the job. The batch carries `meta.persisted`, so a crash at any point
//! leaves the store at the old marker or the new one, never between.
const std = @import("std");
const builtin = @import("builtin");
const kv_mod = @import("../platform/kv.zig");
const codec = @import("codec.zig");
const layer_mod = @import("layer.zig");
const history = @import("history.zig");

pub const Phase = enum(u8) { planned, staged, committed, failed };

/// Deterministic fault points for tests. Production builds never read these.
pub const Fault = enum(u8) { none, before_stage, before_commit };
pub var test_fault: std.atomic.Value(Fault) = .init(.none);
/// Jobs that still fail; the fault clears itself when this reaches zero.
pub var test_fault_budget: std.atomic.Value(u32) = .init(0);

/// Arms `fault` for the next `times` jobs.
pub fn injectFault(fault: Fault, times: u32) void {
    test_fault_budget.store(times, .release);
    test_fault.store(if (times == 0) .none else fault, .release);
}

fn faultFires(fault: Fault) bool {
    if (!builtin.is_test) return false;
    if (test_fault.load(.acquire) != fault) return false;
    if (test_fault_budget.fetchSub(1, .acq_rel) == 1) test_fault.store(.none, .release);
    return true;
}

pub const FlushJob = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    kv: kv_mod.KvBackend,
    scratch: std.ArrayList(u8) = .{},
    /// Oldest first; the slice is owned by `gpa`, the layers by `LayerTree`.
    chain: []const *const layer_mod.BlockLayer,
    base: codec.PersistedMarker,
    target: codec.PersistedMarker,
    history_floor: u64,
    retention: ?u64,
    durable: bool,
    /// Approximate RAM held by the pinned layers.
    pinned_bytes: usize,
    /// Arena bytes of the staged batch; valid once the job is done.
    staged_bytes: usize = 0,
    batch: ?history.StagedBatch = null,
    phase: Phase = .planned,
    err: ?anyerror = null,
    /// Filled by the runner; zero when it does not time phases.
    stage_ns: u64 = 0,
    commit_ns: u64 = 0,
    /// Written last by the executing thread, read by the foreground.
    done: std.atomic.Value(bool) = .init(false),

    pub fn destroy(self: *FlushJob) void {
        const gpa = self.gpa;
        self.arena.deinit();
        self.scratch.deinit(gpa);
        gpa.free(self.chain);
        gpa.destroy(self);
    }

    pub fn isDone(self: *const FlushJob) bool {
        return self.done.load(.acquire);
    }

    /// Reads pre-images and builds the atomic batch. Writes nothing.
    pub fn stage(self: *FlushJob) void {
        std.debug.assert(self.phase == .planned);
        std.debug.assert(self.chain.len > 0);
        self.batch = self.stageBatch() catch |err| return self.fail(err);
        std.debug.assert(std.mem.eql(u8, &self.batch.?.marker.hash, &self.target.hash));
        self.staged_bytes = self.arena.queryCapacity();
        self.phase = .staged;
    }

    fn stageBatch(self: *FlushJob) !history.StagedBatch {
        if (faultFires(.before_stage)) return error.InjectedPersistFault;
        return history.stageChain(.{
            .kv = self.kv,
            .gpa = self.gpa,
            .scratch = &self.scratch,
            .history_floor = self.history_floor,
            .retention = self.retention,
        }, self.arena.allocator(), self.chain);
    }

    /// Writes the staged batch. After a failure the store still holds `base`.
    pub fn commit(self: *FlushJob) void {
        if (self.phase != .staged) return;
        if (faultFires(.before_commit)) return self.fail(error.InjectedPersistFault);
        self.kv.write(self.batch.?.ops, self.durable) catch |err| return self.fail(err);
        self.phase = .committed;
    }

    /// Stages, commits and marks the job done. The single-writer entry point.
    pub fn run(self: *FlushJob) void {
        std.debug.assert(!self.isDone());
        self.stage();
        self.commit();
        self.finish();
    }

    /// Marks the job done after `stage` and `commit` ran separately.
    pub fn finish(self: *FlushJob) void {
        std.debug.assert(self.phase == .committed or self.phase == .failed);
        self.done.store(true, .release);
    }

    fn fail(self: *FlushJob, err: anyerror) void {
        self.err = err;
        self.phase = .failed;
    }
};

/// What a finished job did, kept by `FlatDb` for the persistence controller.
pub const Outcome = struct {
    target: codec.PersistedMarker,
    err: ?anyerror,
    stats: history.StageStats,
    staged_bytes: usize,
    stage_ns: u64,
    commit_ns: u64,
};
