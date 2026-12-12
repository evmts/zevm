//! Native TCP and UDP adapters for callers with socket-level deadlines.
const std = @import("std");
const builtin = @import("builtin");
const native_io = @import("io.zig");
const io_net = std.Io.net;
const threaded = std.Io.Threaded;
const posix = std.posix;

pub const Handle = io_net.Socket.Handle;
pub const PollFd = if (builtin.os.tag == .windows)
    extern struct { fd: Handle, events: i16, revents: i16 }
else
    posix.pollfd;

pub const POLL = if (builtin.os.tag == .windows) struct {
    pub const IN = 0x0300;
    pub const OUT = 0x0010;
} else posix.POLL;

const WinSock = struct {
    var mutex: native_io.Mutex = .{};
    var ready = false;

    const socket_invalid = std.os.windows.INVALID_HANDLE_VALUE;
    const would_block = 10035;
    const in_progress = 10036;
    const timed_out = 10060;
    const interrupted = 10004;
    const connection_reset = 10054;
    const connection_refused = 10061;
    const address_in_use = 10048;
    const address_unavailable = 10049;
    const network_unreachable = 10051;
    const host_unreachable = 10065;
    const message_too_long = 10040;
    const not_connected = 10057;
    const ioctl_nonblocking = @as(i32, @bitCast(@as(u32, 0x8004667e)));
    const socket_overlapped = 1;
    const socket_no_inherit = 0x80;

    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn WSASocketW(af: c_int, kind: c_int, protocol: c_int, info: ?*anyopaque, group: u32, flags: u32) callconv(.winapi) Handle;
    extern "ws2_32" fn closesocket(fd: Handle) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(fd: Handle, request: c_long, value: *u32) callconv(.winapi) c_int;
    extern "ws2_32" fn bind(fd: Handle, address: *const posix.sockaddr, length: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(fd: Handle, backlog: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn accept(fd: Handle, address: *posix.sockaddr, length: *c_int) callconv(.winapi) Handle;
    extern "ws2_32" fn getsockname(fd: Handle, address: *posix.sockaddr, length: *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn shutdown(fd: Handle, how: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recvfrom(fd: Handle, buffer: [*]u8, length: c_int, flags: c_int, address: *posix.sockaddr, address_len: *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn connect(fd: Handle, address: *const posix.sockaddr, length: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(fd: Handle, buffer: [*]u8, length: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn send(fd: Handle, buffer: [*]const u8, length: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn sendto(fd: Handle, buffer: [*]const u8, length: c_int, flags: c_int, address: *const posix.sockaddr, address_len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAPoll(fds: [*]PollFd, count: u32, timeout_ms: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockopt(fd: Handle, level: c_int, option: c_int, value: *anyopaque, length: *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(fd: Handle, level: c_int, option: c_int, value: *const anyopaque, length: c_int) callconv(.winapi) c_int;

    fn ensure() !void {
        mutex.lock();
        defer mutex.unlock();
        if (ready) return;

        // The opaque result is at most 408 bytes across the supported Windows ABIs.
        var startup_data: [512]u8 align(@alignOf(usize)) = undefined;
        if (WSAStartup(0x0202, &startup_data) != 0) return error.NetworkFailed;
        ready = true;
    }

    fn open(family: c_int, kind: c_int, protocol: c_int) error{SystemResources}!Handle {
        ensure() catch return error.SystemResources;
        const fd = WSASocketW(family, kind, protocol, null, 0, socket_overlapped | socket_no_inherit);
        if (fd == socket_invalid) return error.SystemResources;
        return fd;
    }

    fn bindAddress(fd: Handle, address: Address) !void {
        if (bind(fd, &address.any, @intCast(address.getOsSockLen())) != 0) return switch (WSAGetLastError()) {
            address_in_use => error.AddressInUse,
            address_unavailable => error.AddressUnavailable,
            else => error.NetworkFailed,
        };
    }

    fn localAddress(fd: Handle) !Address {
        var address: Address = undefined;
        var len: c_int = @sizeOf(Address);
        if (getsockname(fd, &address.any, &len) != 0) return error.NetworkFailed;
        return address;
    }
};

pub const Address = extern union {
    any: posix.sockaddr,
    in: extern struct { sa: posix.sockaddr.in },
    in6: extern struct { sa: posix.sockaddr.in6 },

    pub fn fromIo(address: io_net.IpAddress) Address {
        var storage: threaded.PosixAddress = undefined;
        _ = threaded.addressToPosix(&address, &storage);
        return switch (address) {
            .ip4 => .{ .in = .{ .sa = storage.in } },
            .ip6 => .{ .in6 = .{ .sa = storage.in6 } },
        };
    }

    pub fn toIo(address: Address) io_net.IpAddress {
        const storage: threaded.PosixAddress = switch (address.any.family) {
            posix.AF.INET => .{ .in = address.in.sa },
            posix.AF.INET6 => .{ .in6 = address.in6.sa },
            else => return .{ .ip4 = .loopback(0) },
        };
        return threaded.addressFromPosix(&storage);
    }

    pub fn parseIp(text: []const u8, port: u16) !Address {
        return fromIo(try io_net.IpAddress.parse(text, port));
    }

    pub fn parseIp4(text: []const u8, port: u16) !Address {
        return fromIo(try io_net.IpAddress.parseIp4(text, port));
    }

    pub fn parseIp6(text: []const u8, port: u16) !Address {
        return fromIo(try io_net.IpAddress.parseIp6(text, port));
    }

    pub fn initIp4(bytes: [4]u8, port: u16) Address {
        return fromIo(.{ .ip4 = .{ .bytes = bytes, .port = port } });
    }

    pub fn initIp6(bytes: [16]u8, port: u16, flow_info: u32, scope_id: u32) Address {
        var address = fromIo(.{ .ip6 = .{ .bytes = bytes, .port = port } });
        address.in6.sa.flowinfo = flow_info;
        address.in6.sa.scope_id = scope_id;
        return address;
    }

    pub fn getOsSockLen(address: Address) posix.socklen_t {
        return switch (address.any.family) {
            posix.AF.INET => @sizeOf(posix.sockaddr.in),
            posix.AF.INET6 => @sizeOf(posix.sockaddr.in6),
            else => @sizeOf(posix.sockaddr),
        };
    }

    pub fn getPort(address: Address) u16 {
        return address.toIo().getPort();
    }

    pub fn setPort(address: *Address, port: u16) void {
        switch (address.any.family) {
            posix.AF.INET => address.in.sa.port = std.mem.nativeToBig(u16, port),
            posix.AF.INET6 => address.in6.sa.port = std.mem.nativeToBig(u16, port),
            else => {},
        }
    }

    pub fn eql(address: Address, other: Address) bool {
        return address.toIo().eql(&other.toIo());
    }

    pub fn format(address: Address, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try address.toIo().format(writer);
    }

    pub fn listen(address: Address, options: io_net.IpAddress.ListenOptions) !Server {
        if (comptime builtin.os.tag == .windows) {
            if (options.mode != .stream or options.protocol != .tcp) return error.OptionUnsupported;
            const fd = try WinSock.open(address.any.family, posix.SOCK.STREAM, posix.IPPROTO.TCP);
            errdefer close(fd);
            if (options.reuse_address) {
                const enabled: c_int = 1;
                try setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&enabled));
            }
            try WinSock.bindAddress(fd, address);
            if (WinSock.listen(fd, options.kernel_backlog) != 0) return error.NetworkFailed;
            return .{ .stream = .{ .handle = fd }, .listen_address = try WinSock.localAddress(fd) };
        }
        const server = try address.toIo().listen(native_io.handle(), options);
        return .{
            .server = server,
            .stream = .{ .handle = server.socket.handle },
            .listen_address = fromIo(server.socket.address),
        };
    }
};

pub const Stream = struct {
    handle: Handle,

    pub const ReadError = io_net.Stream.Reader.Error || error{WouldBlock};
    pub const WriteError = io_net.Stream.Writer.Error || error{WouldBlock};

    fn toIo(stream: Stream) io_net.Stream {
        return .{ .socket = socketFromHandle(stream.handle) };
    }

    pub fn close(stream: Stream) void {
        closeSocket(stream.handle);
    }

    pub fn read(stream: Stream, data: []u8) ReadError!usize {
        return readSocket(stream.handle, data);
    }

    pub fn write(stream: Stream, data: []const u8) WriteError!usize {
        return writeSocket(stream.handle, data);
    }

    pub fn writeAll(stream: Stream, data: []const u8) WriteError!void {
        var output = stream.writer(&.{});
        output.interface.writeAll(data) catch return output.err orelse error.Unexpected;
    }

    pub fn reader(stream: Stream, buffer: []u8) io_net.Stream.Reader {
        return stream.toIo().reader(socketIo(), buffer);
    }

    pub fn writer(stream: Stream, buffer: []u8) io_net.Stream.Writer {
        return stream.toIo().writer(socketIo(), buffer);
    }
};

fn readSocket(fd: Handle, data: []u8) Stream.ReadError!usize {
    if (data.len == 0) return 0;
    if (comptime builtin.os.tag == .windows) {
        WinSock.ensure() catch return error.Unexpected;
        while (true) {
            const n = WinSock.recv(fd, data.ptr, @intCast(@min(data.len, std.math.maxInt(c_int))), 0);
            if (n >= 0) return @intCast(n);
            switch (WinSock.WSAGetLastError()) {
                WinSock.interrupted => continue,
                WinSock.would_block, WinSock.timed_out => return error.WouldBlock,
                WinSock.connection_reset => return error.ConnectionResetByPeer,
                WinSock.not_connected => return error.SocketUnconnected,
                else => return error.Unexpected,
            }
        }
    }
    while (true) {
        const rc = std.c.recv(fd, data.ptr, data.len, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .TIMEDOUT => return error.ConnectionTimedOut,
            .CONNRESET => return error.ConnectionResetByPeer,
            .NOTCONN => return error.SocketUnconnected,
            else => return error.Unexpected,
        }
    }
}

fn writeSocket(fd: Handle, data: []const u8) Stream.WriteError!usize {
    if (data.len == 0) return 0;
    if (comptime builtin.os.tag == .windows) {
        WinSock.ensure() catch return error.Unexpected;
        while (true) {
            const n = WinSock.send(fd, data.ptr, @intCast(@min(data.len, std.math.maxInt(c_int))), 0);
            if (n >= 0) return @intCast(n);
            switch (WinSock.WSAGetLastError()) {
                WinSock.interrupted => continue,
                WinSock.would_block, WinSock.timed_out => return error.WouldBlock,
                WinSock.connection_reset => return error.ConnectionResetByPeer,
                WinSock.not_connected => return error.SocketUnconnected,
                else => return error.Unexpected,
            }
        }
    }
    const flags = if (@hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0;
    while (true) {
        const rc = std.c.send(fd, data.ptr, data.len, flags);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .TIMEDOUT => return error.ConnectionTimedOut,
            .CONNRESET => return error.ConnectionResetByPeer,
            .NOTCONN, .PIPE => return error.SocketUnconnected,
            else => return error.Unexpected,
        }
    }
}

const socket_vtable: std.Io.VTable = vtable: {
    var table = threaded.global_single_threaded.io().vtable.*;
    table.operate = socketOperate;
    table.netWriteFile = socketWriteFile;
    if (builtin.os.tag == .windows) {
        table.netConnectIp = windowsIoConnect;
        table.netClose = windowsIoClose;
        table.netShutdown = windowsIoShutdown;
    }
    break :vtable table;
};

/// Zig 0.17.1 treats EAGAIN on a blocking socket as unreachable. A blocking
/// socket with an idle timeout returns EAGAIN normally, so translate it here.
pub fn socketIo() std.Io {
    return .{ .userdata = native_io.handle().userdata, .vtable = &socket_vtable };
}

fn windowsIoConnect(_: ?*anyopaque, endpoint: *const io_net.IpAddress, options: io_net.IpAddress.ConnectOptions) io_net.IpAddress.ConnectError!io_net.Socket {
    if (options.mode != .stream or (options.protocol orelse .tcp) != .tcp) return error.OptionUnsupported;
    if (options.timeout != .none) return error.OptionUnsupported;
    const address = Address.fromIo(endpoint.*);
    const fd = try WinSock.open(address.any.family, posix.SOCK.STREAM, posix.IPPROTO.TCP);
    errdefer closeSocket(fd);
    if (WinSock.connect(fd, &address.any, @intCast(address.getOsSockLen())) != 0) return switch (WinSock.WSAGetLastError()) {
        WinSock.connection_refused => error.ConnectionRefused,
        WinSock.timed_out => error.Timeout,
        WinSock.network_unreachable => error.NetworkUnreachable,
        WinSock.host_unreachable => error.HostUnreachable,
        else => error.Unexpected,
    };
    return .{ .handle = fd, .address = (WinSock.localAddress(fd) catch return error.Unexpected).toIo() };
}

fn windowsIoClose(_: ?*anyopaque, sockets: []const io_net.Socket) void {
    for (sockets) |socket| closeSocket(socket.handle);
}

fn windowsIoShutdown(_: ?*anyopaque, fd: Handle, direction: io_net.ShutdownHow) io_net.ShutdownError!void {
    const how: c_int = switch (direction) {
        .recv => 0,
        .send => 1,
        .both => 2,
    };
    if (WinSock.shutdown(fd, how) != 0) return switch (WinSock.WSAGetLastError()) {
        WinSock.connection_reset => error.ConnectionResetByPeer,
        WinSock.not_connected => error.SocketUnconnected,
        else => error.Unexpected,
    };
}

fn socketWriteFile(_: ?*anyopaque, _: Handle, _: []const u8, _: *std.Io.File.Reader, _: std.Io.Limit) io_net.Stream.Writer.WriteFileError!usize {
    // Stream.Writer can copy through the timeout-aware write operation.
    return error.Unimplemented;
}

fn socketOperate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    switch (operation) {
        .net_read => |read| if (read.control.len == 0) {
            for (read.data) |buffer| {
                if (buffer.len == 0) continue;
                const n = readSocket(read.socket_handle, buffer) catch |err| switch (err) {
                    error.WouldBlock => return .{ .net_read = error.ConnectionTimedOut },
                    error.Canceled => return error.Canceled,
                    else => |other| return .{ .net_read = other },
                };
                return .{ .net_read = .{ .data_len = n, .control_len = 0, .control_truncated = false } };
            }
            return .{ .net_read = .{ .data_len = 0, .control_len = 0, .control_truncated = false } };
        },
        .net_write => |write| if (write.control.len == 0) {
            const bytes = if (write.header.len != 0) write.header else for (write.data, 0..) |buffer, index| {
                if (index + 1 == write.data.len and write.splat == 0) break &.{};
                if (buffer.len != 0) break buffer;
            } else &.{};
            const n = writeSocket(write.socket_handle, bytes) catch |err| switch (err) {
                error.WouldBlock => return .{ .net_write = error.ConnectionTimedOut },
                error.Canceled => return error.Canceled,
                else => |other| return .{ .net_write = other },
            };
            return .{ .net_write = n };
        },
        else => {},
    }
    return native_io.handle().vtable.operate(userdata, operation);
}

pub const Server = struct {
    server: if (builtin.os.tag == .windows) void else io_net.Server = if (builtin.os.tag == .windows) {} else undefined,
    stream: Stream,
    listen_address: Address,

    pub const Connection = struct {
        stream: Stream,
        address: Address,
    };

    pub fn accept(server: *Server) !Connection {
        if (comptime builtin.os.tag == .windows) {
            var address: Address = undefined;
            while (true) {
                var len: c_int = @sizeOf(Address);
                const fd = WinSock.accept(server.stream.handle, &address.any, &len);
                if (fd != WinSock.socket_invalid) return .{ .stream = .{ .handle = fd }, .address = address };
                switch (WinSock.WSAGetLastError()) {
                    WinSock.interrupted => continue,
                    WinSock.would_block => return error.WouldBlock,
                    else => return error.NetworkFailed,
                }
            }
        }
        const stream = try server.server.accept(native_io.handle());
        return .{
            .stream = .{ .handle = stream.socket.handle },
            .address = Address.fromIo(stream.socket.address),
        };
    }

    pub fn deinit(server: *Server) void {
        if (comptime builtin.os.tag == .windows) {
            closeSocket(server.stream.handle);
        } else {
            server.server.deinit(native_io.handle());
        }
    }
};

pub fn tcpConnectToAddress(address: Address) !Stream {
    const stream = try address.toIo().connect(socketIo(), .{ .mode = .stream, .protocol = .tcp });
    return .{ .handle = stream.socket.handle };
}

const AddressList = struct {
    allocator: std.mem.Allocator,
    addrs: []Address,

    pub fn deinit(list: AddressList) void {
        list.allocator.free(list.addrs);
    }
};

pub fn getAddressList(allocator: std.mem.Allocator, host: []const u8, port: u16) !AddressList {
    const io = native_io.handle();
    const hostname = try io_net.HostName.init(host);
    var storage: [16]io_net.HostName.LookupResult = undefined;
    var results: std.Io.Queue(io_net.HostName.LookupResult) = .init(&storage);
    try hostname.lookup(io, &results, .{ .port = port });

    var addresses: std.ArrayList(Address) = .empty;
    errdefer addresses.deinit(allocator);
    while (results.getOneUncancelable(io)) |result| switch (result) {
        .address => |address| try addresses.append(allocator, Address.fromIo(address)),
        .canonical_name => {},
    } else |_| {}
    return .{ .allocator = allocator, .addrs = try addresses.toOwnedSlice(allocator) };
}

fn socketFromHandle(fd: Handle) io_net.Socket {
    return .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } };
}

pub fn bindUdp(address: Address) !io_net.Socket {
    if (comptime builtin.os.tag == .windows) {
        const fd = try WinSock.open(address.any.family, posix.SOCK.DGRAM, posix.IPPROTO.UDP);
        errdefer closeSocket(fd);
        try WinSock.bindAddress(fd, address);
        return .{ .handle = fd, .address = (try WinSock.localAddress(fd)).toIo() };
    }
    return address.toIo().bind(native_io.handle(), .{ .mode = .dgram, .protocol = .udp });
}

pub fn sendTo(fd: Handle, address: Address, bytes: []const u8) !void {
    // A discovered endpoint can carry an unusable address or port. Preserve
    // the kernel's recoverable send error instead of Threaded's EINVAL panic.
    if (address.getPort() == 0) return error.InvalidArgument;
    if (comptime builtin.os.tag == .windows) {
        try WinSock.ensure();
        const len = std.math.cast(c_int, bytes.len) orelse return error.MessageOversize;
        const n = WinSock.sendto(fd, bytes.ptr, len, 0, &address.any, @intCast(address.getOsSockLen()));
        if (n < 0) return error.NetworkFailed;
        if (@as(usize, @intCast(n)) != bytes.len) return error.MessageOversize;
        return;
    }
    while (true) {
        const n = std.c.sendto(fd, bytes.ptr, bytes.len, 0, &address.any, address.getOsSockLen());
        switch (posix.errno(n)) {
            .SUCCESS => {
                if (@as(usize, @intCast(n)) != bytes.len) return error.MessageOversize;
                return;
            },
            .INTR => continue,
            .INVAL => return error.InvalidArgument,
            .AGAIN => return error.WouldBlock,
            .MSGSIZE => return error.MessageOversize,
            else => return error.NetworkFailed,
        }
    }
}

pub fn receiveFrom(fd: Handle, bytes: []u8) !struct { address: Address, len: usize } {
    if (comptime builtin.os.tag == .windows) {
        const capacity = std.math.cast(c_int, bytes.len) orelse return error.MessageOversize;
        var address: Address = undefined;
        while (true) {
            var len: c_int = @sizeOf(Address);
            const n = WinSock.recvfrom(fd, bytes.ptr, capacity, 0, &address.any, &len);
            if (n >= 0) return .{ .address = address, .len = @intCast(n) };
            switch (WinSock.WSAGetLastError()) {
                WinSock.interrupted => continue,
                WinSock.would_block, WinSock.timed_out => return error.WouldBlock,
                WinSock.message_too_long => return error.MessageOversize,
                else => return error.NetworkFailed,
            }
        }
    }
    const result = try socketFromHandle(fd).receive(native_io.handle(), bytes);
    return .{ .address = Address.fromIo(result.from), .len = result.data.len };
}

pub const close = closeSocket;

fn closeSocket(fd: Handle) void {
    if (comptime builtin.os.tag == .windows) {
        _ = WinSock.closesocket(fd);
    } else {
        socketFromHandle(fd).close(native_io.handle());
    }
}

pub fn setSocketTimeout(fd: Handle, timeout_ms: u32, option: u32) !void {
    if (comptime builtin.os.tag == .windows) {
        try setsockopt(fd, posix.SOL.SOCKET, option, std.mem.asBytes(&timeout_ms));
        return;
    }
    const timeout: posix.timeval = .{
        .sec = @intCast(timeout_ms / std.time.ms_per_s),
        .usec = @intCast((timeout_ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    try setsockopt(fd, posix.SOL.SOCKET, option, std.mem.asBytes(&timeout));
}

pub fn setsockopt(fd: Handle, level: i32, option: u32, value: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        try WinSock.ensure();
        if (WinSock.setsockopt(fd, level, @intCast(option), value.ptr, @intCast(value.len)) != 0)
            return error.NetworkFailed;
        return;
    }
    if (std.c.setsockopt(fd, level, option, value.ptr, @intCast(value.len)) != 0)
        return error.NetworkFailed;
}

pub fn shutdown(fd: Handle, direction: std.Io.net.ShutdownHow) !void {
    try Stream.toIo(.{ .handle = fd }).shutdown(socketIo(), direction);
}

pub fn poll(fds: []PollFd, milliseconds: i32) !usize {
    if (comptime builtin.os.tag == .windows) {
        try WinSock.ensure();
        const result = WinSock.WSAPoll(fds.ptr, @intCast(fds.len), milliseconds);
        return if (result < 0) error.NetworkFailed else @intCast(result);
    }

    const timer = try native_io.Timer.start();
    var remaining = milliseconds;
    while (true) {
        const result = std.c.poll(fds.ptr, @intCast(fds.len), remaining);
        if (result >= 0) return @intCast(result);
        if (posix.errno(result) != .INTR) return error.NetworkFailed;
        if (milliseconds >= 0) {
            const elapsed = timer.read() / std.time.ns_per_ms;
            if (elapsed >= @as(u64, @intCast(milliseconds))) return 0;
            remaining = milliseconds - @as(i32, @intCast(elapsed));
        }
    }
}

/// Connect using a finite deadline. Zig's POSIX Threaded backend currently
/// supports blocking connect only, so use the nonblocking socket directly.
pub fn connectBounded(address: Address, timer: *const native_io.Timer, budget_ns: u64) !Stream {
    if (timer.read() >= budget_ns) return error.ConnectionTimedOut;
    if (comptime builtin.os.tag == .windows) return connectWindowsBounded(address, timer, budget_ns);

    const socket_type = posix.SOCK.STREAM | if (builtin.os.tag == .linux) posix.SOCK.CLOEXEC else 0;
    const fd = std.c.socket(address.any.family, socket_type, posix.IPPROTO.TCP);
    if (fd < 0) return error.NetworkFailed;
    errdefer _ = std.c.close(fd);

    if (comptime @hasDecl(posix.SO, "NOSIGPIPE")) {
        const enabled: c_int = 1;
        try setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&enabled));
    }

    if (builtin.os.tag != .linux) {
        if (std.c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0) return error.NetworkFailed;
    }
    const flags = std.c.fcntl(fd, posix.F.GETFL);
    if (flags < 0) return error.NetworkFailed;
    const nonblock: c_int = @bitCast(posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, posix.F.SETFL, flags | nonblock) < 0) return error.NetworkFailed;

    const status = std.c.connect(fd, &address.any, address.getOsSockLen());
    switch (posix.errno(status)) {
        .SUCCESS => {},
        .AGAIN, .INPROGRESS, .INTR => {
            const remaining = budget_ns -| timer.read();
            if (remaining == 0) return error.ConnectionTimedOut;
            const wait_ms: i32 = @intCast(@min(@max(remaining / std.time.ns_per_ms, 1), std.math.maxInt(i32)));
            var fds = [1]PollFd{.{ .fd = fd, .events = POLL.OUT, .revents = 0 }};
            if (try poll(&fds, wait_ms) == 0) return error.ConnectionTimedOut;
            var socket_error: c_int = 0;
            var len: posix.socklen_t = @sizeOf(c_int);
            if (std.c.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, &socket_error, &len) != 0)
                return error.NetworkFailed;
            if (socket_error == @backingInt(posix.E.TIMEDOUT)) return error.ConnectionTimedOut;
            if (socket_error != 0) return error.NetworkFailed;
        },
        .TIMEDOUT => return error.ConnectionTimedOut,
        else => return error.NetworkFailed,
    }
    if (timer.read() >= budget_ns) return error.ConnectionTimedOut;
    if (std.c.fcntl(fd, posix.F.SETFL, flags) < 0) return error.NetworkFailed;
    return .{ .handle = fd };
}

fn connectWindowsBounded(address: Address, timer: *const native_io.Timer, budget_ns: u64) !Stream {
    const fd = try WinSock.open(address.any.family, posix.SOCK.STREAM, posix.IPPROTO.TCP);
    errdefer closeSocket(fd);

    var nonblocking: u32 = 1;
    if (WinSock.ioctlsocket(fd, WinSock.ioctl_nonblocking, &nonblocking) != 0)
        return error.NetworkFailed;
    if (WinSock.connect(fd, &address.any, @intCast(address.getOsSockLen())) != 0) {
        const socket_error = WinSock.WSAGetLastError();
        if (socket_error == WinSock.timed_out) return error.ConnectionTimedOut;
        if (socket_error != WinSock.would_block and socket_error != WinSock.in_progress)
            return error.NetworkFailed;

        const remaining = budget_ns -| timer.read();
        if (remaining == 0) return error.ConnectionTimedOut;
        const wait_ms: i32 = @intCast(@min(@max(remaining / std.time.ns_per_ms, 1), std.math.maxInt(i32)));
        var fds = [1]PollFd{.{ .fd = fd, .events = POLL.OUT, .revents = 0 }};
        if (try poll(&fds, wait_ms) == 0) return error.ConnectionTimedOut;
        var connect_error: c_int = 0;
        var len: c_int = @sizeOf(c_int);
        if (WinSock.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, &connect_error, &len) != 0)
            return error.NetworkFailed;
        if (connect_error == WinSock.timed_out) return error.ConnectionTimedOut;
        if (connect_error != 0) return error.NetworkFailed;
    }
    if (timer.read() >= budget_ns) return error.ConnectionTimedOut;
    nonblocking = 0;
    if (WinSock.ioctlsocket(fd, WinSock.ioctl_nonblocking, &nonblocking) != 0)
        return error.NetworkFailed;
    return .{ .handle = fd };
}
