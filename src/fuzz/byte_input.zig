//! Keep the raw fixture corpus while using Smith for coverage-guided byte generation.
const std = @import("std");
const builtin = @import("builtin");

pub inline fn fuzz(
    context: anytype,
    comptime testOne: fn (@TypeOf(context), []const u8) anyerror!void,
    options: std.testing.FuzzInputOptions,
) !void {
    if (!builtin.fuzz) {
        for (options.corpus) |input| try testOne(context, input);
    }
    const TestCase = struct {
        fn run(ctx: @TypeOf(context), smith: *std.testing.Smith) !void {
            var input: [64 * 1024]u8 = undefined;
            try testOne(ctx, input[0..smith.slice(&input)]);
        }
    };
    try std.testing.fuzz(context, TestCase.run, options);
}
