// backend_winsock.zig

// Windows Winsock2 backend.
// Uses std.os.windows types and direct syscall wrappers.
// This file compiles only on Windows targets.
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

const builtin = @import("builtin");

// Winsock constants
const AF_INET: i32 = 2;
const AF_INET6: i32 = 23;
const SOCK_STREAM: i32 = 1;
const SOCK_DGRAM: i32 = 2;
const SOCK_RAW: i32 = 3;
const IPPROTO_ICMP: i32 = 1;
const FIONBIO: u32 = 0x8004667E;
const SOL_SOCKET: i32 = 0xFFFF;
const SO_REUSEADDR: i32 = 0x0004;
const INVALID_SOCKET: usize = ~@as(usize, 0);
const SOCKET_ERROR: i32 = -1;
const WSAEWOULDBLOCK: i32 = 10035;
const WSAEINPROGRESS: i32 = 10036;

// Winsock structures
const WSADATA = extern struct {
    wVersion: u16,
    wHighVersion: u16,
    iMaxSockets: u16,
    iMaxUdpDg: u16,
    lpVendorInfo: ?[*]u8,
    szDescription: [257]u8,
    szSystemStatus: [129]u8,
};

const sockaddr_in = extern struct {
    sin_family: i16,
    sin_port: u16,
    sin_addr: [4]u8,
    sin_zero: [8]u8,
};

const sockaddr_in6 = extern struct {
    sin6_family: i16,
    sin6_port: u16,
    sin6_flowinfo: u32,
    sin6_addr: [16]u8,
    sin6_scope_id: u32,
};

const sockaddr_storage = extern struct {
    ss_family: i16,
    _pad: [126]u8,
};

// Winsock function declarations -- resolved at link time from ws2_32.lib
extern "ws2_32" fn WSAStartup(wVersionRequested: u16, lpWSAData: *WSADATA) callconv(.c) i32;
extern "ws2_32" fn WSAGetLastError() callconv(.c) i32;
extern "ws2_32" fn socket(af: i32, sock_type: i32, protocol: i32) callconv(.c) usize;
extern "ws2_32" fn ioctlsocket(s: usize, cmd: u32, argp: *u32) callconv(.c) i32;
extern "ws2_32" fn bind(s: usize, name: *const anyopaque, namelen: i32) callconv(.c) i32;
extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.c) i32;
extern "ws2_32" fn accept(s: usize, addr: ?*anyopaque, addrlen: ?*i32) callconv(.c) usize;
extern "ws2_32" fn connect(s: usize, name: *const anyopaque, namelen: i32) callconv(.c) i32;
extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.c) i32;
extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.c) i32;
extern "ws2_32" fn sendto(s: usize, buf: [*]const u8, len: i32, flags: i32, to: *const anyopaque, tolen: i32) callconv(.c) i32;
extern "ws2_32" fn recvfrom(s: usize, buf: [*]u8, len: i32, flags: i32, from: ?*anyopaque, fromlen: ?*i32) callconv(.c) i32;
extern "ws2_32" fn closesocket(s: usize) callconv(.c) i32;
extern "ws2_32" fn setsockopt(s: usize, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.c) i32;

fn htons(val: u16) u16 {
    return std.mem.nativeToBig(u16, val);
}

fn ntohs(val: u16) u16 {
    return std.mem.bigToNative(u16, val);
}

pub const WinsockBackend = struct {
    initialized: bool = false,

    pub fn init() WinsockBackend {
        var self = WinsockBackend{};
        var wsa_data: WSADATA = undefined;
        const result = WSAStartup(0x0202, &wsa_data); // version 2.2
        if (result == 0) {
            self.initialized = true;
        }
        return self;
    }

    pub fn platformBackend(self: *WinsockBackend) PlatformBackend {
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

    fn makeAddrIn(addr: Address) sockaddr_in {
        return .{
            .sin_family = AF_INET,
            .sin_port = htons(addr.port),
            .sin_addr = addr.ip4,
            .sin_zero = .{0} ** 8,
        };
    }

    fn makeAddrIn6(addr: Address) sockaddr_in6 {
        return .{
            .sin6_family = AF_INET6,
            .sin6_port = htons(addr.port),
            .sin6_flowinfo = 0,
            .sin6_addr = addr.ip6,
            .sin6_scope_id = 0,
        };
    }

    fn extractAddress(sa: *const sockaddr_storage) Address {
        var addr = Address{};
        if (sa.ss_family == AF_INET) {
            const sin: *const sockaddr_in = @ptrCast(@alignCast(sa));
            addr.family = .ipv4;
            addr.ip4 = sin.sin_addr;
            addr.port = ntohs(sin.sin_port);
        } else if (sa.ss_family == AF_INET6) {
            const sin6: *const sockaddr_in6 = @ptrCast(@alignCast(sa));
            addr.family = .ipv6;
            addr.ip6 = sin6.sin6_addr;
            addr.port = ntohs(sin6.sin6_port);
        }
        return addr;
    }

    fn wouldBlock() bool {
        return WSAGetLastError() == WSAEWOULDBLOCK;
    }

    // fd is stored as i32 but winsock uses usize (SOCKET). Convert carefully.
    fn toSocket(fd: i32) usize {
        return @intCast(fd);
    }

    fn fromSocket(s: usize) i32 {
        if (s == INVALID_SOCKET) return -1;
        return @intCast(s);
    }

    // --- vtable functions ---

    fn socketFn(_: *anyopaque, family: AddressFamily, sock_type: SocketType) i32 {
        const af: i32 = if (family == .ipv4) AF_INET else AF_INET6;
        const st: i32 = switch (sock_type) {
            .tcp => SOCK_STREAM,
            .udp => SOCK_DGRAM,
            .raw => SOCK_RAW,
        };
        const proto: i32 = if (sock_type == .raw) IPPROTO_ICMP else 0;
        const s = socket(af, st, proto);
        return fromSocket(s);
    }

    fn setNonblockingFn(_: *anyopaque, fd: i32) i32 {
        var mode: u32 = 1; // non-blocking
        const result = ioctlsocket(toSocket(fd), FIONBIO, &mode);
        return if (result == 0) 0 else -1;
    }

    fn bindFn(_: *anyopaque, fd: i32, addr: Address) i32 {
        // Set SO_REUSEADDR
        const enable: i32 = 1;
        _ = setsockopt(toSocket(fd), SOL_SOCKET, SO_REUSEADDR, @ptrCast(&enable), @sizeOf(i32));

        if (addr.family == .ipv4) {
            var sin = makeAddrIn(addr);
            return bind(toSocket(fd), @ptrCast(&sin), @sizeOf(sockaddr_in));
        } else {
            var sin6 = makeAddrIn6(addr);
            return bind(toSocket(fd), @ptrCast(&sin6), @sizeOf(sockaddr_in6));
        }
    }

    fn listenFn(_: *anyopaque, fd: i32, backlog: i32) i32 {
        return listen(toSocket(fd), backlog);
    }

    fn acceptFn(_: *anyopaque, listen_fd: i32) AcceptResult {
        var storage: sockaddr_storage = undefined;
        var addr_len: i32 = @sizeOf(sockaddr_storage);
        const s = accept(toSocket(listen_fd), @ptrCast(&storage), &addr_len);
        if (s == INVALID_SOCKET) return .{ .fd = -1 };

        // TCP_NODELAY
        const nodelay: i32 = 1;
        _ = setsockopt(s, 6, 1, @ptrCast(&nodelay), @sizeOf(i32)); // IPPROTO_TCP=6, TCP_NODELAY=1

        const remote = extractAddress(&storage);
        return .{ .fd = fromSocket(s), .remote = remote };
    }

    fn connectFn(_: *anyopaque, fd: i32, addr: Address) i32 {
        var result: i32 = undefined;
        if (addr.family == .ipv4) {
            var sin = makeAddrIn(addr);
            result = connect(toSocket(fd), @ptrCast(&sin), @sizeOf(sockaddr_in));
        } else {
            var sin6 = makeAddrIn6(addr);
            result = connect(toSocket(fd), @ptrCast(&sin6), @sizeOf(sockaddr_in6));
        }
        if (result == 0) return 0;
        if (wouldBlock() or WSAGetLastError() == WSAEINPROGRESS) return 1;
        return -1;
    }

    fn sendFn(_: *anyopaque, fd: i32, buf: []const u8) SendResult {
        const n = send(toSocket(fd), buf.ptr, @intCast(buf.len), 0);
        if (n == SOCKET_ERROR) {
            if (wouldBlock()) return .{ .bytes_sent = 0 };
            return .{ .bytes_sent = -1 };
        }
        return .{ .bytes_sent = n };
    }

    fn recvFn(_: *anyopaque, fd: i32, buf: []u8) RecvResult {
        const n = recv(toSocket(fd), buf.ptr, @intCast(buf.len), 0);
        if (n == SOCKET_ERROR) {
            if (wouldBlock()) return .{ .bytes_received = 0 };
            return .{ .bytes_received = -1 };
        }
        if (n == 0) return .{ .bytes_received = -1 }; // peer closed
        return .{ .bytes_received = n };
    }

    fn sendToFn(_: *anyopaque, fd: i32, buf: []const u8, dest: Address) SendToResult {
        var n: i32 = undefined;
        if (dest.family == .ipv4) {
            var sin = makeAddrIn(dest);
            n = sendto(toSocket(fd), buf.ptr, @intCast(buf.len), 0, @ptrCast(&sin), @sizeOf(sockaddr_in));
        } else {
            var sin6 = makeAddrIn6(dest);
            n = sendto(toSocket(fd), buf.ptr, @intCast(buf.len), 0, @ptrCast(&sin6), @sizeOf(sockaddr_in6));
        }
        if (n == SOCKET_ERROR) {
            if (wouldBlock()) return .{ .bytes_sent = 0 };
            return .{ .bytes_sent = -1 };
        }
        return .{ .bytes_sent = n };
    }

    fn recvFromFn(_: *anyopaque, fd: i32, buf: []u8) RecvFromResult {
        var storage: sockaddr_storage = undefined;
        var addr_len: i32 = @sizeOf(sockaddr_storage);
        const n = recvfrom(toSocket(fd), buf.ptr, @intCast(buf.len), 0, @ptrCast(&storage), &addr_len);
        if (n == SOCKET_ERROR) {
            if (wouldBlock()) return .{ .bytes_received = 0 };
            return .{ .bytes_received = -1 };
        }
        const remote = extractAddress(&storage);
        return .{ .bytes_received = n, .remote = remote };
    }

    fn closeFn(_: *anyopaque, fd: i32) void {
        _ = closesocket(toSocket(fd));
    }
};
