// dns.zig

/// Minimal DNS resolver.
/// Builds a DNS query packet for A records and parses the response.
/// Operates on raw byte buffers. No allocations. No network calls.
/// The caller is responsible for sending the query over UDP port 53
/// and passing the response bytes to parseResponse.
const address_mod = @import("address.zig");
pub const Address = address_mod.Address;

/// DNS record types
pub const RecordType = enum(u16) {
    A = 1,
    AAAA = 28,
    CNAME = 5,
};

/// DNS header flags
const DNS_FLAG_RD: u16 = 0x0100; // recursion desired
const DNS_FLAG_QR: u16 = 0x8000; // response flag

/// Build a DNS query packet for an A record.
/// Returns the number of bytes written into buf, or 0 on error.
/// The query ID is set to the provided value for matching responses.
pub fn buildQuery(hostname: []const u8, query_id: u16, buf: []u8) u32 {
    if (buf.len < 512) return 0;
    if (hostname.len == 0 or hostname.len > 253) return 0;

    var pos: u32 = 0;

    // Header: 12 bytes
    // ID
    buf[pos] = @intCast((query_id >> 8) & 0xFF);
    buf[pos + 1] = @intCast(query_id & 0xFF);
    pos += 2;

    // Flags: standard query, recursion desired
    buf[pos] = @intCast((DNS_FLAG_RD >> 8) & 0xFF);
    buf[pos + 1] = @intCast(DNS_FLAG_RD & 0xFF);
    pos += 2;

    // QDCOUNT = 1
    buf[pos] = 0;
    buf[pos + 1] = 1;
    pos += 2;

    // ANCOUNT = 0
    buf[pos] = 0;
    buf[pos + 1] = 0;
    pos += 2;

    // NSCOUNT = 0
    buf[pos] = 0;
    buf[pos + 1] = 0;
    pos += 2;

    // ARCOUNT = 0
    buf[pos] = 0;
    buf[pos + 1] = 0;
    pos += 2;

    // Question section: encode hostname as DNS labels
    pos = encodeName(hostname, buf, pos);
    if (pos == 0) return 0;

    // QTYPE = A (1)
    buf[pos] = 0;
    buf[pos + 1] = 1;
    pos += 2;

    // QCLASS = IN (1)
    buf[pos] = 0;
    buf[pos + 1] = 1;
    pos += 2;

    return pos;
}

/// Build a DNS query for an AAAA record (IPv6).
/// Same as buildQuery but with record type 28.
pub fn buildQueryAAAA(hostname: []const u8, query_id: u16, buf: []u8) u32 {
    if (buf.len < 512) return 0;
    if (hostname.len == 0 or hostname.len > 253) return 0;

    var pos: u32 = 0;

    // Header
    buf[pos] = @intCast((query_id >> 8) & 0xFF);
    buf[pos + 1] = @intCast(query_id & 0xFF);
    pos += 2;

    buf[pos] = @intCast((DNS_FLAG_RD >> 8) & 0xFF);
    buf[pos + 1] = @intCast(DNS_FLAG_RD & 0xFF);
    pos += 2;

    // QDCOUNT = 1
    buf[pos] = 0;
    buf[pos + 1] = 1;
    pos += 2;

    // ANCOUNT, NSCOUNT, ARCOUNT = 0
    buf[pos] = 0;
    buf[pos + 1] = 0;
    pos += 2;
    buf[pos] = 0;
    buf[pos + 1] = 0;
    pos += 2;
    buf[pos] = 0;
    buf[pos + 1] = 0;
    pos += 2;

    pos = encodeName(hostname, buf, pos);
    if (pos == 0) return 0;

    // QTYPE = AAAA (28)
    buf[pos] = 0;
    buf[pos + 1] = 28;
    pos += 2;

    // QCLASS = IN (1)
    buf[pos] = 0;
    buf[pos + 1] = 1;
    pos += 2;

    return pos;
}

/// Parse a DNS response and extract the first A record address.
/// Returns error if no A record found or the packet is malformed.
pub fn parseResponse(buf: []const u8) error{ Malformed, NoRecord, TooShort }!Address {
    if (buf.len < 12) return error.TooShort;

    // Check QR flag is set (this is a response)
    const flags = readU16(buf, 2);
    if (flags & DNS_FLAG_QR == 0) return error.Malformed;

    const qdcount = readU16(buf, 4);
    const ancount = readU16(buf, 6);

    if (ancount == 0) return error.NoRecord;

    // Skip the question section
    var pos: u32 = 12;
    var q: u16 = 0;
    while (q < qdcount) : (q += 1) {
        pos = skipName(buf, pos);
        if (pos == 0) return error.Malformed;
        pos += 4; // QTYPE + QCLASS
        if (pos > buf.len) return error.Malformed;
    }

    // Parse answer records
    var a: u16 = 0;
    while (a < ancount) : (a += 1) {
        // Skip the name
        pos = skipName(buf, pos);
        if (pos == 0) return error.Malformed;
        if (pos + 10 > buf.len) return error.Malformed;

        const rtype = readU16(buf, pos);
        // const rclass = readU16(buf, pos + 2);
        // const ttl = readU32(buf, pos + 4);
        const rdlength = readU16(buf, pos + 8);
        pos += 10;

        if (pos + rdlength > buf.len) return error.Malformed;

        // A record: 4 bytes
        if (rtype == 1 and rdlength == 4) {
            var addr = Address{};
            addr.family = .ipv4;
            addr.ip4[0] = buf[pos];
            addr.ip4[1] = buf[pos + 1];
            addr.ip4[2] = buf[pos + 2];
            addr.ip4[3] = buf[pos + 3];
            return addr;
        }

        // AAAA record: 16 bytes
        if (rtype == 28 and rdlength == 16) {
            var addr = Address{};
            addr.family = .ipv6;
            @memcpy(&addr.ip6, buf[pos..][0..16]);
            return addr;
        }

        // Skip this record's data
        pos += rdlength;
    }

    return error.NoRecord;
}

/// Encode a hostname into DNS label format.
/// "www.example.com" becomes [3]www[7]example[3]com[0]
/// Returns the position after the encoded name, or 0 on error.
fn encodeName(hostname: []const u8, buf: []u8, start: u32) u32 {
    var pos = start;
    var label_start: u32 = 0;

    for (hostname, 0..) |ch, i| {
        if (ch == '.') {
            const label_len: u32 = @intCast(i - label_start);
            if (label_len == 0 or label_len > 63) return 0;
            if (pos >= buf.len) return 0;
            buf[pos] = @intCast(label_len);
            pos += 1;
            if (pos + label_len > buf.len) return 0;
            @memcpy(buf[pos..][0..label_len], hostname[label_start..][0..label_len]);
            pos += label_len;
            label_start = @intCast(i + 1);
        }
    }

    // Final label (after last dot, or the whole string if no dots)
    const label_len: u32 = @intCast(hostname.len - label_start);
    if (label_len == 0 or label_len > 63) return 0;
    if (pos >= buf.len) return 0;
    buf[pos] = @intCast(label_len);
    pos += 1;
    if (pos + label_len > buf.len) return 0;
    @memcpy(buf[pos..][0..label_len], hostname[label_start..][0..label_len]);
    pos += label_len;

    // Null terminator
    if (pos >= buf.len) return 0;
    buf[pos] = 0;
    pos += 1;

    return pos;
}

/// Skip over a DNS name in a packet (handles compression pointers).
/// Returns the position after the name, or 0 on error.
fn skipName(buf: []const u8, start: u32) u32 {
    var pos = start;
    var jumps: u32 = 0;

    while (pos < buf.len) {
        const len_byte = buf[pos];

        if (len_byte == 0) {
            // End of name
            return pos + 1;
        }

        if ((len_byte & 0xC0) == 0xC0) {
            // Compression pointer: 2 bytes, name ends here
            return pos + 2;
        }

        // Regular label
        pos += 1 + len_byte;
        jumps += 1;
        if (jumps > 128) return 0; // prevent infinite loops
    }

    return 0;
}

fn readU16(buf: []const u8, pos: u32) u16 {
    return (@as(u16, buf[pos]) << 8) | @as(u16, buf[pos + 1]);
}

/// Well-known DNS server addresses.
pub const GOOGLE_DNS = Address.initIp4(8, 8, 8, 8, 53);
pub const CLOUDFLARE_DNS = Address.initIp4(1, 1, 1, 1, 53);
