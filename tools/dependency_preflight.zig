const std = @import("std");
const builtin = @import("builtin");

const Dependency = struct {
    name: []const u8,
    repo: []const u8,
    local_path: []const u8,
    expected_revision: ?[]const u8 = null,
};

const Options = struct {
    manifest_path: []const u8 = "build.zig.zon",
    native_deps_path: []const u8 = "native-dependencies.json",
    voltaire_path: []const u8 = ".deps/voltaire",
    guillotine_mini_path: []const u8 = ".deps/guillotine-mini",
    guillotine_path: []const u8 = ".deps/guillotine",
    voltaire_revision: ?[]const u8 = null,
    guillotine_mini_revision: ?[]const u8 = null,
    guillotine_revision: ?[]const u8 = null,
    zig_version: ?[]const u8 = null,
    allow_dirty: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parseArgs(args[1..]);
    try run(init.gpa, init.io, options);
}

const NativeDepsDefaults = struct {
    voltaire_revision: ?[]u8 = null,
    guillotine_mini_revision: ?[]u8 = null,
    guillotine_revision: ?[]u8 = null,

    fn deinit(self: NativeDepsDefaults, allocator: std.mem.Allocator) void {
        if (self.voltaire_revision) |rev| allocator.free(rev);
        if (self.guillotine_mini_revision) |rev| allocator.free(rev);
        if (self.guillotine_revision) |rev| allocator.free(rev);
    }
};

fn loadNativeDepsDefaults(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !NativeDepsDefaults {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer allocator.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedNativeDependencies;

    var out = NativeDepsDefaults{};
    errdefer out.deinit(allocator);

    if (parsed.value.object.get("voltaire")) |entry| {
        if (entry != .object) return error.MalformedNativeDependencies;
        if (entry.object.get("revision")) |rev| {
            if (rev != .string or !isGitRevision(rev.string)) return error.MalformedGitRevision;
            out.voltaire_revision = try allocator.dupe(u8, rev.string);
        }
    }
    if (parsed.value.object.get("guillotine-mini")) |entry| {
        if (entry != .object) return error.MalformedNativeDependencies;
        if (entry.object.get("revision")) |rev| {
            if (rev != .string or !isGitRevision(rev.string)) return error.MalformedGitRevision;
            out.guillotine_mini_revision = try allocator.dupe(u8, rev.string);
        }
    }
    if (parsed.value.object.get("guillotine")) |entry| {
        if (entry != .object) return error.MalformedNativeDependencies;
        if (entry.object.get("revision")) |rev| {
            if (rev != .string or !isGitRevision(rev.string)) return error.MalformedGitRevision;
            out.guillotine_revision = try allocator.dupe(u8, rev.string);
        }
    }
    return out;
}

fn run(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    if (options.zig_version) |expected| {
        if (!std.mem.eql(u8, expected, builtin.zig_version_string)) {
            std.debug.print(
                "dependency-preflight: zig version mismatch expected={s} actual={s}\n",
                .{ expected, builtin.zig_version_string },
            );
            return error.ZigVersionMismatch;
        }
    }

    const defaults = if (options.voltaire_revision == null or
        options.guillotine_mini_revision == null or
        options.guillotine_revision == null)
        try loadNativeDepsDefaults(allocator, io, options.native_deps_path)
    else
        NativeDepsDefaults{};
    defer defaults.deinit(allocator);

    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, options.manifest_path, allocator, .limited(1024 * 1024));
    defer allocator.free(manifest);

    const dependencies = [_]Dependency{
        .{
            .name = "voltaire",
            .repo = "voltaire",
            .local_path = options.voltaire_path,
            .expected_revision = options.voltaire_revision orelse defaults.voltaire_revision,
        },
        .{
            .name = "guillotine-mini",
            .repo = "guillotine-mini",
            .local_path = options.guillotine_mini_path,
            .expected_revision = options.guillotine_mini_revision orelse defaults.guillotine_mini_revision,
        },
    };

    for (dependencies) |dependency| {
        try checkDependency(allocator, io, manifest, dependency);
    }

    // Guillotine is wired via `.deps/guillotine` in `build.zig` rather than `build.zig.zon`;
    // validate its local checkout revision whenever pinned in `native-dependencies.json` or present.
    const guillotine_expected = options.guillotine_revision orelse defaults.guillotine_revision;
    if (guillotine_expected) |expected| {
        const build_path = try std.fs.path.join(allocator, &.{ options.guillotine_path, "build.zig" });
        defer allocator.free(build_path);
        const present = blk: {
            std.Io.Dir.cwd().access(io, build_path, .{}) catch break :blk false;
            break :blk true;
        };
        if (present) {
            const actual = try readLocalRevision(allocator, io, options.guillotine_path);
            defer allocator.free(actual);
            if (!std.mem.eql(u8, actual, expected)) {
                std.debug.print(
                    "dependency-preflight: guillotine revision mismatch expected={s} actual={s} path={s}\n",
                    .{ expected, actual, options.guillotine_path },
                );
                return error.DependencyRevisionMismatch;
            }
            std.debug.print("dependency-preflight: guillotine local={s}\n", .{options.guillotine_path});
        }
    }

    std.debug.print("dependency-preflight: ok zig={s} manifest={s}\n", .{
        builtin.zig_version_string,
        options.manifest_path,
    });
}

fn parseArgs(args: []const []const u8) !Options {
    var options = Options{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--manifest")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.manifest_path = args[index];
        } else if (std.mem.eql(u8, arg, "--native-deps")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.native_deps_path = args[index];
        } else if (std.mem.eql(u8, arg, "--voltaire-revision")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.voltaire_revision = args[index];
        } else if (std.mem.eql(u8, arg, "--guillotine-mini-revision")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.guillotine_mini_revision = args[index];
        } else if (std.mem.eql(u8, arg, "--guillotine-revision")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.guillotine_revision = args[index];
        } else if (std.mem.eql(u8, arg, "--zig-version")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.zig_version = args[index];
        } else if (std.mem.eql(u8, arg, "--voltaire-path")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.voltaire_path = args[index];
        } else if (std.mem.eql(u8, arg, "--guillotine-mini-path")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.guillotine_mini_path = args[index];
        } else if (std.mem.eql(u8, arg, "--guillotine-path")) {
            index += 1;
            if (index >= args.len) return error.MissingArgumentValue;
            options.guillotine_path = args[index];
        } else if (std.mem.eql(u8, arg, "--allow-dirty")) {
            options.allow_dirty = true;
        } else {
            return error.UnknownArgument;
        }
    }
    return options;
}

/// Reads the commit a dependency checkout is based on (`@-`) with Jujutsu.
/// `jj` searches parent directories, so a checkout without its own `.jj`
/// inside a jj-managed ZEVM checkout would report ZEVM's commit: such a path
/// is `error.DependencyNotJjCheckout`. `--ignore-working-copy` keeps the
/// query read-only, so a linked maintainer checkout is never snapshotted.
fn readLocalRevision(allocator: std.mem.Allocator, io: std.Io, local_path: []const u8) ![]u8 {
    if (!hasOwnJjRepo(allocator, io, local_path)) {
        std.debug.print(
            "dependency-preflight: {s} is not a jj checkout; fetch it with tools/checkout-native.sh\n",
            .{local_path},
        );
        return error.DependencyNotJjCheckout;
    }
    const result = std.process.run(allocator, io, .{
        .argv = &.{
            "jj",                   "--no-pager", "--ignore-working-copy", "-R",         local_path,
            "log",                  "-r",         "@-",                    "--no-graph", "-T",
            "commit_id ++ \"\\n\"",
        },
    }) catch return error.DependencyRevisionUnavailable;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.DependencyRevisionUnavailable;
    // A merge working copy prints two parents and is never a single pin.
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (!isGitRevision(trimmed)) return error.MalformedGitRevision;
    return try allocator.dupe(u8, trimmed);
}

fn hasOwnJjRepo(allocator: std.mem.Allocator, io: std.Io, local_path: []const u8) bool {
    const jj_path = std.fs.path.join(allocator, &.{ local_path, ".jj" }) catch return false;
    defer allocator.free(jj_path);
    std.Io.Dir.cwd().access(io, jj_path, .{}) catch return false;
    return true;
}

fn checkDependency(
    allocator: std.mem.Allocator,
    io: std.Io,
    manifest: []const u8,
    dependency: Dependency,
) !void {
    if (try containsLocalPathDependency(allocator, manifest, dependency.local_path)) {
        const build_path = try std.fs.path.join(allocator, &.{ dependency.local_path, "build.zig" });
        defer allocator.free(build_path);
        try std.Io.Dir.cwd().access(io, build_path, .{});
        if (dependency.expected_revision) |expected| {
            const actual = try readLocalRevision(allocator, io, dependency.local_path);
            defer allocator.free(actual);
            if (!std.mem.eql(u8, actual, expected)) {
                std.debug.print(
                    "dependency-preflight: {s} revision mismatch expected={s} actual={s} path={s}\n",
                    .{ dependency.name, expected, actual, dependency.local_path },
                );
                return error.DependencyRevisionMismatch;
            }
        }
        std.debug.print("dependency-preflight: {s} local={s}\n", .{ dependency.name, dependency.local_path });
        return;
    }

    const revision = try archiveRevision(allocator, manifest, dependency.repo);
    defer allocator.free(revision);
    if (dependency.expected_revision) |expected| {
        if (!std.mem.eql(u8, expected, revision)) {
            std.debug.print(
                "dependency-preflight: {s} revision mismatch expected={s} actual={s}\n",
                .{ dependency.name, expected, revision },
            );
            return error.DependencyRevisionMismatch;
        }
    }

    const hash = try dependencyHash(allocator, manifest, dependency.repo);
    defer allocator.free(hash);

    std.debug.print(
        "dependency-preflight: {s} repo=evmts/{s} revision={s} hash={s}\n",
        .{ dependency.name, dependency.repo, revision, hash },
    );
}

fn unquoteZonString(slice: []const u8) ?[]const u8 {
    if (slice.len < 2 or slice[0] != '"' or slice[slice.len - 1] != '"') return null;
    return slice[1 .. slice.len - 1];
}

fn containsLocalPathDependency(allocator: std.mem.Allocator, manifest: []const u8, local_path: []const u8) !bool {
    const source = try allocator.dupeSentinel(u8, manifest, 0);
    defer allocator.free(source);

    var tokenizer = std.zig.Tokenizer.init(source);
    var state: enum { start, saw_dot, saw_path, saw_eq } = .start;
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        const slice = source[tok.loc.start..tok.loc.end];
        switch (state) {
            .start => {
                if (tok.tag == .period) state = .saw_dot;
            },
            .saw_dot => {
                if (tok.tag == .identifier and std.mem.eql(u8, slice, "path")) {
                    state = .saw_path;
                } else {
                    state = if (tok.tag == .period) .saw_dot else .start;
                }
            },
            .saw_path => {
                if (tok.tag == .equal) {
                    state = .saw_eq;
                } else {
                    state = if (tok.tag == .period) .saw_dot else .start;
                }
            },
            .saw_eq => {
                if (tok.tag == .string_literal) {
                    if (unquoteZonString(slice)) |unquoted| {
                        if (std.mem.eql(u8, unquoted, local_path)) return true;
                    }
                }
                state = if (tok.tag == .period) .saw_dot else .start;
            },
        }
    }
    return false;
}

fn archiveRevision(
    allocator: std.mem.Allocator,
    manifest: []const u8,
    repo: []const u8,
) ![]u8 {
    const source = try allocator.dupeSentinel(u8, manifest, 0);
    defer allocator.free(source);

    const prefix = try std.fmt.allocPrint(
        allocator,
        "https://github.com/evmts/{s}/archive/",
        .{repo},
    );
    defer allocator.free(prefix);

    var tokenizer = std.zig.Tokenizer.init(source);
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        if (tok.tag != .string_literal) continue;
        const unquoted = unquoteZonString(source[tok.loc.start..tok.loc.end]) orelse continue;
        if (!std.mem.startsWith(u8, unquoted, prefix)) continue;
        const rest = unquoted[prefix.len..];
        const end = std.mem.find(u8, rest, ".tar.gz") orelse return error.MalformedDependencyUrl;
        const revision = rest[0..end];
        if (!isGitRevision(revision)) return error.MalformedGitRevision;
        return try allocator.dupe(u8, revision);
    }
    return error.MissingDependency;
}

fn dependencyHash(
    allocator: std.mem.Allocator,
    manifest: []const u8,
    repo: []const u8,
) ![]u8 {
    const source = try allocator.dupeSentinel(u8, manifest, 0);
    defer allocator.free(source);

    const prefix = try std.fmt.allocPrint(
        allocator,
        "https://github.com/evmts/{s}/archive/",
        .{repo},
    );
    defer allocator.free(prefix);

    var tokenizer = std.zig.Tokenizer.init(source);
    var saw_repo_url = false;
    var state: enum { start, saw_dot, saw_hash, saw_eq } = .start;
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        const slice = source[tok.loc.start..tok.loc.end];
        if (!saw_repo_url) {
            if (tok.tag == .string_literal) {
                if (unquoteZonString(slice)) |unquoted| {
                    if (std.mem.startsWith(u8, unquoted, prefix)) {
                        saw_repo_url = true;
                    }
                }
            }
            continue;
        }
        switch (state) {
            .start => {
                if (tok.tag == .period) state = .saw_dot;
            },
            .saw_dot => {
                if (tok.tag == .identifier and std.mem.eql(u8, slice, "hash")) {
                    state = .saw_hash;
                } else {
                    state = if (tok.tag == .period) .saw_dot else .start;
                }
            },
            .saw_hash => {
                if (tok.tag == .equal) {
                    state = .saw_eq;
                } else {
                    state = if (tok.tag == .period) .saw_dot else .start;
                }
            },
            .saw_eq => {
                if (tok.tag == .string_literal) {
                    const hash = unquoteZonString(slice) orelse return error.MalformedDependencyHash;
                    if (hash.len == 0 or std.mem.findAny(u8, hash, " \t\r\n") != null) {
                        return error.MalformedDependencyHash;
                    }
                    return try allocator.dupe(u8, hash);
                }
                return error.MalformedDependencyHash;
            },
        }
    }
    return if (saw_repo_url) error.MissingDependencyHash else error.MissingDependency;
}

fn isGitRevision(text: []const u8) bool {
    if (text.len != 40) return false;
    for (text) |byte| {
        const hex =
            (byte >= '0' and byte <= '9') or
            (byte >= 'a' and byte <= 'f');
        if (!hex) return false;
    }
    return true;
}

test "parseArgs captures expected revisions, paths, and zig version" {
    const options = try parseArgs(&.{
        "--manifest",
        "example.zon",
        "--voltaire-path",
        "/tmp/voltaire",
        "--guillotine-mini-path",
        "/tmp/guillotine-mini",
        "--voltaire-revision",
        "1111111111111111111111111111111111111111",
        "--guillotine-mini-revision",
        "2222222222222222222222222222222222222222",
        "--zig-version",
        "0.15.2",
        "--allow-dirty",
    });

    try std.testing.expectEqualStrings("example.zon", options.manifest_path);
    try std.testing.expectEqualStrings("/tmp/voltaire", options.voltaire_path);
    try std.testing.expectEqualStrings("/tmp/guillotine-mini", options.guillotine_mini_path);
    try std.testing.expectEqualStrings("1111111111111111111111111111111111111111", options.voltaire_revision.?);
    try std.testing.expectEqualStrings("2222222222222222222222222222222222222222", options.guillotine_mini_revision.?);
    try std.testing.expectEqualStrings("0.15.2", options.zig_version.?);
    try std.testing.expect(options.allow_dirty);
}

test "manifest scanners distinguish local paths, comments, and archive pins" {
    const manifest =
        \\.{
        \\  // .path = "../voltaire",
        \\  .dependencies = .{
        \\    .voltaire = .{
        \\      .url = "https://github.com/evmts/voltaire/archive/1111111111111111111111111111111111111111.tar.gz",
        \\      .hash = "primitives-0.1.0-example",
        \\    },
        \\  },
        \\}
    ;

    try std.testing.expect(!try containsLocalPathDependency(std.testing.allocator, manifest, "../voltaire"));

    const revision = try archiveRevision(std.testing.allocator, manifest, "voltaire");
    defer std.testing.allocator.free(revision);
    try std.testing.expectEqualStrings("1111111111111111111111111111111111111111", revision);

    const hash = try dependencyHash(std.testing.allocator, manifest, "voltaire");
    defer std.testing.allocator.free(hash);
    try std.testing.expectEqualStrings("primitives-0.1.0-example", hash);
}

test "isGitRevision validates lowercase full object ids" {
    try std.testing.expect(isGitRevision("1111111111111111111111111111111111111111"));
    try std.testing.expect(!isGitRevision("111111111111111111111111111111111111111"));
    try std.testing.expect(!isGitRevision("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"));
    try std.testing.expect(!isGitRevision("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"));
}

test "local dependencies resolve inside the zevm-owned .deps directory" {
    const manifest = ".path = \".deps/voltaire\"";
    try std.testing.expect(try containsLocalPathDependency(std.testing.allocator, manifest, ".deps/voltaire"));
    try std.testing.expect(!try containsLocalPathDependency(std.testing.allocator, manifest, "../voltaire"));
    try checkDependency(std.testing.allocator, std.testing.io, manifest, .{
        .name = "voltaire",
        .repo = "voltaire",
        .local_path = ".deps/voltaire",
    });
}

test "the checked-in manifest never resolves a sibling checkout" {
    const manifest = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "build.zig.zon", std.testing.allocator, .limited(1024 * 1024));
    defer std.testing.allocator.free(manifest);
    try std.testing.expect(try containsLocalPathDependency(std.testing.allocator, manifest, ".deps/voltaire"));
    try std.testing.expect(try containsLocalPathDependency(std.testing.allocator, manifest, ".deps/guillotine-mini"));
    try std.testing.expect(!try containsLocalPathDependency(std.testing.allocator, manifest, "../voltaire"));
    try std.testing.expect(!try containsLocalPathDependency(std.testing.allocator, manifest, "../guillotine-mini"));
}

test "a checkout without its own jj repository is refused, never read through a parent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try std.testing.expect(!hasOwnJjRepo(std.testing.allocator, std.testing.io, path));
    try std.testing.expectError(error.DependencyNotJjCheckout, readLocalRevision(std.testing.allocator, std.testing.io, path));
    try tmp.dir.createDir(std.testing.io, ".jj", .default_dir);
    try std.testing.expect(hasOwnJjRepo(std.testing.allocator, std.testing.io, path));
}
