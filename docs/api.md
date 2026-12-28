# netio-zig API Reference

## Table of Contents

- [address.zig](#addresszig)
- [ring_buffer.zig](#ring_bufferzig)
- [backend.zig](#backendzig)
- [connection.zig](#connectionzig)
- [net_io.zig](#net_iozig)
- [protocol.zig](#protocolzig)
- [http.zig](#httpzig)
- [http_router.zig](#http_routerzig)
- [http_client.zig](#http_clientzig)
- [tcp.zig](#tcpzig)
- [udp.zig](#udpzig)
- [dns.zig](#dnszig)
- [icmp.zig](#icmpzig)
- [backend_posix.zig](#backend_posixzig)
- [backend_winsock.zig](#backend_winsockzig)
- [backend_stub.zig](#backend_stubzig)

---

## address.zig

### AddressFamily

```zig
pub const AddressFamily = enum(i32) {
    ipv4 = 0,
    ipv6 = 1,
};
```

### Address

```zig
pub const Address = struct {
    family: AddressFamily = .ipv4,
    ip4: [4]u8 = .{ 0, 0, 0, 0 },
    ip6: [16]u8 = .{0} ** 16,
    port: u16 = 0,
};
```

#### `initIp4(a: u8, b: u8, c: u8, d: u8, port: u16) Address`

Construct an IPv4 address from four octets and a port number.

```zig
const addr = Address.initIp4(192, 168, 1, 100, 8080);
```

#### `initLoopback(port: u16) Address`

Construct the loopback address 127.0.0.1 with the given port.

```zig
const addr = Address.initLoopback(3000);
```

#### `initAny(port: u16) Address`

Construct the wildcard address 0.0.0.0 with the given port. Used for binding to all interfaces.

```zig
const addr = Address.initAny(8080);
```

#### `parseIp4(text: []const u8) error{InvalidAddress}!Address`

Parse a dotted-decimal IPv4 string. Does not parse a port. Set the port field separately after parsing.

```zig
const addr = try Address.parseIp4("10.0.0.1");
addr.port = 443;
```

Returns `error.InvalidAddress` if the string is not a valid dotted-decimal IPv4 address.

#### `parsePort(text: []const u8) error{InvalidPort}!u16`

Parse a decimal port number string. Valid range is 0 to 65535.

```zig
const port = try Address.parsePort("8080");
```

#### `parseUrl(url: []const u8) error{InvalidUrl}!UrlParts`

Parse a URL into host, port, and path components. Supports the following forms:

- `http://host:port/path`
- `https://host:port/path`
- `host:port/path`
- `host:port`
- `host/path`
- `host`

Default port is 80 for `http://` and 443 for `https://`. Path defaults to `/` when not present. All returned slices reference the input string. No allocations.

```zig
const parts = try Address.parseUrl("http://example.com:9090/api/v1");
// parts.host  = "example.com"
// parts.port  = 9090
// parts.path  = "/api/v1"
```

#### `formatBuf(self: *const Address, buf: []u8) error{BufferTooSmall}![]const u8`

Format the address as `a.b.c.d:port` into the provided buffer. Returns the written slice.

```zig
var buf: [32]u8 = undefined;
const str = try addr.formatBuf(&buf);
// str = "192.168.1.100:8080"
```

#### `eql(self: *const Address, other: *const Address) bool`

Compare two addresses for equality on family, IP, and port.

### UrlParts

```zig
pub const UrlParts = struct {
    host: []const u8 = "",
    port: u16 = 80,
    path: []const u8 = "/",
    default_port: u16 = 80,
};
```

---

## ring_buffer.zig

### RingBuffer

```zig
pub fn RingBuffer(comptime capacity: u32) type
```

Fixed-capacity single-producer single-consumer byte ring buffer. `capacity` must be a power of two. Usable capacity is `capacity - 1` bytes.

#### `readable(self: *const Self) u32`

Returns the number of bytes available to read.

#### `writable(self: *const Self) u32`

Returns the number of bytes available to write.

#### `isEmpty(self: *const Self) bool`

Returns true when no data is available to read.

#### `isFull(self: *const Self) bool`

Returns true when no more data can be written.

#### `peekContiguous(self: *Self) []const u8`

Returns a contiguous slice of readable data starting from the head position. If data wraps around the end of the buffer, this returns only the portion from head to the end. Call `advanceHead` after consuming bytes.

```zig
const data = ring.peekContiguous();
processData(data);
ring.advanceHead(@intCast(data.len));
```

#### `writeSlice(self: *Self) []u8`

Returns a contiguous slice of writable space starting from the tail position. Call `advanceTail` after filling bytes.

```zig
const ws = ring.writeSlice();
const n = fillFromSource(ws);
ring.advanceTail(n);
```

#### `advanceHead(self: *Self, n: u32) void`

Advance the read position by `n` bytes. Call after consuming data from `peekContiguous`.

#### `advanceTail(self: *Self, n: u32) void`

Advance the write position by `n` bytes. Call after writing data into `writeSlice`.

#### `push(self: *Self, src: []const u8) u32`

Copy bytes into the ring buffer. Returns the number of bytes actually written. Handles wrap-around automatically.

```zig
const written = ring.push("hello world");
```

#### `pull(self: *Self, dst: []u8) u32`

Copy bytes out of the ring buffer into `dst`. Returns the number of bytes actually read. Handles wrap-around automatically.

```zig
var buf: [1024]u8 = undefined;
const n = ring.pull(&buf);
```

#### `peekAt(self: *const Self, offset: u32) ?u8`

Peek at a single byte at the given offset from head without consuming. Returns null if offset is beyond readable data.

#### `discard(self: *Self, n: u32) void`

Discard `n` bytes from the read side without copying them anywhere.

#### `clear(self: *Self) void`

Discard all data and reset to empty.

---

## backend.zig

### SocketType

```zig
pub const SocketType = enum(i32) {
    tcp = 0,
    udp = 1,
    raw = 2,
};
```

### SendResult

```zig
pub const SendResult = struct {
    bytes_sent: i32 = 0,
};
```

Values: positive = bytes sent. Zero = would-block. Negative = error.

### RecvResult

```zig
pub const RecvResult = struct {
    bytes_received: i32 = 0,
};
```

Values: positive = bytes received. Zero = would-block. Negative = error or peer closed.

### AcceptResult

```zig
pub const AcceptResult = struct {
    fd: i32 = -1,
    remote: Address = .{},
};
```

`fd` is -1 when no connection is pending.

### SendToResult

```zig
pub const SendToResult = struct {
    bytes_sent: i32 = 0,
};
```

### RecvFromResult

```zig
pub const RecvFromResult = struct {
    bytes_received: i32 = 0,
    remote: Address = .{},
};
```

### PlatformBackend

```zig
pub const PlatformBackend = struct {
    ptr: *anyopaque,
    socket_fn: ...,
    set_nonblocking_fn: ...,
    bind_fn: ...,
    listen_fn: ...,
    accept_fn: ...,
    connect_fn: ...,
    send_fn: ...,
    recv_fn: ...,
    sendto_fn: ...,
    recvfrom_fn: ...,
    close_fn: ...,
};
```

#### `socket(self, family: AddressFamily, sock_type: SocketType) i32`

Create a socket. Returns the file descriptor or a negative error value.

#### `setNonblocking(self, fd: i32) i32`

Set the socket to non-blocking mode. Returns 0 on success, negative on error.

#### `bind(self, fd: i32, addr: Address) i32`

Bind a socket to a local address. Returns 0 on success, negative on error.

#### `listenOn(self, fd: i32, backlog: i32) i32`

Start listening for connections. Returns 0 on success, negative on error.

#### `accept(self, listen_fd: i32) AcceptResult`

Non-blocking accept. Returns `AcceptResult` with `fd = -1` when no connection is waiting.

#### `connect(self, fd: i32, addr: Address) i32`

Non-blocking connect. Returns 0 for immediate connection, 1 for in-progress, negative for error.

#### `send(self, fd: i32, buf: []const u8) SendResult`

Non-blocking send.

#### `recv(self, fd: i32, buf: []u8) RecvResult`

Non-blocking receive.

#### `sendTo(self, fd: i32, buf: []const u8, dest: Address) SendToResult`

Non-blocking UDP send to a specific address.

#### `recvFrom(self, fd: i32, buf: []u8) RecvFromResult`

Non-blocking UDP receive with sender address.

#### `close(self, fd: i32) void`

Close a socket.

---

## connection.zig

### ConnectionState

```zig
pub const ConnectionState = enum(i32) {
    free = 0,
    connecting = 1,
    open = 2,
    draining = 3,
    closed = 4,
};
```

### ConnectionKind

```zig
pub const ConnectionKind = enum(i32) {
    tcp = 0,
    udp = 1,
    raw = 2,
};
```

### Connection

```zig
pub const Connection = struct {
    fd: i32 = -1,
    state: ConnectionState = .free,
    kind: ConnectionKind = .tcp,
    inbound: RingBuffer(16384) = .{},
    outbound: RingBuffer(16384) = .{},
    remote: Address = .{},
    local_port: u16 = 0,
    last_recv_frame: u64 = 0,
    last_send_frame: u64 = 0,
    user_data: u32 = 0,
};
```

#### `reset(self: *Connection) void`

Clear all fields to the free state. Clears both ring buffers.

#### `canRead(self: *const Connection) bool`

Returns true if the connection state is `open` or `draining`.

#### `canWrite(self: *const Connection) bool`

Returns true if the connection state is `open`.

---

## net_io.zig

### Constants

```zig
pub const MAX_CONNECTIONS: u32 = 1024;
pub const MAX_LISTENERS: u32 = 16;
```

### NetIO

The core struct. Must be heap-allocated due to its size (approximately 33 MB).

```zig
pub const NetIO = struct {
    bk: PlatformBackend,
    connections: [MAX_CONNECTIONS]Connection,
    free_list: [MAX_CONNECTIONS]u32,
    free_count: u32,
    active_count: u32,
    listeners: [MAX_LISTENERS]ListenSlot,
    listener_count: u32,
    frame_counter: u64,
    timeout_frames: u64,
    total_accepted: u64,
    total_closed: u64,
    total_bytes_in: u64,
    total_bytes_out: u64,
};
```

#### `initInPlace(self: *NetIO, bk: PlatformBackend) void`

Initialize an already-allocated NetIO struct in place. This avoids creating a 33 MB stack temporary.

```zig
var net = try std.heap.page_allocator.create(NetIO);
net.initInPlace(bk);
```

#### `listenTcp(self: *NetIO, addr: Address) error{BindFailed, TooManyListeners, SocketFailed}!u32`

Create a TCP listener socket bound to `addr`. Returns the listener index. The listener begins accepting connections on the next `collectInbound` call.

```zig
const listener_idx = try net.listenTcp(Address.initAny(8080));
```

#### `connectTcp(self: *NetIO, addr: Address) error{NoFreeSlots, SocketFailed}!u32`

Create an outbound TCP connection to `addr`. Returns the connection index. The connection starts in `.connecting` state and transitions to `.open` when `collectInbound` detects the connect has completed.

```zig
const conn_idx = try net.connectTcp(Address.initIp4(93, 184, 216, 34, 80));
```

#### `bindUdp(self: *NetIO, addr: Address) error{NoFreeSlots, SocketFailed, BindFailed}!u32`

Bind a UDP socket to `addr`. Returns the connection index. The socket is immediately in `.open` state.

```zig
const conn_idx = try net.bindUdp(Address.initAny(9001));
```

#### `collectInbound(self: *NetIO) void`

**Main thread only. Call before dispatching thread work.**

Increments the frame counter. Accepts all pending TCP connections from all listeners. Performs non-blocking recv on all open TCP connections, filling their inbound rings. Performs non-blocking recvfrom on all open UDP connections, filling their inbound rings with length-prefixed datagrams. Checks connecting sockets for completion.

#### `flushOutbound(self: *NetIO) void`

**Main thread only. Call after all thread work is complete.**

Sends all data from outbound rings on all open TCP connections via non-blocking send. Sends all length-prefixed datagrams from outbound rings on all open UDP connections via non-blocking sendto. Closes connections in the `draining` state whose outbound rings are empty.

#### `processControl(self: *NetIO) void`

**Main thread only. Call after flushOutbound.**

Closes connections that have not received data within `timeout_frames` frames.

#### `readInbound(self: *NetIO, conn_idx: u32, dst: []u8) u32`

**Thread-safe during the work phase.**

Pull bytes from the connection's inbound ring into `dst`. Returns the number of bytes read.

#### `peekInbound(self: *NetIO, conn_idx: u32) []const u8`

**Thread-safe during the work phase.**

Returns a contiguous slice of the inbound ring's readable data without consuming it.

#### `advanceInbound(self: *NetIO, conn_idx: u32, n: u32) void`

**Thread-safe during the work phase.**

Advance the inbound ring's read position by `n` bytes after peeking.

#### `writeOutbound(self: *NetIO, conn_idx: u32, src: []const u8) u32`

**Thread-safe during the work phase.**

Push bytes into the connection's outbound ring. Returns the number of bytes written.

#### `requestClose(self: *NetIO, conn_idx: u32) void`

Mark a connection for graceful close. The connection transitions to `draining` state. Remaining outbound data is sent before the socket is closed.

#### `forceClose(self: *NetIO, conn_idx: u32) void`

Immediately close a connection, discarding any unsent outbound data.

#### `getConnection(self: *NetIO, conn_idx: u32) *Connection`

Get a pointer to the connection struct at the given index.

#### `inboundReadable(self: *NetIO, conn_idx: u32) u32`

Returns the number of bytes available to read from the inbound ring.

#### `outboundWritable(self: *NetIO, conn_idx: u32) u32`

Returns the number of bytes that can be written to the outbound ring.

#### `forEachActive(self: *NetIO, ctx: anytype, callback: fn(ctx, u32, *Connection) void) void`

Call the provided function for each connection that is not in the `free` state. The callback receives the caller's context, the connection index, and a pointer to the connection.

---

## protocol.zig

### FrameMode

```zig
pub const FrameMode = enum(i32) {
    length_prefix_u32 = 0,
    delimiter_lf = 1,
    delimiter_crlf = 2,
    raw = 3,
    length_prefix_u16 = 4,
};
```

- `length_prefix_u32` — 4-byte little-endian length header followed by payload.
- `length_prefix_u16` — 2-byte little-endian length header followed by payload. Used internally for UDP datagram boundaries.
- `delimiter_lf` — messages end with `\n`.
- `delimiter_crlf` — messages end with `\r\n`.
- `raw` — no framing, the entire readable region is one message.

#### `frameReady(comptime capacity: u32, ring: *const RingBuffer(capacity), mode: FrameMode) u32`

Check if a complete framed message is available in the ring. Returns the total frame length including header or delimiter. Returns 0 if no complete frame is present.

For `length_prefix_u32`: returns `payload_length + 4`.
For `length_prefix_u16`: returns `payload_length + 2`.
For `delimiter_lf`: returns bytes up to and including `\n`.
For `delimiter_crlf`: returns bytes up to and including `\r\n`.
For `raw`: returns total readable bytes.

#### `writeFrame(comptime capacity: u32, ring: *RingBuffer(capacity), mode: FrameMode, payload: []const u8) u32`

Write a framed message into a ring buffer. Returns total bytes written (header + payload + delimiter) or 0 if the ring does not have enough space.

---

## http.zig

### HttpMethod

```zig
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
```

### HttpHeader

```zig
pub const HttpHeader = struct {
    name: []const u8 = "",
    value: []const u8 = "",
};
```

### HttpRequest

```zig
pub const HttpRequest = struct {
    method: HttpMethod = .UNKNOWN,
    method_str: []const u8 = "",
    path: []const u8 = "",
    version: []const u8 = "",
    headers: [64]HttpHeader,
    header_count: u32 = 0,
    body: []const u8 = "",
    content_length: u32 = 0,
    total_len: u32 = 0,
};
```

`total_len` is the total bytes consumed from the input buffer (headers + body). Use this to know how many bytes to discard from the inbound ring after parsing.

#### `getHeader(self: *const HttpRequest, name: []const u8) ?[]const u8`

Find a header value by name using case-insensitive comparison. Returns null if not found.

```zig
if (req.getHeader("Content-Type")) |ct| {
    // ct = "application/json"
}
```

### HttpResponse

```zig
pub const HttpResponse = struct {
    status_code: u16 = 200,
    status_text: []const u8 = "OK",
    headers: [64]HttpHeader,
    header_count: u32 = 0,
    body: []const u8 = "",
};
```

#### `setHeader(self: *HttpResponse, name: []const u8, value: []const u8) void`

Add a header to the response. Maximum 64 headers. Additional headers beyond 64 are silently dropped.

#### `setStatus(self: *HttpResponse, code: u16, text: []const u8) void`

Set the response status code and text.

```zig
var resp = HttpResponse{};
resp.setStatus(404, "Not Found");
resp.body = "Resource not found";
resp.setHeader("Content-Type", "text/plain");
```

### Functions

#### `parseRequest(buf: []const u8) error{Incomplete, BadRequest}!HttpRequest`

Parse an HTTP/1.1 request from raw bytes. Zero-copy: all slices in the returned struct reference the input buffer. The input buffer must remain valid for the lifetime of the returned struct.

Returns `error.Incomplete` if the full headers or body have not arrived yet.
Returns `error.BadRequest` if the request line or headers are malformed.

```zig
const req = netio.http.parseRequest(buf[0..n]) catch |err| {
    switch (err) {
        error.Incomplete => return, // wait for more data
        error.BadRequest => { /* send 400 */ },
    }
};
```

#### `parseResponse(buf: []const u8) error{Incomplete, BadResponse}!HttpRequest`

Parse an HTTP/1.1 response from raw bytes. Used by the HTTP client. The returned struct reuses `HttpRequest` with the following field mapping:

- `version` — HTTP version string (e.g. "HTTP/1.1")
- `path` — status code as string (e.g. "200")
- `method_str` — status text (e.g. "OK")
- `headers` — response headers
- `body` — response body

#### `writeResponse(resp: *const HttpResponse, buf: []u8) u32`

Serialize an HTTP/1.1 response into the provided buffer. Automatically adds `Content-Length` and `Connection: keep-alive` headers. Returns the number of bytes written, or 0 if the buffer is too small.

```zig
var resp_buf: [4096]u8 = undefined;
const n = netio.http.writeResponse(&resp, &resp_buf);
_ = net.writeOutbound(conn_idx, resp_buf[0..n]);
```

#### `writeRequest(method: HttpMethod, path: []const u8, host: []const u8, body: []const u8, buf: []u8) u32`

Serialize an outbound HTTP/1.1 request into the provided buffer. Adds `Host`, `Content-Length`, and `Connection: close` headers. Returns bytes written.

#### `methodToString(m: HttpMethod) []const u8`

Convert an HttpMethod enum value to its string representation.

---

## http_router.zig

### Router

```zig
pub const Router = struct {
    routes: [128]Route,
    route_count: u32 = 0,
    not_found_handler: HandlerFn,
};
```

Must be heap-allocated if used in functions with limited stack space.

### HandlerFn

```zig
pub const HandlerFn = *const fn (req: *const HttpRequest, resp: *HttpResponse) void;
```

### Route

```zig
pub const Route = struct {
    method: HttpMethod = .GET,
    path: []const u8 = "",
    handler: HandlerFn,
};
```

#### `addRoute(self: *Router, method: HttpMethod, path: []const u8, handler: HandlerFn) i32`

Register a route. Returns the route index, or -1 if the table is full (128 routes maximum).

Path patterns support exact match and wildcard prefix. A pattern ending with `*` matches any path that starts with the prefix before the `*`.

```zig
_ = router.addRoute(.GET, "/api/*", handleApi);
// matches /api/users, /api/items/123, etc.
```

#### `get(self: *Router, path: []const u8, handler: HandlerFn) i32`

Convenience method for `addRoute(.GET, path, handler)`.

#### `post(self: *Router, path: []const u8, handler: HandlerFn) i32`

Convenience method for `addRoute(.POST, path, handler)`.

#### `put(self: *Router, path: []const u8, handler: HandlerFn) i32`

Convenience method for `addRoute(.PUT, path, handler)`.

#### `delete(self: *Router, path: []const u8, handler: HandlerFn) i32`

Convenience method for `addRoute(.DELETE, path, handler)`.

#### `setNotFound(self: *Router, handler: HandlerFn) void`

Set the handler called when no route matches the request path.

#### `dispatch(self: *Router, req: *const HttpRequest, resp: *HttpResponse) void`

Match the request against registered routes and call the matching handler. Routes are checked in registration order. The first match wins.

If the path exists but the method does not match any route for that path, a 405 Method Not Allowed response is generated. If no route matches the path, the `not_found_handler` is called (defaults to 404 Not Found).

---

## http_client.zig

### HttpClient

```zig
pub const HttpClient = struct {
    net: *NetIO,
    pending: [64]PendingRequest,
    pending_count: u32 = 0,
};
```

#### `init(net: *NetIO) HttpClient`

Create an HTTP client attached to a NetIO instance.

```zig
var client = netio.HttpClient.init(net);
```

#### `request(self: *HttpClient, method: HttpMethod, addr: Address, host: []const u8, path: []const u8, body: []const u8) i32`

Submit an outbound HTTP request. Opens a TCP connection to `addr`, serializes the request, and writes it to the outbound ring. The request is sent on the next `flushOutbound` call.

Returns a slot index (0 to 63) for polling, or -1 on error. Maximum 64 concurrent pending requests.

```zig
const slot = client.request(.GET, addr, "example.com", "/api/data", "");
if (slot < 0) { /* error */ }
```

#### `pollSlot(self: *HttpClient, slot: u32) u32`

Returns the number of response bytes available for the given slot. Returns 0 if no data has arrived.

#### `readResponse(self: *HttpClient, slot: u32, buf: []u8) ?HttpRequest`

Attempt to read and parse the response for a pending request. Pulls data from the inbound ring into `buf` and attempts to parse it as an HTTP response.

Returns the parsed response on success and releases the slot. Returns null if the response is not yet complete. The connection is closed after a successful read.

```zig
var resp_buf: [65536]u8 = undefined;
if (client.readResponse(slot_u, &resp_buf)) |resp| {
    // resp.path = status code, resp.method_str = status text
    // resp.body = response body
}
```

#### `cancel(self: *HttpClient, slot: u32) void`

Cancel a pending request and force-close its connection.

---

## tcp.zig

All functions take a `*NetIO` as the first parameter.

#### `listen(net: *NetIO, addr: Address) !u32`

Start a TCP listener. Returns the listener index.

#### `listenOnPort(net: *NetIO, port: u16) !u32`

Start a TCP listener on 0.0.0.0 at the given port.

#### `connect(net: *NetIO, addr: Address) !u32`

Open an outbound TCP connection. Returns the connection index.

#### `send(net: *NetIO, conn_idx: u32, data: []const u8) u32`

Write data to the outbound ring. Returns bytes written. Data is not sent until `flushOutbound`.

#### `recv(net: *NetIO, conn_idx: u32, buf: []u8) u32`

Read data from the inbound ring. Returns bytes read.

#### `peek(net: *NetIO, conn_idx: u32) []const u8`

Peek at inbound data without consuming.

#### `consume(net: *NetIO, conn_idx: u32, n: u32) void`

Consume bytes from the inbound ring after peeking.

#### `frameReady(net: *NetIO, conn_idx: u32, mode: FrameMode) u32`

Check if a complete framed message is available. Returns frame length or 0.

#### `sendFrame(net: *NetIO, conn_idx: u32, mode: FrameMode, payload: []const u8) u32`

Write a framed message to the outbound ring. Returns total bytes written or 0.

#### `close(net: *NetIO, conn_idx: u32) void`

Request a graceful close. Outbound data drains first.

#### `forceClose(net: *NetIO, conn_idx: u32) void`

Immediately close, discarding unsent data.

#### `isOpen(net: *NetIO, conn_idx: u32) bool`

Returns true if the connection state is `.open`.

#### `isConnecting(net: *NetIO, conn_idx: u32) bool`

Returns true if the connection state is `.connecting`.

#### `hasData(net: *NetIO, conn_idx: u32) bool`

Returns true if the inbound ring has data to read.

#### `echoAll(net: *NetIO, conn_idx: u32) u32`

Copy all inbound data to the outbound ring. Returns total bytes echoed. Used for echo server implementations.

#### `sendAll(net: *NetIO, conn_idx: u32, data: []const u8) u32`

Write the entire buffer to the outbound ring. Returns bytes written.

#### `recvAll(net: *NetIO, conn_idx: u32, buf: []u8) u32`

Read from the inbound ring into the buffer. Returns bytes read.

---

## udp.zig

UDP datagrams are stored in ring buffers with a 2-byte little-endian length prefix per datagram: `[u16 length][payload bytes]`.

All functions take a `*NetIO` as the first parameter.

#### `bind(net: *NetIO, addr: Address) !u32`

Bind a UDP socket to the given address. Returns the connection index.

#### `bindOnPort(net: *NetIO, port: u16) !u32`

Bind a UDP socket on 0.0.0.0 at the given port.

#### `recvDatagram(net: *NetIO, conn_idx: u32, dst: []u8) u32`

Read one datagram from the inbound ring. Skips the 2-byte length header. Returns the number of payload bytes copied into `dst`, or 0 if no complete datagram is available. If `dst` is smaller than the datagram, the remainder is discarded.

```zig
var buf: [65536]u8 = undefined;
const n = netio.udp.recvDatagram(net, conn_idx, &buf);
if (n > 0) {
    // buf[0..n] contains the datagram payload
}
```

#### `sendDatagram(net: *NetIO, conn_idx: u32, data: []const u8) u32`

Queue one datagram for sending on the next `flushOutbound`. Writes the 2-byte length header followed by the payload to the outbound ring. The datagram is sent to `connection.remote`. Returns the payload size or 0 if the ring is full. Maximum datagram size is 65535 bytes.

#### `setRemote(net: *NetIO, conn_idx: u32, addr: Address) void`

Set the destination address for outbound datagrams on this connection.

#### `getRemote(net: *NetIO, conn_idx: u32) Address`

Get the current remote address for this connection.

#### `hasDatagram(net: *NetIO, conn_idx: u32) bool`

Returns true if at least one complete datagram is available to read.

#### `inboundAvailable(net: *NetIO, conn_idx: u32) u32`

Returns the number of raw bytes in the inbound ring (including length headers).

#### `echoAll(net: *NetIO, conn_idx: u32) u32`

Read all available datagrams and queue them for echo. Returns total payload bytes echoed.

#### `close(net: *NetIO, conn_idx: u32) void`

Close the UDP socket immediately.

---

## dns.zig

Builds and parses DNS packets. Does not perform network operations. The caller sends the query over UDP to a DNS server and passes the response to `parseResponse`.

### Constants

```zig
pub const GOOGLE_DNS = Address.initIp4(8, 8, 8, 8, 53);
pub const CLOUDFLARE_DNS = Address.initIp4(1, 1, 1, 1, 53);
```

### RecordType

```zig
pub const RecordType = enum(u16) {
    A = 1,
    AAAA = 28,
    CNAME = 5,
};
```

#### `buildQuery(hostname: []const u8, query_id: u16, buf: []u8) u32`

Build a DNS query packet for an A record (IPv4). The `query_id` is used to match responses. `buf` must be at least 512 bytes. Returns bytes written or 0 on error.

```zig
var query: [512]u8 = undefined;
const n = netio.dns.buildQuery("example.com", 0x1234, &query);
// send query[0..n] to a DNS server on UDP port 53
```

#### `buildQueryAAAA(hostname: []const u8, query_id: u16, buf: []u8) u32`

Build a DNS query for an AAAA record (IPv6). Same interface as `buildQuery`.

#### `parseResponse(buf: []const u8) error{Malformed, NoRecord, TooShort}!Address`

Parse a DNS response packet and extract the first A or AAAA record. Returns the resolved address with port set to 0. The caller must set the port.

```zig
const addr = try netio.dns.parseResponse(resp_buf[0..n]);
addr.port = 80;
```

---

## icmp.zig

Builds and parses ICMP packets. Does not perform network operations. The caller sends packets through a raw socket.

### Constants

```zig
pub const ICMP_ECHO_REPLY: u8 = 0;
pub const ICMP_ECHO_REQUEST: u8 = 8;
pub const ICMP_TIME_EXCEEDED: u8 = 11;
pub const ICMP_DEST_UNREACHABLE: u8 = 3;
```

### EchoResult

```zig
pub const EchoResult = struct {
    seq: u16 = 0,
    id: u16 = 0,
    ttl: u8 = 0,
    payload_len: u32 = 0,
};
```

### TracerouteHop

```zig
pub const TracerouteHop = struct {
    hop_num: u8 = 0,
    addr: Address = .{},
    reached_dest: bool = false,
};
```

#### `buildEchoRequest(id: u16, seq: u16, payload_size: u32, buf: []u8) u32`

Build an ICMP echo request packet with a computed checksum. The payload is filled with incrementing byte values. Returns total bytes written (8 + payload_size) or 0 if the buffer is too small.

```zig
var pkt: [1024]u8 = undefined;
const n = netio.icmp.buildEchoRequest(0xABCD, 0, 56, &pkt);
// send pkt[0..n] via raw socket
```

#### `parseEchoReply(buf: []const u8) error{TooShort, NotEchoReply, BadChecksum}!EchoResult`

Parse an ICMP echo reply from a raw IP packet. The IP header is expected at the start of `buf` (typically 20 bytes). Extracts the TTL from the IP header.

Returns `error.NotEchoReply` if the ICMP type is not echo reply.

#### `parseTimeExceeded(buf: []const u8) error{TooShort, NotTimeExceeded}!TracerouteHop`

Parse an ICMP Time Exceeded or Destination Unreachable message. Extracts the source IP address from the outer IP header. Sets `reached_dest = true` for echo reply and destination unreachable messages.

#### `ttlOptionValue(ttl: u8) i32`

Convert a TTL value to the i32 format used by `IP_TTL` socket option.

---

## backend_posix.zig

### PosixBackend

```zig
pub const PosixBackend = struct {
    _pad: u8 = 0,
};
```

#### `init() PosixBackend`

Create a POSIX backend instance.

#### `platformBackend(self: *PosixBackend) PlatformBackend`

Get the vtable for use with `NetIO.initInPlace`.

```zig
var posix_bk = netio.backend_posix.PosixBackend.init();
net.initInPlace(posix_bk.platformBackend());
```

Supports Linux and macOS. Uses `std.posix` syscalls. All sockets are set non-blocking via `O_NONBLOCK`. Sets `SO_REUSEADDR` on bind. Uses `MSG_NOSIGNAL` on send. Raw socket protocol is `IPPROTO_ICMP`.

---

## backend_winsock.zig

### WinsockBackend

```zig
pub const WinsockBackend = struct {
    initialized: bool = false,
};
```

#### `init() WinsockBackend`

Create a Winsock backend instance. Calls `WSAStartup` to initialize Winsock 2.2.

#### `platformBackend(self: *WinsockBackend) PlatformBackend`

Get the vtable for use with `NetIO.initInPlace`.

```zig
var winsock_bk = netio.backend_winsock.WinsockBackend.init();
net.initInPlace(winsock_bk.platformBackend());
```

Links against `ws2_32.dll`. Uses `ioctlsocket(FIONBIO)` for non-blocking mode.

---

## backend_stub.zig

### StubBackend

```zig
pub const StubBackend = struct {
    buffers: [64]RingBuffer(16384),
    fd_active: [64]bool,
    next_fd: i32 = 0,
};
```

A loopback backend for testing without OS sockets. Each fd has an internal ring buffer. `send` writes into the fd's buffer; `recv` reads from it. `accept` always returns `fd = -1`.

#### `init() StubBackend`

Create a stub backend instance.

#### `platformBackend(self: *StubBackend) PlatformBackend`

Get the vtable for use with `NetIO.initInPlace`.

#### `inject(self: *StubBackend, fd: i32, data: []const u8) u32`

Inject data into an fd's internal buffer from the test harness. Simulates incoming network data. Returns bytes written.

```zig
_ = stub.inject(fd, "HTTP/1.1 200 OK\r\n\r\n");
```

#### `drain(self: *StubBackend, fd: i32, dst: []u8) u32`

Read data that was sent to an fd. Used to verify outbound data in tests. Returns bytes read.

```zig
var buf: [1024]u8 = undefined;
const n = stub.drain(fd, &buf);
// buf[0..n] contains what the application sent
```
