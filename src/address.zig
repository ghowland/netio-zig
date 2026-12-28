const std = @import("std");

pub const AddressFamily = enum(i32) {
    ipv4 = 0,
    ipv6 = 1,
};

pub const Address = struct {
    family: AddressFamily = .ipv4,
    ip4: [4]u8 = .{ 0, 0, 0, 0 },
    ip6: [16]u8 = .{0} ** 16,
    port: u16 = 0,

    pub fn initIp4(a: u8, b: u8, c: u8, d: u8, port: u16) Address {
        return .{
            .family = .ipv4,
            .ip4 = .{ a, b, c, d },
            .port = port,
        };
    }

    pub fn initLoopback(port: u16) Address {
        return initIp4(127, 0, 0, 1, port);
    }

    pub fn initAny(port: u16) Address {
        return initIp4(0, 0, 0, 0, port);
    }

    /// Parse a dotted-decimal IPv4 string such as "192.168.1.1".
    /// Does not handle port. Set port separately after parsing.
    pub fn parseIp4(text: []const u8) error{InvalidAddress}!Address {
        var addr = Address{ .family = .ipv4 };
        var octet_idx: u32 = 0;
        var current: u32 = 0;
        var digit_count: u32 = 0;

        for (text) |ch| {
            if (ch == '.') {
                if (digit_count == 0) return error.InvalidAddress;
                if (current > 255) return error.InvalidAddress;
                if (octet_idx >= 4) return error.InvalidAddress;
                addr.ip4[octet_idx] = @intCast(current);
                octet_idx += 1;
                current = 0;
                digit_count = 0;
            } else if (ch >= '0' and ch <= '9') {
                current = current * 10 + (ch - '0');
                digit_count += 1;
                if (digit_count > 3) return error.InvalidAddress;
            } else {
                return error.InvalidAddress;
            }
        }

        // Final octet
        if (digit_count == 0) return error.InvalidAddress;
        if (current > 255) return error.InvalidAddress;
        if (octet_idx != 3) return error.InvalidAddress;
        addr.ip4[octet_idx] = @intCast(current);

        return addr;
    }

    /// Parse a port number from a decimal string.
    pub fn parsePort(text: []const u8) error{InvalidPort}!u16 {
        var value: u32 = 0;
        if (text.len == 0) return error.InvalidPort;
        for (text) |ch| {
            if (ch < '0' or ch > '9') return error.InvalidPort;
            value = value * 10 + (ch - '0');
            if (value > 65535) return error.InvalidPort;
        }
        return @intCast(value);
    }

    /// Format as "a.b.c.d:port" into a provided buffer. Returns the slice written.
    pub fn formatBuf(self: *const Address, buf: []u8) error{BufferTooSmall}![]const u8 {
        if (self.family == .ipv4) {
            var pos: usize = 0;
            // Write each octet and dots
            for (0..4) |i| {
                if (i > 0) {
                    if (pos >= buf.len) return error.BufferTooSmall;
                    buf[pos] = '.';
                    pos += 1;
                }
                pos = writeDecimalU8(buf, pos, self.ip4[i]);
            }
            // Write :port
            if (pos >= buf.len) return error.BufferTooSmall;
            buf[pos] = ':';
            pos += 1;
            pos = writeDecimalU16(buf, pos, self.port);
            return buf[0..pos];
        }
        // IPv6 not formatted yet, return placeholder
        if (buf.len < 5) return error.BufferTooSmall;
        @memcpy(buf[0..5], "[::]:"); // minimal
        return buf[0..5];
    }

    /// Parse a URL into host, port, and path components.
    /// Supports "http://host:port/path" and "host:port" and "host" forms.
    /// Does not allocate. All returned slices reference the input.
    pub fn parseUrl(url: []const u8) error{InvalidUrl}!UrlParts {
        var parts = UrlParts{};
        var rest = url;

        // Skip scheme if present
        if (startsWith(rest, "http://")) {
            rest = rest[7..];
            parts.default_port = 80;
        } else if (startsWith(rest, "https://")) {
            rest = rest[8..];
            parts.default_port = 443;
        }

        // Find path separator
        var host_end: usize = rest.len;
        for (rest, 0..) |ch, i| {
            if (ch == '/') {
                host_end = i;
                break;
            }
        }

        // Path is everything from the / onward, or "/" if none
        if (host_end < rest.len) {
            parts.path = rest[host_end..];
        } else {
            parts.path = "/";
        }

        const host_port = rest[0..host_end];

        // Split host:port
        var colon_pos: usize = host_port.len;
        // Scan from right for colon (handles IPv6 in brackets later)
        var j: usize = host_port.len;
        while (j > 0) {
            j -= 1;
            if (host_port[j] == ':') {
                colon_pos = j;
                break;
            }
        }

        if (colon_pos < host_port.len) {
            parts.host = host_port[0..colon_pos];
            parts.port = parsePort(host_port[colon_pos + 1 ..]) catch parts.default_port;
        } else {
            parts.host = host_port;
            parts.port = parts.default_port;
        }

        if (parts.host.len == 0) return error.InvalidUrl;

        return parts;
    }

    /// Returns true if two addresses match on family, ip, and port.
    pub fn eql(self: *const Address, other: *const Address) bool {
        if (self.family != other.family) return false;
        if (self.port != other.port) return false;
        if (self.family == .ipv4) {
            return std.mem.eql(u8, &self.ip4, &other.ip4);
        }
        return std.mem.eql(u8, &self.ip6, &other.ip6);
    }
};

pub const UrlParts = struct {
    host: []const u8 = "",
    port: u16 = 80,
    path: []const u8 = "/",
    default_port: u16 = 80,
};

fn startsWith(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.mem.eql(u8, haystack[0..needle.len], needle);
}

fn writeDecimalU8(buf: []u8, start: usize, val: u8) usize {
    var pos = start;
    if (val >= 100) {
        buf[pos] = '0' + val / 100;
        pos += 1;
        buf[pos] = '0' + (val / 10) % 10;
        pos += 1;
        buf[pos] = '0' + val % 10;
        pos += 1;
    } else if (val >= 10) {
        buf[pos] = '0' + val / 10;
        pos += 1;
        buf[pos] = '0' + val % 10;
        pos += 1;
    } else {
        buf[pos] = '0' + val;
        pos += 1;
    }
    return pos;
}

fn writeDecimalU16(buf: []u8, start: usize, val: u16) usize {
    var tmp: [5]u8 = undefined;
    var v = val;
    var len: usize = 0;
    if (v == 0) {
        buf[start] = '0';
        return start + 1;
    }
    while (v > 0) {
        tmp[len] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        len += 1;
    }
    var pos = start;
    var i = len;
    while (i > 0) {
        i -= 1;
        buf[pos] = tmp[i];
        pos += 1;
    }
    return pos;
}
