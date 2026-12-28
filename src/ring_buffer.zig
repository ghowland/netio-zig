// ring_buffer.zig

/// Fixed-capacity single-producer single-consumer ring buffer.
/// No allocations. Capacity must be a power of two for fast modulo.
/// Usable capacity is (capacity - 1) bytes to distinguish full from empty.
pub fn RingBuffer(comptime capacity: u32) type {
    // Compile-time check: capacity must be power of two
    if (capacity == 0 or (capacity & (capacity - 1)) != 0) {
        @compileError("RingBuffer capacity must be a power of two");
    }

    const mask: u32 = capacity - 1;

    return struct {
        const Self = @This();

        data: [capacity]u8 = undefined,
        head: u32 = 0, // read position
        tail: u32 = 0, // write position

        /// Number of bytes available to read.
        pub fn readable(self: *const Self) u32 {
            return (self.tail -% self.head) & mask;
        }

        /// Number of bytes available to write.
        pub fn writable(self: *const Self) u32 {
            return (capacity - 1) - self.readable();
        }

        /// Returns true when no data is available to read.
        pub fn isEmpty(self: *const Self) bool {
            return self.head == self.tail;
        }

        /// Returns true when no more data can be written.
        pub fn isFull(self: *const Self) bool {
            return self.writable() == 0;
        }

        /// Returns a contiguous slice of readable data starting from head.
        /// May not cover all readable bytes if the data wraps around the end.
        /// Call advanceHead after consuming bytes.
        pub fn peekContiguous(self: *Self) []const u8 {
            const h = self.head & mask;
            const t = self.tail & mask;
            if (t >= h) {
                return self.data[h..t];
            }
            // Data wraps: return from head to end of buffer
            return self.data[h..capacity];
        }

        /// Advance the read position by n bytes.
        pub fn advanceHead(self: *Self, n: u32) void {
            self.head = (self.head +% n) & mask;
        }

        /// Returns a contiguous slice of writable space starting from tail.
        /// May not cover all writable space if it wraps around the end.
        /// Call advanceTail after filling bytes.
        pub fn writeSlice(self: *Self) []u8 {
            const h = self.head & mask;
            const t = self.tail & mask;
            if (t >= h) {
                // Can write to end of buffer. If head is at 0, leave one byte gap.
                const end: u32 = if (h == 0) capacity - 1 else capacity;
                return self.data[t..end];
            }
            // tail < head: can write up to head - 1
            return self.data[t .. h - 1];
        }

        /// Advance the write position by n bytes.
        pub fn advanceTail(self: *Self, n: u32) void {
            self.tail = (self.tail +% n) & mask;
        }

        /// Copy bytes into the ring. Returns the number of bytes actually written.
        pub fn push(self: *Self, src: []const u8) u32 {
            var written: u32 = 0;
            while (written < src.len) {
                const ws = self.writeSlice();
                if (ws.len == 0) break;
                const n: u32 = @intCast(@min(ws.len, src.len - written));
                @memcpy(ws[0..n], src[written..][0..n]);
                self.advanceTail(n);
                written += n;
            }
            return written;
        }

        /// Copy bytes out of the ring. Returns the number of bytes actually read.
        pub fn pull(self: *Self, dst: []u8) u32 {
            var total: u32 = 0;
            while (total < dst.len) {
                const rs = self.peekContiguous();
                if (rs.len == 0) break;
                const n: u32 = @intCast(@min(rs.len, dst.len - total));
                @memcpy(dst[total..][0..n], rs[0..n]);
                self.advanceHead(n);
                total += n;
            }
            return total;
        }

        /// Discard all data in the ring.
        pub fn clear(self: *Self) void {
            self.head = 0;
            self.tail = 0;
        }

        /// Peek at a single byte at offset from head without consuming.
        /// Returns null if offset is beyond readable data.
        pub fn peekAt(self: *const Self, offset: u32) ?u8 {
            if (offset >= self.readable()) return null;
            return self.data[(self.head +% offset) & mask];
        }

        /// Discard n bytes from the read side without copying.
        pub fn discard(self: *Self, n: u32) void {
            const to_discard = @min(n, self.readable());
            self.head = (self.head +% to_discard) & mask;
        }
    };
}
