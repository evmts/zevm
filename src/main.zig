const std = @import("std");
const native_io = zevm.platform.native.io;
const builtin = @import("builtin");
const zevm = @import("zevm");

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = zevm.log.logFn,
};

/// Written when `--authrpc.jwtsecret` is omitted so a consensus client can
/// reuse the same secret across restarts.
const GENERATED_JWT_SECRET_DIR = ".zevm";
const GENERATED_JWT_SECRET_PATH = ".zevm/jwtsecret";
const SHUTDOWN_POLL_NS = 100 * std.time.ns_per_ms;

var shutdown_requested = std.atomic.Value(bool).init(false);

pub fn main(init: std.process.Init) !void {
    const allocator = rootAllocator();
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len >= 2 and std.mem.eql(u8, args[1], "mcp")) {
        if (comptime zevm.mcp.enabled) {
            zevm.mcp.runStdio(allocator, args[2..]) catch |err| {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "zevm mcp: error={s}\nRun `zevm mcp --help` for usage.\n", .{@errorName(err)}) catch "zevm mcp: error\n";
                std.Io.File.stderr().writeStreamingAll(init.io, msg) catch return;
                std.process.exit(2);
            };
            return;
        }
        exitStartupError("mcp subcommand unsupported on this target", .{});
    }

    if (zevm.cli.earlyAction(args[1..])) |action| {
        try printEarlyAction(action);
        return;
    }

    if (!zevm.log.initFromEnv(.info)) {
        zevm.log.warn(.startup, "invalid log level env={s} fallback=info", .{zevm.log.LEVEL_ENV_VAR});
    }
    zevm.telemetry.initFromEnv();
    defer zevm.telemetry.flushTraceFileIfConfigured(allocator);

    var load_diagnostics = zevm.config.LoadDiagnostics{};
    var app_config = zevm.config.loadWithDiagnostics(
        allocator,
        args[1..],
        &load_diagnostics,
    ) catch |err| {
        if (load_diagnostics.config_path) |path| {
            zevm.log.err(.startup, "config load failed path={s} failureClass={s} error={s}", .{
                path,
                load_diagnostics.failure_class.name(),
                @errorName(err),
            });
        } else {
            zevm.log.err(.startup, "config load failed failureClass={s} error={s}", .{
                load_diagnostics.failure_class.name(),
                @errorName(err),
            });
        }
        std.process.exit(1);
    };
    defer app_config.deinit(allocator);

    installShutdownHandlers();
    raiseNofileLimit();

    const allow_dev_methods = app_config.engine_rpc == null and zevm.rpc.server.isLoopbackHost(app_config.rpc.host);
    switch (app_config.mode) {
        .trusted => |trusted_config| {
            zevm.log.info(.startup, "mode selected mode=trusted", .{});
            logForkUrl(trusted_config.fork);
            var node_config = trusted_config.toNodeConfig();
            const preset_genesis_path = materializePresetGenesis(allocator, trusted_config);
            defer if (preset_genesis_path) |path| allocator.free(path);
            if (preset_genesis_path) |path| node_config.genesis_alloc_path = path;

            var chain_evm: ?zevm.chains.MultiChainReusableEvm = null;
            defer if (chain_evm) |*ce| ce.deinit();
            if (trusted_config.chain) |cid| {
                const meta = zevm.chains.metadata(cid);
                zevm.log.info(.startup, "chain preset chain={s} chain_id={} symbol={s} max_code={} block_gas_limit={} precompile_overrides={}", .{
                    meta.name,
                    meta.chain_id,
                    meta.native_symbol,
                    meta.max_bytecode_size,
                    meta.block_gas_limit,
                    meta.precompile_override_count,
                });
                if (cid != .ethereum) {
                    chain_evm = zevm.chains.MultiChainReusableEvm.init(allocator, cid) catch |err|
                        exitStartupError("startup failed phase=chain_preset mode=trusted error={s}", .{@errorName(err)});
                    node_config.evm_backend = chain_evm.?.backend();
                }
            }

            // Runtime initialization validates startup config before the listener opens.
            var node: zevm.exex.NodeWith(zevm.node_runtime.NodeRuntime, .{}) = undefined;
            node.init(
                allocator,
                node_config,
            ) catch |err| exitStartupError("startup failed phase=runtime_init mode=trusted error={s}", .{@errorName(err)});
            defer node.deinit();
            const runtime = &node.runtime;
            runtime.execution_api_timestamps = trusted_config.execution_apis;
            try node.startExtensions();
            var handlers = zevm.rpc.dispatcher.HandlerRegistry{};
            zevm.rpc.dispatch_wiring.install(&handlers, runtime);
            runtime.startBackgroundServices() catch |err| exitStartupError("startup failed phase=background_services mode=trusted error={s}", .{@errorName(err)});
            defer runtime.stopBackgroundServices();

            const p2p_service = startP2p(allocator, runtime, trusted_config);
            defer if (p2p_service) |service| service.stop();

            var fixture_cache_ptr: ?*zevm.rpc.dispatch_wiring.FixtureCache = null;
            defer if (fixture_cache_ptr) |ptr| {
                ptr.deinit(allocator);
                allocator.destroy(ptr);
            };
            if (trusted_config.execution_fixture_rpc_dir) |dir| {
                fixture_cache_ptr = zevm.rpc.dispatch_wiring.loadFixtureCacheFromDir(allocator, dir) catch |err| exitStartupError("startup failed phase=fixture_rpc_cache dir={s} error={s}", .{ dir, @errorName(err) });
                if (fixture_cache_ptr) |ptr| {
                    runtime.fixture_cache = ptr;
                    zevm.log.info(.startup, "execution fixture RPC cache loaded dir={s} entries={}", .{ dir, ptr.entries.items.len });
                } else {
                    zevm.log.warn(.startup, "execution fixture RPC dir empty dir={s}", .{dir});
                }
            }

            var engine_jwt_secret: [zevm.config.ENGINE_JWT_SECRET_BYTES]u8 = undefined;
            defer std.crypto.secureZero(u8, &engine_jwt_secret);

            // Declared before `engine_listener` so LIFO defers stop & join all Engine
            // worker threads BEFORE clearing/zeroizing `shadow_diff_inst`.
            var shadow_diff_inst: ?zevm.rpc.shadow_diff.ShadowDiff = null;
            var shadow_diff_ptr: ?*zevm.rpc.shadow_diff.ShadowDiff = null;
            defer {
                zevm.rpc.shadow_diff.installGlobal(null);
                if (shadow_diff_inst) |*sd| {
                    if (sd.config.jwt_secret) |*secret| std.crypto.secureZero(u8, secret);
                }
            }

            var engine_listener: ?zevm.rpc.server.RpcServer = null;
            defer if (engine_listener) |*listener| listener.deinit();

            if (app_config.engine_rpc) |engine_rpc| {
                resolveEngineJwtSecret(allocator, engine_rpc, &engine_jwt_secret) catch |err| exitStartupError("startup failed phase=engine_jwt_secret mode=trusted error={s}", .{@errorName(err)});
            }
            if (app_config.shadow_diff) |sd_cfg| {
                shadow_diff_inst = zevm.rpc.shadow_diff.ShadowDiff.init(.{
                    .rpc_url = sd_cfg.rpc_url,
                    .engine_url = sd_cfg.engine_url,
                    .jwt_secret = if (app_config.engine_rpc != null) engine_jwt_secret else null,
                    .fail_fast = sd_cfg.fail_fast,
                    .dump_path = sd_cfg.dump_path,
                    .raw_dump = sd_cfg.raw_dump,
                });
                shadow_diff_ptr = &shadow_diff_inst.?;
                zevm.rpc.shadow_diff.installGlobal(shadow_diff_ptr);
                var rpc_url_buf: [256]u8 = undefined;
                var eng_url_buf: [256]u8 = undefined;
                const safe_rpc = if (sd_cfg.rpc_url) |u| zevm.log.redactUrl(&rpc_url_buf, u) else "none";
                const safe_eng = if (sd_cfg.engine_url) |u| zevm.log.redactUrl(&eng_url_buf, u) else "none";
                zevm.log.info(.startup, "shadow_diff enabled fail_fast={} rpc={s} engine={s}", .{
                    sd_cfg.fail_fast,
                    safe_rpc,
                    safe_eng,
                });
            }

            if (app_config.engine_rpc) |engine_rpc| {
                const engine_cfg = engine_rpc.listener();
                engine_listener = zevm.rpc.server.RpcServer.init(
                    allocator,
                    engine_cfg,
                    &handlers,
                    .{
                        .allow_engine_methods = true,
                        .allow_dev_methods = false,
                        .jwt_secret = &engine_jwt_secret,
                        .jwt_max_time_drift_seconds = zevm.rpc.server.DEFAULT_ENGINE_JWT_MAX_TIME_DRIFT_SECONDS,
                        .max_body_bytes = zevm.rpc.server.ENGINE_MAX_BODY_BYTES,
                        .cors_allow_origin = null,
                        .validate_host = if (zevm.rpc.server.isLoopbackHost(engine_cfg.host)) engine_cfg.host else null,
                        .shadow_diff = shadow_diff_ptr,
                    },
                ) catch |err| exitStartupError("startup failed phase=engine_rpc_listener mode=trusted host={s} port={} error={s}", .{
                    engine_rpc.host,
                    engine_rpc.port,
                    @errorName(err),
                });
                engine_listener.?.start() catch |err| exitStartupError("startup failed phase=engine_rpc_listener mode=trusted host={s} port={} error={s}", .{
                    engine_rpc.host,
                    engine_rpc.port,
                    @errorName(err),
                });
            }
            var metrics_server: ?zevm.metrics.MetricsServer = null;
            defer if (metrics_server) |*ms| ms.deinit();
            if (app_config.metrics) |m_cfg| {
                metrics_server = zevm.metrics.MetricsServer.init(allocator, m_cfg.host, m_cfg.port, runtime) catch |err|
                    exitStartupError("startup failed phase=metrics_server host={s} port={} error={s}", .{
                        m_cfg.host,
                        m_cfg.port,
                        @errorName(err),
                    });
                metrics_server.?.start() catch |err|
                    exitStartupError("startup failed phase=metrics_server host={s} port={} error={s}", .{
                        m_cfg.host,
                        m_cfg.port,
                        @errorName(err),
                    });
                zevm.log.info(.startup, "metrics server listening host={s} port={}", .{ m_cfg.host, metrics_server.?.port() });
                if (!metrics_server.?.isLoopbackBound()) {
                    zevm.log.warn(.startup, "metrics server bound to non-loopback address host={s} port={} note=debug_endpoints_unauthenticated", .{ m_cfg.host, metrics_server.?.port() });
                }
            }

            var otlp_pusher = zevm.otel.OtlpPusher.init(
                allocator,
                zevm.cli.VERSION,
                runtime.chain_id,
                if (runtime.full != null) "flat_lsm" else if (runtime.disk != null) "legacy_disk" else "memory",
            );
            otlp_pusher.startIfConfigured();
            defer otlp_pusher.stopAndFlush();

            servePublicRpc(
                allocator,
                app_config.rpc,
                runtime,
                &handlers,
                "trusted",
                allow_dev_methods,
                trusted_config.execution_apis,
                shadow_diff_ptr,
            );
        },
        .light => |light_config| {
            zevm.log.info(.startup, "mode selected mode=light", .{});
            zevm.log.info(.startup, "light network network={s}", .{zevm.cli.networkName(light_config.network)});

            var node: zevm.exex.NodeWith(zevm.node_runtime.NodeRuntime, .{}) = undefined;
            node.init(
                allocator,
                light_config.toNodeConfig(),
            ) catch |err| exitStartupError("startup failed phase=runtime_init mode=light error={s}", .{@errorName(err)});
            defer node.deinit();
            const runtime = &node.runtime;
            try node.startExtensions();
            var handlers = zevm.rpc.dispatcher.HandlerRegistry{};
            zevm.rpc.dispatch_wiring.install(&handlers, runtime);
            runtime.startBackgroundServices() catch |err| exitStartupError("startup failed phase=background_services mode=light error={s}", .{@errorName(err)});
            defer runtime.stopBackgroundServices();

            var shadow_diff_inst: ?zevm.rpc.shadow_diff.ShadowDiff = null;
            var shadow_diff_ptr: ?*zevm.rpc.shadow_diff.ShadowDiff = null;
            defer {
                zevm.rpc.shadow_diff.installGlobal(null);
                if (shadow_diff_inst) |*sd| {
                    if (sd.config.jwt_secret) |*secret| std.crypto.secureZero(u8, secret);
                }
            }
            if (app_config.shadow_diff) |sd_cfg| {
                shadow_diff_inst = zevm.rpc.shadow_diff.ShadowDiff.init(.{
                    .rpc_url = sd_cfg.rpc_url,
                    .fail_fast = sd_cfg.fail_fast,
                    .dump_path = sd_cfg.dump_path,
                    .raw_dump = sd_cfg.raw_dump,
                });
                shadow_diff_ptr = &shadow_diff_inst.?;
                zevm.rpc.shadow_diff.installGlobal(shadow_diff_ptr);
                var rpc_url_buf: [256]u8 = undefined;
                const safe_rpc = if (sd_cfg.rpc_url) |u| zevm.log.redactUrl(&rpc_url_buf, u) else "none";
                zevm.log.info(.startup, "shadow_diff enabled mode=light fail_fast={} rpc={s}", .{ sd_cfg.fail_fast, safe_rpc });
            }
            var metrics_server: ?zevm.metrics.MetricsServer = null;
            defer if (metrics_server) |*ms| ms.deinit();
            if (app_config.metrics) |m_cfg| {
                metrics_server = zevm.metrics.MetricsServer.init(allocator, m_cfg.host, m_cfg.port, runtime) catch |err|
                    exitStartupError("startup failed phase=metrics_server mode=light host={s} port={} error={s}", .{
                        m_cfg.host,
                        m_cfg.port,
                        @errorName(err),
                    });
                metrics_server.?.start() catch |err|
                    exitStartupError("startup failed phase=metrics_server mode=light host={s} port={} error={s}", .{
                        m_cfg.host,
                        m_cfg.port,
                        @errorName(err),
                    });
                zevm.log.info(.startup, "metrics server listening mode=light host={s} port={}", .{ m_cfg.host, metrics_server.?.port() });
                if (!metrics_server.?.isLoopbackBound()) {
                    zevm.log.warn(.startup, "metrics server bound to non-loopback address mode=light host={s} port={} note=debug_endpoints_unauthenticated", .{ m_cfg.host, metrics_server.?.port() });
                }
            }
            var otlp_pusher = zevm.otel.OtlpPusher.init(allocator, zevm.cli.VERSION, runtime.chain_id, "light");
            otlp_pusher.startIfConfigured();
            defer otlp_pusher.stopAndFlush();
            servePublicRpc(allocator, app_config.rpc, runtime, &handlers, "light", allow_dev_methods, false, shadow_diff_ptr);
        },
    }
    zevm.log.info(.startup, "shutdown complete", .{});
}

/// Serves the public listener until SIGINT/SIGTERM. Returning lets the caller's
/// defers stop the engine listener and run `NodeRuntime.deinit`.
fn servePublicRpc(
    allocator: std.mem.Allocator,
    rpc_config: zevm.config.RpcConfig,
    runtime: *zevm.node_runtime.NodeRuntime,
    handlers: *const zevm.rpc.dispatcher.HandlerRegistry,
    comptime mode_name: []const u8,
    allow_dev_methods: bool,
    allow_testing_build_block: bool,
    shadow_diff: ?*zevm.rpc.shadow_diff.ShadowDiff,
) void {
    var listener = zevm.rpc.server.RpcServer.init(allocator, rpc_config, handlers, .{
        .allow_dev_methods = allow_dev_methods,
        .allow_testing_build_block = allow_testing_build_block,
        .validate_host = if (zevm.rpc.server.isLoopbackHost(rpc_config.host)) rpc_config.host else null,
        .shadow_diff = shadow_diff,
    }) catch |err| exitStartupError("startup failed phase=rpc_listener mode=" ++ mode_name ++ " host={s} port={} error={s}", .{
        rpc_config.host,
        rpc_config.port,
        @errorName(err),
    });
    defer listener.deinit();
    var host_buffer: [64]u8 = undefined;
    if (runtime.event_hub != null) runtime.notifyNodeStarted(listener.boundHost(&host_buffer), listener.address().getPort());
    defer runtime.notifyNodeStopping();

    const watcher = std.Thread.spawn(.{}, shutdownWatcher, .{&listener}) catch |err| exitStartupError("startup failed phase=shutdown_watcher mode=" ++ mode_name ++ " error={s}", .{@errorName(err)});
    defer watcher.join();

    listener.run() catch |err| exitStartupError("startup failed phase=rpc_listener mode=" ++ mode_name ++ " host={s} port={} error={s}", .{
        rpc_config.host,
        rpc_config.port,
        @errorName(err),
    });
    // Release the watcher if `run` returned for a reason other than a signal.
    listener.stop_requested.store(true, .seq_cst);
}

fn shutdownWatcher(listener: *zevm.rpc.server.RpcServer) void {
    while (!shutdown_requested.load(.seq_cst)) {
        if (listener.stop_requested.load(.seq_cst)) return;
        native_io.sleep(SHUTDOWN_POLL_NS);
    }
    zevm.log.info(.startup, "shutdown requested reason=signal", .{});
    listener.requestShutdown();
}

/// The handler only flips an atomic; the watcher thread does the real work
/// outside signal context. A second signal exits immediately.
fn handleShutdownSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    if (shutdown_requested.swap(true, .seq_cst)) {
        std.c._exit(130);
    }
}

fn installShutdownHandlers() void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const action = std.posix.Sigaction{
        .handler = .{ .handler = handleShutdownSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
}

/// Loads the configured or persisted JWT secret. On first startup, writes a
/// CSPRNG secret (hex, mode 0600) for the consensus client.
fn resolveEngineJwtSecret(
    allocator: std.mem.Allocator,
    engine_rpc: zevm.config.EngineRpcConfig,
    out: *[zevm.config.ENGINE_JWT_SECRET_BYTES]u8,
) !void {
    if (engine_rpc.jwt_secret_file) |path| {
        out.* = try zevm.config.loadJwtSecretFile(allocator, path);
        zevm.log.info(.startup, "engine jwt secret loaded path={s}", .{path});
        return;
    }

    if (zevm.config.loadJwtSecretFile(allocator, GENERATED_JWT_SECRET_PATH)) |secret| {
        out.* = secret;
        zevm.log.info(.startup, "engine jwt secret loaded path={s}", .{GENERATED_JWT_SECRET_PATH});
        return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    try std.Io.Dir.cwd().createDirPath(native_io.handle(), GENERATED_JWT_SECRET_DIR);
    const file = try std.Io.Dir.cwd().createFile(native_io.handle(), GENERATED_JWT_SECRET_PATH, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer std.Io.Dir.cwd().deleteFile(native_io.handle(), GENERATED_JWT_SECRET_PATH) catch |cleanup_err| {
        zevm.log.warn(.startup, "engine_jwt_cleanup_failed path={s} error={s}", .{
            GENERATED_JWT_SECRET_PATH,
            @errorName(cleanup_err),
        });
    };
    defer file.close(native_io.handle());

    try native_io.handle().randomSecure(out);
    var hex = std.fmt.bytesToHex(out.*, .lower);
    defer std.crypto.secureZero(u8, &hex);
    try file.writeStreamingAll(native_io.handle(), &hex);
    zevm.log.warn(.startup, "engine jwt secret generated path={s} hint=pass_--authrpc.jwtsecret_to_pin_a_secret", .{GENERATED_JWT_SECRET_PATH});
}

fn logForkUrl(fork_config: ?zevm.config.ForkConfig) void {
    const fork = fork_config orelse return zevm.log.info(.startup, "fork url url=null", .{});
    var url_buffer: [256]u8 = undefined;
    const safe_url = zevm.log.redactUrl(&url_buffer, fork.url);
    if (fork.block_number) |fork_block_number| {
        zevm.log.info(.startup, "fork url url={s} block_number={}", .{ safe_url, fork_block_number });
    } else {
        zevm.log.info(.startup, "fork url url={s} block_number=latest", .{safe_url});
    }
}

/// Writes the `--network` preset genesis file (`<datadir>/genesis-<network>.json`,
/// or a per-user temp directory without `--datadir`) and returns its path.
/// Returns null when no preset is selected.
fn materializePresetGenesis(allocator: std.mem.Allocator, trusted_config: zevm.config.TrustedConfig) ?[]u8 {
    const network = trusted_config.network orelse return null;
    const preset = zevm.network_presets.get(network) orelse
        exitStartupError("startup failed phase=preset_genesis error=UnsupportedNetwork", .{});
    const path = zevm.network_presets_genesis.materialize(allocator, preset, trusted_config.datadir) catch |err|
        exitStartupError("startup failed phase=preset_genesis network={s} error={s}", .{
            preset.name(),
            @errorName(err),
        });
    const hash_hex = std.fmt.bytesToHex(preset.genesis_hash, .lower);
    zevm.log.info(.startup, "network preset network={s} chain_id={} genesis_hash=0x{s} genesis_file={s}", .{
        preset.name(),
        preset.chain_id,
        &hash_hex,
        path,
    });
    return path;
}

/// Starts devp2p when `--p2p-port`, `--bootnodes`, `--max-peers`, `--snap`
/// or `--fork-policy` is set.
/// The node identity persists in `<datadir>/nodekey` when `--datadir` is set.
/// `ZEVM_ALLOCATOR=c` selects libc malloc instead of the SMP allocator and
/// `ZEVM_HEAP_ACCOUNTING=1` adds live-byte counters to `/metrics`. Both exist
/// to attribute memory growth; the defaults are unchanged.
fn rootAllocator() std.mem.Allocator {
    const use_libc = if (native_io.getenv("ZEVM_ALLOCATOR")) |name| std.mem.eql(u8, name, "c") else false;
    const base = if (builtin.link_libc and use_libc) std.heap.c_allocator else std.heap.smp_allocator;
    const accounting = if (native_io.getenv("ZEVM_HEAP_ACCOUNTING")) |value| std.mem.eql(u8, value, "1") else false;
    return if (accounting) zevm.heap_accounting.install(base) else base;
}

fn startP2p(
    allocator: std.mem.Allocator,
    runtime: *zevm.node_runtime.NodeRuntime,
    trusted_config: zevm.config.TrustedConfig,
) ?*zevm.p2p.Service {
    const p2p_config = trusted_config.p2p orelse return null;
    const bootnodes = if (p2p_config.bootnodes) |text|
        zevm.p2p.service.parseBootnodes(allocator, text) catch |err|
            exitStartupError("startup failed phase=p2p_bootnodes error={s}", .{@errorName(err)})
    else
        &.{};
    defer if (bootnodes.len > 0) allocator.free(bootnodes);
    const node_key = zevm.p2p.service.loadOrCreateNodeKey(allocator, trusted_config.datadir) catch |err|
        exitStartupError("startup failed phase=p2p_nodekey error={s}", .{@errorName(err)});
    const use_snap = p2p_config.snap or trusted_config.sync_mode == .snap;
    return zevm.p2p.Service.start(allocator, runtime, .{
        .port = p2p_config.port,
        .bootnodes = bootnodes,
        .max_peers = p2p_config.max_peers,
        .node_key = node_key,
        .auto_sync = trusted_config.sync_mode != .snap,
        .snap = use_snap,
        .auto_snap = trusted_config.sync_mode == .snap,
        .sync = .{ .fork_policy = switch (p2p_config.fork_policy) {
            .extend_only => .extend_only,
            .longest_chain => .longest_chain,
        } },
    }) catch |err|
        exitStartupError("startup failed phase=p2p_listener port={} error={s}", .{ p2p_config.port, @errorName(err) });
}

fn printEarlyAction(action: zevm.cli.EarlyAction) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(native_io.handle(), &buffer);
    switch (action) {
        .help => try stdout.interface.writeAll(zevm.cli.usage),
        .version => try stdout.interface.print("zevm {s}\n", .{zevm.cli.VERSION}),
        .list_chains => {
            try stdout.interface.writeAll("NAME                 CHAIN_ID    SYMBOL  HARDFORK  MAX_CODE   GAS_LIMIT        COLD_ACC/SLOAD  PRECOMPILES\n");
            for (zevm.chains.ALL) |cid| {
                const m = zevm.chains.metadata(cid);
                try stdout.interface.print("{s: <20} {d: <11} {s: <7} {s: <9} {d: <10} {d: <16} {d}/{d:<10} {d}\n", .{
                    m.name,
                    m.chain_id,
                    m.native_symbol,
                    @tagName(m.hardfork),
                    m.max_bytecode_size,
                    m.block_gas_limit,
                    m.cold_account_access_cost,
                    m.cold_sload_cost,
                    m.precompile_override_count,
                });
            }
        },
    }
    try stdout.interface.flush();
}

fn raiseNofileLimit() void {
    if (comptime builtin.os.tag == .windows or builtin.target.cpu.arch.isWasm()) return;
    const desired: std.posix.rlim_t = 262_144;
    const current = std.posix.getrlimit(.NOFILE) catch |err| {
        zevm.log.debug(.startup, "nofile_getrlimit_failed error={s}", .{@errorName(err)});
        return;
    };
    const target: std.posix.rlim_t = @min(current.max, desired);
    if (current.cur >= target) return;
    std.posix.setrlimit(.NOFILE, .{ .cur = target, .max = current.max }) catch |err| {
        const fallback: std.posix.rlim_t = @min(current.max, 10_240);
        if (fallback > current.cur) {
            std.posix.setrlimit(.NOFILE, .{ .cur = fallback, .max = current.max }) catch |err2| {
                zevm.log.warn(.startup, "nofile_setrlimit_failed cur={} max={} error={s}", .{
                    current.cur,
                    current.max,
                    @errorName(err2),
                });
                return;
            };
            zevm.log.info(.startup, "nofile_limit_raised prev={} cur={} max={}", .{
                current.cur,
                fallback,
                current.max,
            });
            return;
        }
        zevm.log.warn(.startup, "nofile_setrlimit_failed cur={} max={} error={s}", .{
            current.cur,
            current.max,
            @errorName(err),
        });
        return;
    };
    zevm.log.info(.startup, "nofile_limit_raised prev={} cur={} max={}", .{
        current.cur,
        target,
        current.max,
    });
}

fn exitStartupError(comptime fmt: []const u8, args: anytype) noreturn {
    zevm.log.err(.startup, fmt, args);
    std.process.exit(1);
}
