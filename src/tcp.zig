// tcp.zig

/// TCP helper functions that wrap NetIO for common TCP patterns.
/// No allocations. All operations use the frame-batched model.
const net_io_mod = @import("net_io.zig");
const address_mod = @import("address.zig");
const connection_mod = @import("connection.zig");
const protocol_mod = @import("protocol.zig");
const ring_buffer = @import("ring_buffer.zig");

pub const NetIO = net_io_mod.NetIO;
pub const Address = address_mod.Address;
pub const Connection = connection_mod.Connection;
pub const ConnectionState = connection_mod.ConnectionState;
pub const FrameMode = protocol_mod.FrameMode;
pub const RING_SIZE = connection_mod.RING_SIZE;

/// Start a TCP listener on the given address and port.
/// Returns the listener index.
pub fn listen(net: *NetIO, addr: Address) error{ BindFailed, TooManyListeners, SocketFailed }!u32 {
    return net.listenTcp(addr);
}

/// Start a TCP listener on any interface at the given port.
pub fn listenOnPort(net: *NetIO, port: u16) error{ BindFailed, TooManyListeners, SocketFailed }!u32 {
    return net.listenTcp(Address.initAny(port));
}

/// Open an outbound TCP connection. Returns the connection index.
/// The connection may be in .connecting state until the next frame.
pub fn connect(net: *NetIO, addr: Address) error{ NoFreeSlots, SocketFailed }!u32 {
    return net.connectTcp(addr);
}

/// Send data on a TCP connection. Returns bytes written to the outbound ring.
/// Data is not sent to the network until flushOutbound is called.
pub fn send(net: *NetIO, conn_idx: u32, data: []const u8) u32 {
    return net.writeOutbound(conn_idx, data);
}

/// Receive data from a TCP connection. Returns bytes read from the inbound ring.
/// Data was placed into the ring by the most recent collectInbound call.
pub fn recv(net: *NetIO, conn_idx: u32, buf: []u8) u32 {
    return net.readInbound(conn_idx, buf);
}

/// Peek at inbound data without consuming it.
pub fn peek(net: *NetIO, conn_idx: u32) []const u8 {
    return net.peekInbound(conn_idx);
}

/// Consume n bytes from the inbound ring after peeking.
pub fn consume(net: *NetIO, conn_idx: u32, n: u32) void {
    net.advanceInbound(conn_idx, n);
}

/// Check if a complete framed message is available in the inbound ring.
/// Returns the total frame length (including header/delimiter) or 0.
pub fn frameReady(net: *NetIO, conn_idx: u32, mode: FrameMode) u32 {
    const conn = net.getConnection(conn_idx);
    return protocol_mod.frameReady(RING_SIZE, &conn.inbound, mode);
}

/// Write a framed message to the outbound ring.
/// Returns total bytes written (including header/delimiter) or 0 if no space.
pub fn sendFrame(net: *NetIO, conn_idx: u32, mode: FrameMode, payload: []const u8) u32 {
    var conn = net.getConnection(conn_idx);
    return protocol_mod.writeFrame(RING_SIZE, &conn.outbound, mode, payload);
}

/// Request graceful close. Outbound data drains before the socket closes.
pub fn close(net: *NetIO, conn_idx: u32) void {
    net.requestClose(conn_idx);
}

/// Force close immediately, discarding unsent data.
pub fn forceClose(net: *NetIO, conn_idx: u32) void {
    net.forceClose(conn_idx);
}

/// Returns true if the connection is open and can send/receive data.
pub fn isOpen(net: *NetIO, conn_idx: u32) bool {
    return net.getConnection(conn_idx).state == .open;
}

/// Returns true if the connection is in the connecting state (outbound TCP).
pub fn isConnecting(net: *NetIO, conn_idx: u32) bool {
    return net.getConnection(conn_idx).state == .connecting;
}

/// Returns true if inbound data is available to read.
pub fn hasData(net: *NetIO, conn_idx: u32) bool {
    return net.inboundReadable(conn_idx) > 0;
}

/// Echo server helper: copy all inbound data to outbound for a connection.
/// Returns the number of bytes echoed.
pub fn echoAll(net: *NetIO, conn_idx: u32) u32 {
    var total: u32 = 0;
    while (true) {
        const data = net.peekInbound(conn_idx);
        if (data.len == 0) break;
        const written = net.writeOutbound(conn_idx, data);
        if (written == 0) break;
        net.advanceInbound(conn_idx, written);
        total += written;
    }
    return total;
}

/// Send a complete buffer, returning how many bytes fit into the outbound ring.
/// If the ring is too small for the entire buffer, a partial write occurs.
pub fn sendAll(net: *NetIO, conn_idx: u32, data: []const u8) u32 {
    return net.writeOutbound(conn_idx, data);
}

/// Receive into a buffer, returning the number of bytes read.
/// Convenience wrapper around readInbound.
pub fn recvAll(net: *NetIO, conn_idx: u32, buf: []u8) u32 {
    return net.readInbound(conn_idx, buf);
}
