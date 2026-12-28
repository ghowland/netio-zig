// backend.zig

const address = @import("address.zig");
pub const Address = address.Address;

pub const SendResult = struct {
    bytes_sent: i32 = 0,
};

pub const RecvResult = struct {
    bytes_received: i32 = 0,
};

pub const AcceptResult = struct {
    fd: i32 = -1,
    remote: Address = .{},
};

pub const SendToResult = struct {
    bytes_sent: i32 = 0,
};

pub const RecvFromResult = struct {
    bytes_received: i32 = 0,
    remote: Address = .{},
};

pub const SocketType = enum(i32) {
    tcp = 0,
    udp = 1,
    raw = 2, // for ICMP
};

/// Platform backend vtable. The only part of netio that touches the OS.
/// All operations are non-blocking. Functions return immediately.
/// Negative return values in fd or bytes fields indicate errors.
pub const PlatformBackend = struct {
    ptr: *anyopaque,

    // Create a socket. Returns fd or negative error.
    socket_fn: *const fn (ptr: *anyopaque, family: address.AddressFamily, sock_type: SocketType) i32,

    // Set socket to non-blocking mode. Returns 0 on success, negative on error.
    set_nonblocking_fn: *const fn (ptr: *anyopaque, fd: i32) i32,

    // Bind a socket to an address. Returns 0 on success, negative on error.
    bind_fn: *const fn (ptr: *anyopaque, fd: i32, addr: Address) i32,

    // Start listening on a bound socket. Returns 0 on success, negative on error.
    listen_fn: *const fn (ptr: *anyopaque, fd: i32, backlog: i32) i32,

    // Non-blocking accept. Returns .fd = -1 when nothing waiting.
    accept_fn: *const fn (ptr: *anyopaque, listen_fd: i32) AcceptResult,

    // Non-blocking connect. Returns 0 for success, 1 for in-progress, negative for error.
    connect_fn: *const fn (ptr: *anyopaque, fd: i32, addr: Address) i32,

    // Non-blocking send. Returns bytes sent, 0 for would-block, negative for error.
    send_fn: *const fn (ptr: *anyopaque, fd: i32, buf: []const u8) SendResult,

    // Non-blocking recv. Returns bytes received, 0 for would-block, negative for error.
    recv_fn: *const fn (ptr: *anyopaque, fd: i32, buf: []u8) RecvResult,

    // Non-blocking sendto (UDP). Returns bytes sent.
    sendto_fn: *const fn (ptr: *anyopaque, fd: i32, buf: []const u8, dest: Address) SendToResult,

    // Non-blocking recvfrom (UDP). Returns bytes received and sender address.
    recvfrom_fn: *const fn (ptr: *anyopaque, fd: i32, buf: []u8) RecvFromResult,

    // Close a socket.
    close_fn: *const fn (ptr: *anyopaque, fd: i32) void,

    // --- Convenience wrappers ---

    pub fn socket(self: PlatformBackend, family: address.AddressFamily, sock_type: SocketType) i32 {
        return self.socket_fn(self.ptr, family, sock_type);
    }

    pub fn setNonblocking(self: PlatformBackend, fd: i32) i32 {
        return self.set_nonblocking_fn(self.ptr, fd);
    }

    pub fn bind(self: PlatformBackend, fd: i32, addr: Address) i32 {
        return self.bind_fn(self.ptr, fd, addr);
    }

    pub fn listenOn(self: PlatformBackend, fd: i32, backlog: i32) i32 {
        return self.listen_fn(self.ptr, fd, backlog);
    }

    pub fn accept(self: PlatformBackend, listen_fd: i32) AcceptResult {
        return self.accept_fn(self.ptr, listen_fd);
    }

    pub fn connect(self: PlatformBackend, fd: i32, addr: Address) i32 {
        return self.connect_fn(self.ptr, fd, addr);
    }

    pub fn send(self: PlatformBackend, fd: i32, buf: []const u8) SendResult {
        return self.send_fn(self.ptr, fd, buf);
    }

    pub fn recv(self: PlatformBackend, fd: i32, buf: []u8) RecvResult {
        return self.recv_fn(self.ptr, fd, buf);
    }

    pub fn sendTo(self: PlatformBackend, fd: i32, buf: []const u8, dest: Address) SendToResult {
        return self.sendto_fn(self.ptr, fd, buf, dest);
    }

    pub fn recvFrom(self: PlatformBackend, fd: i32, buf: []u8) RecvFromResult {
        return self.recvfrom_fn(self.ptr, fd, buf);
    }

    pub fn close(self: PlatformBackend, fd: i32) void {
        return self.close_fn(self.ptr, fd);
    }
};
