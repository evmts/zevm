//! Platform dependency-injection contracts and host adapters.
//!
//! Core ZEVM modules depend exclusively on the pure interfaces in this module
//! (`Clock`, `HttpTransport`, `Scheduler`, `CheckpointStore`, `ArtifactStore`,
//! `BlsVerifier`, `KzgVerifier`, `LogSink`, `Entropy`, `PlatformServices`).
//! OS-specific implementations live under `native` and are wired only at host
//! composition roots (`main.zig`, native C ABI, N-API).
pub const clock = @import("clock.zig");
pub const http = @import("http.zig");
pub const scheduler = @import("scheduler.zig");
pub const store = @import("store.zig");
pub const kv = @import("kv.zig");
pub const executor = @import("executor.zig");
pub const crypto = @import("crypto.zig");
pub const entropy = @import("entropy.zig");
pub const observability = @import("observability.zig");
pub const services = @import("services.zig");
pub const native = @import("native/root.zig");

pub const Clock = clock.Clock;
pub const NullClock = clock.NullClock;
pub const ManualClock = clock.ManualClock;

pub const HttpTransport = http.HttpTransport;
pub const HttpRequest = http.Request;
pub const HttpResponse = http.Response;
pub const RpcRequest = http.RpcRequest;
pub const RpcTransport = http.RpcTransport;
pub const NullHttpTransport = http.NullHttpTransport;
pub const MockHttpTransport = http.MockHttpTransport;

pub const Scheduler = scheduler.Scheduler;
pub const NullScheduler = scheduler.NullScheduler;
pub const ManualScheduler = scheduler.ManualScheduler;

pub const CheckpointStore = store.CheckpointStore;
pub const ArtifactStore = store.ArtifactStore;
pub const MemoryCheckpointStore = store.MemoryCheckpointStore;
pub const MemoryArtifactStore = store.MemoryArtifactStore;

pub const Column = kv.Column;
pub const KvBackend = kv.KvBackend;
pub const KvOp = kv.Op;
pub const KvEntry = kv.Entry;
pub const KvIterator = kv.Iterator;
pub const MemKv = kv.MemKv;

pub const Executor = executor.Executor;
pub const ExecutorTask = executor.Task;
pub const InlineExecutor = executor.InlineExecutor;

pub const BlsVerifier = crypto.BlsVerifier;
pub const KzgVerifier = crypto.KzgVerifier;
pub const UnsupportedBlsVerifier = crypto.UnsupportedBlsVerifier;
pub const UnsupportedKzgVerifier = crypto.UnsupportedKzgVerifier;

pub const Entropy = entropy.Entropy;
pub const DeterministicEntropy = entropy.DeterministicEntropy;

pub const LogSink = observability.LogSink;
pub const Logger = observability.Logger;
pub const NullLogSink = observability.NullLogSink;
pub const BufferLogSink = observability.BufferLogSink;

pub const PlatformServices = services.PlatformServices;

test {
    _ = @import("clock.zig");
    _ = @import("http.zig");
    _ = @import("scheduler.zig");
    _ = @import("store.zig");
    _ = @import("kv.zig");
    _ = @import("executor.zig");
    _ = @import("crypto.zig");
    _ = @import("entropy.zig");
    _ = @import("observability.zig");
    _ = @import("services.zig");
    _ = @import("native/root.zig");
}
