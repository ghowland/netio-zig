// http_client.zig

/// Outbound HTTP client that operates in the frame-batched model.
/// Submit a request in frame N. Poll for the response in frame N+1 or later.
/// No allocations. Uses NetIO connections and ring buffers.
const http = @import("http.zig");
const net_io_mod = @import("net_io.zig");
const address_mod = @import("address.zig");

pub const HttpMethod = http.HttpMethod;
pub const HttpRequest = http.HttpRequest;
pub const HttpResponse = http.HttpResponse;
pub const NetIO = net_io_mod.NetIO;
pub const Address = address_mod.Address;

pub const MAX_PENDING: u32 = 64;

pub const PendingRequest = struct {
    conn_idx: u32 = 0,
    active: bool = false,
    request_sent: bool = false,
};

pub const HttpClient = struct {
    net: *NetIO,
    pending: [MAX_PENDING]PendingRequest = [_]PendingRequest{.{}} ** MAX_PENDING,
    pending_count: u32 = 0,

    pub fn init(net: *NetIO) HttpClient {
        return .{ .net = net };
    }

    /// Start an HTTP request to the given address and path.
    /// Returns a slot index to poll for completion, or -1 on error.
    /// The request bytes are written to the connection's outbound ring.
    /// They will be sent on the next flushOutbound call.
    pub fn request(
        self: *HttpClient,
        method: HttpMethod,
        addr: Address,
        host: []const u8,
        path: []const u8,
        body: []const u8,
    ) i32 {
        // Find a free pending slot
        var slot: i32 = -1;
        for (&self.pending, 0..) |*p, i| {
            if (!p.active) {
                slot = @intCast(i);
                break;
            }
        }
        if (slot < 0) return -1; // no free slots

        // Open a TCP connection
        const conn_idx = self.net.connectTcp(addr) catch return -1;

        // Build the request into a scratch buffer
        var req_buf: [4096]u8 = undefined;
        const req_len = http.writeRequest(method, path, host, body, &req_buf);
        if (req_len == 0) {
            self.net.forceClose(conn_idx);
            return -1;
        }

        // Write to the connection's outbound ring
        const written = self.net.writeOutbound(conn_idx, req_buf[0..req_len]);
        if (written == 0) {
            self.net.forceClose(conn_idx);
            return -1;
        }

        const slot_u: u32 = @intCast(slot);
        self.pending[slot_u] = .{
            .conn_idx = conn_idx,
            .active = true,
            .request_sent = true,
        };
        self.pending_count += 1;

        return slot;
    }

    /// Poll for a completed response on the given slot.
    /// Returns the number of response bytes available, or 0 if incomplete.
    /// When complete, the response can be read from the connection's inbound ring.
    /// Call readResponse to parse it.
    pub fn pollSlot(self: *HttpClient, slot: u32) u32 {
        if (slot >= MAX_PENDING) return 0;
        const p = &self.pending[slot];
        if (!p.active) return 0;
        return self.net.inboundReadable(p.conn_idx);
    }

    /// Attempt to parse the response from a pending request slot.
    /// Returns null if the response is not yet complete.
    /// On success, the pending slot is released.
    pub fn readResponse(self: *HttpClient, slot: u32, buf: []u8) ?HttpRequest {
        if (slot >= MAX_PENDING) return null;
        const p = &self.pending[slot];
        if (!p.active) return null;

        // Pull data from inbound ring into caller's buffer
        const avail = self.net.inboundReadable(p.conn_idx);
        if (avail == 0) return null;

        const to_read = @min(avail, @as(u32, @intCast(buf.len)));
        const n = self.net.readInbound(p.conn_idx, buf[0..to_read]);
        if (n == 0) return null;

        // Try to parse
        const resp = http.parseResponse(buf[0..n]) catch return null;

        // Success: release the slot and close the connection
        p.active = false;
        self.pending_count -= 1;
        self.net.requestClose(p.conn_idx);

        return resp;
    }

    /// Cancel a pending request and close its connection.
    pub fn cancel(self: *HttpClient, slot: u32) void {
        if (slot >= MAX_PENDING) return;
        const p = &self.pending[slot];
        if (!p.active) return;
        self.net.forceClose(p.conn_idx);
        p.active = false;
        if (self.pending_count > 0) self.pending_count -= 1;
    }
};
