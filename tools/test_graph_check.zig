const std = @import("std");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const root_test_entries = [_][]const u8{
    "src/root.zig",
    "src/c_bindings.zig",
    "src/fuzz_tests.zig",
    "src/native_precompiles.zig",
    "src/kzg_verification.zig",
};

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer arena.deinit();

    try check(arena.allocator());
}

pub fn check(allocator: std.mem.Allocator) !void {
    var reachable = std.StringHashMap(void).init(allocator);
    defer reachable.deinit();

    var queue = std.ArrayList([]const u8).empty;
    defer queue.deinit(allocator);

    for (root_test_entries) |entry| {
        const root_path = try allocator.dupe(u8, entry);
        try reachable.put(root_path, {});
        try queue.append(allocator, root_path);
    }

    var index: usize = 0;
    while (index < queue.items.len) : (index += 1) {
        const file_path = queue.items[index];
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), file_path, allocator, .limited(4 * 1024 * 1024));
        const source = try allocator.dupeSentinel(u8, bytes, 0);
        try collectImports(allocator, file_path, source, &reachable, &queue);
    }

    var missing = std.ArrayList([]const u8).empty;
    defer missing.deinit(allocator);

    var src_dir = try std.Io.Dir.cwd().openDir(io(), "src", .{ .iterate = true });
    defer src_dir.close(io());

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io())) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;

        const full_path = try std.fmt.allocPrint(allocator, "src/{s}", .{entry.path});
        if (reachable.contains(full_path)) continue;

        const is_test_named = std.mem.endsWith(u8, entry.path, "_test.zig");
        if (!is_test_named) {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), full_path, allocator, .limited(4 * 1024 * 1024));
            const source = try allocator.dupeSentinel(u8, bytes, 0);
            if (!hasTestToken(source)) continue;
        }
        try missing.append(allocator, full_path);
    }

    if (missing.items.len != 0) {
        for (missing.items) |path| {
            std.debug.print("orphan test file is not reachable from wired test roots: {s}\n", .{path});
        }
        return error.OrphanTestFile;
    }

    std.debug.print("test graph: all src/**/*.zig files containing tests are reachable from wired test roots\n", .{});
}

fn hasTestToken(source: [:0]const u8) bool {
    var tokenizer = std.zig.Tokenizer.init(source);
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) return false;
        if (tok.tag == .keyword_test) return true;
    }
}

fn collectImports(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    source: [:0]const u8,
    reachable: *std.StringHashMap(void),
    queue: *std.ArrayList([]const u8),
) !void {
    const file_dir = std.fs.path.dirname(file_path) orelse "";
    var tokenizer = std.zig.Tokenizer.init(source);
    var state: enum { start, saw_import, saw_lparen } = .start;
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        const slice = source[tok.loc.start..tok.loc.end];
        switch (state) {
            .start => {
                if (tok.tag == .builtin and std.mem.eql(u8, slice, "@import")) {
                    state = .saw_import;
                }
            },
            .saw_import => {
                if (tok.tag == .l_paren) {
                    state = .saw_lparen;
                } else {
                    state = if (tok.tag == .builtin and std.mem.eql(u8, slice, "@import")) .saw_import else .start;
                }
            },
            .saw_lparen => {
                state = .start;
                if (tok.tag != .string_literal or slice.len < 2) continue;
                // @import receives the decoded Zig string, including escaped
                // separators, dots and filename characters.
                const import_path = try std.zig.string_literal.parseAlloc(allocator, slice);
                defer allocator.free(import_path);
                if (!std.mem.endsWith(u8, import_path, ".zig")) continue;

                const resolved = try normalizeImportPath(allocator, file_dir, import_path);
                try std.Io.Dir.cwd().access(io(), resolved, .{});

                if (!reachable.contains(resolved)) {
                    try reachable.put(resolved, {});
                    try queue.append(allocator, resolved);
                }
            },
        }
    }
}

fn normalizeImportPath(
    allocator: std.mem.Allocator,
    file_dir: []const u8,
    import_path: []const u8,
) ![]const u8 {
    const joined = if (file_dir.len == 0)
        try allocator.dupe(u8, import_path)
    else
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ file_dir, import_path });

    var components = std.ArrayList([]const u8).empty;
    defer components.deinit(allocator);

    var parts = std.mem.splitScalar(u8, joined, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (components.items.len == 0) return error.InvalidImportPath;
            components.items.len -= 1;
            continue;
        }
        try components.append(allocator, part);
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (components.items, 0..) |component, index| {
        if (index != 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, component);
    }
    return out.toOwnedSlice(allocator);
}

test "test declarations count but strings, comments and identifiers do not" {
    try std.testing.expect(hasTestToken("test {}"));
    try std.testing.expect(hasTestToken("test \"rpc\" {}"));
    try std.testing.expect(!hasTestToken(
        \\// test {}
        \\const @"test" = "test";
        \\const contest = 1;
        \\const block =
        \\    \\test {}
        \\;
    ));
}

test "test graph resolves escaped imports and queues each file once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var reachable = std.StringHashMap(void).init(allocator);
    var queue = std.ArrayList([]const u8).empty;
    const contents =
        \\// @import("fake.zig")
        \\const decoy = "@import(\"absent.zig\")";
        \\test { _ = @import ("../src/./root\x2ezig"); }
        \\test { _ = @import ("../src/root.zig"); }
        \\test { _ = @import ("../src/\u{72}oot.zig"); }
    ;
    for (0..1024) |_| {
        try collectImports(allocator, "tools/test_graph_check.zig", contents, &reachable, &queue);
    }
    try std.testing.expectEqual(1, reachable.count());
    try std.testing.expectEqual(1, queue.items.len);
    try std.testing.expectEqualStrings("src/root.zig", queue.items[0]);
}

test "relative imports stay inside the workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectError(error.InvalidImportPath, normalizeImportPath(allocator, "src/rpc", "../../../test.zig"));
    var rng = std.Random.DefaultPrng.init(0x5eed0042);
    for (0..512) |_| {
        const depth = rng.random().uintLessThan(usize, 64);
        var text = std.ArrayList(u8).empty;
        for (0..depth) |_| try text.appendSlice(allocator, "./sub//");
        for (0..depth) |_| try text.appendSlice(allocator, "../");
        try text.appendSlice(allocator, "router.zig");
        try std.testing.expectEqualStrings("src/rpc/router.zig", try normalizeImportPath(allocator, "src/rpc", text.items));
    }
}
