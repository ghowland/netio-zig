// protocol.zig

const ring_buffer = @import("ring_buffer.zig");

pub const FrameMode = enum(i32) {
    /// Each message is prefixed with a 4-byte little-endian length.
    length_prefix_u32 = 0,

    /// Messages are delimited by a newline character (0x0A).
    delimiter_lf = 1,

    /// Messages are delimited by CRLF (0x0D 0x0A).
    delimiter_crlf = 2,

    /// No framing. The entire readable region is one message.
    raw = 3,

    /// Each message is prefixed with a 2-byte little-endian length.
    /// Used internally for UDP datagram boundaries in rings.
    length_prefix_u16 = 4,
};

/// Attempt to read one complete frame from a ring buffer.
/// Returns the frame length (header included) if a complete frame is available.
/// Returns 0 if no complete frame is present.
/// The caller should then pull that many bytes, skipping the header portion.
///
/// For length_prefix modes, the returned length includes the header bytes.
/// For delimiter modes, the returned length includes the delimiter.
/// For raw mode, returns the total readable bytes.
pub fn frameReady(comptime capacity: u32, ring: *const ring_buffer.RingBuffer(capacity), mode: FrameMode) u32 {
    const avail = ring.readable();
    if (avail == 0) return 0;

    switch (mode) {
        .length_prefix_u32 => {
            if (avail < 4) return 0;
            const b0 = ring.peekAt(0) orelse return 0;
            const b1 = ring.peekAt(1) orelse return 0;
            const b2 = ring.peekAt(2) orelse return 0;
            const b3 = ring.peekAt(3) orelse return 0;
            const payload_len: u32 = @as(u32, b0) |
                (@as(u32, b1) << 8) |
                (@as(u32, b2) << 16) |
                (@as(u32, b3) << 24);
            const total = payload_len + 4;
            if (avail < total) return 0;
            return total;
        },

        .length_prefix_u16 => {
            if (avail < 2) return 0;
            const b0 = ring.peekAt(0) orelse return 0;
            const b1 = ring.peekAt(1) orelse return 0;
            const payload_len: u32 = @as(u32, b0) | (@as(u32, b1) << 8);
            const total = payload_len + 2;
            if (avail < total) return 0;
            return total;
        },

        .delimiter_lf => {
            var i: u32 = 0;
            while (i < avail) : (i += 1) {
                const ch = ring.peekAt(i) orelse break;
                if (ch == '\n') return i + 1; // include the delimiter
            }
            return 0;
        },

        .delimiter_crlf => {
            if (avail < 2) return 0;
            var i: u32 = 0;
            while (i + 1 < avail) : (i += 1) {
                const c0 = ring.peekAt(i) orelse break;
                const c1 = ring.peekAt(i + 1) orelse break;
                if (c0 == '\r' and c1 == '\n') return i + 2;
            }
            return 0;
        },

        .raw => {
            return avail;
        },
    }
}

/// Write a framed message into a ring buffer.
/// For length_prefix modes, writes the header then the payload.
/// For delimiter modes, writes the payload then the delimiter.
/// For raw mode, writes the payload with no framing.
/// Returns the total bytes written (header + payload + delimiter).
/// Returns 0 if the ring does not have enough space.
pub fn writeFrame(comptime capacity: u32, ring: *ring_buffer.RingBuffer(capacity), mode: FrameMode, payload: []const u8) u32 {
    const payload_len: u32 = @intCast(payload.len);

    switch (mode) {
        .length_prefix_u32 => {
            const total = payload_len + 4;
            if (ring.writable() < total) return 0;
            const header: [4]u8 = .{
                @intCast(payload_len & 0xFF),
                @intCast((payload_len >> 8) & 0xFF),
                @intCast((payload_len >> 16) & 0xFF),
                @intCast((payload_len >> 24) & 0xFF),
            };
            _ = ring.push(&header);
            _ = ring.push(payload);
            return total;
        },

        .length_prefix_u16 => {
            if (payload_len > 65535) return 0;
            const total = payload_len + 2;
            if (ring.writable() < total) return 0;
            const len_u16: u16 = @intCast(payload_len);
            const header: [2]u8 = .{
                @intCast(len_u16 & 0xFF),
                @intCast((len_u16 >> 8) & 0xFF),
            };
            _ = ring.push(&header);
            _ = ring.push(payload);
            return total;
        },

        .delimiter_lf => {
            const total = payload_len + 1;
            if (ring.writable() < total) return 0;
            _ = ring.push(payload);
            _ = ring.push(&[_]u8{'\n'});
            return total;
        },

        .delimiter_crlf => {
            const total = payload_len + 2;
            if (ring.writable() < total) return 0;
            _ = ring.push(payload);
            _ = ring.push(&[_]u8{ '\r', '\n' });
            return total;
        },

        .raw => {
            if (ring.writable() < payload_len) return 0;
            _ = ring.push(payload);
            return payload_len;
        },
    }
}
