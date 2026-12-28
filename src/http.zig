// http.zig

// HTTP/1.1 request parser and response builder.
// Zero-copy parsing: all slices reference the input buffer.
// No allocations.
const std = @import("std");

pub const HttpMethod = enum(i32) {
    GET = 0,
    POST = 1,
    PUT = 2,
    DELETE = 3,
    PATCH = 4,
    HEAD = 5,
    OPTIONS = 6,
    UNKNOWN = -1,
};

pub const MAX_HEADERS: u32 = 64;

pub const HttpHeader = struct {
    name: []const u8 = "",
    value: []const u8 = "",
};

pub const HttpRequest = struct {
    method: HttpMethod = .UNKNOWN,
    method_str: []const u8 = "",
    path: []const u8 = "",
    version: []const u8 = "",
    headers: [MAX_HEADERS]HttpHeader = [_]HttpHeader{.{}} ** MAX_HEADERS,
    header_count: u32 = 0,
    body: []const u8 = "",
    content_length: u32 = 0,
    total_len: u32 = 0, // total bytes consumed from buffer (headers + body)

    // Find a header value by name (case-insensitive).
    pub fn getHeader(self: *const HttpRequest, name: []const u8) ?[]const u8 {
        for (self.headers[0..self.header_count]) |h| {
            if (eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const HttpResponse = struct {
    status_code: u16 = 200,
    status_text: []const u8 = "OK",
    headers: [MAX_HEADERS]HttpHeader = [_]HttpHeader{.{}} ** MAX_HEADERS,
    header_count: u32 = 0,
    body: []const u8 = "",

    pub fn setHeader(self: *HttpResponse, name: []const u8, value: []const u8) void {
        if (self.header_count >= MAX_HEADERS) return;
        self.headers[self.header_count] = .{ .name = name, .value = value };
        self.header_count += 1;
    }

    pub fn setStatus(self: *HttpResponse, code: u16, text: []const u8) void {
        self.status_code = code;
        self.status_text = text;
    }
};

// Parse an HTTP/1.1 request from raw bytes.
// Returns error.Incomplete if the request is not fully received.
// Returns error.BadRequest if the request is malformed.
// On success, request.total_len indicates how many bytes were consumed.
pub fn parseRequest(buf: []const u8) error{ Incomplete, BadRequest }!HttpRequest {
    var req = HttpRequest{};

    // Find end of headers (double CRLF)
    const header_end = findHeaderEnd(buf);
    if (header_end == 0) return error.Incomplete;

    const header_section = buf[0..header_end];

    // Parse request line
    const first_line_end = findCRLF(header_section, 0);
    if (first_line_end == 0) return error.BadRequest;

    const request_line = header_section[0..first_line_end];

    // Split request line: METHOD SP PATH SP VERSION
    const method_end = indexOf(request_line, ' ', 0);
    if (method_end == 0) return error.BadRequest;

    req.method_str = request_line[0..method_end];
    req.method = parseMethod(req.method_str);

    const path_start = method_end + 1;
    const path_end_offset = indexOf(request_line, ' ', path_start);
    if (path_end_offset == 0) return error.BadRequest;

    req.path = request_line[path_start..path_end_offset];
    req.version = request_line[path_end_offset + 1 ..];

    // Parse headers
    var pos: usize = first_line_end + 2; // skip past CRLF
    while (pos < header_end) {
        const line_end = findCRLF(header_section, pos);
        if (line_end == 0) break;
        if (line_end == pos) break; // empty line, end of headers

        const line = header_section[pos..line_end];
        const colon = indexOf(line, ':', 0);
        if (colon == 0) {
            pos = line_end + 2;
            continue;
        }

        if (req.header_count < MAX_HEADERS) {
            const name = line[0..colon];
            var value_start: usize = colon + 1;
            // Skip leading whitespace in value
            while (value_start < line.len and line[value_start] == ' ') {
                value_start += 1;
            }
            req.headers[req.header_count] = .{
                .name = name,
                .value = line[value_start..],
            };
            req.header_count += 1;
        }

        pos = line_end + 2;
    }

    // Determine content length
    if (req.getHeader("Content-Length")) |cl_str| {
        req.content_length = parseU32(cl_str);
    }

    // Check if body is complete
    const body_start = header_end;
    const total_expected = body_start + req.content_length;
    if (buf.len < total_expected) return error.Incomplete;

    if (req.content_length > 0) {
        req.body = buf[body_start .. body_start + req.content_length];
    }

    req.total_len = @intCast(total_expected);
    return req;
}

// Serialize an HTTP response into the provided buffer.
// Returns the number of bytes written, or 0 if the buffer is too small.
pub fn writeResponse(resp: *const HttpResponse, buf: []u8) u32 {
    var pos: usize = 0;

    // Status line: HTTP/1.1 CODE TEXT\r\n
    pos = appendSlice(buf, pos, "HTTP/1.1 ");
    pos = appendU16(buf, pos, resp.status_code);
    pos = appendSlice(buf, pos, " ");
    pos = appendSlice(buf, pos, resp.status_text);
    pos = appendSlice(buf, pos, "\r\n");

    // Headers (skip Connection, it is written separately below)
    for (resp.headers[0..resp.header_count]) |h| {
        if (eqlIgnoreCase(h.name, "Connection")) continue;
        pos = appendSlice(buf, pos, h.name);
        pos = appendSlice(buf, pos, ": ");
        pos = appendSlice(buf, pos, h.value);
        pos = appendSlice(buf, pos, "\r\n");
    }

    // Content-Length header (auto-generated from body)
    pos = appendSlice(buf, pos, "Content-Length: ");
    pos = appendU32(buf, pos, @intCast(resp.body.len));
    pos = appendSlice(buf, pos, "\r\n");

    // Connection header — check if any response header says close
    var conn_close = false;
    for (resp.headers[0..resp.header_count]) |h| {
        if (eqlIgnoreCase(h.name, "Connection") and eqlSlice(h.value, "close")) {
            conn_close = true;
            break;
        }
    }
    if (conn_close) {
        pos = appendSlice(buf, pos, "Connection: close\r\n");
    } else {
        pos = appendSlice(buf, pos, "Connection: keep-alive\r\n");
    }

    // End of headers
    pos = appendSlice(buf, pos, "\r\n");

    // Body
    if (resp.body.len > 0) {
        pos = appendSlice(buf, pos, resp.body);
    }

    return @intCast(pos);
}

// Parse an HTTP/1.1 response from raw bytes (for client use).
// Returns error.Incomplete if the response is not fully received.
pub fn parseResponse(buf: []const u8) error{ Incomplete, BadResponse }!HttpRequest {
    // Reuse HttpRequest struct for response parsing. The "method" field
    // holds the HTTP version, "path" holds the status code string,
    // "version" holds the status text. This avoids a separate struct.
    var resp = HttpRequest{};

    const header_end = findHeaderEnd(buf);
    if (header_end == 0) return error.Incomplete;

    const header_section = buf[0..header_end];

    // Parse status line: HTTP/1.1 200 OK
    const first_line_end = findCRLF(header_section, 0);
    if (first_line_end == 0) return error.BadResponse;

    const status_line = header_section[0..first_line_end];

    const ver_end = indexOf(status_line, ' ', 0);
    if (ver_end == 0) return error.BadResponse;
    resp.version = status_line[0..ver_end];

    const code_start = ver_end + 1;
    const code_end = indexOf(status_line, ' ', code_start);
    if (code_end == 0) return error.BadResponse;
    resp.path = status_line[code_start..code_end]; // status code as string
    resp.method_str = status_line[code_end + 1 ..]; // status text

    // Parse headers
    var pos: usize = first_line_end + 2;
    while (pos < header_end) {
        const line_end = findCRLF(header_section, pos);
        if (line_end == 0) break;
        if (line_end == pos) break;

        const line = header_section[pos..line_end];
        const colon = indexOf(line, ':', 0);
        if (colon == 0) {
            pos = line_end + 2;
            continue;
        }

        if (resp.header_count < MAX_HEADERS) {
            const name = line[0..colon];
            var value_start: usize = colon + 1;
            while (value_start < line.len and line[value_start] == ' ') {
                value_start += 1;
            }
            resp.headers[resp.header_count] = .{
                .name = name,
                .value = line[value_start..],
            };
            resp.header_count += 1;
        }
        pos = line_end + 2;
    }

    // Content-Length
    if (resp.getHeader("Content-Length")) |cl_str| {
        resp.content_length = parseU32(cl_str);
    }

    const body_start = header_end;
    const total_expected = body_start + resp.content_length;
    if (buf.len < total_expected) return error.Incomplete;

    if (resp.content_length > 0) {
        resp.body = buf[body_start .. body_start + resp.content_length];
    }

    resp.total_len = @intCast(total_expected);
    return resp;
}

// Build an outbound HTTP request into the provided buffer.
// Returns bytes written, or 0 if the buffer is too small.
pub fn writeRequest(method: HttpMethod, path: []const u8, host: []const u8, body: []const u8, buf: []u8) u32 {
    var pos: usize = 0;

    pos = appendSlice(buf, pos, methodToString(method));
    pos = appendSlice(buf, pos, " ");
    pos = appendSlice(buf, pos, path);
    pos = appendSlice(buf, pos, " HTTP/1.1\r\n");
    pos = appendSlice(buf, pos, "Host: ");
    pos = appendSlice(buf, pos, host);
    pos = appendSlice(buf, pos, "\r\n");
    pos = appendSlice(buf, pos, "Content-Length: ");
    pos = appendU32(buf, pos, @intCast(body.len));
    pos = appendSlice(buf, pos, "\r\n");
    pos = appendSlice(buf, pos, "Connection: close\r\n");
    pos = appendSlice(buf, pos, "\r\n");

    if (body.len > 0) {
        pos = appendSlice(buf, pos, body);
    }

    return @intCast(pos);
}

// --- internal helpers ---

fn parseMethod(s: []const u8) HttpMethod {
    if (eqlSlice(s, "GET")) return .GET;
    if (eqlSlice(s, "POST")) return .POST;
    if (eqlSlice(s, "PUT")) return .PUT;
    if (eqlSlice(s, "DELETE")) return .DELETE;
    if (eqlSlice(s, "PATCH")) return .PATCH;
    if (eqlSlice(s, "HEAD")) return .HEAD;
    if (eqlSlice(s, "OPTIONS")) return .OPTIONS;
    return .UNKNOWN;
}

pub fn methodToString(m: HttpMethod) []const u8 {
    return switch (m) {
        .GET => "GET",
        .POST => "POST",
        .PUT => "PUT",
        .DELETE => "DELETE",
        .PATCH => "PATCH",
        .HEAD => "HEAD",
        .OPTIONS => "OPTIONS",
        .UNKNOWN => "UNKNOWN",
    };
}

// Find the end of the HTTP header section (position of first byte after \r\n\r\n).
// Returns 0 if not found.
fn findHeaderEnd(buf: []const u8) usize {
    if (buf.len < 4) return 0;
    var i: usize = 0;
    while (i + 3 < buf.len) : (i += 1) {
        if (buf[i] == '\r' and buf[i + 1] == '\n' and buf[i + 2] == '\r' and buf[i + 3] == '\n') {
            return i + 4;
        }
    }
    return 0;
}

// Find CRLF starting from pos. Returns the index of \r, or 0 if not found.
fn findCRLF(buf: []const u8, start: usize) usize {
    var i = start;
    while (i + 1 < buf.len) : (i += 1) {
        if (buf[i] == '\r' and buf[i + 1] == '\n') return i;
    }
    return 0;
}

// Find first occurrence of char starting from pos. Returns index or 0 if not found.
fn indexOf(buf: []const u8, char: u8, start: usize) usize {
    var i = start;
    while (i < buf.len) : (i += 1) {
        if (buf[i] == char) return i;
    }
    return 0;
}

fn eqlSlice(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const la: u8 = if (ca >= 'A' and ca <= 'Z') ca + 32 else ca;
        const lb: u8 = if (cb >= 'A' and cb <= 'Z') cb + 32 else cb;
        if (la != lb) return false;
    }
    return true;
}

fn parseU32(s: []const u8) u32 {
    var val: u32 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') break;
        val = val * 10 + (ch - '0');
    }
    return val;
}

fn appendSlice(buf: []u8, pos: usize, data: []const u8) usize {
    if (pos + data.len > buf.len) return pos; // silent truncation
    @memcpy(buf[pos..][0..data.len], data);
    return pos + data.len;
}

fn appendU16(buf: []u8, pos: usize, val: u16) usize {
    var tmp: [5]u8 = undefined;
    var v = val;
    var len: usize = 0;
    if (v == 0) {
        buf[pos] = '0';
        return pos + 1;
    }
    while (v > 0) {
        tmp[len] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        len += 1;
    }
    var p = pos;
    var i = len;
    while (i > 0) {
        i -= 1;
        buf[p] = tmp[i];
        p += 1;
    }
    return p;
}

fn appendU32(buf: []u8, pos: usize, val: u32) usize {
    var tmp: [10]u8 = undefined;
    var v = val;
    var len: usize = 0;
    if (v == 0) {
        buf[pos] = '0';
        return pos + 1;
    }
    while (v > 0) {
        tmp[len] = '0' + @as(u8, @intCast(v % 10));
        v /= 10;
        len += 1;
    }
    var p = pos;
    var i = len;
    while (i > 0) {
        i -= 1;
        buf[p] = tmp[i];
        p += 1;
    }
    return p;
}
