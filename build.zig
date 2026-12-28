const builtin = @import("builtin");
const std = @import("std");

const ModuleSet = struct {
    rust_crypto: RustCrypto,
    primitives_mod: *std.Build.Module,
    state_manager_mod: *std.Build.Module,
    blockchain_mod: *std.Build.Module,
    crypto_mod: *std.Build.Module,
    kzg_mod: *std.Build.Module,
    precompiles_mod: *std.Build.Module,
    voltaire_precompiles_mod: *std.Build.Module,
    precompile_options_mod: *std.Build.Module,
    jsonrpc_mod: *std.Build.Module,
    guillotine_mini_mod: *std.Build.Module,
    guillotine_mod: ?*std.Build.Module,
    guillotine_precompiles_mod: ?*std.Build.Module,
    guillotine_chains_mod: ?*std.Build.Module,
    guillotine_layer2_mod: ?*std.Build.Module,
    zevm_build_options_mod: *std.Build.Module,
    zevm_mod: *std.Build.Module,
    c_kzg_include_path: std.Build.LazyPath,
    blst_include_path: std.Build.LazyPath,
};

/// Native crypto every ZEVM artifact links: Voltaire's Rust archive and the
/// C libsecp256k1 that sender recovery and ECRECOVER call.
const RustCrypto = struct {
    build_step: ?*std.Build.Step,
    archive: std.Build.LazyPath,
    secp256k1: *std.Build.Step.Compile,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const skip_rust_build = b.option(bool, "skip-rust-build", "Skip invoking cargo build for Voltaire Rust crypto (caller pre-built it)") orelse false;
    const lto_option = b.option(bool, "lto", "Enable LLVM LTO for release executables and shared libraries (defaults to true for ReleaseFast/ReleaseSmall)");
    const want_lto = lto_option orelse defaultWantsLto(target, optimize);
    const release_optimize = b.option(
        std.builtin.OptimizeMode,
        "release-optimize",
        "Optimize mode for release-binaries and npm-platform-artifacts (defaults to -Doptimize when non-Debug, else ReleaseFast)",
    ) orelse (if (optimize != .Debug) optimize else .ReleaseFast);
    const link_metal = b.option(bool, "gpu-metal", "Link the optional Apple silicon shadow executor from tools/metal/build.sh") orelse false;
    if (link_metal and (target.result.os.tag != .macos or target.result.cpu.arch != .aarch64))
        std.debug.panic("-Dgpu-metal requires macOS on Apple silicon", .{});
    const test_filter = b.option([]const u8, "test-filter", "Run matching ZEVM module tests (e.g. safety_rpc_fuzz_test)");
    const test_filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
    const target_supports_guillotine = !target.result.cpu.arch.isWasm() and target.result.ptrBitWidth() >= 64;
    const evm_backend_opt = b.option(
        []const u8,
        "evm-backend",
        "Default native EVM backend: guillotine (default on 64-bit native) or guillotine-mini",
    ) orelse (if (target_supports_guillotine) "guillotine" else "guillotine-mini");
    const default_use_guillotine = if (std.mem.eql(u8, evm_backend_opt, "guillotine-mini"))
        false
    else if (std.mem.eql(u8, evm_backend_opt, "guillotine"))
        target_supports_guillotine
    else
        std.debug.panic("unsupported -Devm-backend={s} (expected 'guillotine-mini' or 'guillotine')", .{evm_backend_opt});
    const enable_guillotine = ((b.option(bool, "enable-guillotine", "Compile the Guillotine EVM backend (default: true on 64-bit native)") orelse default_use_guillotine) or default_use_guillotine) and target_supports_guillotine;
    const guillotine_path_opt = b.option(
        []const u8,
        "guillotine-path",
        "Guillotine source root (contains src/); defaults to .deps/guillotine",
    );
    const guillotine_root: ?std.Build.LazyPath = if (enable_guillotine) resolveGuillotineRoot(b, guillotine_path_opt) else null;
    guillotine_mini_path_override = b.option(
        []const u8,
        "guillotine-mini-path",
        "Guillotine Mini checkout to compile instead of .deps/guillotine-mini (absolute or cwd-relative)",
    );
    const fuzz_filter = b.option([]const u8, "fuzz-filter", "Filter tests in the fuzz and fuzz-c-abi steps");
    const fuzz_filters: []const []const u8 = if (fuzz_filter) |filter| &.{filter} else &.{};

    const launch_policy_preflight_step = b.step("launch-policy-preflight", "Check that locally built executables can launch on this host");
    if (builtin.os.tag == .macos) {
        const launch_policy_preflight_cmd = b.addSystemCommand(&.{ "bun", "tools/macos_launch_policy_preflight.js" });
        launch_policy_preflight_cmd.setName("launch-policy-preflight");
        launch_policy_preflight_step.dependOn(&launch_policy_preflight_cmd.step);
    }

    const release_metadata_exe = b.addExecutable(.{
        .name = "release-metadata",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/release_metadata.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });

    const release_metadata_step = b.step("release-metadata", "Generate release metadata artifacts");
    const release_metadata_cmd = b.addRunArtifact(release_metadata_exe);
    release_metadata_cmd.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| {
        release_metadata_cmd.addArgs(args);
    }
    release_metadata_step.dependOn(&release_metadata_cmd.step);

    const qualification_check_exe = b.addExecutable(.{
        .name = "qualification-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/qualification_check.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });

    const qualification_check_step = b.step("qualification-check", "Validate release qualification assertion map");
    const qualification_check_cmd = b.addRunArtifact(qualification_check_exe);
    qualification_check_cmd.step.dependOn(launch_policy_preflight_step);
    qualification_check_cmd.addArg("--map");
    qualification_check_cmd.addFileArg(b.path("docs/specs/qualification/assertion-map.json"));
    if (b.args) |args| {
        qualification_check_cmd.addArgs(args);
    }
    qualification_check_step.dependOn(&qualification_check_cmd.step);

    const test_graph_check_exe = b.addExecutable(.{
        .name = "test-graph-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/test_graph_check.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });

    const arch_purity_check_exe = b.addExecutable(.{
        .name = "arch-purity-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/arch_purity_check.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const run_arch_purity_check = b.addRunArtifact(arch_purity_check_exe);
    run_arch_purity_check.step.dependOn(launch_policy_preflight_step);
    const arch_purity_check_step = b.step("arch-purity-check", "Verify core modules contain no direct OS/target-gate leaks");
    arch_purity_check_step.dependOn(&run_arch_purity_check.step);

    const dependency_preflight_exe = b.addExecutable(.{
        .name = "dependency-preflight",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dependency_preflight.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });

    const dependency_preflight_step = b.step("dependency-preflight", "Validate package dependency pins and optional expected revisions");
    const dependency_preflight_cmd = b.addRunArtifact(dependency_preflight_exe);
    dependency_preflight_cmd.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| {
        dependency_preflight_cmd.addArgs(args);
    }
    dependency_preflight_step.dependOn(&dependency_preflight_cmd.step);

    const qualification_check_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/qualification_check.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
        .filters = test_filters,
    });
    const run_qualification_check_tests = b.addRunArtifact(qualification_check_tests);
    run_qualification_check_tests.step.dependOn(launch_policy_preflight_step);
    const dependency_preflight_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dependency_preflight.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
        .filters = test_filters,
    });
    const run_dependency_preflight_tests = b.addRunArtifact(dependency_preflight_tests);
    run_dependency_preflight_tests.step.dependOn(launch_policy_preflight_step);
    const run_test_graph_check = b.addRunArtifact(test_graph_check_exe);
    run_test_graph_check.step.dependOn(launch_policy_preflight_step);

    const release_binaries_step = b.step("release-binaries", "Build the selected target's release ZEVM CLI under zig-out/dist/<target>/bin");
    const npm_platform_step = b.step("npm-platform-artifacts", "Build the selected target's release Node-API addon under zig-out/npm/prebuilds");
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const requested_ecmult_window = b.option(
        u8,
        "wasm-ecmult-window",
        "libsecp256k1 ECMULT_WINDOW_SIZE for the browser reactor, 2..15 (default: 10, a 32 KiB table; 15 is 1 MiB)",
    ) orelse 10;
    if (requested_ecmult_window < 2 or requested_ecmult_window > 15) {
        // Same path as a malformed -D value: the build runner exits non-zero
        // for every requested step instead of building some of them.
        std.log.err(
            "-Dwasm-ecmult-window={d} is out of range: use 2..15 (the vendored table stops at 15)",
            .{requested_ecmult_window},
        );
        b.invalid_user_input = true;
    }
    wasm_ecmult_window = std.math.clamp(requested_ecmult_window, 2, 15);
    const wasm_deps = voltaireDependency(b, wasm_target, .ReleaseSmall);
    const wasm_light_deps = voltaireDependencyWithOptions(b, wasm_target, .ReleaseSmall, false);
    const wasm_rust_crypto = configureRustCrypto(b, wasm_target, "wasm32-unknown-unknown", .ReleaseSmall, wasm_deps, true);
    const wasm_strip = b.option(bool, "wasm-strip", "Strip the browser reactor name section (default: true)") orelse true;
    // Binaryen is a host tool, not a Zig dependency. Default: optimize the
    // installed reactors when a `wasm-opt` that accepts `--skip-pass` is on
    // PATH (tested: Binaryen version_116 and version_123); -Dwasm-opt=true requires one.
    const wasm_opt_mode = b.option(bool, "wasm-opt", "Run Binaryen wasm-opt -Oz on zevm.wasm and zevm-light.wasm (default: when a wasm-opt with --skip-pass is on PATH)");
    const wasm_opt_program = findWasmOpt(b);
    const run_wasm_opt = wasm_opt_mode orelse (wasm_opt_program != null);
    const wasm_opt_missing: ?*std.Build.Step = if (wasm_opt_program == null)
        &b.addFail("wasm-opt: put a Binaryen wasm-opt that accepts --skip-pass on PATH, or pass -Dwasm-opt=false").step
    else
        null;

    // Combined reactor: trusted dev node, blob KZG, and the light client.
    const reactor = addBrowserReactor(b, wasm_target, wasm_deps, wasm_rust_crypto, .{
        .name = "zevm",
        .root_source = "src/browser.zig",
        .light_only = false,
        .strip = wasm_strip,
        .exports = &.{
            "zevm_alloc",
            "zevm_free",
            "zevm_node_create",
            "zevm_node_destroy",
            "zevm_node_rpc",
            "zevm_node_begin",
            "zevm_node_step",
            "zevm_node_respond",
            "zevm_node_free_response",
            "zevm_light_create",
            "zevm_light_destroy",
            "zevm_light_begin",
            "zevm_light_step",
            "zevm_light_respond",
            "zevm_light_status_json",
        },
    });
    const reactor_bin = if (run_wasm_opt) addWasmOpt(b, wasm_opt_program, reactor.getEmittedBin(), "zevm.wasm") else reactor.getEmittedBin();
    const wasm_install = b.addInstallFile(reactor_bin, "npm/browser/zevm.wasm");
    if (run_wasm_opt) if (wasm_opt_missing) |failure| wasm_install.step.dependOn(failure);
    b.step("wasm", "Build the browser execution reactor (wasm-opt -Oz when available)").dependOn(&wasm_install.step);
    // Explicit optimized copy; fails when no suitable wasm-opt is on PATH.
    // A separate file: `zig build wasm wasm-opt` must not race two installs to one path.
    const wasm_opt_install = b.addInstallFile(addWasmOpt(b, wasm_opt_program, reactor.getEmittedBin(), "zevm.wasm"), "npm/browser/zevm.opt.wasm");
    if (wasm_opt_missing) |failure| wasm_opt_install.step.dependOn(failure);
    b.step("wasm-opt", "Also write npm/browser/zevm.opt.wasm via Binaryen wasm-opt -Oz (needs wasm-opt on PATH)")
        .dependOn(&wasm_opt_install.step);

    // Light-only reactor: `light_only_wasm` comptime-removes trusted mode and
    // `wasm_light_deps` compiles out `StateBackend` so light WASM stays 0-byte overhead.
    const light_reactor = addBrowserReactor(b, wasm_target, wasm_light_deps, wasm_rust_crypto, .{
        .name = "zevm-light",
        .root_source = "src/browser_light_entry.zig",
        .light_only = true,
        .strip = wasm_strip,
        .exports = &.{
            "zevm_alloc",
            "zevm_free",
            "zevm_node_free_response",
            "zevm_light_create",
            "zevm_light_destroy",
            "zevm_light_begin",
            "zevm_light_step",
            "zevm_light_respond",
            "zevm_light_status_json",
        },
    });
    const light_bin = if (run_wasm_opt) addWasmOpt(b, wasm_opt_program, light_reactor.getEmittedBin(), "zevm-light.wasm") else light_reactor.getEmittedBin();
    const wasm_light_install = b.addInstallFile(light_bin, "npm/browser/zevm-light.wasm");
    if (run_wasm_opt) if (wasm_opt_missing) |failure| wasm_light_install.step.dependOn(failure);
    b.step("wasm-light", "Build the light-client-only browser reactor (wasm-opt -Oz when available)")
        .dependOn(&wasm_light_install.step);
    const rust_target = rustTargetTriple(target) orelse {
        const failure = b.addFail(if (target.result.cpu.arch == .wasm64)
            "ZEVM does not support wasm64"
        else
            b.fmt("ZEVM has no Voltaire Rust crypto target for {s}", .{target.result.zigTriple(b.allocator) catch unreachable}));
        b.getInstallStep().dependOn(&failure.step);
        release_binaries_step.dependOn(&failure.step);
        npm_platform_step.dependOn(&failure.step);
        return;
    };

    const voltaire = voltaireDependency(b, target, optimize);
    const rust_crypto = configureRustCrypto(b, target, rust_target, optimize, voltaire, skip_rust_build);
    const modules = createModuleSet(b, target, optimize, "zevm", voltaire, rust_crypto, default_use_guillotine, guillotine_root, false, link_metal);
    const mod = modules.zevm_mod;

    const exe = addZevmCli(b, target, optimize, modules, want_lto);
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(launch_policy_preflight_step);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Tests
    const mod_tests = b.addTest(.{
        .root_module = mod,
        .filters = test_filters,
    });
    linkRustSupport(mod_tests, target, rust_crypto);
    const run_mod_tests = b.addRunArtifact(mod_tests);
    run_mod_tests.step.dependOn(launch_policy_preflight_step);

    // Linking test support must not add the Rust archive to the production module.
    const kzg_tests = b.addTest(.{
        .root_module = createKzgModule(
            b,
            target,
            optimize,
            modules.crypto_mod,
            modules.c_kzg_include_path,
            modules.blst_include_path,
        ),
        .filters = test_filters,
    });
    linkRustSupport(kzg_tests, target, rust_crypto);
    const run_kzg_tests = b.addRunArtifact(kzg_tests);
    run_kzg_tests.step.dependOn(launch_policy_preflight_step);

    const precompiles_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/native_precompiles.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "primitives", .module = modules.primitives_mod },
                .{ .name = "crypto", .module = modules.crypto_mod },
                .{ .name = "voltaire_precompiles", .module = modules.voltaire_precompiles_mod },
                .{ .name = "kzg_verification", .module = modules.kzg_mod },
                .{ .name = "precompile_options", .module = modules.precompile_options_mod },
            },
        }),
        .filters = test_filters,
    });
    linkRustSupport(precompiles_tests, target, rust_crypto);
    const run_precompiles_tests = b.addRunArtifact(precompiles_tests);
    run_precompiles_tests.step.dependOn(launch_policy_preflight_step);

    const c_bindings_test_mod = createCBindingsModule(b, target, optimize, modules);
    const c_bindings_tests = b.addTest(.{
        .root_module = c_bindings_test_mod,
        .filters = test_filters,
    });
    c_bindings_tests.linkLibC();
    linkRustSupport(c_bindings_tests, target, rust_crypto);
    const run_c_bindings_tests = b.addRunArtifact(c_bindings_tests);
    run_c_bindings_tests.step.dependOn(launch_policy_preflight_step);

    const abi_tests_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/abi_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "primitives", .module = modules.primitives_mod },
            },
        }),
        .filters = test_filters,
    });
    linkRustSupport(abi_tests_tests, target, rust_crypto);
    const run_abi_tests_tests = b.addRunArtifact(abi_tests_tests);
    run_abi_tests_tests.step.dependOn(launch_policy_preflight_step);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = modules.primitives_mod },
            .{ .name = "state-manager", .module = modules.state_manager_mod },
            .{ .name = "blockchain", .module = modules.blockchain_mod },
            .{ .name = "crypto", .module = modules.crypto_mod },
            .{ .name = "precompiles", .module = modules.precompiles_mod },
            .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
            .{ .name = "zevm_build_options", .module = modules.zevm_build_options_mod },
            .{ .name = "kzg_verification", .module = modules.kzg_mod },
            .{ .name = "jsonrpc", .module = modules.jsonrpc_mod },
        },
    });
    if (modules.guillotine_mod) |g_mod| fuzz_mod.addImport("guillotine", g_mod);
    if (modules.guillotine_precompiles_mod) |gp_mod| fuzz_mod.addImport("guillotine_precompiles", gp_mod);
    if (modules.guillotine_chains_mod) |gc_mod| fuzz_mod.addImport("guillotine_chains", gc_mod);
    if (modules.guillotine_layer2_mod) |gl_mod| fuzz_mod.addImport("guillotine_layer2", gl_mod);
    fuzz_mod.addIncludePath(modules.c_kzg_include_path);
    fuzz_mod.addIncludePath(modules.blst_include_path);

    const fuzz_tests = b.addTest(.{
        .name = "zevm-fuzz",
        .root_module = fuzz_mod,
        .filters = fuzz_filters,
        .use_llvm = true,
    });
    linkRustSupport(fuzz_tests, target, rust_crypto);
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    run_fuzz_tests.step.dependOn(launch_policy_preflight_step);

    const c_abi_fuzz_c_mod = createCBindingsModule(b, target, optimize, modules);
    const c_abi_fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tools/c_abi_fuzz_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c_bindings", .module = c_abi_fuzz_c_mod },
        },
    });
    const c_abi_fuzz_tests = b.addTest(.{
        .name = "zevm-c-abi-fuzz",
        .root_module = c_abi_fuzz_mod,
        .filters = fuzz_filters,
        .use_llvm = true,
    });
    c_abi_fuzz_tests.linkLibC();
    linkRustSupport(c_abi_fuzz_tests, target, rust_crypto);
    const run_c_abi_fuzz_tests = b.addRunArtifact(c_abi_fuzz_tests);
    run_c_abi_fuzz_tests.step.dependOn(launch_policy_preflight_step);

    const fuzz_c_abi_step = b.step("fuzz-c-abi", "Run C ABI fuzz and property tests (supports -Dfuzz-filter and --fuzz on Linux)");
    fuzz_c_abi_step.dependOn(&run_c_abi_fuzz_tests.step);

    const fuzz_step = b.step("fuzz", "Run all zevm fuzz and property suites (supports -Dfuzz-filter and --fuzz on Linux)");
    fuzz_step.dependOn(&run_fuzz_tests.step);
    if (fuzz_filter == null) {
        fuzz_step.dependOn(&run_c_abi_fuzz_tests.step);
    }

    const fuzz_campaign_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_campaign_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = modules.primitives_mod },
            .{ .name = "state-manager", .module = modules.state_manager_mod },
            .{ .name = "blockchain", .module = modules.blockchain_mod },
            .{ .name = "crypto", .module = modules.crypto_mod },
            .{ .name = "precompiles", .module = modules.precompiles_mod },
            .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
            .{ .name = "zevm_build_options", .module = modules.zevm_build_options_mod },
            .{ .name = "kzg_verification", .module = modules.kzg_mod },
            .{ .name = "jsonrpc", .module = modules.jsonrpc_mod },
        },
    });
    if (modules.guillotine_mod) |g_mod| fuzz_campaign_mod.addImport("guillotine", g_mod);
    if (modules.guillotine_precompiles_mod) |gp_mod| fuzz_campaign_mod.addImport("guillotine_precompiles", gp_mod);
    if (modules.guillotine_chains_mod) |gc_mod| fuzz_campaign_mod.addImport("guillotine_chains", gc_mod);
    if (modules.guillotine_layer2_mod) |gl_mod| fuzz_campaign_mod.addImport("guillotine_layer2", gl_mod);
    fuzz_campaign_mod.addIncludePath(modules.c_kzg_include_path);
    fuzz_campaign_mod.addIncludePath(modules.blst_include_path);

    const fuzz_campaign_exe = b.addExecutable(.{
        .name = "zevm-fuzz-campaign",
        .root_module = fuzz_campaign_mod,
        .use_llvm = true,
    });
    linkRustSupport(fuzz_campaign_exe, target, rust_crypto);
    const run_fuzz_campaign = b.addRunArtifact(fuzz_campaign_exe);
    run_fuzz_campaign.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| run_fuzz_campaign.addArgs(args);
    const fuzz_campaign_step = b.step(
        "fuzz-campaign",
        "Run multi-threaded havoc fuzz campaign across FullNode/FlatDB/PathTrie/LSM/SnapSync/P2P targets",
    );
    fuzz_campaign_step.dependOn(&run_fuzz_campaign.step);

    const lean_diff_fuzz = b.addExecutable(.{
        .name = "lean-diff-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/lean_diff_fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zevm", .module = modules.zevm_mod },
                .{ .name = "primitives", .module = modules.primitives_mod },
                .{ .name = "precompiles", .module = modules.precompiles_mod },
                .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
            },
        }),
    });
    linkRustSupport(lean_diff_fuzz, target, rust_crypto);
    const run_lean_diff_fuzz = b.addRunArtifact(lean_diff_fuzz);
    run_lean_diff_fuzz.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| {
        run_lean_diff_fuzz.addArgs(args);
    } else {
        run_lean_diff_fuzz.addArgs(&.{ "--lean-bin", "spec/lean/.lake/build/bin/zevm-spec" });
    }
    const diff_fuzz_lean_step = b.step("diff-fuzz-lean", "Run differential fuzzing comparing Zig implementations against the Lean 4 reference spec");
    diff_fuzz_lean_step.dependOn(&run_lean_diff_fuzz.step);

    // 4-Layer Formal Verification (Guillotine style: SMT-LIB2, LLVM 20 SSA IR, Lean 4, Zean AIR)
    const verify_voltaire = if (optimize == .ReleaseFast) voltaire else voltaireDependency(b, target, .ReleaseFast);
    const verify_modules = if (optimize == .ReleaseFast)
        modules
    else
        createModuleSet(b, target, .ReleaseFast, "zevm-verify", verify_voltaire, rust_crypto, false, null, false, false);
    const verify_exports_mod = b.createModule(.{
        .root_source_file = b.path("verify/zig/verify_exports.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "zevm", .module = verify_modules.zevm_mod },
        },
    });
    const verify_exports_obj = b.addObject(.{
        .name = "zevm_verify_exports",
        .root_module = verify_exports_mod,
        .use_llvm = true,
    });
    const run_verify_ir = b.addSystemCommand(&.{ "python3", "verify/llvm/llvm_ir_verify.py" });
    run_verify_ir.addFileArg(verify_exports_obj.getEmittedLlvmIr());
    const verify_ir_step = b.step("verify-ir", "Verify compiled Zig ReleaseFast LLVM 20 SSA IR equivalence and Alive2 UB-freedom via Bitwuzla/Z3");
    verify_ir_step.dependOn(&run_verify_ir.step);

    const run_verify_smt = b.addSystemCommand(&.{ "python3", "verify/smt/run_smt_suite.py", "--solver", "auto" });
    const verify_smt_step = b.step("verify-smt", "Run Bitwuzla/Z3 SMT-LIB2 bitvector formal proofs with SHA-256 source-pin drift guard");
    verify_smt_step.dependOn(&run_verify_smt.step);

    const run_verify_lean = b.addSystemCommand(&.{
        "bash",
        "-c",
        "export PATH=\"$HOME/.elan/bin:$PATH\" && cd spec/lean && lake build",
    });
    const verify_lean_step = b.step("verify-lean", "Build and kernel-check Lean 4 ZevmSpec proofs and executable reference oracle");
    verify_lean_step.dependOn(&run_verify_lean.step);

    const run_verify_zean = b.addSystemCommand(&.{
        "bash",
        "-c",
        "export PATH=\"$HOME/.elan/bin:$PATH\" && " ++
            "if [ -n \"${ZEAN_BIN:-}\" ] && [ -n \"${ZEAN_TOOLCHAIN:-}\" ]; then " ++
            "ev=$(mktemp -d) && rmdir \"$ev\" && trap 'rm -rf \"$ev\"' EXIT && " ++
            "\"$ZEAN_BIN\" verify/zean/zevm_client_ops.json --check --toolchain \"$ZEAN_TOOLCHAIN\" --evidence \"$ev\"; " ++
            "fi && " ++
            "cd verify/lean && lake build ZevmZean",
    });
    const verify_zean_step = b.step("verify-zean", "Kernel-check direct Zig 0.17.1 AIR -> Lean 4 Zean proofs in verify/lean/ZevmZean/");
    verify_zean_step.dependOn(&run_verify_zean.step);

    const verify_formal_step = b.step("verify-formal", "Run all 4 formal verification layers: SMT-LIB2, ReleaseFast LLVM IR, Lean 4, and Zean AIR");
    verify_formal_step.dependOn(verify_smt_step);
    verify_formal_step.dependOn(verify_ir_step);
    verify_formal_step.dependOn(verify_lean_step);
    verify_formal_step.dependOn(verify_zean_step);

    // MEMORY.md audit: every production allocation, free, thread spawn, and FFI
    // symbol must carry an exact operation signature, proof links, and a
    // safety argument. Any undocumented memory operation fails this step.
    const run_memory_audit_self_test = b.addSystemCommand(&.{ "python3", "scripts/check-memory-audit.py", "--self-test" });
    const run_memory_audit_rows = b.addSystemCommand(&.{ "python3", "scripts/memory-audit-rows.py", "--check" });
    const run_memory_audit = b.addSystemCommand(&.{ "python3", "scripts/check-memory-audit.py", "--stats" });
    run_memory_audit.step.dependOn(&run_memory_audit_self_test.step);
    run_memory_audit.step.dependOn(&run_memory_audit_rows.step);
    const check_memory_audit_step = b.step(
        "check-memory-audit",
        "Fail if any production allocation, free, thread spawn, or FFI symbol is missing from MEMORY.md",
    );
    check_memory_audit_step.dependOn(&run_memory_audit.step);
    verify_formal_step.dependOn(check_memory_audit_step);

    const startup_smoke_step = b.step("startup-smoke", "Run executable startup failure smoke tests");
    const startup_smoke_files = b.addWriteFiles();

    const missing_config_smoke = b.addRunArtifact(exe);
    missing_config_smoke.step.dependOn(launch_policy_preflight_step);
    missing_config_smoke.addArgs(&.{ "--config", ".zig-cache/startup-smoke/missing.json" });
    missing_config_smoke.expectExitCode(1);
    missing_config_smoke.addCheck(.{ .expect_stderr_match = "\"scope\":\"startup\"" });
    missing_config_smoke.addCheck(.{ .expect_stderr_match = "path=.zig-cache/startup-smoke/missing.json" });
    missing_config_smoke.addCheck(.{ .expect_stderr_match = "failureClass=missing-file" });
    startup_smoke_step.dependOn(&missing_config_smoke.step);

    const malformed_config = startup_smoke_files.add("malformed-config.json", "{");
    const malformed_config_smoke = b.addRunArtifact(exe);
    malformed_config_smoke.step.dependOn(launch_policy_preflight_step);
    malformed_config_smoke.addArg("--config");
    malformed_config_smoke.addFileArg(malformed_config);
    malformed_config_smoke.expectExitCode(1);
    malformed_config_smoke.addCheck(.{ .expect_stderr_match = "\"scope\":\"startup\"" });
    malformed_config_smoke.addCheck(.{ .expect_stderr_match = "malformed-config.json" });
    malformed_config_smoke.addCheck(.{ .expect_stderr_match = "failureClass=malformed-json" });
    startup_smoke_step.dependOn(&malformed_config_smoke.step);

    const schema_config = startup_smoke_files.add("schema-config.json",
        \\{ "unknown": true }
    );
    const schema_config_smoke = b.addRunArtifact(exe);
    schema_config_smoke.step.dependOn(launch_policy_preflight_step);
    schema_config_smoke.addArg("--config");
    schema_config_smoke.addFileArg(schema_config);
    schema_config_smoke.expectExitCode(1);
    schema_config_smoke.addCheck(.{ .expect_stderr_match = "\"scope\":\"startup\"" });
    schema_config_smoke.addCheck(.{ .expect_stderr_match = "schema-config.json" });
    schema_config_smoke.addCheck(.{ .expect_stderr_match = "failureClass=schema" });
    startup_smoke_step.dependOn(&schema_config_smoke.step);

    const datadir_lock_smoke_exe = b.addExecutable(.{
        .name = "datadir-lock-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/datadir_lock_smoke.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_datadir_lock_smoke = b.addRunArtifact(datadir_lock_smoke_exe);
    run_datadir_lock_smoke.step.dependOn(launch_policy_preflight_step);
    run_datadir_lock_smoke.addArtifactArg(exe);
    const datadir_lock_smoke_step = b.step(
        "datadir-lock-smoke",
        "Check that a second zevm process cannot open an owned --datadir",
    );
    datadir_lock_smoke_step.dependOn(&run_datadir_lock_smoke.step);
    startup_smoke_step.dependOn(datadir_lock_smoke_step);

    const rlp_tests_mod = b.createModule(.{
        .root_source_file = b.path("tools/rlp_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = modules.primitives_mod },
        },
    });
    const rlp_tests_unit = b.addTest(.{ .root_module = rlp_tests_mod, .filters = test_filters });
    linkRustSupport(rlp_tests_unit, target, rust_crypto);
    const run_rlp_tests_unit = b.addRunArtifact(rlp_tests_unit);
    run_rlp_tests_unit.step.dependOn(launch_policy_preflight_step);

    const rlp_tests_exe = b.addExecutable(.{ .name = "rlp-tests", .root_module = rlp_tests_mod });
    linkRustSupport(rlp_tests_exe, target, rust_crypto);
    const run_rlp_tests = b.addRunArtifact(rlp_tests_exe);
    run_rlp_tests.step.dependOn(launch_policy_preflight_step);
    run_rlp_tests.addDirectoryArg(b.path("."));
    const verify_rlp_step = b.step("verify-rlp", "Run ethereum-tests/RLPTests against the RLP codec");
    verify_rlp_step.dependOn(&run_rlp_tests_unit.step);
    verify_rlp_step.dependOn(&run_rlp_tests.step);

    const test_precompiles_step = b.step("test-precompiles", "Run native precompile unit tests");
    test_precompiles_step.dependOn(&run_precompiles_tests.step);

    const test_lib_step = b.step("test-lib", "Run core zevm library and precompile unit tests");
    test_lib_step.dependOn(&run_mod_tests.step);
    test_lib_step.dependOn(&run_precompiles_tests.step);

    const test_step = b.step("test", "Run tests");
    if (test_filter == null) {
        test_step.dependOn(&run_test_graph_check.step);
        test_step.dependOn(&run_arch_purity_check.step);
        test_step.dependOn(startup_smoke_step);
        test_step.dependOn(&run_c_abi_fuzz_tests.step);
    }
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_precompiles_tests.step);
    test_step.dependOn(&run_kzg_tests.step);
    test_step.dependOn(&run_c_bindings_tests.step);
    test_step.dependOn(&run_qualification_check_tests.step);
    test_step.dependOn(&run_dependency_preflight_tests.step);
    test_step.dependOn(&run_abi_tests_tests.step);
    test_step.dependOn(&run_rlp_tests_unit.step);

    const external_verify_exe = b.addExecutable(.{
        .name = "external-verify",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/external_verify.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zevm", .module = mod },
                .{ .name = "primitives", .module = modules.primitives_mod },
                .{ .name = "state-manager", .module = modules.state_manager_mod },
                .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
                .{ .name = "rlp_tests", .module = rlp_tests_mod },
            },
        }),
    });

    if (!target.result.cpu.arch.isWasm()) external_verify_exe.stack_size = 32 * 1024 * 1024;
    linkRustSupport(external_verify_exe, target, rust_crypto);
    const run_external_verify = b.addRunArtifact(external_verify_exe);
    run_external_verify.step.dependOn(launch_policy_preflight_step);
    run_external_verify.addDirectoryArg(b.path("."));
    run_external_verify.addArtifactArg(exe);
    if (b.args) |args| {
        run_external_verify.addArgs(args);
    }

    const trie_tests_module = b.createModule(.{
        .root_source_file = b.path("tools/trie_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zevm", .module = mod },
            .{ .name = "primitives", .module = modules.primitives_mod },
        },
    });
    const trie_tests_exe = b.addExecutable(.{
        .name = "trie-tests",
        .root_module = trie_tests_module,
    });
    linkRustSupport(trie_tests_exe, target, rust_crypto);
    const run_trie_tests = b.addRunArtifact(trie_tests_exe);
    run_trie_tests.step.dependOn(launch_policy_preflight_step);
    run_trie_tests.addDirectoryArg(b.path("."));
    const trie_tests_step = b.step("trie-tests", "Run ethereum-tests/TrieTests against ZEVM trie roots and proofs");
    trie_tests_step.dependOn(&run_trie_tests.step);

    const trie_tests_unit = b.addTest(.{ .root_module = trie_tests_module, .filters = test_filters });
    linkRustSupport(trie_tests_unit, target, rust_crypto);
    const run_trie_tests_unit = b.addRunArtifact(trie_tests_unit);
    run_trie_tests_unit.step.dependOn(launch_policy_preflight_step);
    test_step.dependOn(&run_trie_tests_unit.step);
    trie_tests_step.dependOn(&run_trie_tests_unit.step);

    const transaction_tests = b.addExecutable(.{
        .name = "transaction-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/transaction_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zevm", .module = mod },
                .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
            },
        }),
    });
    linkRustSupport(transaction_tests, target, rust_crypto);
    const run_transaction_tests = b.addRunArtifact(transaction_tests);
    run_transaction_tests.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| run_transaction_tests.addArgs(args);
    b.step("transaction-tests", "Run the ethereum-tests TransactionTests fixtures").dependOn(&run_transaction_tests.step);

    const difficulty_tests = b.addExecutable(.{
        .name = "difficulty-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/difficulty_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zevm", .module = mod },
            },
        }),
    });
    linkRustSupport(difficulty_tests, target, rust_crypto);
    const run_difficulty_tests = b.addRunArtifact(difficulty_tests);
    run_difficulty_tests.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| run_difficulty_tests.addArgs(args);
    b.step("difficulty-tests", "Run the ethereum-tests DifficultyTests fixtures").dependOn(&run_difficulty_tests.step);

    const eof_tests = b.addExecutable(.{
        .name = "eof-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/eof_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zevm", .module = mod },
            },
        }),
    });
    linkRustSupport(eof_tests, target, rust_crypto);
    const run_eof_tests = b.addRunArtifact(eof_tests);
    run_eof_tests.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| run_eof_tests.addArgs(args);
    b.step("eof-tests", "Run the ethereum-tests EOFTests static validation fixtures").dependOn(&run_eof_tests.step);

    const blockchain_tests_module = b.createModule(.{
        .root_source_file = b.path("tools/blockchain_tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zevm", .module = mod },
            .{ .name = "primitives", .module = modules.primitives_mod },
            .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
            .{ .name = "state-manager", .module = modules.state_manager_mod },
        },
    });
    const blockchain_tests = b.addExecutable(.{
        .name = "blockchain-tests",
        .root_module = blockchain_tests_module,
    });
    if (!target.result.cpu.arch.isWasm()) blockchain_tests.stack_size = 32 * 1024 * 1024;
    linkRustSupport(blockchain_tests, target, rust_crypto);
    const run_blockchain_tests = b.addRunArtifact(blockchain_tests);
    run_blockchain_tests.step.dependOn(launch_policy_preflight_step);
    if (b.args) |args| run_blockchain_tests.addArgs(args);
    const blockchain_tests_step = b.step("blockchain-tests", "Run the ethereum-tests BlockchainTests fixtures");
    blockchain_tests_step.dependOn(&run_blockchain_tests.step);

    const run_blockchain_tests_archive = b.addRunArtifact(blockchain_tests);
    run_blockchain_tests_archive.step.dependOn(launch_policy_preflight_step);
    run_blockchain_tests_archive.addArg("--archive=lib/ethereum-tests/fixtures_blockchain_tests.tgz");
    if (b.args) |args| run_blockchain_tests_archive.addArgs(args);
    const blockchain_tests_archive_step = b.step(
        "blockchain-tests-archive",
        "Run all 3,006 ethereum-tests BlockchainTests JSON files from fixtures_blockchain_tests.tgz",
    );
    blockchain_tests_archive_step.dependOn(&run_blockchain_tests_archive.step);

    const blockchain_tests_unit = b.addTest(.{ .root_module = blockchain_tests_module, .filters = test_filters });
    linkRustSupport(blockchain_tests_unit, target, rust_crypto);
    const run_blockchain_tests_unit = b.addRunArtifact(blockchain_tests_unit);
    run_blockchain_tests_unit.step.dependOn(launch_policy_preflight_step);
    test_step.dependOn(&run_blockchain_tests_unit.step);
    blockchain_tests_step.dependOn(&run_blockchain_tests_unit.step);

    const early_state_step = b.step("verify-early-state", "Verify Frontier through Istanbul state fixtures and report each fork");
    const run_early_state = b.addRunArtifact(external_verify_exe);
    run_early_state.step.dependOn(launch_policy_preflight_step);
    run_early_state.addDirectoryArg(b.path("."));
    run_early_state.addArg("--early-state");
    if (b.args) |args| run_early_state.addArgs(args);
    early_state_step.dependOn(&run_early_state.step);

    const run_mid_forks = b.addRunArtifact(external_verify_exe);
    run_mid_forks.step.dependOn(launch_policy_preflight_step);
    run_mid_forks.addDirectoryArg(b.path("."));
    run_mid_forks.addArg("--mid-forks");
    if (b.args) |args| run_mid_forks.addArgs(args);
    b.step("verify-mid-forks", "Verify Berlin and Shanghai external state tests").dependOn(&run_mid_forks.step);

    const external_verify_tests = b.addTest(.{ .root_module = external_verify_exe.root_module, .filters = test_filters });
    linkRustSupport(external_verify_tests, target, rust_crypto);
    const run_external_verify_tests = b.addRunArtifact(external_verify_tests);
    run_external_verify_tests.step.dependOn(launch_policy_preflight_step);
    test_step.dependOn(&run_external_verify_tests.step);
    const external_verify_test_step = b.step("test-external-verify", "Run external verification runner unit tests");
    external_verify_test_step.dependOn(&run_external_verify_tests.step);

    // Cancun/Prague GeneralStateTests report from the pinned ethereum/tests
    // archive, gated by tools/latest_fork_state_baseline.json.
    const run_latest_fork_state = b.addRunArtifact(external_verify_exe);
    run_latest_fork_state.step.dependOn(launch_policy_preflight_step);
    run_latest_fork_state.addDirectoryArg(b.path("."));
    run_latest_fork_state.addArtifactArg(exe);
    run_latest_fork_state.addArg("--latest-fork-state");
    if (b.args) |args| {
        run_latest_fork_state.addArgs(args);
    }
    const latest_fork_state_step = b.step("verify-latest-state", "Run Cancun and Prague GeneralStateTests and check per-category pass floors");
    latest_fork_state_step.dependOn(&run_latest_fork_state.step);

    const verify_fast_step = b.step("verify-fast", "Run fast local verification");
    verify_fast_step.dependOn(test_step);

    const verify_step = b.step("verify", "Run fast checks and active external suite slices");
    run_external_verify.step.dependOn(verify_fast_step);
    verify_step.dependOn(&run_external_verify.step);
    const run_verify_trie_tests = b.addRunArtifact(trie_tests_exe);
    run_verify_trie_tests.addDirectoryArg(b.path("."));
    run_verify_trie_tests.step.dependOn(verify_fast_step);
    verify_step.dependOn(&run_verify_trie_tests.step);

    const abi_tests_exe = b.addExecutable(.{
        .name = "abi-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/abi_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "primitives", .module = modules.primitives_mod },
            },
        }),
    });
    linkRustSupport(abi_tests_exe, target, rust_crypto);
    const run_abi_tests = b.addRunArtifact(abi_tests_exe);
    run_abi_tests.step.dependOn(launch_policy_preflight_step);
    run_abi_tests.addDirectoryArg(b.path("."));
    const abi_tests_step = b.step("abi-tests", "Run ethereum-tests/ABITests against primitives.Abi");
    abi_tests_step.dependOn(&run_abi_tests_tests.step);
    abi_tests_step.dependOn(&run_abi_tests.step);
    verify_step.dependOn(&run_abi_tests.step);

    const genesis_basic_tests_exe = b.addExecutable(.{
        .name = "genesis-basic-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/genesis_basic_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zevm", .module = mod },
                .{ .name = "primitives", .module = modules.primitives_mod },
                .{ .name = "crypto", .module = modules.crypto_mod },
            },
        }),
    });
    linkRustSupport(genesis_basic_tests_exe, target, rust_crypto);
    const run_genesis_basic_tests = b.addRunArtifact(genesis_basic_tests_exe);
    run_genesis_basic_tests.step.dependOn(launch_policy_preflight_step);
    run_genesis_basic_tests.addDirectoryArg(b.path("."));
    const genesis_basic_tests_step = b.step(
        "genesis-basic-tests",
        "Run ethereum-tests/GenesisTests and BasicTests (genesis RLP, HP encode, keyaddr, tx)",
    );
    genesis_basic_tests_step.dependOn(&run_genesis_basic_tests.step);
    verify_step.dependOn(&run_genesis_basic_tests.step);

    // C ABI libraries for embedding in non-Zig hosts (Swift, C/C++, N-API).
    // Additive only: the default `zig build` step still produces the CLI.
    const static_lib = addCAbiLibrary(b, "zevm", .static, target, optimize, modules, want_lto);
    const shared_lib = addCAbiLibrary(b, "zevm", .dynamic, target, optimize, modules, want_lto);

    const install_static_lib = b.addInstallArtifact(static_lib, .{});
    const install_shared_lib = b.addInstallArtifact(shared_lib, .{});
    const install_zevm_header = b.addInstallFile(b.path("include/zevm.h"), "include/zevm.h");

    const static_lib_step = b.step("static-lib", "Build libzevm.a + install zevm.h for C/Swift consumers");
    static_lib_step.dependOn(&install_static_lib.step);
    static_lib_step.dependOn(&install_zevm_header.step);

    const shared_lib_step = b.step("shared-lib", "Build a shared C ABI library + install zevm.h");
    shared_lib_step.dependOn(&install_shared_lib.step);
    shared_lib_step.dependOn(&install_zevm_header.step);

    const c_ffi_step = b.step("c-ffi", "Build static/shared C ABI libraries and public header");
    c_ffi_step.dependOn(static_lib_step);
    c_ffi_step.dependOn(shared_lib_step);

    // C-side linkage smoke test. Exists to prove the static library is
    // self-contained enough to be linked from a vanilla C program; not
    // wired into `zig build test` because it is an integration check.
    const c_smoke_exe = b.addExecutable(.{
        .name = "zevm-c-smoke",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    c_smoke_exe.addCSourceFile(.{ .file = b.path("tools/c_smoke.c"), .flags = &.{"-std=c11"} });
    c_smoke_exe.addIncludePath(b.path("include"));
    c_smoke_exe.linkLibrary(static_lib);
    c_smoke_exe.linkLibC();
    linkRustSupport(c_smoke_exe, target, rust_crypto);

    const run_c_smoke = b.addRunArtifact(c_smoke_exe);
    run_c_smoke.step.dependOn(launch_policy_preflight_step);
    run_c_smoke.expectExitCode(0);
    run_c_smoke.addCheck(.{ .expect_stdout_match = "ok" });

    const c_smoke_step = b.step("c-smoke", "Compile and run a C program that links libzevm.a");
    c_smoke_step.dependOn(&install_static_lib.step);
    c_smoke_step.dependOn(&install_zevm_header.step);
    c_smoke_step.dependOn(&run_c_smoke.step);
    if (test_filter == null and
        target.result.os.tag == builtin.target.os.tag and
        target.result.cpu.arch == builtin.target.cpu.arch and
        target.result.abi == builtin.target.abi)
    {
        verify_fast_step.dependOn(c_smoke_step);
    }

    const npm_native_c_mod = createCBindingsModule(b, target, optimize, modules);
    const npm_native = addNapiAddon(b, target, modules, npm_native_c_mod, "npm/native", "zevm.node", want_lto);
    const npm_native_step = b.step("npm-native", "Build the local Node-API addon at zig-out/npm/native/zevm.node");
    npm_native_step.dependOn(&npm_native.step);

    const npm_native_path = b.getInstallPath(.{ .custom = "npm/native" }, "zevm.node");
    const npm_smoke_cmd = b.addSystemCommand(&.{ "node", "npm/zevm/scripts/smoke.cjs", npm_native_path });
    const npm_smoke_step = b.step("npm-smoke", "Run a Node-API addon smoke test");
    npm_smoke_step.dependOn(&npm_native.step);
    npm_smoke_cmd.step.dependOn(&npm_native.step);
    npm_smoke_step.dependOn(&npm_smoke_cmd.step);
    const execution_smoke = b.addSystemCommand(&.{ "node", "npm/zevm/scripts/execution-smoke.cjs", npm_native_path });
    execution_smoke.step.dependOn(&npm_native.step);
    npm_smoke_step.dependOn(&execution_smoke.step);

    const release_name = releaseTargetName(b, target);
    const npm_platform_name = npmPlatformName(b, target);
    if (release_name != null or npm_platform_name != null) {
        const release_want_lto = lto_option orelse defaultWantsLto(target, release_optimize);
        const release_voltaire = voltaireDependency(b, target, release_optimize);
        const same_rust_profile = usesRustReleaseFast(release_optimize) == usesRustReleaseFast(optimize);
        const release_rust_crypto = if (same_rust_profile)
            rust_crypto
        else
            configureRustCrypto(b, target, rust_target, release_optimize, release_voltaire, skip_rust_build);
        const release_modules = createModuleSet(b, target, release_optimize, "zevm_release", release_voltaire, release_rust_crypto, default_use_guillotine, guillotine_root, false, link_metal);
        if (release_name) |name| {
            const release_exe = addZevmCli(b, target, release_optimize, release_modules, release_want_lto);
            release_exe.root_module.strip = true;
            const install_release_exe = b.addInstallArtifact(release_exe, .{
                .dest_dir = .{ .override = .{ .custom = b.fmt("dist/{s}/bin", .{name}) } },
            });
            release_binaries_step.dependOn(&install_release_exe.step);
        }
        if (npm_platform_name) |name| {
            const npm_platform_c_mod = createCBindingsModule(b, target, release_optimize, release_modules);
            npm_platform_c_mod.strip = true;
            const npm_platform_addon = addNapiAddon(
                b,
                target,
                release_modules,
                npm_platform_c_mod,
                b.fmt("npm/prebuilds/{s}", .{name}),
                "zevm.node",
                release_want_lto,
            );
            npm_platform_step.dependOn(&npm_platform_addon.step);
        }
    }
    if (release_name == null) {
        release_binaries_step.dependOn(&b.addFail("No release binary is published for the selected target").step);
    }
    if (npm_platform_name == null) {
        npm_platform_step.dependOn(&b.addFail("No npm addon is published for the selected target").step);
    }

    // Performance benchmark suites (each wired as its own `bench-<suite>` step
    // so Smithers PACKAGE.ts targets can build and run only affected suites).
    const bench_harness_mod = b.createModule(.{
        .root_source_file = b.path("bench/harness.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bench_suites = [_]struct {
        name: []const u8,
        root: []const u8,
        link_c_abi: bool = false,
    }{
        .{ .name = "database", .root = "bench/database/main.zig" },
        .{ .name = "flat-db", .root = "bench/flat-db/main.zig" },
        .{ .name = "pathtrie", .root = "bench/pathtrie/main.zig" },
        .{ .name = "lsm", .root = "bench/lsm/main.zig" },
        .{ .name = "fullnode", .root = "bench/fullnode/main.zig" },
        .{ .name = "host-adapter", .root = "bench/host-adapter/main.zig" },
        .{ .name = "tx-encoding", .root = "bench/tx-encoding/main.zig" },
        .{ .name = "blob-kzg", .root = "bench/blob-kzg/main.zig" },
        .{ .name = "tx-processor", .root = "bench/tx-processor/main.zig" },
        .{ .name = "evm-exec", .root = "bench/evm-exec/main.zig" },
        .{ .name = "txpool", .root = "bench/txpool/main.zig" },
        .{ .name = "block-builder", .root = "bench/block-builder/main.zig" },
        .{ .name = "indexes", .root = "bench/indexes/main.zig" },
        .{ .name = "mpt-proof", .root = "bench/mpt-proof/main.zig" },
        .{ .name = "consensus-light", .root = "bench/consensus-light/main.zig" },
        .{ .name = "chain-genesis", .root = "bench/chain-genesis/main.zig" },
        .{ .name = "mining-node", .root = "bench/mining-node/main.zig" },
        .{ .name = "rpc", .root = "bench/rpc/main.zig" },
        .{ .name = "config-cli-log", .root = "bench/config-cli-log/main.zig" },
        .{ .name = "microarch", .root = "bench/microarch/main.zig" },
        .{ .name = "c-ffi", .root = "bench/c-ffi/main.zig", .link_c_abi = true },
        .{ .name = "evm-guillotine-vs-mini", .root = "bench/evm-exec/guillotine_vs_mini.zig" },
        .{ .name = "parity", .root = "bench/parity/main.zig" },
    };

    const bench_all_step = b.step("bench", "Run all performance benchmark suites");
    for (bench_suites) |suite| {
        const bench_exe = b.addExecutable(.{
            .name = b.fmt("bench-{s}", .{suite.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(suite.root),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "harness", .module = bench_harness_mod },
                    .{ .name = "zevm", .module = mod },
                    .{ .name = "primitives", .module = modules.primitives_mod },
                    .{ .name = "state-manager", .module = modules.state_manager_mod },
                    .{ .name = "blockchain", .module = modules.blockchain_mod },
                    .{ .name = "crypto", .module = modules.crypto_mod },
                    .{ .name = "precompiles", .module = modules.precompiles_mod },
                    .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
                    .{ .name = "jsonrpc", .module = modules.jsonrpc_mod },
                },
            }),
        });
        if (suite.link_c_abi) {
            bench_exe.linkLibrary(static_lib);
            bench_exe.linkLibC();
        }
        bench_exe.root_module.addIncludePath(modules.c_kzg_include_path);
        bench_exe.root_module.addIncludePath(modules.blst_include_path);
        if (want_lto) bench_exe.want_lto = true;
        linkRustSupport(bench_exe, target, rust_crypto);

        const run_bench = b.addRunArtifact(bench_exe);
        run_bench.step.dependOn(launch_policy_preflight_step);
        if (b.args) |args| {
            run_bench.addArgs(args);
        }

        const suite_step = b.step(
            b.fmt("bench-{s}", .{suite.name}),
            b.fmt("Run {s} performance benchmark suite", .{suite.name}),
        );
        suite_step.dependOn(&run_bench.step);
        bench_all_step.dependOn(&run_bench.step);
    }

    // Microarchitecture regression tests (comptime cache-line budgets, PMU collector, deterministic probes)
    const microarch_test = b.addTest(.{
        .name = "microarch-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/microarch/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "harness", .module = bench_harness_mod },
                .{ .name = "zevm", .module = mod },
            },
        }),
    });
    microarch_test.root_module.addIncludePath(modules.c_kzg_include_path);
    microarch_test.root_module.addIncludePath(modules.blst_include_path);
    linkRustSupport(microarch_test, target, rust_crypto);
    const pmu_test = b.addTest(.{
        .name = "pmu-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/pmu.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_microarch_test = b.addRunArtifact(microarch_test);
    run_microarch_test.step.dependOn(launch_policy_preflight_step);
    const run_pmu_test = b.addRunArtifact(pmu_test);
    run_pmu_test.step.dependOn(launch_policy_preflight_step);
    const microarch_test_step = b.step("test-microarch", "Run comptime cache-line layout, PMU, and microarch probe tests");
    microarch_test_step.dependOn(&run_microarch_test.step);
    microarch_test_step.dependOn(&run_pmu_test.step);

    if (guillotine_root != null) requireLlvmForGuillotine(b);
}

/// Guillotine dispatches opcodes with `.always_tail` calls. Zig 0.15's
/// self-hosted x86_64 backend (the Debug default on x86_64 Linux) rejects them
/// with "unable to perform tail call", so every compile step reachable from a
/// top-level step uses LLVM when the Guillotine backend is compiled in.
fn requireLlvmForGuillotine(b: *std.Build) void {
    var visited = std.AutoHashMap(*std.Build.Step, void).init(b.allocator);
    var pending = std.ArrayList(*std.Build.Step){};
    var top_level = b.top_level_steps.iterator();
    while (top_level.next()) |entry| pending.append(b.allocator, &entry.value_ptr.*.step) catch @panic("OOM");
    while (pending.pop()) |step| {
        const seen = visited.getOrPut(step) catch @panic("OOM");
        if (seen.found_existing) continue;
        if (step.cast(std.Build.Step.Compile)) |compile| {
            if (compile.use_llvm == null) compile.use_llvm = true;
        }
        pending.appendSlice(b.allocator, step.dependencies.items) catch @panic("OOM");
    }
}

const GuillotineModules = struct {
    guillotine_mod: *std.Build.Module,
    guillotine_precompiles_mod: *std.Build.Module,
    guillotine_chains_mod: *std.Build.Module,
    guillotine_layer2_mod: *std.Build.Module,
};

/// The checkout tool provisions the pin under .deps/guillotine. An explicit
/// path overrides that checkout for this build.
fn resolveGuillotineRoot(b: *std.Build, override: ?[]const u8) std.Build.LazyPath {
    const root: std.Build.LazyPath = if (override) |path|
        (if (std.fs.path.isAbsolute(path)) .{ .cwd_relative = path } else b.path(path))
    else
        b.path(".deps/guillotine");
    const probe = root.path(b, "src/evm.zig").getPath(b);
    std.fs.cwd().access(probe, .{}) catch {
        std.debug.panic(
            "Guillotine sources not found at {s}; run `bash tools/checkout-native.sh` " ++
                "or pass -Dguillotine-path=<checkout> (or -Devm-backend=guillotine-mini)",
            .{root.getPath(b)},
        );
    };
    return root;
}

fn createGuillotineModule(
    b: *std.Build,
    guillotine_root: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    zevm_module_name: []const u8,
    primitives_mod: *std.Build.Module,
    crypto_mod: *std.Build.Module,
    kzg_mod: *std.Build.Module,
    point_precompiles: *std.Build.Module,
    precompiles_mod: *std.Build.Module,
    guillotine_mini_mod: *std.Build.Module,
) GuillotineModules {
    const guillotine_src = guillotine_root.path(b, "src");
    const g_build_options = b.addOptions();
    g_build_options.addOption(bool, "enable_tracing", false);
    g_build_options.addOption(bool, "disable_tailcall_dispatch", false);
    g_build_options.addOption([]const u8, "hardfork", "OSAKA");
    g_build_options.addOption(bool, "disable_gas_checks", false);
    g_build_options.addOption(bool, "enable_fusion", true);
    g_build_options.addOption([]const u8, "optimize_strategy", "safe");
    g_build_options.addOption(u11, "max_call_depth", 1024);
    g_build_options.addOption(u12, "stack_size", 1024);
    g_build_options.addOption(u32, "max_bytecode_size", 24576);
    g_build_options.addOption(u32, "max_initcode_size", 49152);
    g_build_options.addOption(u64, "block_gas_limit", 30_000_000);
    g_build_options.addOption(usize, "memory_initial_capacity", 4096);
    g_build_options.addOption(u64, "memory_limit", 0xFFFFFF);
    g_build_options.addOption(usize, "arena_capacity_limit", 64 * 1024 * 1024);
    g_build_options.addOption(bool, "disable_balance_checks", false);
    g_build_options.addOption(bool, "llvm_jit", false);
    const g_build_options_mod = g_build_options.createModule();

    const g_voltaire_mod = b.createModule(.{
        .root_source_file = b.path("src/guillotine_voltaire_shim.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = primitives_mod },
        },
    });

    const g_crypto_mod = b.createModule(.{
        .root_source_file = b.path("src/guillotine_crypto_shim.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "real_crypto", .module = crypto_mod },
            .{ .name = "kzg_verification", .module = kzg_mod },
        },
    });
    // Guillotine initializes the setup and Voltaire verifies the proof.
    // Both sides of that call must use the same context.
    point_precompiles.addImport("crypto", g_crypto_mod);

    const g_precompiles_mod = b.createModule(.{
        .root_source_file = b.path("src/guillotine_precompiles_shim.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = primitives_mod },
            .{ .name = "crypto", .module = crypto_mod },
            .{ .name = "precompiles", .module = precompiles_mod },
            .{ .name = "guillotine_mini", .module = guillotine_mini_mod },
        },
    });

    // Build Guillotine's vendored Nitro Brotli-0 C encoder for Arbitrum/Robinhood
    // chain fee accounting (`src/chains/robinhood/fees.zig`).
    const brotli_native = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true });
    brotli_native.addIncludePath(guillotine_root.path(b, "lib/nitro-brotli/vendor/c/include"));
    brotli_native.addCSourceFiles(.{
        .root = guillotine_root.path(b, "lib/nitro-brotli/vendor/c"),
        .flags = &.{ "-DBROTLI_ENCODER_CLEANUP_ON_OOM", "-DBROTLI_BUILD_PORTABLE" },
        .files = &.{
            "common/constants.c",         "common/context.c",          "common/dictionary.c",       "common/platform.c",
            "common/shared_dictionary.c", "common/transform.c",        "enc/backward_references.c", "enc/backward_references_hq.c",
            "enc/bit_cost.c",             "enc/block_splitter.c",      "enc/brotli_bit_stream.c",   "enc/cluster.c",
            "enc/command.c",              "enc/compound_dictionary.c", "enc/compress_fragment.c",   "enc/compress_fragment_two_pass.c",
            "enc/dictionary_hash.c",      "enc/encode.c",              "enc/encoder_dict.c",        "enc/entropy_encode.c",
            "enc/fast_log.c",             "enc/histogram.c",           "enc/literal_cost.c",        "enc/memory.c",
            "enc/metablock.c",            "enc/static_dict.c",         "enc/utf8_util.c",
        },
    });
    const brotli_lib = b.addLibrary(.{
        .name = b.fmt("nitro_brotli_for_{s}", .{zevm_module_name}),
        .linkage = .static,
        .root_module = brotli_native,
    });
    const nitro_brotli_mod = b.createModule(.{
        .root_source_file = guillotine_root.path(b, "lib/nitro-brotli/encoder.zig"),
        .target = target,
        .optimize = optimize,
    });
    nitro_brotli_mod.linkLibrary(brotli_lib);

    const guillotine_compat_dir = stageGuillotineZig015(b, guillotine_src);
    const guillotine_effective_src = guillotine_compat_dir orelse guillotine_src;

    const omit_frame_pointer: ?bool = if (optimize == .ReleaseFast or optimize == .ReleaseSmall) true else null;
    const guillotine_mod = b.addModule(b.fmt("guillotine_for_{s}", .{zevm_module_name}), .{
        .root_source_file = guillotine_effective_src.path(b, "root.zig"),
        .target = target,
        .optimize = optimize,
        .omit_frame_pointer = omit_frame_pointer,
        .imports = &.{
            .{ .name = "voltaire", .module = g_voltaire_mod },
            .{ .name = "crypto", .module = g_crypto_mod },
            .{ .name = "precompiles", .module = g_precompiles_mod },
            .{ .name = "build_options", .module = g_build_options_mod },
            .{ .name = "nitro_brotli", .module = nitro_brotli_mod },
        },
    });

    const guillotine_layer2_mod = b.addModule(b.fmt("guillotine_layer2_for_{s}", .{zevm_module_name}), .{
        .root_source_file = guillotine_effective_src.path(b, "layer2_package.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evm", .module = guillotine_mod },
            .{ .name = "voltaire", .module = g_voltaire_mod },
        },
    });

    const guillotine_chains_mod = b.addModule(b.fmt("guillotine_chains_for_{s}", .{zevm_module_name}), .{
        .root_source_file = guillotine_effective_src.path(b, "chains_package.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "evm", .module = guillotine_mod },
            .{ .name = "voltaire", .module = g_voltaire_mod },
            .{ .name = "precompiles", .module = g_precompiles_mod },
            .{ .name = "nitro_brotli", .module = nitro_brotli_mod },
        },
    });

    return .{
        .guillotine_mod = guillotine_mod,
        .guillotine_precompiles_mod = g_precompiles_mod,
        .guillotine_chains_mod = guillotine_chains_mod,
        .guillotine_layer2_mod = guillotine_layer2_mod,
    };
}

/// Adapts Zig 0.17 syntax (`@backingInt`, `@fromBackingInt`, `@Int`, lowercase
/// `OptimizeMode` tags) in pinned Guillotine sources when ZEVM builds on Zig 0.15.
/// Becomes a zero-cost pass-through on Zig 0.16+.
fn stageGuillotineZig015(b: *std.Build, guillotine_src: std.Build.LazyPath) ?std.Build.LazyPath {
    if (comptime @import("builtin").zig_version.minor >= 16) return null;

    const src_root = guillotine_src.getPath(b);
    var dir = std.fs.cwd().openDir(src_root, .{ .iterate = true }) catch |err|
        std.debug.panic("cannot open guillotine src dir {s}: {s}", .{ src_root, @errorName(err) });
    defer dir.close();

    const wf = b.addWriteFiles();
    const reps = [_]struct { old: []const u8, new: []const u8 }{
        .{ .old = "@fromBackingInt(@intCast(", .new = "@enumFromInt((" },
        .{ .old = "@backingInt(", .new = "@intFromEnum(" },
        .{ .old = "@fromBackingInt(", .new = "@enumFromInt(" },
        .{ .old = "@Int(", .new = "@import(\"std\").meta.Int(" },
        .{ .old = "std.array_hash_map.Auto(", .new = "std.AutoArrayHashMapUnmanaged(" },
        .{ .old = "std.array_hash_map.Custom(", .new = "std.ArrayHashMapUnmanaged(" },
        .{ .old = "builtin.mode == .debug", .new = "builtin.mode == .Debug" },
        .{ .old = "builtin.mode != .debug", .new = "builtin.mode != .Debug" },
        .{ .old = "builtin.mode == .safe", .new = "builtin.mode == .ReleaseSafe" },
        .{ .old = "builtin.mode != .safe", .new = "builtin.mode != .ReleaseSafe" },
        .{ .old = "builtin.mode == .fast", .new = "builtin.mode == .ReleaseFast" },
        .{ .old = "builtin.mode != .fast", .new = "builtin.mode != .ReleaseFast" },
        .{ .old = "builtin.mode == .small", .new = "builtin.mode == .ReleaseSmall" },
        .{ .old = "builtin.mode != .small", .new = "builtin.mode != .ReleaseSmall" },
        .{
            .old = "s.push_unsafe(@as(Word, @truncate(value)));",
            .new = "s.push_unsafe(if (@bitSizeOf(Word) < 64) @as(Word, @truncate(value)) else @as(Word, value));",
        },
        .{
            .old = "    fn io() std.Io {\n        return std.Io.Threaded.global_single_threaded.io();\n    }",
            .new = "    const FutexCompat = struct {\n        pub fn futexWaitUncancelable(_: @This(), comptime T: type, ptr: *T, expect: T) void {\n            const val: u32 = if (@typeInfo(T) == .@\"enum\") @intFromEnum(expect) else @intCast(expect);\n            std.Thread.Futex.wait(@ptrCast(ptr), val);\n        }\n        pub fn futexWake(_: @This(), comptime _: type, ptr: anytype, max_waiters: u32) void {\n            std.Thread.Futex.wake(@ptrCast(ptr), max_waiters);\n        }\n    };\n    fn io() FutexCompat {\n        return .{};\n    }",
        },
        .{
            .old = "std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake)",
            .new = ".{ .nanoseconds = std.time.nanoTimestamp() }",
        },
        .{
            .old = "if (demand_commit) .{} else .{ .READ = true, .WRITE = true },",
            .new = "if (demand_commit) std.posix.PROT.NONE else std.posix.PROT.READ | std.posix.PROT.WRITE,",
        },
        .{
            .old = "            self.list.capacity - keep,\n            .{},\n            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },",
            .new = "            self.list.capacity - keep,\n            std.posix.PROT.NONE,\n            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },",
        },
        .{
            .old = "const protection: std.posix.PROT = .{ .READ = true, .WRITE = true };",
            .new = "const protection = std.posix.PROT.READ | std.posix.PROT.WRITE;",
        },
        .{
            .old = "const dec: WordType = @truncate(cursor[1].push_inline.value);",
            .new = "const dec: WordType = if (@bitSizeOf(WordType) >= 64) cursor[1].push_inline.value else @truncate(cursor[1].push_inline.value);",
        },
        .{
            .old = "const v1: WordType = @truncate(cursor[1].push_inline.value);",
            .new = "const v1: WordType = if (@bitSizeOf(WordType) >= 64) cursor[1].push_inline.value else @truncate(cursor[1].push_inline.value);",
        },
        .{
            .old = "const v2: WordType = @truncate(cursor[2].push_inline.value);",
            .new = "const v2: WordType = if (@bitSizeOf(WordType) >= 64) cursor[2].push_inline.value else @truncate(cursor[2].push_inline.value);",
        },
        .{
            .old = "s.push_unsafe(@truncate(cursor[1].push_inline.value));",
            .new = "s.push_unsafe(if (@bitSizeOf(WordType) >= 64) @as(WordType, cursor[1].push_inline.value) else @as(WordType, @truncate(cursor[1].push_inline.value)));",
        },
        .{
            .old = "@as(WordType, @truncate(factor))",
            .new = "(if (@bitSizeOf(WordType) >= 64) @as(WordType, factor) else @as(WordType, @truncate(factor)))",
        },
        .{
            .old = "const subtrahend: WordType = @truncate(cursor[1].push_inline.value);",
            .new = "const subtrahend: WordType = if (@bitSizeOf(WordType) >= 64) cursor[1].push_inline.value else @truncate(cursor[1].push_inline.value);",
        },
        .{
            .old = "pub const handler_cc: CallingConvention = if (!has_preserve_none) .c else switch (builtin.cpu.arch) {",
            .new = "pub const handler_cc: CallingConvention = if (!has_preserve_none) .auto else switch (builtin.cpu.arch) {",
        },
        .{
            .old = "} else extern union {",
            .new = "} else union {",
        },
        .{
            .old = "0xaa, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5 => .BOGOTA,",
            .new = "0xaa, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5 => if (@hasField(Hardfork, \"BOGOTA\")) @field(Hardfork, \"BOGOTA\") else return false,",
        },
        .{
            .old = "        const bogota = amsterdam ++ [_]u16{ 8141, 8250, 8288 };\n",
            .new = "",
        },
        .{
            .old = "            .AMSTERDAM => &amsterdam,\n            .BOGOTA => &bogota,\n        };",
            .new = "            .AMSTERDAM => &amsterdam,\n        };",
        },
        .{
            .old = "lock: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,",
            .new = "lock: std.Thread.Mutex align(std.atomic.cache_line) = .{},",
        },
        .{
            .old = "std.atomic.Mutex = .unlocked",
            .new = "std.Thread.Mutex = .{}",
        },
        .{
            .old = "std.atomic.Mutex",
            .new = "std.Thread.Mutex",
        },
        .{
            .old = "inline for (info.field_names, info.field_types) |name, Field| {",
            .new = "inline for (info.fields) |field_info| {\n            const name = field_info.name;\n            const Field = field_info.type;",
        },
        .{
            .old = "inline for (@typeInfo(engine_mod.Stats).@\"struct\".field_names) |name| {",
            .new = "inline for (@typeInfo(engine_mod.Stats).@\"struct\".fields) |field_info| {\n            const name = field_info.name;",
        },
        .{
            .old = ".@\"enum\".field_names.len",
            .new = ".@\"enum\".fields.len",
        },
        .{
            .old = "fn protect(bytes: []align(std.heap.page_size_min) u8, prot: std.posix.PROT) ProtectError!void {",
            .new = "fn protect(bytes: []align(std.heap.page_size_min) u8, prot: u32) ProtectError!void {",
        },
        .{
            .old = "std.posix.system.mprotect(@ptrCast(@alignCast(bytes.ptr)), bytes.len, prot)",
            .new = "std.posix.system.mprotect(@ptrCast(@alignCast(bytes.ptr)), bytes.len, @intCast(prot))",
        },
        .{
            .old = ".{ .READ = true, .WRITE = true, .EXEC = true },",
            .new = "std.posix.PROT.READ | std.posix.PROT.WRITE | std.posix.PROT.EXEC,",
        },
        .{
            .old = ".{ .READ = true, .WRITE = true },",
            .new = "std.posix.PROT.READ | std.posix.PROT.WRITE,",
        },
        .{
            .old = ".{ .READ = true, .EXEC = true },",
            .new = "std.posix.PROT.READ | std.posix.PROT.EXEC,",
        },
        .{
            .old = "try protect(bytes, .{ .READ = true, .EXEC = true });",
            .new = "try protect(bytes, std.posix.PROT.READ | std.posix.PROT.EXEC);",
        },
        .{
            .old = "linux.errno(",
            .new = "linux.E.init(",
        },
    };

    var walker = dir.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next() catch |err| std.debug.panic("walk guillotine src failed: {s}", .{@errorName(err)})) |entry| {
        if (entry.kind != .file) continue;
        // Skip test/doc/bench/provider artifacts that are not imported by evm/chains/layer2.
        if (std.mem.endsWith(u8, entry.path, ".md") or
            std.mem.endsWith(u8, entry.path, ".txt") or
            std.mem.endsWith(u8, entry.path, ".sol") or
            std.mem.endsWith(u8, entry.path, ".log")) continue;
        const dst_rel = b.pathJoin(&.{ "guillotine_src", entry.path });
        if (!std.mem.endsWith(u8, entry.path, ".zig")) {
            _ = wf.addCopyFile(guillotine_src.path(b, entry.path), dst_rel);
            continue;
        }
        const raw = dir.readFileAlloc(b.allocator, entry.path, 4 * 1024 * 1024) catch |err|
            std.debug.panic("cannot read guillotine {s}: {s}", .{ entry.path, @errorName(err) });
        var cur = raw;
        var changed = false;
        for (reps) |rep| {
            if (std.mem.indexOf(u8, cur, rep.old) != null) {
                cur = std.mem.replaceOwned(u8, b.allocator, cur, rep.old, rep.new) catch @panic("OOM");
                changed = true;
            }
        }
        if (changed) {
            _ = wf.add(dst_rel, cur);
        } else {
            _ = wf.addCopyFile(guillotine_src.path(b, entry.path), dst_rel);
        }
    }
    return wf.getDirectory().path(b, "guillotine_src");
}

fn createKzgModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    crypto_mod: *std.Build.Module,
    kzg_include: std.Build.LazyPath,
    blst_include: std.Build.LazyPath,
) *std.Build.Module {
    const kzg_mod = b.createModule(.{
        .root_source_file = b.path("src/kzg_verification.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "crypto", .module = crypto_mod }},
    });
    kzg_mod.addIncludePath(kzg_include);
    kzg_mod.addIncludePath(blst_include);
    return kzg_mod;
}

fn createModuleSet(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    zevm_module_name: []const u8,
    voltaire: *std.Build.Dependency,
    rust_crypto: RustCrypto,
    default_use_guillotine: bool,
    guillotine_root: ?std.Build.LazyPath,
    light_only_wasm: bool,
    metal: bool,
) ModuleSet {
    const enable_guillotine = guillotine_root != null;
    const primitives_mod = voltaire.module("primitives");
    const state_manager_mod = voltaire.module("state-manager");
    const blockchain_mod = voltaire.module("blockchain");
    const crypto_mod = voltaire.module("crypto");
    const jsonrpc_mod = voltaire.module("jsonrpc");
    const c_kzg_include_path = voltaire.path("packages/voltaire-zig/lib/c-kzg-4844/src");
    const blst_include_path = voltaire.path("packages/voltaire-zig/lib/c-kzg-4844/blst/bindings");
    const kzg_mod = createKzgModule(b, target, optimize, crypto_mod, c_kzg_include_path, blst_include_path);

    // Voltaire modules can be shared between release, verification and CLI
    // graphs. Keep the native adapter local to this module set.
    const upstream = voltaire.module("precompiles");
    // The browser reactor loads a verify-only KZG setup for point evaluation.
    // The light reactor leaves it out to stay within its size budget.
    const load_point_evaluation_setup = target.result.cpu.arch.isWasm() and !light_only_wasm;
    const point_precompiles = if (enable_guillotine or load_point_evaluation_setup) b.createModule(.{
        .root_source_file = upstream.root_source_file,
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "primitives", .module = primitives_mod }},
    }) else upstream;

    if (load_point_evaluation_setup) point_precompiles.addImport("crypto", b.createModule(.{
        .root_source_file = b.path("src/guillotine_crypto_shim.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "real_crypto", .module = crypto_mod },
            .{ .name = "kzg_verification", .module = kzg_mod },
        },
    }));

    const precompile_options = b.addOptions();
    precompile_options.addOption(bool, "load_point_evaluation_setup", load_point_evaluation_setup);
    const precompile_options_mod = precompile_options.createModule();

    // Every ZEVM module, guillotine-mini and Guillotine import this one
    // `precompiles` module: Voltaire's table with ECRECOVER on libsecp256k1.
    const precompiles_mod = b.createModule(.{
        .root_source_file = b.path("src/native_precompiles.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = primitives_mod },
            .{ .name = "crypto", .module = crypto_mod },
            .{ .name = "voltaire_precompiles", .module = point_precompiles },
            .{ .name = "kzg_verification", .module = kzg_mod },
            .{ .name = "precompile_options", .module = precompile_options_mod },
        },
    });

    const zevm_build_options = b.addOptions();
    zevm_build_options.addOption(bool, "default_use_guillotine", default_use_guillotine);
    zevm_build_options.addOption(bool, "enable_guillotine", enable_guillotine);
    zevm_build_options.addOption(bool, "light_only_wasm", light_only_wasm);
    zevm_build_options.addOption(bool, "gpu_metal", metal);
    const zevm_build_options_mod = zevm_build_options.createModule();

    // Import the maintained interpreter sources using the same Voltaire modules
    // as ZEVM. Evaluating its standalone build would instantiate a second graph
    // with paths relative to its checkout (which may be a symlink).

    const gm_build_options = b.addOptions();
    const vector_length: usize = if (target.result.cpu.arch == .x86_64 and
        std.Target.x86.featureSetHas(target.result.cpu.features, .avx2))
        32
    else
        16;
    gm_build_options.addOption(usize, "vector_length", vector_length);
    const gm_build_options_mod = gm_build_options.createModule();

    const guillotine_mini_mod = b.addModule(b.fmt("guillotine_mini_for_{s}", .{zevm_module_name}), .{
        .root_source_file = guillotineMiniPath(b, "src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = primitives_mod },
            .{ .name = "voltaire", .module = primitives_mod },
            .{ .name = "precompiles", .module = precompiles_mod },
            .{ .name = "crypto", .module = crypto_mod },
            .{ .name = "build_options", .module = gm_build_options_mod },
        },
    });

    const g_mods: ?GuillotineModules = if (guillotine_root) |g_root|
        createGuillotineModule(
            b,
            g_root,
            target,
            optimize,
            zevm_module_name,
            primitives_mod,
            crypto_mod,
            kzg_mod,
            point_precompiles,
            precompiles_mod,
            guillotine_mini_mod,
        )
    else
        null;

    const zevm_mod = b.addModule(zevm_module_name, .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = primitives_mod },
            .{ .name = "state-manager", .module = state_manager_mod },
            .{ .name = "blockchain", .module = blockchain_mod },
            .{ .name = "crypto", .module = crypto_mod },
            .{ .name = "precompiles", .module = precompiles_mod },
            .{ .name = "guillotine_mini", .module = guillotine_mini_mod },
            .{ .name = "zevm_build_options", .module = zevm_build_options_mod },
            .{ .name = "kzg_verification", .module = kzg_mod },
            .{ .name = "jsonrpc", .module = jsonrpc_mod },
        },
    });
    if (g_mods) |gm| {
        zevm_mod.addImport("guillotine", gm.guillotine_mod);
        zevm_mod.addImport("guillotine_precompiles", gm.guillotine_precompiles_mod);
        zevm_mod.addImport("guillotine_chains", gm.guillotine_chains_mod);
        zevm_mod.addImport("guillotine_layer2", gm.guillotine_layer2_mod);
    }

    if (metal) {
        zevm_mod.addObjectFile(b.path(".deps/metal/libzevm_metal.a"));
        zevm_mod.linkFramework("Metal", .{});
        zevm_mod.linkFramework("Foundation", .{});
        zevm_mod.linkSystemLibrary("objc", .{});
    }
    zevm_mod.addIncludePath(c_kzg_include_path);
    zevm_mod.addIncludePath(blst_include_path);

    return .{
        .rust_crypto = rust_crypto,
        .primitives_mod = primitives_mod,
        .state_manager_mod = state_manager_mod,
        .blockchain_mod = blockchain_mod,
        .crypto_mod = crypto_mod,
        .kzg_mod = kzg_mod,
        .precompiles_mod = precompiles_mod,
        .voltaire_precompiles_mod = point_precompiles,
        .precompile_options_mod = precompile_options_mod,
        .jsonrpc_mod = jsonrpc_mod,
        .guillotine_mini_mod = guillotine_mini_mod,
        .guillotine_mod = if (g_mods) |gm| gm.guillotine_mod else null,
        .guillotine_precompiles_mod = if (g_mods) |gm| gm.guillotine_precompiles_mod else null,
        .guillotine_chains_mod = if (g_mods) |gm| gm.guillotine_chains_mod else null,
        .guillotine_layer2_mod = if (g_mods) |gm| gm.guillotine_layer2_mod else null,
        .zevm_build_options_mod = zevm_build_options_mod,
        .zevm_mod = zevm_mod,
        .c_kzg_include_path = c_kzg_include_path,
        .blst_include_path = blst_include_path,
    };
}

/// Set once from `-Dguillotine-mini-path` in `build`; null selects the pinned
/// checkout that `tools/checkout-native.sh` places in `.deps/guillotine-mini`.
var guillotine_mini_path_override: ?[]const u8 = null;

/// Resolves `sub_path` inside the Guillotine Mini checkout. Voltaire has no
/// equivalent build option because Zig resolves `build.zig.zon` path
/// dependencies before `build.zig` runs: link a Voltaire checkout with
/// `tools/checkout-native.sh --link voltaire=<path>` instead.
fn guillotineMiniPath(b: *std.Build, sub_path: []const u8) std.Build.LazyPath {
    if (guillotine_mini_path_override) |root| {
        return .{ .cwd_relative = b.pathJoin(&.{ root, sub_path }) };
    }
    const default_root = ".deps/guillotine-mini";
    b.build_root.handle.access(b.pathJoin(&.{ default_root, sub_path }), .{}) catch |err| std.debug.panic(
        "cannot read {s}/{s}: {s}. Run `bash tools/checkout-native.sh` or pass -Dguillotine-mini-path=<dir>.",
        .{ default_root, sub_path, @errorName(err) },
    );
    return b.path(b.pathJoin(&.{ default_root, sub_path }));
}

fn voltaireDependency(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Dependency {
    return voltaireDependencyWithOptions(b, target, optimize, true);
}

fn voltaireDependencyWithOptions(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    state_backend: bool,
) *std.Build.Dependency {
    const dependency = b.dependency("voltaire", .{
        .target = target,
        .optimize = optimize,
        .@"state-backend" = state_backend,
    });
    if (target.result.os.tag == .windows) {
        // MSVC translates the C KeccakResult enum as signed. Keep the upstream
        // wrapper and select its actual ABI type in the generated crypto module.
        const crypto_dir = dependency.path("packages/voltaire-zig/src/crypto");
        const wrapper = crypto_dir.path(b, "keccak_asm.zig");
        const source = std.fs.cwd().readFileAlloc(b.allocator, wrapper.getPath(b), 1024 * 1024) catch |err|
            std.debug.panic("cannot read Voltaire Keccak wrapper: {s}", .{@errorName(err)});
        const old_signature = "fn keccakResultToError(result: c_uint)";
        if (std.mem.indexOf(u8, source, old_signature) != null) {
            const files = b.addWriteFiles();
            const dir = files.addCopyDirectory(crypto_dir, "crypto", .{ .exclude_extensions = &.{"keccak_asm.zig"} });
            const patched = std.mem.replaceOwned(u8, b.allocator, source, old_signature, "fn keccakResultToError(result: c.KeccakResult)") catch @panic("OOM");
            _ = files.add("crypto/keccak_asm.zig", patched);
            dependency.module("crypto").root_source_file = dir.path(b, "root.zig");
        }

        // The pinned Voltaire passes the ELF -fPIC flag to its C archives.
        // COFF uses relocations directly, and Clang rejects the flag on MSVC.
        for ([_][]const u8{ "blst", "c-kzg-4844" }) |name| {
            const module = dependency.artifact(name).root_module;
            for (module.link_objects.items) |object| {
                if (object != .c_source_files) continue;
                const sources = object.c_source_files;
                for (sources.flags, 0..) |flag, i| {
                    if (std.mem.eql(u8, flag, "-fPIC")) {
                        sources.flags = std.mem.concat(b.allocator, []const u8, &.{ sources.flags[0..i], sources.flags[i + 1 ..] }) catch @panic("OOM");
                        break;
                    }
                }
            }
        }
    }
    if (target.result.cpu.arch != .wasm32) {
        // Voltaire attaches `libcrypto_wrappers.a` via `addObjectFile` on its
        // exported `crypto` module. Every native ZEVM executable, test, and
        // shared library already links ZEVM's Cargo-built `rust_crypto.archive`
        // via `linkRustSupport`. Stripping the duplicate `.a` from `crypto_mod`
        // prevents Zig + LLVM on ELF from packing a nested `.a` archive inside
        // `libzevm.a`, which LLD rejects with a warning during `c-smoke`.
        const crypto_mod = dependency.module("crypto");
        var keep: usize = 0;
        for (crypto_mod.link_objects.items) |obj| {
            const is_rust_archive = switch (obj) {
                .static_path => |lp| switch (lp) {
                    .generated => |g| std.mem.endsWith(u8, g.sub_path, "libcrypto_wrappers.a") or
                        std.mem.endsWith(u8, g.sub_path, "crypto_wrappers.lib"),
                    .src_path => |sp| std.mem.endsWith(u8, sp.sub_path, "libcrypto_wrappers.a") or
                        std.mem.endsWith(u8, sp.sub_path, "crypto_wrappers.lib"),
                    .cwd_relative => |p| std.mem.endsWith(u8, p, "libcrypto_wrappers.a") or
                        std.mem.endsWith(u8, p, "crypto_wrappers.lib"),
                    else => false,
                },
                else => false,
            };
            if (!is_rust_archive) {
                crypto_mod.link_objects.items[keep] = obj;
                keep += 1;
            }
        }
        crypto_mod.link_objects.items.len = keep;
    }
    return dependency;
}

/// Zig links Mach-O with its own linker, and LLVM LTO requires LLD, so the
/// release default enables LTO only where LLD links (ELF, COFF, Wasm).
/// An explicit `-Dlto=true` still requests it on every target.
fn defaultWantsLto(target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) bool {
    if (optimize != .ReleaseFast and optimize != .ReleaseSmall) return false;
    return target.result.ofmt != .macho;
}

/// Set once by `build` before any library is configured. The G table costs
/// 2^(window - 2) * 128 bytes of incompressible data: 1 MiB at 15, 32 KiB at 10.
var wasm_ecmult_window: u8 = 10;

/// Bitcoin Core's libsecp256k1 (vendored in Voltaire's libwally-core) with the
/// recovery module, for transaction sender recovery and ECRECOVER (0x01).
/// The library has no config header: modules and table sizes are -D flags.
fn addSecp256k1Library(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    voltaire: *std.Build.Dependency,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "secp256k1",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = if (optimize == .Debug) .ReleaseSafe else optimize,
            .link_libc = true,
            .pic = if (target.result.cpu.arch == .wasm32 or target.result.os.tag == .windows) null else true,
        }),
    });
    const is_wasm = target.result.cpu.arch == .wasm32;
    const use_x86_64_asm = !is_wasm and target.result.cpu.arch == .x86_64 and target.result.abi != .msvc;
    const common_flags = [_][]const u8{
        "-std=c89",
        "-DENABLE_MODULE_RECOVERY=1",
        b.fmt("-DECMULT_WINDOW_SIZE={d}", .{if (is_wasm) wasm_ecmult_window else 15}),
        "-DECMULT_GEN_PREC_BITS=4",
        "-DSECP256K1_STATIC",
        "-fno-sanitize=undefined",
    };
    // WASM: src/secp256k1_c.zig supplies abort-only default callbacks, so the
    // reactor links no libc printf. wasm32 has native i64 multiply but emulates
    // __int128, so the 10x26 field is 4.4x smaller (133 KiB -> 30 KiB of code)
    // and recovers senders about 2x faster than the 5x52 field.
    const flags: []const []const u8 = if (is_wasm)
        b.dupeStrings(&(common_flags ++ [_][]const u8{
            "-DUSE_EXTERNAL_DEFAULT_CALLBACKS=1",
            "-DUSE_FORCE_WIDEMUL_INT64=1",
        }))
    else if (use_x86_64_asm)
        b.dupeStrings(&(common_flags ++ [_][]const u8{
            "-DUSE_ASM_X86_64=1",
        }))
    else
        b.dupeStrings(&common_flags);
    // secp256k1_batch.c includes secp256k1.c, because it needs its static functions.
    const source = voltaire.path("packages/voltaire-zig/lib/libwally-core/src/secp256k1/src");
    lib.root_module.addIncludePath(source);
    lib.root_module.addCSourceFile(.{ .file = b.path("src/native/secp256k1_batch.c"), .flags = flags });
    lib.root_module.addCSourceFiles(.{
        .root = source,
        .files = &.{ "precomputed_ecmult.c", "precomputed_ecmult_gen.c" },
        .flags = flags,
    });
    return lib;
}

fn usesRustReleaseFast(optimize: std.builtin.OptimizeMode) bool {
    return optimize == .ReleaseFast or optimize == .ReleaseSafe;
}

fn supportsKeccakAsm(target: std.Build.ResolvedTarget) bool {
    // sha3-asm 0.1.9 selects flavor "void" (CHERI registers) on aarch64-unknown-freebsd.
    if (target.result.os.tag == .freebsd and target.result.cpu.arch == .aarch64) return false;
    return switch (target.result.cpu.arch) {
        .x86_64, .aarch64 => true,
        else => false,
    };
}

fn configureRustCrypto(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    rust_target: []const u8,
    optimize: std.builtin.OptimizeMode,
    voltaire: *std.Build.Dependency,
    skip_rust_build: bool,
) RustCrypto {
    const explicit_target = usesExplicitRustTarget(target);
    const use_release_fast = usesRustReleaseFast(optimize);
    const profile_dir = if (use_release_fast) "release-fast" else "release";
    const filename = if (target.result.os.tag == .windows and target.result.abi == .msvc)
        "crypto_wrappers.lib"
    else
        "libcrypto_wrappers.a";
    const target_dir = b.graph.env_map.get("CARGO_TARGET_DIR") orelse "";
    const cargo_output: std.Build.LazyPath = if (std.fs.path.isAbsolute(target_dir))
        .{ .cwd_relative = target_dir }
    else
        voltaire.path(if (target_dir.len == 0) "target" else target_dir);
    const archive_path = if (explicit_target)
        b.fmt("{s}/{s}/{s}", .{ rust_target, profile_dir, filename })
    else
        b.fmt("{s}/{s}", .{ profile_dir, filename });
    const archive = cargo_output.path(b, archive_path);
    const secp256k1 = addSecp256k1Library(b, target, optimize, voltaire);
    if (skip_rust_build) return .{ .build_step = null, .archive = archive, .secp256k1 = secp256k1 };

    const cargo_build = if (use_release_fast)
        b.addSystemCommand(&.{ "cargo", "build", "--profile", "release-fast" })
    else
        b.addSystemCommand(&.{ "cargo", "build", "--release" });
    cargo_build.setName("voltaire-rust-crypto");
    cargo_build.setCwd(voltaire.path("."));
    if (explicit_target) {
        cargo_build.addArgs(&.{ "--target", rust_target });
    }
    if (!supportsKeccakAsm(target)) {
        cargo_build.addArgs(&.{ "--no-default-features", "--features", "portable" });
    }
    return .{ .build_step = &cargo_build.step, .archive = archive, .secp256k1 = secp256k1 };
}

fn rustTargetTriple(target: std.Build.ResolvedTarget) ?[]const u8 {
    if (target.result.cpu.arch == .wasm64) return null;
    if (target.result.cpu.arch == .wasm32) return "wasm32-unknown-unknown";

    return switch (target.result.os.tag) {
        .linux => switch (target.result.abi) {
            .gnu => switch (target.result.cpu.arch) {
                .x86_64 => "x86_64-unknown-linux-gnu",
                .aarch64 => "aarch64-unknown-linux-gnu",
                else => return null,
            },
            .musl => switch (target.result.cpu.arch) {
                .x86_64 => "x86_64-unknown-linux-musl",
                .aarch64 => "aarch64-unknown-linux-musl",
                else => return null,
            },
            else => return null,
        },
        .freebsd => switch (target.result.cpu.arch) {
            .x86_64 => "x86_64-unknown-freebsd",
            .aarch64 => "aarch64-unknown-freebsd",
            else => return null,
        },
        .macos => switch (target.result.cpu.arch) {
            .x86_64 => "x86_64-apple-darwin",
            .aarch64 => "aarch64-apple-darwin",
            else => return null,
        },
        .windows => switch (target.result.abi) {
            .gnu => switch (target.result.cpu.arch) {
                .x86_64 => "x86_64-pc-windows-gnu",
                .x86 => "i686-pc-windows-gnu",
                .aarch64 => "aarch64-pc-windows-gnu",
                else => return null,
            },
            .msvc => switch (target.result.cpu.arch) {
                .x86_64 => "x86_64-pc-windows-msvc",
                .x86 => "i686-pc-windows-msvc",
                .aarch64 => "aarch64-pc-windows-msvc",
                else => return null,
            },
            else => return null,
        },
        else => return null,
    };
}

fn usesExplicitRustTarget(target: std.Build.ResolvedTarget) bool {
    // Match Voltaire even when Zig and rustup choose different Windows host ABIs.
    if (target.result.os.tag == .windows) return true;
    if (target.result.cpu.arch == .wasm32) return true;
    if (target.result.os.tag != builtin.target.os.tag) return true;
    if (target.result.cpu.arch != builtin.target.cpu.arch) return true;
    if (target.result.abi != builtin.target.abi) return true;
    return false;
}

fn releaseTargetName(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    const arch = switch (target.result.cpu.arch) {
        .aarch64 => "aarch64",
        .x86 => "x86",
        .x86_64 => "x86_64",
        else => return null,
    };
    const os = switch (target.result.os.tag) {
        .freebsd => "freebsd",
        .macos => "macos",
        .linux => "linux",
        .windows => "windows",
        else => return null,
    };
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        return b.fmt("{s}-{s}-{s}", .{ arch, os, @tagName(target.result.abi) });
    }
    return b.fmt("{s}-{s}", .{ arch, os });
}

fn npmPlatformName(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    const arch = switch (target.result.cpu.arch) {
        .aarch64 => "arm64",
        .x86 => "ia32",
        .x86_64 => "x64",
        else => return null,
    };
    const os = switch (target.result.os.tag) {
        .freebsd => "freebsd",
        .macos => "darwin",
        .linux => "linux",
        .windows => "win32",
        else => return null,
    };
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        return b.fmt("{s}-{s}-{s}", .{ os, arch, @tagName(target.result.abi) });
    }
    return b.fmt("{s}-{s}", .{ os, arch });
}

fn addZevmCli(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: ModuleSet,
    want_lto: bool,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "zevm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = if (optimize == .ReleaseFast or optimize == .ReleaseSmall) true else null,
            .imports = &.{
                .{ .name = "zevm", .module = modules.zevm_mod },
            },
        }),
    });
    if (!target.result.cpu.arch.isWasm()) exe.stack_size = 32 * 1024 * 1024;
    if (want_lto) exe.want_lto = true;
    linkRustSupport(exe, target, modules.rust_crypto);
    return exe;
}

const BrowserReactorOptions = struct {
    name: []const u8,
    root_source: []const u8,
    light_only: bool,
    strip: bool,
    exports: []const []const u8,
};

/// One WASI reactor per entry point. Each gets its own module set so the
/// `light_only_wasm` build option can differ between reactors.
fn addBrowserReactor(
    b: *std.Build,
    wasm_target: std.Build.ResolvedTarget,
    wasm_deps: *std.Build.Dependency,
    rust_crypto: RustCrypto,
    options: BrowserReactorOptions,
) *std.Build.Step.Compile {
    const module_name = b.fmt("zevm_browser_{s}", .{if (options.light_only) "light" else "full"});
    const modules = createModuleSet(b, wasm_target, .ReleaseSmall, module_name, wasm_deps, rust_crypto, false, null, options.light_only, false);
    const root = createCBindingsModule(b, wasm_target, .ReleaseSmall, modules);
    root.root_source_file = b.path(options.root_source);
    root.strip = options.strip;
    root.single_threaded = true;
    root.export_symbol_names = options.exports;
    // Voltaire builds this archive with __BLST_PORTABLE__ and __BLST_NO_ASM__ for WASM.
    root.linkLibrary(wasm_deps.artifact("blst"));
    const reactor = b.addExecutable(.{ .name = options.name, .root_module = root });
    reactor.entry = .disabled;
    reactor.wasi_exec_model = .reactor;
    reactor.linkLibC();
    reactor.root_module.linkLibrary(modules.rust_crypto.secp256k1);
    return reactor;
}

/// Returns the `wasm-opt` on PATH when it supports `--skip-pass`.
fn findWasmOpt(b: *std.Build) ?[]const u8 {
    const path = b.findProgram(&.{"wasm-opt"}, &.{}) catch return null;
    const result = std.process.Child.run(.{
        .allocator = b.allocator,
        .argv = &.{ path, "--help" },
        .max_output_bytes = 1 << 20,
    }) catch return null;
    if (std.mem.indexOf(u8, result.stdout, "--skip-pass") == null) return null;
    return path;
}

/// Binaryen size pass shared by both reactors. Two -Oz defaults slow the EVM
/// interpreter loop in V8 (200k-iteration eth_call, 2.88 ms unoptimized):
/// inlining every single-caller function makes the dispatch function so large
/// that tier-up to TurboFan lags (7.2 ms), and `remove-unused-brs` costs 3%
/// even in TurboFan (2.96 ms). Without both: 2.87 ms, 1.4 KB more gzip.
fn addWasmOpt(
    b: *std.Build,
    program: ?[]const u8,
    input: std.Build.LazyPath,
    basename: []const u8,
) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{
        program orelse "wasm-opt",
        "-Oz",
        "--one-caller-inline-max-function-size=0",
        "--skip-pass=remove-unused-brs",
        "--enable-bulk-memory",
        "--enable-nontrapping-float-to-int",
        "--enable-sign-ext",
        "--enable-mutable-globals",
        "--enable-multivalue",
        "--strip-debug",
        "--strip-producers",
    });
    run.setName(b.fmt("wasm-opt -Oz {s}", .{basename}));
    run.addFileArg(input);
    // Binaryen parses `-o <path>` as two arguments; `-o<path>` is an unknown option.
    run.addArg("-o");
    return run.addOutputFileArg(basename);
}

fn createCBindingsModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: ModuleSet,
) *std.Build.Module {
    const c_bindings_mod = b.createModule(.{
        .root_source_file = b.path("src/c_bindings.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "primitives", .module = modules.primitives_mod },
            .{ .name = "crypto", .module = modules.crypto_mod },
            .{ .name = "state-manager", .module = modules.state_manager_mod },
            .{ .name = "blockchain", .module = modules.blockchain_mod },
            .{ .name = "precompiles", .module = modules.precompiles_mod },
            .{ .name = "guillotine_mini", .module = modules.guillotine_mini_mod },
            .{ .name = "zevm_build_options", .module = modules.zevm_build_options_mod },
            .{ .name = "kzg_verification", .module = modules.kzg_mod },
            .{ .name = "jsonrpc", .module = modules.jsonrpc_mod },
        },
    });
    if (modules.guillotine_mod) |g_mod| c_bindings_mod.addImport("guillotine", g_mod);
    if (modules.guillotine_precompiles_mod) |gp_mod| c_bindings_mod.addImport("guillotine_precompiles", gp_mod);
    if (modules.guillotine_chains_mod) |gc_mod| c_bindings_mod.addImport("guillotine_chains", gc_mod);
    if (modules.guillotine_layer2_mod) |gl_mod| c_bindings_mod.addImport("guillotine_layer2", gl_mod);
    c_bindings_mod.addIncludePath(modules.c_kzg_include_path);
    c_bindings_mod.addIncludePath(modules.blst_include_path);
    return c_bindings_mod;
}

fn addCAbiLibrary(
    b: *std.Build,
    name: []const u8,
    linkage: std.builtin.LinkMode,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    modules: ModuleSet,
    want_lto: bool,
) *std.Build.Step.Compile {
    const c_mod = createCBindingsModule(b, target, optimize, modules);
    if (optimize != .Debug) c_mod.strip = true;
    const lib = b.addLibrary(.{
        .name = name,
        .linkage = linkage,
        .root_module = c_mod,
        // Zig 0.15.2's self-hosted x86_64 backend (the Debug default on
        // x86_64-linux) miscompiles this shared library: the first RPC
        // dereferences a null allocator vtable. The static archive keeps the
        // default backend, which bundles the Rust crypto objects c-smoke needs.
        .use_llvm = if (linkage == .dynamic) true else null,
    });
    if (linkage == .dynamic and want_lto) lib.want_lto = true;
    lib.linkLibC();
    if (linkage == .dynamic) {
        linkRustSupport(lib, target, modules.rust_crypto);
    } else if (modules.rust_crypto.build_step) |step| {
        // Static archives already inherit libcrypto_wrappers.a once via crypto_mod.
        lib.step.dependOn(step);
    }
    return lib;
}

fn addNapiAddon(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    modules: ModuleSet,
    c_bindings_mod: *std.Build.Module,
    install_dir: []const u8,
    filename: []const u8,
    want_lto: bool,
) *std.Build.Step.InstallArtifact {
    const napi_lib = b.addLibrary(.{
        .name = "zevm_napi",
        .linkage = .dynamic,
        .root_module = c_bindings_mod,
        // See addCAbiLibrary: the self-hosted x86_64 backend segfaults this
        // addon on its first nodeRpc call.
        .use_llvm = true,
    });
    if (want_lto) napi_lib.want_lto = true;
    const napi_c_flags: []const []const u8 = if (target.result.os.tag == .windows)
        &.{"-std=c11"}
    else
        &.{ "-std=c11", "-fvisibility=hidden" };
    napi_lib.addCSourceFile(.{ .file = b.path("npm/zevm/native/zevm_napi.c"), .flags = napi_c_flags });
    napi_lib.addIncludePath(b.path("include"));
    napi_lib.addIncludePath(b.path("npm/zevm/native"));
    napi_lib.linkLibC();
    if (target.result.os.tag == .windows) {
        if (b.graph.env_map.get("ZEVM_NODE_IMPORT_LIB")) |lib| {
            napi_lib.root_module.addObjectFile(.{ .cwd_relative = lib });
        } else {
            napi_lib.linkSystemLibrary("node");
        }
    } else {
        napi_lib.linker_allow_shlib_undefined = true;
    }
    linkRustSupport(napi_lib, target, modules.rust_crypto);

    return b.addInstallArtifact(napi_lib, .{
        .dest_dir = .{ .override = .{ .custom = install_dir } },
        .dest_sub_path = filename,
    });
}

fn linkRustSupport(compile: *std.Build.Step.Compile, target: std.Build.ResolvedTarget, rust_crypto: RustCrypto) void {
    if (rust_crypto.build_step) |step| compile.step.dependOn(step);
    compile.root_module.linkLibrary(rust_crypto.secp256k1);
    if (target.result.cpu.arch != .wasm32) compile.root_module.addObjectFile(rust_crypto.archive);
    if (target.result.os.tag == .linux) {
        compile.linkSystemLibrary(if (target.result.abi == .musl) "unwind" else "gcc_s");
    } else if (target.result.os.tag == .windows and target.result.abi == .msvc) {
        // Rust's staticlib already supplies compiler_builtins. On COFF the
        // weak aliases in Zig's second runtime collide at final link.
        compile.bundle_compiler_rt = false;
        // std.json uses roundq for checked integer conversion. Rust lacks this
        // quad-precision math routine and the two f80 conversions it uses.
        const b = compile.step.owner;
        for ([_][]const u8{ "round.zig", "extendxftf2.zig", "trunctfxf2.zig" }) |file| {
            const source = b.graph.zig_lib_directory.join(b.allocator, &.{ "compiler_rt", file }) catch @panic("OOM");
            const obj = b.addObject(.{
                .name = std.fs.path.stem(file),
                .root_module = b.createModule(.{
                    .root_source_file = .{ .cwd_relative = source },
                    .target = target,
                    .optimize = .ReleaseFast,
                    .link_libc = true,
                }),
            });
            obj.bundle_compiler_rt = false;
            compile.addObject(obj);
        }
        // Synchronization.lib supplies the Win32 address waits used by std.
        for ([_][]const u8{ "kernel32", "ntdll", "userenv", "ws2_32", "dbghelp", "synchronization" }) |lib|
            compile.linkSystemLibrary(lib);
    } else if (target.result.os.tag == .windows and target.result.abi == .gnu) {
        compile.linkSystemLibrary("gcc_eh");
    }
}
