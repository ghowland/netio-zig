// upd.zig

/// UDP helper functions that wrap NetIO for datagram patterns.
/// UDP packets are stored in rings with a 2-byte length prefix per datagram.
/// No allocations. All operations use the frame-batched model.
const net_io_mod = @import("net_io.zig");
const address_mod = @import("address.zig");
const connection_mod = @import("connection.zig");
const protocol_mod = @import("protocol.zig");
const ring_buffer = @import("ring_buffer.zig");

pub const NetIO = net_io_mod.NetIO;
pub const Address = address_mod.Address;
pub const RING_SIZE = connection_mod.RING_SIZE;

/// Bind a UDP socket on the given address and port.
/// Returns the connection index.
pub fn bind(net: *NetIO, addr: Address) error{ NoFreeSlots, SocketFailed, BindFailed }!u32 {
    return net.bindUdp(addr);
}

/// Bind a UDP socket on any interface at the given port.
pub fn bindOnPort(net: *NetIO, port: u16) error{ NoFreeSlots, SocketFailed, BindFailed }!u32 {
    return net.bindUdp(Address.initAny(port));
}

/// Read one datagram from the inbound ring.
/// UDP datagrams are stored as [u16 length][payload] in the ring.
/// Returns the number of payload bytes copied into dst, or 0 if no datagram available.
pub fn recvDatagram(net: *NetIO, conn_idx: u32, dst: []u8) u32 {
    var conn = net.getConnection(conn_idx);

    // Need at least 2 bytes for the length header
    if (conn.inbound.readable() < 2) return 0;

    const lo = conn.inbound.peekAt(0) orelse return 0;
    const hi = conn.inbound.peekAt(1) orelse return 0;
    const pkt_len: u32 = @as(u32, lo) | (@as(u32, hi) << 8);

    // Check if the full datagram is available
    if (conn.inbound.readable() < pkt_len + 2) return 0;

    // Skip the 2-byte length header
    conn.inbound.discard(2);

    // Pull the payload
    const to_read = @min(pkt_len, @as(u32, @intCast(dst.len)));
    const n = conn.inbound.pull(dst[0..to_read]);

    // If dst was smaller than the datagram, discard the remainder
    if (to_read < pkt_len) {
        conn.inbound.discard(pkt_len - to_read);
    }

    return n;
}

/// Queue a datagram for sending on the next flushOutbound.
/// The destination address is set on the connection's remote field.
/// UDP datagrams are stored as [u16 length][payload] in the outbound ring.
/// Returns bytes queued (payload size) or 0 if the ring is full.
pub fn sendDatagram(net: *NetIO, conn_idx: u32, data: []const u8) u32 {
    var conn = net.getConnection(conn_idx);
    const data_len: u32 = @intCast(data.len);

    // Need space for 2-byte header + payload
    if (conn.outbound.writable() < data_len + 2) return 0;
    if (data_len > 65535) return 0;

    const len_u16: u16 = @intCast(data_len);
    const header: [2]u8 = .{
        @intCast(len_u16 & 0xFF),
        @intCast((len_u16 >> 8) & 0xFF),
    };
    _ = conn.outbound.push(&header);
    _ = conn.outbound.push(data);
    return data_len;
}

/// Set the remote address for a UDP connection.
/// Outbound datagrams are sent to this address.
pub fn setRemote(net: *NetIO, conn_idx: u32, addr: Address) void {
    net.getConnection(conn_idx).remote = addr;
}

/// Get the remote address of a UDP connection.
pub fn getRemote(net: *NetIO, conn_idx: u32) Address {
    return net.getConnection(conn_idx).remote;
}

/// Returns the number of readable bytes in the inbound ring.
pub fn inboundAvailable(net: *NetIO, conn_idx: u32) u32 {
    return net.inboundReadable(conn_idx);
}

/// Returns true if at least one complete datagram is available.
pub fn hasDatagram(net: *NetIO, conn_idx: u32) bool {
    const conn = net.getConnection(conn_idx);
    if (conn.inbound.readable() < 2) return false;
    const lo = conn.inbound.peekAt(0) orelse return false;
    const hi = conn.inbound.peekAt(1) orelse return false;
    const pkt_len: u32 = @as(u32, lo) | (@as(u32, hi) << 8);
    return conn.inbound.readable() >= pkt_len + 2;
}

/// Echo server helper: read each datagram and queue it back as outbound.
/// Returns total bytes echoed.
pub fn echoAll(net: *NetIO, conn_idx: u32) u32 {
    var total: u32 = 0;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = recvDatagram(net, conn_idx, &buf);
        if (n == 0) break;
        const sent = sendDatagram(net, conn_idx, buf[0..n]);
        if (sent == 0) break;
        total += n;
    }
    return total;
}

/// Close the UDP socket.
pub fn close(net: *NetIO, conn_idx: u32) void {
    net.forceClose(conn_idx);
}
