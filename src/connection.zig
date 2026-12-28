// connection.zig

const ring_buffer = @import("ring_buffer.zig");
const backend = @import("backend.zig");
const Address = backend.Address;

pub const RING_SIZE: u32 = 16384; // 16 KB per direction, must be power of two

pub const ConnectionState = enum(i32) {
    free = 0,
    connecting = 1, // outbound TCP connect in progress
    open = 2,
    draining = 3, // outbound data remains, no new writes accepted
    closed = 4,
};

pub const ConnectionKind = enum(i32) {
    tcp = 0,
    udp = 1,
    raw = 2,
};

pub const Connection = struct {
    fd: i32 = -1,
    state: ConnectionState = .free,
    kind: ConnectionKind = .tcp,
    inbound: ring_buffer.RingBuffer(RING_SIZE) = .{},
    outbound: ring_buffer.RingBuffer(RING_SIZE) = .{},
    remote: Address = .{},
    local_port: u16 = 0,
    last_recv_frame: u64 = 0,
    last_send_frame: u64 = 0,
    user_data: u32 = 0, // application slot, netio does not touch this

    /// Reset all fields back to the free state.
    pub fn reset(self: *Connection) void {
        self.fd = -1;
        self.state = .free;
        self.kind = .tcp;
        self.inbound.clear();
        self.outbound.clear();
        self.remote = .{};
        self.local_port = 0;
        self.last_recv_frame = 0;
        self.last_send_frame = 0;
        self.user_data = 0;
    }

    /// Returns true if the connection is in a state where data can be read.
    pub fn canRead(self: *const Connection) bool {
        return self.state == .open or self.state == .draining;
    }

    /// Returns true if the connection is in a state where data can be written.
    pub fn canWrite(self: *const Connection) bool {
        return self.state == .open;
    }
};
