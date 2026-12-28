// backend_posix.zig

// POSIX backend for Linux and macOS.
// Uses std.posix syscalls with non-blocking sockets.
const std = @import("std");
const backend_mod = @import("backend.zig");
const address_mod = @import("address.zig");

const PlatformBackend = backend_mod.PlatformBackend;
const Address = backend_mod.Address;
const AddressFamily = address_mod.AddressFamily;
const SocketType = backend_mod.SocketType;
const SendResult = backend_mod.SendResult;
const RecvResult = backend_mod.RecvResult;
const AcceptResult = backend_mod.AcceptResult;
const SendToResult = backend_mod.SendToResult;
const RecvFromResult = backend_mod.RecvFromResult;

const posix = std.posix;

pub const PosixBackend = struct {
    _pad: u8 = 0, // struct must have at least one field

    pub fn init() PosixBackend {
        return .{};
    }

    pub fn platformBackend(self: *PosixBackend) PlatformBackend {
        return .{
            .ptr = @ptrCast(self),
            .socket_fn = socketFn,
            .set_nonblocking_fn = setNonblockingFn,
            .bind_fn = bindFn,
            .listen_fn = listenFn,
            .accept_fn = acceptFn,
            .connect_fn = connectFn,
            .send_fn = sendFn,
            .recv_fn = recvFn,
            .sendto_fn = sendToFn,
            .recvfrom_fn = recvFromFn,
            .close_fn = closeFn,
        };
    }

    // --- helpers ---

    fn addressToSockaddr(addr: Address) posix.sockaddr {
        var sa: posix.sockaddr = undefined;
        // Zero the whole thing
        const sa_bytes: *[*]u8 = @ptrCast(&sa);
        _ = sa_bytes;

        if (addr.family == .ipv4) {
            var sin: posix.sockaddr.in = std.mem.zeroes(posix.sockaddr.in);
            sin.port = std.mem.nativeToBig(u16, addr.port);
            sin.addr = @bitCast(addr.ip4);
            sa = @bitCast(sin);
        } else {
            var sin6: posix.sockaddr.in6 = std.mem.zeroes(posix.sockaddr.in6);
            sin6.port = std.mem.nativeToBig(u16, addr.port);
            sin6.addr = addr.ip6;
            sa = @bitCast(sin6);
        }
        return sa;
    }

    fn sockaddrToAddress(sa: *const posix.sockaddr) Address {
        var addr = Address{};
        const family = sa.family;
        if (family == posix.AF.INET) {
            const sin: *const posix.sockaddr.in = @ptrCast(@alignCast(sa));
            addr.family = .ipv4;
            addr.ip4 = @bitCast(sin.addr);
            addr.port = std.mem.bigToNative(u16, sin.port);
        } else if (family == posix.AF.INET6) {
            const sin6: *const posix.sockaddr.in6 = @ptrCast(@alignCast(sa));
            addr.family = .ipv6;
            addr.ip6 = sin6.addr;
            addr.port = std.mem.bigToNative(u16, sin6.port);
        }
        return addr;
    }

    fn posixFamily(family: AddressFamily) u32 {
        return switch (family) {
            .ipv4 => posix.AF.INET,
            .ipv6 => posix.AF.INET6,
        };
    }

    fn posixSockType(sock_type: SocketType) u32 {
        return switch (sock_type) {
            .tcp => posix.SOCK.STREAM,
            .udp => posix.SOCK.DGRAM,
            .raw => posix.SOCK.RAW,
        };
    }

    // --- vtable functions ---

    fn socketFn(_: *anyopaque, family: AddressFamily, sock_type: SocketType) i32 {
        const protocol_num: u32 = if (sock_type == .raw) 1 else 0; // IPPROTO_ICMP = 1 for raw
        const fd = posix.socket(posixFamily(family), posixSockType(sock_type), protocol_num) catch return -1;
        return @intCast(fd);
    }

    fn setNonblockingFn(_: *anyopaque, fd: i32) i32 {
        const flags = posix.fcntl(@intCast(fd), posix.F.GETFL) catch return -1;
        _ = posix.fcntl(@intCast(fd), posix.F.SETFL, flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true }))) catch return -1;
        return 0;
    }

    fn bindFn(_: *anyopaque, fd: i32, addr: Address) i32 {
        var sa = addressToSockaddr(addr);
        const sa_len: posix.socklen_t = if (addr.family == .ipv4) @sizeOf(posix.sockaddr.in) else @sizeOf(posix.sockaddr.in6);
        posix.bind(@intCast(fd), @ptrCast(&sa), sa_len) catch return -1;

        // Set SO_REUSEADDR so we can rebind quickly after restart
        const enable: i32 = 1;
        const enable_bytes: [*]const u8 = @ptrCast(&enable);
        posix.setsockopt(@intCast(fd), posix.SOL.SOCKET, posix.SO.REUSEADDR, enable_bytes[0..@sizeOf(i32)]) catch {};

        return 0;
    }

    fn listenFn(_: *anyopaque, fd: i32, backlog: i32) i32 {
        const bl: u31 = if (backlog > 0) @intCast(backlog) else 128;
        posix.listen(@intCast(fd), bl) catch return -1;
        return 0;
    }

    fn acceptFn(_: *anyopaque, listen_fd: i32) AcceptResult {
        var client_addr: posix.sockaddr.storage = undefined;
        var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
        const client_fd = posix.accept(@intCast(listen_fd), @ptrCast(&client_addr), &addr_len, 0) catch {
            return .{ .fd = -1 };
        };

        // Disable Nagle's algorithm for low latency
        const nodelay: i32 = 1;
        const nodelay_bytes: [*]const u8 = @ptrCast(&nodelay);
        const IPPROTO_TCP: u32 = 6;
        const TCP_NODELAY: u32 = 1;
        posix.setsockopt(@intCast(client_fd), IPPROTO_TCP, TCP_NODELAY, nodelay_bytes[0..@sizeOf(i32)]) catch {};

        const remote = sockaddrToAddress(@ptrCast(&client_addr));
        return .{
            .fd = @intCast(client_fd),
            .remote = remote,
        };
    }

    fn connectFn(_: *anyopaque, fd: i32, addr: Address) i32 {
        var sa = addressToSockaddr(addr);
        const sa_len: posix.socklen_t = if (addr.family == .ipv4) @sizeOf(posix.sockaddr.in) else @sizeOf(posix.sockaddr.in6);
        posix.connect(@intCast(fd), @ptrCast(&sa), sa_len) catch |err| {
            if (err == error.WouldBlock) return 1; // in progress
            return -1;
        };
        return 0; // connected immediately
    }

    fn sendFn(_: *anyopaque, fd: i32, buf: []const u8) SendResult {
        const n = posix.send(@intCast(fd), buf, posix.MSG.NOSIGNAL) catch |err| {
            if (err == error.WouldBlock) return .{ .bytes_sent = 0 };
            return .{ .bytes_sent = -1 };
        };
        return .{ .bytes_sent = @intCast(n) };
    }

    fn recvFn(_: *anyopaque, fd: i32, buf: []u8) RecvResult {
        const n = posix.recv(@intCast(fd), buf, 0) catch |err| {
            if (err == error.WouldBlock) return .{ .bytes_received = 0 };
            return .{ .bytes_received = -1 };
        };
        if (n == 0) return .{ .bytes_received = -1 }; // connection closed by peer
        return .{ .bytes_received = @intCast(n) };
    }

    fn sendToFn(_: *anyopaque, fd: i32, buf: []const u8, dest: Address) SendToResult {
        var sa = addressToSockaddr(dest);
        const sa_len: posix.socklen_t = if (dest.family == .ipv4) @sizeOf(posix.sockaddr.in) else @sizeOf(posix.sockaddr.in6);
        const n = posix.sendto(@intCast(fd), buf, posix.MSG.NOSIGNAL, @ptrCast(&sa), sa_len) catch |err| {
            if (err == error.WouldBlock) return .{ .bytes_sent = 0 };
            return .{ .bytes_sent = -1 };
        };
        return .{ .bytes_sent = @intCast(n) };
    }

    fn recvFromFn(_: *anyopaque, fd: i32, buf: []u8) RecvFromResult {
        var src_addr: posix.sockaddr.storage = undefined;
        var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
        const n = posix.recvfrom(@intCast(fd), buf, 0, @ptrCast(&src_addr), &addr_len) catch |err| {
            if (err == error.WouldBlock) return .{ .bytes_received = 0 };
            return .{ .bytes_received = -1 };
        };
        const remote = sockaddrToAddress(@ptrCast(&src_addr));
        return .{ .bytes_received = @intCast(n), .remote = remote };
    }

    fn closeFn(_: *anyopaque, fd: i32) void {
        posix.close(@intCast(fd));
    }
};
