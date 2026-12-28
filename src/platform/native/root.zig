//! Native platform composition root bundling OS clock, HTTP transport,
//! thread scheduler, filesystem stores, CSPRNG, stderr logging, and native
//! BLS/KZG crypto verifiers.
const std = @import("std");
const builtin = @import("builtin");
const services_mod = @import("../services.zig");
pub const clock = @import("clock.zig");
pub const http = @import("http.zig");
pub const scheduler = @import("scheduler.zig");
pub const store = @import("store.zig");
pub const executor = @import("executor.zig");
pub const crypto = @import("crypto.zig");
pub const entropy = @import("entropy.zig");
pub const observability = @import("observability.zig");

/// Stateless native services suitable as a default when callers do not
/// construct a long-lived `NativePlatform` lifecycle handle.
pub fn statelessServices() services_mod.PlatformServices {
    return .{
        .clock = clock.NativeClock.clock(),
        .http = http.NativeHttpTransport.stateless(),
        .scheduler = scheduler.NativeScheduler.stateless(),
        .checkpoint_store = store.FsCheckpointStore.store(),
        .artifact_store = store.FsArtifactStore.store(),
        .log_sink = observability.StderrLogSink.sink(),
        .entropy = entropy.NativeEntropy.entropy(),
        .allow_background_threads = true,
    };
}

/// Target-appropriate default services resolved once at the platform boundary:
/// pure freestanding defaults on WASI/freestanding targets, stateless native OS
/// services on desktop/server OS targets.
pub fn defaultServices() services_mod.PlatformServices {
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) {
        return services_mod.PlatformServices.freestanding();
    }
    return statelessServices();
}

/// Owning lifecycle container for native host platform services.
/// Must be pinned in memory while `services()` is in use; call `deinit()`
/// after the node shuts down to join scheduled threads and free KZG settings.
pub const NativePlatform = struct {
    http_transport: http.NativeHttpTransport = .{},
    task_scheduler: scheduler.NativeScheduler,
    bls: crypto.NativeBlsVerifier = .{},
    kzg: crypto.NativeKzgVerifier = .{},

    pub fn init(allocator: std.mem.Allocator) NativePlatform {
        return .{
            .task_scheduler = scheduler.NativeScheduler.init(allocator),
        };
    }

    pub fn deinit(self: *NativePlatform) void {
        self.task_scheduler.deinit();
        self.kzg.deinit();
    }

    pub fn services(self: *NativePlatform) services_mod.PlatformServices {
        return .{
            .clock = clock.NativeClock.clock(),
            .http = self.http_transport.transport(),
            .scheduler = self.task_scheduler.scheduler(),
            .checkpoint_store = store.FsCheckpointStore.store(),
            .artifact_store = store.FsArtifactStore.store(),
            .bls_verifier = self.bls.verifier(),
            .kzg_verifier = self.kzg.verifier(),
            .log_sink = observability.StderrLogSink.sink(),
            .entropy = entropy.NativeEntropy.entropy(),
            .allow_background_threads = true,
        };
    }
};

test {
    if (builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
        _ = @import("crypto.zig");
        _ = @import("clock.zig");
        _ = @import("entropy.zig");
        _ = @import("observability.zig");
        _ = @import("scheduler.zig");
    }
}

pub const io = @import("io.zig");
