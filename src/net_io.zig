// net_io.zig

const connection_mod = @import("connection.zig");
const backend_mod = @import("backend.zig");

const Connection = connection_mod.Connection;
const ConnectionState = connection_mod.ConnectionState;
const ConnectionKind = connection_mod.ConnectionKind;
const PlatformBackend = backend_mod.PlatformBackend;
const Address = backend_mod.Address;
const SocketType = backend_mod.SocketType;

pub const MAX_CONNECTIONS: u32 = 1024;
pub const MAX_LISTENERS: u32 = 16;

pub const ListenSlot = struct {
    fd: i32 = -1,
    port: u16 = 0,
    active: bool = false,
};

pub const NetIO = struct {
    bk: PlatformBackend,
    connections: [MAX_CONNECTIONS]Connection = [_]Connection{.{}} ** MAX_CONNECTIONS,
    free_list: [MAX_CONNECTIONS]u32 = undefined,
    free_count: u32 = MAX_CONNECTIONS,
    active_count: u32 = 0,

    listeners: [MAX_LISTENERS]ListenSlot = [_]ListenSlot{.{}} ** MAX_LISTENERS,
    listener_count: u32 = 0,

    frame_counter: u64 = 0,
    timeout_frames: u64 = 300, // frames with no recv before auto-close

    // --- Stats ---
    total_accepted: u64 = 0,
    total_closed: u64 = 0,
    total_bytes_in: u64 = 0,
    total_bytes_out: u64 = 0,

    pub fn initInPlace(self: *NetIO, bk: PlatformBackend) void {
        self.bk = bk;
        self.connections = [_]Connection{.{}} ** MAX_CONNECTIONS;
        self.free_count = MAX_CONNECTIONS;
        self.active_count = 0;
        self.listeners = [_]ListenSlot{.{}} ** MAX_LISTENERS;
        self.listener_count = 0;
        self.frame_counter = 0;
        self.timeout_frames = 300;
        self.total_accepted = 0;
        self.total_closed = 0;
        self.total_bytes_in = 0;
        self.total_bytes_out = 0;
        for (0..MAX_CONNECTIONS) |i| {
            self.free_list[i] = @intCast(i);
        }
    }

    // ---------------------------------------------------------------
    // Setup
    // ---------------------------------------------------------------

    // Create a TCP listen socket on the given address and port.
    // Returns the listener index.
    pub fn listenTcp(self: *NetIO, addr: Address) error{ BindFailed, TooManyListeners, SocketFailed }!u32 {
        if (self.listener_count >= MAX_LISTENERS) return error.TooManyListeners;

        const fd = self.bk.socket(addr.family, .tcp);
        if (fd < 0) return error.SocketFailed;

        if (self.bk.setNonblocking(fd) < 0) {
            self.bk.close(fd);
            return error.SocketFailed;
        }

        if (self.bk.bind(fd, addr) < 0) {
            self.bk.close(fd);
            return error.BindFailed;
        }

        if (self.bk.listenOn(fd, 128) < 0) {
            self.bk.close(fd);
            return error.BindFailed;
        }

        const idx = self.listener_count;
        self.listeners[idx] = .{
            .fd = fd,
            .port = addr.port,
            .active = true,
        };
        self.listener_count += 1;
        return idx;
    }

    // Create an outbound TCP connection. Returns the connection index.
    // The connection starts in .connecting state. It transitions to .open
    // when the next collectInbound detects the connect completed.
    pub fn connectTcp(self: *NetIO, addr: Address) error{ NoFreeSlots, SocketFailed }!u32 {
        const slot_idx = self.allocSlot();
        if (slot_idx < 0) return error.NoFreeSlots;
        const idx: u32 = @intCast(slot_idx);

        const fd = self.bk.socket(addr.family, .tcp);
        if (fd < 0) {
            self.freeSlot(idx);
            return error.SocketFailed;
        }

        if (self.bk.setNonblocking(fd) < 0) {
            self.bk.close(fd);
            self.freeSlot(idx);
            return error.SocketFailed;
        }

        const result = self.bk.connect(fd, addr);

        var conn = &self.connections[idx];
        conn.fd = fd;
        conn.kind = .tcp;
        conn.remote = addr;
        conn.last_recv_frame = self.frame_counter;
        conn.last_send_frame = self.frame_counter;

        if (result == 0) {
            conn.state = .open;
        } else if (result == 1) {
            conn.state = .connecting;
        } else {
            self.bk.close(fd);
            conn.reset();
            self.freeSlot(idx);
            return error.SocketFailed;
        }

        return idx;
    }

    // Bind a UDP socket. Returns the connection index.
    // UDP connections use sendTo/recvFrom through the outbound/inbound rings
    // with address info stored per-packet using the protocol framing layer.
    pub fn bindUdp(self: *NetIO, addr: Address) error{ NoFreeSlots, SocketFailed, BindFailed }!u32 {
        const slot_idx = self.allocSlot();
        if (slot_idx < 0) return error.NoFreeSlots;
        const idx: u32 = @intCast(slot_idx);

        const fd = self.bk.socket(addr.family, .udp);
        if (fd < 0) {
            self.freeSlot(idx);
            return error.SocketFailed;
        }

        if (self.bk.setNonblocking(fd) < 0) {
            self.bk.close(fd);
            self.freeSlot(idx);
            return error.SocketFailed;
        }

        if (self.bk.bind(fd, addr) < 0) {
            self.bk.close(fd);
            self.freeSlot(idx);
            return error.BindFailed;
        }

        var conn = &self.connections[idx];
        conn.fd = fd;
        conn.kind = .udp;
        conn.state = .open;
        conn.local_port = addr.port;
        conn.last_recv_frame = self.frame_counter;
        conn.last_send_frame = self.frame_counter;

        return idx;
    }

    // ---------------------------------------------------------------
    // Frame boundary calls
    // ---------------------------------------------------------------

    // Call BEFORE dispatching thread work each frame.
    // Accepts new TCP connections and reads all available data into inbound rings.
    pub fn collectInbound(self: *NetIO) void {
        self.frame_counter += 1;

        // Accept new TCP connections from all listeners
        for (self.listeners[0..self.listener_count]) |*listener| {
            if (!listener.active) continue;
            self.acceptAll(listener.fd);
        }

        // Read from all open connections
        for (&self.connections) |*conn| {
            if (conn.state == .connecting) {
                // Check if connect completed by attempting a zero-byte recv.
                // If recv returns would-block (0), the connection is open.
                // If recv returns negative, the connect failed.
                var dummy: [1]u8 = undefined;
                const r = self.bk.recv(conn.fd, &dummy);
                if (r.bytes_received == 0) {
                    // Would-block means connected and no data yet
                    conn.state = .open;
                } else if (r.bytes_received < 0) {
                    // Connect failed
                    self.closeAndFree(conn);
                    continue;
                } else {
                    // Got data, definitely connected
                    conn.state = .open;
                    _ = conn.inbound.push(dummy[0..1]);
                    conn.last_recv_frame = self.frame_counter;
                }
            }

            if (!conn.canRead()) continue;

            if (conn.kind == .tcp) {
                self.recvTcp(conn);
            } else if (conn.kind == .udp) {
                self.recvUdp(conn);
            }
        }
    }

    // Call AFTER all thread work is complete each frame.
    // Sends all outbound ring data to the platform.
    pub fn flushOutbound(self: *NetIO) void {
        for (&self.connections) |*conn| {
            if (conn.state != .open and conn.state != .draining) continue;

            if (conn.kind == .tcp) {
                self.sendTcp(conn);
            } else if (conn.kind == .udp) {
                self.sendUdp(conn);
            }

            // If draining and outbound is empty, close the connection
            if (conn.state == .draining and conn.outbound.readable() == 0) {
                self.closeAndFree(conn);
            }
        }
    }

    // Call after flushOutbound. Closes timed-out connections.
    pub fn processControl(self: *NetIO) void {
        for (&self.connections) |*conn| {
            if (conn.state != .open) continue;
            if (self.frame_counter - conn.last_recv_frame > self.timeout_frames) {
                self.closeAndFree(conn);
            }
        }
    }

    // ---------------------------------------------------------------
    // Thread-callable interface
    // ---------------------------------------------------------------

    // Read bytes from a connection's inbound ring.
    // Safe to call from a worker thread during the frame work phase.
    pub fn readInbound(self: *NetIO, conn_idx: u32, dst: []u8) u32 {
        return self.connections[conn_idx].inbound.pull(dst);
    }

    // Peek at inbound data without consuming it.
    pub fn peekInbound(self: *NetIO, conn_idx: u32) []const u8 {
        return self.connections[conn_idx].inbound.peekContiguous();
    }

    // Advance the inbound read position after peeking.
    pub fn advanceInbound(self: *NetIO, conn_idx: u32, n: u32) void {
        self.connections[conn_idx].inbound.advanceHead(n);
    }

    // Write bytes to a connection's outbound ring.
    // Safe to call from a worker thread during the frame work phase.
    pub fn writeOutbound(self: *NetIO, conn_idx: u32, src: []const u8) u32 {
        return self.connections[conn_idx].outbound.push(src);
    }

    // Mark a connection for graceful close. Outbound data drains first.
    pub fn requestClose(self: *NetIO, conn_idx: u32) void {
        var conn = &self.connections[conn_idx];
        if (conn.state == .open) {
            conn.state = .draining;
        }
    }

    // Force-close a connection immediately. Discards any unsent data.
    pub fn forceClose(self: *NetIO, conn_idx: u32) void {
        const conn = &self.connections[conn_idx];
        if (conn.state != .free) {
            self.closeAndFree(conn);
        }
    }

    // Get a pointer to a connection by index.
    pub fn getConnection(self: *NetIO, conn_idx: u32) *Connection {
        return &self.connections[conn_idx];
    }

    // Return the number of bytes available to read on a connection.
    pub fn inboundReadable(self: *NetIO, conn_idx: u32) u32 {
        return self.connections[conn_idx].inbound.readable();
    }

    // Return the number of bytes that can be written to the outbound ring.
    pub fn outboundWritable(self: *NetIO, conn_idx: u32) u32 {
        return self.connections[conn_idx].outbound.writable();
    }

    // ---------------------------------------------------------------
    // Iteration
    // ---------------------------------------------------------------

    // Call the provided function for each active (non-free) connection index.
    // The callback receives the connection index and a pointer to the connection.
    pub fn forEachActive(self: *NetIO, ctx: anytype, callback: fn (ctx: @TypeOf(ctx), idx: u32, conn: *Connection) void) void {
        for (&self.connections, 0..) |*conn, i| {
            if (conn.state != .free) {
                callback(ctx, @intCast(i), conn);
            }
        }
    }

    // ---------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------

    fn acceptAll(self: *NetIO, listen_fd: i32) void {
        while (true) {
            const result = self.bk.accept(listen_fd);
            if (result.fd < 0) break; // no more pending accepts

            const slot_idx = self.allocSlot();
            if (slot_idx < 0) {
                // No free connection slots, reject this connection
                self.bk.close(result.fd);
                continue;
            }

            if (self.bk.setNonblocking(result.fd) < 0) {
                self.bk.close(result.fd);
                self.freeSlot(@intCast(slot_idx));
                continue;
            }

            const idx: u32 = @intCast(slot_idx);
            var conn = &self.connections[idx];
            conn.reset();
            conn.fd = result.fd;
            conn.kind = .tcp;
            conn.state = .open;
            conn.remote = result.remote;
            conn.last_recv_frame = self.frame_counter;
            conn.last_send_frame = self.frame_counter;

            self.total_accepted += 1;
        }
    }

    fn recvTcp(self: *NetIO, conn: *Connection) void {
        while (true) {
            const ws = conn.inbound.writeSlice();
            if (ws.len == 0) break; // inbound ring full
            const result = self.bk.recv(conn.fd, ws);
            if (result.bytes_received <= 0) break; // would-block or error
            const n: u32 = @intCast(result.bytes_received);
            conn.inbound.advanceTail(n);
            conn.last_recv_frame = self.frame_counter;
            self.total_bytes_in += n;
        }
    }

    fn recvUdp(self: *NetIO, conn: *Connection) void {
        // UDP: each recvfrom returns one datagram.
        // We store: [u16 length][payload bytes] in the inbound ring.
        // We also update conn.remote to the most recent sender so echo works.
        var buf: [65536]u8 = undefined;
        while (true) {
            const result = self.bk.recvFrom(conn.fd, &buf);
            if (result.bytes_received <= 0) break;
            const len: u32 = @intCast(result.bytes_received);

            // Check if ring has space for 2-byte header + payload
            if (conn.inbound.writable() < len + 2) break;

            // Update remote address to the sender of this datagram
            conn.remote = result.remote;

            // Write length header (little-endian u16)
            const len_u16: u16 = @intCast(len);
            const len_bytes: [2]u8 = .{
                @intCast(len_u16 & 0xFF),
                @intCast((len_u16 >> 8) & 0xFF),
            };
            _ = conn.inbound.push(&len_bytes);
            _ = conn.inbound.push(buf[0..len]);
            conn.last_recv_frame = self.frame_counter;
            self.total_bytes_in += len;
        }
    }

    fn sendTcp(self: *NetIO, conn: *Connection) void {
        while (conn.outbound.readable() > 0) {
            const chunk = conn.outbound.peekContiguous();
            if (chunk.len == 0) break;
            const result = self.bk.send(conn.fd, chunk);
            if (result.bytes_sent <= 0) break; // would-block or error
            const n: u32 = @intCast(result.bytes_sent);
            conn.outbound.advanceHead(n);
            conn.last_send_frame = self.frame_counter;
            self.total_bytes_out += n;
        }
    }

    fn sendUdp(self: *NetIO, conn: *Connection) void {
        // UDP outbound ring stores: [u16 length][payload bytes]
        // Each chunk is sent as one sendTo call.
        while (conn.outbound.readable() >= 2) {
            // Peek the length header
            const lo = conn.outbound.peekAt(0) orelse break;
            const hi = conn.outbound.peekAt(1) orelse break;
            const pkt_len: u32 = @as(u32, lo) | (@as(u32, hi) << 8);

            if (conn.outbound.readable() < pkt_len + 2) break; // incomplete packet

            // Skip the 2-byte header
            conn.outbound.discard(2);

            // Pull the packet payload
            var pkt_buf: [65536]u8 = undefined;
            const pulled = conn.outbound.pull(pkt_buf[0..pkt_len]);
            if (pulled == 0) break;

            const result = self.bk.sendTo(conn.fd, pkt_buf[0..pulled], conn.remote);
            if (result.bytes_sent <= 0) break;
            conn.last_send_frame = self.frame_counter;
            self.total_bytes_out += pulled;
        }
    }

    fn closeAndFree(self: *NetIO, conn: *Connection) void {
        if (conn.fd >= 0) {
            self.bk.close(conn.fd);
        }
        const idx = self.connIndex(conn);
        conn.reset();
        self.freeSlot(idx);
        self.total_closed += 1;
    }

    fn connIndex(self: *NetIO, conn: *Connection) u32 {
        return @intCast((@intFromPtr(conn) - @intFromPtr(&self.connections[0])) / @sizeOf(Connection));
    }

    fn allocSlot(self: *NetIO) i32 {
        if (self.free_count == 0) return -1;
        self.free_count -= 1;
        self.active_count += 1;
        return @intCast(self.free_list[self.free_count]);
    }

    fn freeSlot(self: *NetIO, idx: u32) void {
        self.free_list[self.free_count] = idx;
        self.free_count += 1;
        if (self.active_count > 0) self.active_count -= 1;
    }
};
