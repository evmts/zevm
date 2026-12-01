//! Connection-scoped Ethereum subscriptions. Producers enqueue owned JSON and
//! never access sockets. The WebSocket connection is the sole writer.
const std = @import("std");
const primitives = @import("primitives");
const runtime = @import("../node/runtime.zig");
const log_index = @import("../log_index.zig");
const txpool = @import("../txpool.zig");
const block_queries = @import("block_queries.zig");
const block_query_handlers = @import("handlers/block_query_handlers.zig");
const txpool_handlers = @import("handlers/txpool.zig");
const rpc_parse = @import("parse.zig");

const max_subscriptions = 64;
const max_queue_messages = 4096;
const max_queue_bytes = 8 * 1024 * 1024;

const Filter = union(enum) {
    new_heads,
    logs: log_index.LogFilter,
    pending: bool,

    fn deinit(self: *Filter, allocator: std.mem.Allocator) void {
        if (self.* == .logs) log_index.deinitLogFilter(allocator, &self.logs);
    }
};

const Subscription = struct { id: u64, filter: Filter };
const Message = struct { id: u64, bytes: []u8 };

pub const Client = struct {
    allocator: std.mem.Allocator,
    next: ?*Client = null,
    subscriptions: std.ArrayList(Subscription) = .empty,
    queue: std.ArrayList(Message) = .empty,
    queued_bytes: usize = 0,
    overflow: bool = false,

    fn clear(self: *Client) void {
        for (self.subscriptions.items) |*sub| sub.filter.deinit(self.allocator);
        self.subscriptions.deinit(self.allocator);
        for (self.queue.items) |message| self.allocator.free(message.bytes);
        self.queue.deinit(self.allocator);
    }

    fn enqueue(self: *Client, id: u64, result: []const u8) !void {
        const framing = "{{\"jsonrpc\":\"2.0\",\"method\":\"eth_subscription\",\"params\":{{" ++
            "\"subscription\":\"0x{x}\",\"result\":{s}}}}}";
        if (self.queue.items.len == max_queue_messages or result.len +| 128 > max_queue_bytes - self.queued_bytes) {
            return error.QueueFull;
        }
        const bytes = try std.fmt.allocPrint(self.allocator, framing, .{ id, result });
        errdefer self.allocator.free(bytes);
        try self.queue.append(self.allocator, .{ .id = id, .bytes = bytes });
        self.queued_bytes += bytes.len;
    }
};

pub const SubscriptionManager = struct {
    mutex: std.Thread.Mutex = .{},
    head: ?*Client = null,
    next_id: u64 = 1,

    pub fn attach(self: *SubscriptionManager, client: *Client) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        client.next = self.head;
        self.head = client;
    }

    pub fn detach(self: *SubscriptionManager, client: *Client) void {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            var link = &self.head;
            while (link.*) |entry| : (link = &entry.next) {
                if (entry != client) continue;
                link.* = entry.next;
                client.next = null;
                break;
            }
        }
        client.clear();
    }

    pub fn subscribe(
        self: *SubscriptionManager,
        client: *Client,
        allocator: std.mem.Allocator,
        params: ?std.json.Value,
    ) !std.json.Value {
        const items = try paramItems(params);
        if (items.len == 0 or items.len > 2 or items[0] != .string) return error.InvalidParams;
        var filter = try parseFilter(client.allocator, items[0].string, if (items.len == 2) items[1] else null);
        errdefer filter.deinit(client.allocator);

        self.mutex.lock();
        defer self.mutex.unlock();
        if (client.subscriptions.items.len == max_subscriptions) return error.TooManySubscriptions;
        const id = self.next_id;
        const next_id = std.math.add(u64, id, 1) catch return error.TooManySubscriptions;
        const encoded = try std.fmt.allocPrint(allocator, "0x{x}", .{id});
        errdefer allocator.free(encoded);
        try client.subscriptions.append(client.allocator, .{ .id = id, .filter = filter });
        self.next_id = next_id;
        return .{ .string = encoded };
    }

    pub fn unsubscribe(self: *SubscriptionManager, client: *Client, params: ?std.json.Value) !std.json.Value {
        const items = try paramItems(params);
        if (items.len != 1 or items[0] != .string) return error.InvalidParams;
        const id = rpc_parse.parseQuantityString(u256, items[0].string) catch return error.InvalidParams;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (client.subscriptions.items, 0..) |sub, i| {
            if (sub.id != id) continue;
            var removed = client.subscriptions.swapRemove(i);
            removed.filter.deinit(client.allocator);
            return .{ .bool = true };
        }
        return .{ .bool = false };
    }

    /// Transfers one queued message to the connection's writer. Messages
    /// queued before an unsubscribe are discarded if they have not been sent.
    pub fn take(self: *SubscriptionManager, client: *Client) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (client.overflow) return error.QueueFull;
        while (client.queue.items.len != 0) {
            const message = client.queue.orderedRemove(0);
            client.queued_bytes -= message.bytes.len;
            for (client.subscriptions.items) |sub| {
                if (sub.id == message.id) return message.bytes;
            }
            client.allocator.free(message.bytes);
        }
        return null;
    }

    pub fn hasClients(self: *SubscriptionManager) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.head != null;
    }

    /// The caller holds the runtime lock. No runtime data survives this call
    /// except the encoded messages in the bounded client queues.
    pub fn publishBlock(
        self: *SubscriptionManager,
        rt: *runtime.NodeRuntime,
        block: primitives.Block.Block,
        include_logs: bool,
    ) void {
        const subscribed_before = notify: {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.head == null) return;
            self.publishLocked(rt, .{ .head = block }, self.next_id);
            if (!include_logs or !self.hasFilterLocked(.logs, self.next_id)) return;
            break :notify self.next_id;
        };

        // Let writers drain while a log-heavy block is being delivered.
        for (rt.log_index.logsForBlock(block.hash)) |entry| {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.hasFilterLocked(.logs, subscribed_before)) break;
            self.publishLocked(rt, .{ .log = entry }, subscribed_before);
        }
    }

    pub fn publishPending(self: *SubscriptionManager, rt: *runtime.NodeRuntime, tx: txpool.PooledTransaction) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.head == null) return;
        self.publishLocked(rt, .{ .pending = tx }, self.next_id);
    }

    fn hasFilterLocked(self: *SubscriptionManager, tag: std.meta.Tag(Filter), subscribed_before: u64) bool {
        var next = self.head;
        while (next) |client| : (next = client.next) {
            if (client.overflow) continue;
            for (client.subscriptions.items) |sub| {
                if (sub.id < subscribed_before and std.meta.activeTag(sub.filter) == tag) return true;
            }
        }
        return false;
    }

    fn publishLocked(
        self: *SubscriptionManager,
        rt: *runtime.NodeRuntime,
        event: Event,
        subscribed_before: u64,
    ) void {
        var scratch = std.heap.ArenaAllocator.init(rt.allocator);
        defer scratch.deinit();
        var encoded: [2]?[]const u8 = .{ null, null };
        var next = self.head;
        while (next) |client| : (next = client.next) {
            if (client.overflow) continue;
            for (client.subscriptions.items) |sub| {
                if (sub.id >= subscribed_before) continue;
                const format = matchFormat(sub.filter, event) orelse continue;
                const bytes = encoded[format] orelse event.encode(scratch.allocator(), rt, format) catch {
                    client.overflow = true;
                    break;
                };
                encoded[format] = bytes;
                client.enqueue(sub.id, bytes) catch {
                    client.overflow = true;
                    break;
                };
            }
        }
    }
};

fn paramItems(params: ?std.json.Value) ![]const std.json.Value {
    return switch (params orelse return error.InvalidParams) {
        .array => |array| array.items,
        else => error.InvalidParams,
    };
}

fn parseFilter(allocator: std.mem.Allocator, name: []const u8, option: ?std.json.Value) !Filter {
    if (std.mem.eql(u8, name, "newHeads")) {
        if (option != null) return error.InvalidParams;
        return .new_heads;
    }
    if (std.mem.eql(u8, name, "newPendingTransactions")) {
        const full = if (option) |value| switch (value) {
            .bool => value.bool,
            .null => false,
            else => return error.InvalidParams,
        } else false;
        return .{ .pending = full };
    }
    if (!std.mem.eql(u8, name, "logs")) return error.InvalidParams;
    var filter: log_index.LogFilter = .{};
    const value = option orelse return .{ .logs = filter };
    if (value == .null) return .{ .logs = filter };
    if (value != .object) return error.InvalidParams;
    errdefer log_index.deinitLogFilter(allocator, &filter);
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        if (std.mem.eql(u8, field.key_ptr.*, "address")) {
            if (field.value_ptr.* != .null) {
                filter.addresses = try block_query_handlers.parseAddressFilter(allocator, field.value_ptr.*);
            }
        } else if (std.mem.eql(u8, field.key_ptr.*, "topics")) {
            if (field.value_ptr.* != .null) {
                filter.topics = try block_query_handlers.parseTopicsFilter(allocator, field.value_ptr.*);
            }
        } else return error.InvalidParams;
    }
    return .{ .logs = filter };
}

const Event = union(enum) {
    head: primitives.Block.Block,
    log: log_index.IndexedLog,
    pending: txpool.PooledTransaction,

    fn encode(self: Event, allocator: std.mem.Allocator, rt: *runtime.NodeRuntime, format: usize) ![]const u8 {
        const value = switch (self) {
            .head => |block| try block_query_handlers.subscriptionHeadValue(allocator, &.{
                .rt = rt,
                .blockchain = &rt.blockchain,
                .receipt_index = &rt.receipt_index,
                .log_index = &rt.log_index,
            }, block),
            .log => |entry| log_value: {
                var value = try block_query_handlers.logResponseValue(allocator, block_queries.logResponse(entry));
                if (rt.execution_api_timestamps) {
                    const block = rt.blockchain.getBlockLocal(entry.block_hash) orelse return error.BlockUnavailable;
                    try value.object.put("blockTimestamp", .{
                        .string = try std.fmt.allocPrint(allocator, "0x{x}", .{block.header.timestamp}),
                    });
                }
                break :log_value value;
            },
            .pending => |tx| if (format == 1)
                try pendingObject(allocator, rt, tx)
            else
                std.json.Value{ .string = try std.fmt.allocPrint(allocator, "0x{x}", .{&tx.hash}) },
        };
        return std.json.Stringify.valueAlloc(allocator, value, .{});
    }

    fn pendingObject(
        allocator: std.mem.Allocator,
        rt: *runtime.NodeRuntime,
        tx: txpool.PooledTransaction,
    ) !std.json.Value {
        var value = try txpool_handlers.transactionObject(allocator, tx);
        if (rt.execution_api_timestamps) try value.object.put("blockTimestamp", .null);
        return value;
    }
};

fn matchFormat(filter: Filter, event: Event) ?usize {
    return switch (filter) {
        .new_heads => if (event == .head) 0 else null,
        .logs => |criteria| if (event == .log and log_index.matchesFilter(event.log, criteria)) 0 else null,
        .pending => |full| if (event == .pending) @intFromBool(full) else null,
    };
}

test "ids are scoped to their connection and detach releases queued messages" {
    const allocator = std.testing.allocator;
    var manager: SubscriptionManager = .{};
    var first: Client = .{ .allocator = allocator };
    var second: Client = .{ .allocator = allocator };
    manager.attach(&first);
    defer manager.detach(&first);
    manager.attach(&second);
    defer manager.detach(&second);

    var params = std.json.Array.init(allocator);
    defer params.deinit();
    try params.append(.{ .string = "newHeads" });
    const id = try manager.subscribe(&first, allocator, .{ .array = params });
    defer allocator.free(id.string);
    try first.enqueue(1, "null");
    try first.enqueue(1, "null");
    params.items[0] = id;
    try std.testing.expect(!(try manager.unsubscribe(&second, .{ .array = params })).bool);
    try std.testing.expect((try manager.unsubscribe(&first, .{ .array = params })).bool);
    try std.testing.expect((try manager.take(&first)) == null);
    try second.enqueue(2, "null");
}
