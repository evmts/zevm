//! Ordered upstream endpoint lists for light mode.
//!
//! `--consensus-rpc-url` and `--execution-rpc-url` each accept one URL or a
//! comma-separated list. The first entry is the primary endpoint. A failed
//! request moves to the next entry and wraps around. Fallback never relaxes
//! verification: every endpoint's responses pass the same proof checks.
const std = @import("std");

/// Upper bound on configured endpoints per list.
pub const MAX_ENDPOINTS: usize = 8;

/// Number of endpoints in `list`. An empty or blank list counts as one empty
/// endpoint so callers surface the transport's own invalid-URL error.
pub fn count(list: []const u8) usize {
    var entries = std.mem.tokenizeScalar(u8, list, ',');
    var total: usize = 0;
    while (entries.next()) |entry| {
        if (std.mem.trim(u8, entry, " \t").len != 0) total += 1;
    }
    return @max(total, 1);
}

/// Endpoint at `index`, wrapping around the list. Surrounding blanks are
/// trimmed. Returns an empty string when `list` holds no endpoint.
pub fn at(list: []const u8, index: usize) []const u8 {
    const wanted = index % count(list);
    var entries = std.mem.tokenizeScalar(u8, list, ',');
    var position: usize = 0;
    while (entries.next()) |entry| {
        const trimmed = std.mem.trim(u8, entry, " \t");
        if (trimmed.len == 0) continue;
        if (position == wanted) return trimmed;
        position += 1;
    }
    std.debug.assert(position == 0);
    return "";
}

/// Rejects lists with more than `MAX_ENDPOINTS` entries.
pub fn validateCount(list: []const u8) error{TooManyEndpoints}!void {
    if (count(list) > MAX_ENDPOINTS) return error.TooManyEndpoints;
}

/// Validates absolute `http`/`https` endpoints without user info or fragments.
pub fn validate(list: []const u8) error{ TooManyEndpoints, InvalidEndpointUrl }!void {
    const total = count(list);
    if (total > MAX_ENDPOINTS) return error.TooManyEndpoints;
    var index: usize = 0;
    while (index < total) : (index += 1) {
        const url = at(list, index);
        const uri = std.Uri.parse(url) catch return error.InvalidEndpointUrl;
        const host = uri.host orelse return error.InvalidEndpointUrl;
        if (host.isEmpty() or uri.user != null or uri.password != null or uri.fragment != null) {
            return error.InvalidEndpointUrl;
        }
        const http = std.mem.eql(u8, uri.scheme, "http") or std.mem.eql(u8, uri.scheme, "https");
        if (!http) return error.InvalidEndpointUrl;
    }
}

/// True when a consensus sync failure may be specific to one beacon endpoint,
/// so the same step is worth repeating on the next one. Allocation failure,
/// cancellation and the local checkpoint-age policy are endpoint-independent.
pub fn isBeaconEndpointFailure(err: anyerror) bool {
    return switch (err) {
        error.OutOfMemory, error.CheckpointTooOld, error.Canceled, error.TransportUnavailable => false,
        else => true,
    };
}

/// True when an execution-endpoint read failed in transport, returned a
/// malformed payload, or failed proof verification. Every other error is a
/// property of the request itself and is returned to the caller unchanged.
pub fn isProofEndpointFailure(err: anyerror) bool {
    return switch (err) {
        error.UpstreamRpcFailed,
        error.UpstreamTimeout,
        error.InvalidUpstreamRpcResponse,
        error.ProofResponseTooLarge,
        error.MalformedProof,
        error.ProofVerifyFailed,
        => true,
        else => false,
    };
}

/// Bounded exponential backoff measured in seconds on an injected clock.
pub const Backoff = struct {
    pub const MIN_SECONDS: u64 = 1;
    pub const MAX_SECONDS: u64 = 60;

    delay_seconds: u64 = MIN_SECONDS,
    next_attempt_seconds: u64 = 0,
    failures: u32 = 0,

    /// True when the next attempt may run at `now_seconds`.
    pub fn due(self: *const Backoff, now_seconds: u64) bool {
        return now_seconds >= self.next_attempt_seconds;
    }

    /// Records a failed attempt and schedules the next one. Returns the delay.
    pub fn recordFailure(self: *Backoff, now_seconds: u64) u64 {
        std.debug.assert(self.delay_seconds >= MIN_SECONDS and self.delay_seconds <= MAX_SECONDS);
        const delay = self.delay_seconds;
        self.next_attempt_seconds = now_seconds +| delay;
        self.delay_seconds = @min(delay *| 2, MAX_SECONDS);
        self.failures +|= 1;
        return delay;
    }

    pub fn reset(self: *Backoff) void {
        self.* = .{};
    }
};

test "endpoint lists split on commas, trim blanks and wrap around" {
    const list = "https://a.example , http://b.example:5052/,";
    try std.testing.expectEqual(@as(usize, 2), count(list));
    try std.testing.expectEqualStrings("https://a.example", at(list, 0));
    try std.testing.expectEqualStrings("http://b.example:5052/", at(list, 1));
    try std.testing.expectEqualStrings("https://a.example", at(list, 2));
    try std.testing.expectEqual(@as(usize, 1), count("https://only.example"));
    try std.testing.expectEqualStrings("https://only.example", at("https://only.example", 7));
    try std.testing.expectEqual(@as(usize, 1), count(""));
    try std.testing.expectEqualStrings("", at("", 3));
}

test "endpoint list validation rejects non-HTTP entries and oversized lists" {
    try validate("https://a.example,http://127.0.0.1:5052");
    try std.testing.expectError(error.InvalidEndpointUrl, validate("https://a.example,ftp://b.example"));
    try std.testing.expectError(error.InvalidEndpointUrl, validate(""));
    try std.testing.expectError(error.TooManyEndpoints, validate("http://a" ++ (std.mem.asBytes(&@as([MAX_ENDPOINTS][9]u8, @splat(",http://a".*))))));
}

test "endpoint failure classes separate upstream faults from request faults" {
    try std.testing.expect(isBeaconEndpointFailure(error.NetworkFailed));
    try std.testing.expect(isBeaconEndpointFailure(error.InvalidSignature));
    try std.testing.expect(!isBeaconEndpointFailure(error.OutOfMemory));
    try std.testing.expect(!isBeaconEndpointFailure(error.CheckpointTooOld));
    try std.testing.expect(isProofEndpointFailure(error.UpstreamRpcFailed));
    try std.testing.expect(isProofEndpointFailure(error.ProofVerifyFailed));
    try std.testing.expect(!isProofEndpointFailure(error.InvalidParams));
    try std.testing.expect(!isProofEndpointFailure(error.ExecutionFailed));
    try std.testing.expect(!isProofEndpointFailure(error.OutOfMemory));
}

test "backoff doubles from one second and stays within the cap" {
    var backoff: Backoff = .{};
    try std.testing.expect(backoff.due(0));
    try std.testing.expectEqual(@as(u64, 1), backoff.recordFailure(100));
    try std.testing.expect(!backoff.due(100));
    try std.testing.expect(backoff.due(101));
    try std.testing.expectEqual(@as(u64, 2), backoff.recordFailure(101));
    var index: usize = 0;
    while (index < 16) : (index += 1) _ = backoff.recordFailure(200);
    try std.testing.expectEqual(Backoff.MAX_SECONDS, backoff.recordFailure(200));
    try std.testing.expectEqual(@as(u64, 260), backoff.next_attempt_seconds);
    backoff.reset();
    try std.testing.expect(backoff.due(0));
    try std.testing.expectEqual(@as(u32, 0), backoff.failures);
}
