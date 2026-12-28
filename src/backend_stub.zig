// backend_stub.zig

/// Stub backend for testing without OS sockets.
/// Supports a fixed number of loopback socket pairs.
/// Data written to one side appears readable on the other.
/// Accept always returns -1 (no connections). Bind/listen succeed.
const backend_mod = @import("backend.zig");
const PlatformBackend = backend_mod.PlatformBackend;
const Address = backend_mod.Address;
const SocketType = backend_mod.SocketType;
const SendResult = backend_mod.SendResult;
const RecvResult = backend_mod.RecvResult;
const AcceptResult = backend_mod.AcceptResult;
const SendToResult = backend_mod.SendToResult;
const RecvFromResult = backend_mod.RecvFromResult;
const AddressFamily = @import("address.zig").AddressFamily;

const ring_buffer = @import("ring_buffer.zig");

const STUB_MAX_FDS: u32 = 64;
const STUB_BUF_SIZE: u32 = 16384;

pub const StubBackend = struct {
    // Each fd has a buffer that simulates the kernel's receive buffer.
    // send() on fd N writes into buffer[N]. recv() on fd N reads from buffer[N].
    buffers: [STUB_MAX_FDS]ring_buffer.RingBuffer(STUB_BUF_SIZE) = [_]ring_buffer.RingBuffer(STUB_BUF_SIZE){.{}} ** STUB_MAX_FDS,
    fd_active: [STUB_MAX_FDS]bool = [_]bool{false} ** STUB_MAX_FDS,
    next_fd: i32 = 0,

    pub fn init() StubBackend {
        return .{};
    }

    /// Get the PlatformBackend vtable pointing at this stub instance.
    pub fn platformBackend(self: *StubBackend) PlatformBackend {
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

    /// Inject data into an fd's buffer, simulating incoming network data.
    /// Use this in test harnesses to feed data to a connection.
    pub fn inject(self: *StubBackend, fd: i32, data: []const u8) u32 {
        if (fd < 0 or fd >= STUB_MAX_FDS) return 0;
        const idx: u32 = @intCast(fd);
        return self.buffers[idx].push(data);
    }

    /// Read data from an fd's buffer without going through recv.
    /// Use this to verify what was sent through the stub.
    pub fn drain(self: *StubBackend, fd: i32, dst: []u8) u32 {
        if (fd < 0 or fd >= STUB_MAX_FDS) return 0;
        const idx: u32 = @intCast(fd);
        return self.buffers[idx].pull(dst);
    }

    // --- vtable functions ---

    fn socketFn(ptr: *anyopaque, _: AddressFamily, _: SocketType) i32 {
        const self: *StubBackend = @ptrCast(@alignCast(ptr));
        const fd = self.next_fd;
        if (fd >= STUB_MAX_FDS) return -1;
        self.fd_active[@intCast(fd)] = true;
        self.next_fd += 1;
        return fd;
    }

    fn setNonblockingFn(_: *anyopaque, _: i32) i32 {
        return 0; // always succeeds
    }

    fn bindFn(_: *anyopaque, _: i32, _: Address) i32 {
        return 0;
    }

    fn listenFn(_: *anyopaque, _: i32, _: i32) i32 {
        return 0;
    }

    fn acceptFn(_: *anyopaque, _: i32) AcceptResult {
        return .{ .fd = -1 }; // nothing to accept
    }

    fn connectFn(_: *anyopaque, _: i32, _: Address) i32 {
        return 0; // instant connect
    }

    fn sendFn(ptr: *anyopaque, fd: i32, buf: []const u8) SendResult {
        // In the stub, "sending" writes into the fd's buffer so it can be drained.
        const self: *StubBackend = @ptrCast(@alignCast(ptr));
        if (fd < 0 or fd >= STUB_MAX_FDS) return .{ .bytes_sent = -1 };
        const written = self.buffers[@intCast(fd)].push(buf);
        return .{ .bytes_sent = @intCast(written) };
    }

    fn recvFn(ptr: *anyopaque, fd: i32, buf: []u8) RecvResult {
        const self: *StubBackend = @ptrCast(@alignCast(ptr));
        if (fd < 0 or fd >= STUB_MAX_FDS) return .{ .bytes_received = -1 };
        const idx: u32 = @intCast(fd);
        const n = self.buffers[idx].pull(buf);
        if (n == 0) return .{ .bytes_received = 0 }; // would-block
        return .{ .bytes_received = @intCast(n) };
    }

    fn sendToFn(ptr: *anyopaque, fd: i32, buf: []const u8, _: Address) SendToResult {
        const self: *StubBackend = @ptrCast(@alignCast(ptr));
        if (fd < 0 or fd >= STUB_MAX_FDS) return .{ .bytes_sent = -1 };
        const written = self.buffers[@intCast(fd)].push(buf);
        return .{ .bytes_sent = @intCast(written) };
    }

    fn recvFromFn(ptr: *anyopaque, fd: i32, buf: []u8) RecvFromResult {
        const self: *StubBackend = @ptrCast(@alignCast(ptr));
        if (fd < 0 or fd >= STUB_MAX_FDS) return .{ .bytes_received = -1 };
        const idx: u32 = @intCast(fd);
        const n = self.buffers[idx].pull(buf);
        if (n == 0) return .{ .bytes_received = 0 };
        return .{ .bytes_received = @intCast(n), .remote = Address.initLoopback(0) };
    }

    fn closeFn(ptr: *anyopaque, fd: i32) void {
        const self: *StubBackend = @ptrCast(@alignCast(ptr));
        if (fd >= 0 and fd < STUB_MAX_FDS) {
            self.fd_active[@intCast(fd)] = false;
            self.buffers[@intCast(fd)].clear();
        }
    }
};
