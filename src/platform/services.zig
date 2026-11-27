//! Unified platform capability bundle injected into ZEVM core components.
//!
//! Core modules inspect capabilities via `PlatformServices` (`hasHttp()`,
//! `hasScheduler()`, `hasCheckpointStore()`, `hasBls()`, `hasKzg()`) rather
//! than branching on `builtin.os.tag == .wasi` or `builtin.target.cpu.arch`.
const std = @import("std");
const clock_mod = @import("clock.zig");
const http_mod = @import("http.zig");
const scheduler_mod = @import("scheduler.zig");
const store_mod = @import("store.zig");
const crypto_mod = @import("crypto.zig");
const observability_mod = @import("observability.zig");
const entropy_mod = @import("entropy.zig");

pub const PlatformServices = struct {
    clock: clock_mod.Clock = clock_mod.NullClock.clock(),
    http: ?http_mod.HttpTransport = null,
    scheduler: ?scheduler_mod.Scheduler = null,
    checkpoint_store: ?store_mod.CheckpointStore = null,
    artifact_store: ?store_mod.ArtifactStore = null,
    bls_verifier: ?crypto_mod.BlsVerifier = null,
    kzg_verifier: ?crypto_mod.KzgVerifier = null,
    log_sink: observability_mod.LogSink = observability_mod.NullLogSink.sink(),
    entropy: ?entropy_mod.Entropy = null,
    /// True when the host platform permits spawning native background threads
    /// even if no custom `Scheduler` VTable is supplied.
    allow_background_threads: bool = false,

    /// Pure freestanding default bundle with zero OS/network/filesystem/thread
    /// dependencies. Suitable for browsers, Cloudflare Workers, embedded WASM,
    /// and isolated unit tests.
    pub fn freestanding() PlatformServices {
        return .{};
    }

    pub fn hasHttp(self: PlatformServices) bool {
        return self.http != null;
    }

    pub fn hasScheduler(self: PlatformServices) bool {
        return self.scheduler != null;
    }

    pub fn hasBackgroundExecution(self: PlatformServices) bool {
        return self.scheduler != null or self.allow_background_threads;
    }

    pub fn hasCheckpointStore(self: PlatformServices) bool {
        return self.checkpoint_store != null;
    }

    pub fn hasArtifactStore(self: PlatformServices) bool {
        return self.artifact_store != null;
    }

    pub fn hasBls(self: PlatformServices) bool {
        return self.bls_verifier != null;
    }

    pub fn hasKzg(self: PlatformServices) bool {
        return self.kzg_verifier != null;
    }

    pub fn logger(self: PlatformServices) observability_mod.Logger {
        return .{
            .sink = self.log_sink,
            .clock = self.clock,
        };
    }
};

test "PlatformServices.freestanding exposes pure zero-OS defaults" {
    const services = PlatformServices.freestanding();
    try std.testing.expect(!services.hasHttp());
    try std.testing.expect(!services.hasScheduler());
    try std.testing.expect(!services.hasCheckpointStore());
    try std.testing.expect(!services.hasArtifactStore());
    try std.testing.expect(!services.hasBls());
    try std.testing.expect(!services.hasKzg());
    try std.testing.expectEqual(@as(u64, 0), services.clock.nowUnixSeconds());
}
