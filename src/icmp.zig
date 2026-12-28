// icmp.zig

/// ICMP echo request/reply (ping) and traceroute probe builder/parser.
/// Operates on raw byte buffers. No allocations. No network calls.
/// The caller sends packets through a raw socket via the PlatformBackend.
const std = @import("std");
const address_mod = @import("address.zig");
pub const Address = address_mod.Address;

/// ICMP message types
pub const ICMP_ECHO_REPLY: u8 = 0;
pub const ICMP_ECHO_REQUEST: u8 = 8;
pub const ICMP_TIME_EXCEEDED: u8 = 11;
pub const ICMP_DEST_UNREACHABLE: u8 = 3;

/// ICMP echo request/reply header layout:
///   [0]    type
///   [1]    code
///   [2..3] checksum
///   [4..5] identifier
///   [6..7] sequence number
///   [8..]  payload
pub const EchoResult = struct {
    seq: u16 = 0,
    id: u16 = 0,
    ttl: u8 = 0,
    payload_len: u32 = 0,
};

pub const TracerouteHop = struct {
    hop_num: u8 = 0,
    addr: Address = .{},
    reached_dest: bool = false,
};

/// Build an ICMP echo request packet.
/// Returns the number of bytes written into buf, or 0 on error.
/// payload_size specifies extra bytes of padding after the ICMP header (typically 56).
pub fn buildEchoRequest(id: u16, seq: u16, payload_size: u32, buf: []u8) u32 {
    const total: u32 = 8 + payload_size;
    if (buf.len < total) return 0;

    // Type = echo request
    buf[0] = ICMP_ECHO_REQUEST;
    // Code = 0
    buf[1] = 0;
    // Checksum placeholder
    buf[2] = 0;
    buf[3] = 0;
    // Identifier
    buf[4] = @intCast((id >> 8) & 0xFF);
    buf[5] = @intCast(id & 0xFF);
    // Sequence
    buf[6] = @intCast((seq >> 8) & 0xFF);
    buf[7] = @intCast(seq & 0xFF);

    // Fill payload with incrementing bytes
    var i: u32 = 0;
    while (i < payload_size) : (i += 1) {
        buf[8 + i] = @intCast(i & 0xFF);
    }

    // Compute and write checksum
    const cksum = icmpChecksum(buf[0..total]);
    buf[2] = @intCast((cksum >> 8) & 0xFF);
    buf[3] = @intCast(cksum & 0xFF);

    return total;
}

/// Parse an ICMP echo reply from a raw IP packet.
/// The IP header is typically 20 bytes, so the ICMP data starts at offset 20.
/// Returns the parsed echo result, or error if not an echo reply.
pub fn parseEchoReply(buf: []const u8) error{ TooShort, NotEchoReply, BadChecksum }!EchoResult {
    // Minimum: 20 bytes IP header + 8 bytes ICMP header
    if (buf.len < 28) return error.TooShort;

    // IP header length from IHL field
    const ihl: u32 = @as(u32, buf[0] & 0x0F) * 4;
    if (buf.len < ihl + 8) return error.TooShort;

    const icmp = buf[ihl..];

    // Check type
    if (icmp[0] != ICMP_ECHO_REPLY) return error.NotEchoReply;

    // TTL from IP header
    const ttl = buf[8];

    // Identifier and sequence
    const id: u16 = (@as(u16, icmp[4]) << 8) | @as(u16, icmp[5]);
    const seq: u16 = (@as(u16, icmp[6]) << 8) | @as(u16, icmp[7]);

    const payload_len: u32 = @intCast(buf.len - ihl - 8);

    return .{
        .seq = seq,
        .id = id,
        .ttl = ttl,
        .payload_len = payload_len,
    };
}

/// Parse an ICMP Time Exceeded message (used in traceroute).
/// Returns the source IP of the router that sent the time exceeded message.
pub fn parseTimeExceeded(buf: []const u8) error{ TooShort, NotTimeExceeded }!TracerouteHop {
    if (buf.len < 28) return error.TooShort;

    const ihl: u32 = @as(u32, buf[0] & 0x0F) * 4;
    if (buf.len < ihl + 8) return error.TooShort;

    const icmp = buf[ihl..];

    if (icmp[0] == ICMP_TIME_EXCEEDED) {
        // Source IP from the outer IP header
        var addr = Address{};
        addr.family = .ipv4;
        addr.ip4[0] = buf[12];
        addr.ip4[1] = buf[13];
        addr.ip4[2] = buf[14];
        addr.ip4[3] = buf[15];

        const ttl = buf[8];
        return .{
            .hop_num = ttl,
            .addr = addr,
            .reached_dest = false,
        };
    }

    if (icmp[0] == ICMP_ECHO_REPLY) {
        var addr = Address{};
        addr.family = .ipv4;
        addr.ip4[0] = buf[12];
        addr.ip4[1] = buf[13];
        addr.ip4[2] = buf[14];
        addr.ip4[3] = buf[15];

        return .{
            .hop_num = 0,
            .addr = addr,
            .reached_dest = true,
        };
    }

    if (icmp[0] == ICMP_DEST_UNREACHABLE) {
        var addr = Address{};
        addr.family = .ipv4;
        addr.ip4[0] = buf[12];
        addr.ip4[1] = buf[13];
        addr.ip4[2] = buf[14];
        addr.ip4[3] = buf[15];

        return .{
            .hop_num = 0,
            .addr = addr,
            .reached_dest = true,
        };
    }

    return error.NotTimeExceeded;
}

/// Compute the ICMP checksum over a buffer.
/// Standard ones-complement sum.
fn icmpChecksum(data: []const u8) u16 {
    var sum: u32 = 0;
    var i: u32 = 0;
    const len: u32 = @intCast(data.len);

    while (i + 1 < len) : (i += 2) {
        sum += (@as(u32, data[i]) << 8) | @as(u32, data[i + 1]);
    }

    // Handle odd byte
    if (i < len) {
        sum += @as(u32, data[i]) << 8;
    }

    // Fold 32-bit sum into 16-bit
    while (sum > 0xFFFF) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }

    return @intCast(~sum & 0xFFFF);
}

/// Set IP TTL on a raw socket.
/// This is a helper that the caller uses via setsockopt.
/// Returns the TTL value encoded for the IP_TTL option.
pub fn ttlOptionValue(ttl: u8) i32 {
    return @intCast(ttl);
}
