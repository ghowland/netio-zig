# netio-zig Technical Specification

## Overview

netio-zig is a pure-Zig networking library and standalone tool for high-concurrency connection handling. It uses a frame-batched IO model where network operations are collected and flushed at frame boundaries rather than processed asynchronously or through continuations. The library has zero external dependencies and runs on any platform by swapping a thin backend vtable.

## Architecture

```
┌─────────────────────────────────────┐
│         User Application            │
│   (ThreadContext, game loop, etc)   │
├─────────────────────────────────────┤
│    NetIO (net_io.zig)               │
│    Frame loop: collect/flush/ctrl   │
│    Connection table + free list     │
├──────────┬──────────────────────────┤
│ TCP      │  UDP       │  HTTP      │
│ helpers  │  helpers   │  parse/rtr │
├──────────┴──────────┴──────────────┤
│ Connection (connection.zig)         │
│ Per-connection state + ring buffers │
├─────────────────────────────────────┤
│ RingBuffer (ring_buffer.zig)        │
│ Fixed-capacity SPSC byte ring       │
├─────────────────────────────────────┤
│ PlatformBackend (backend.zig)       │
│ Vtable: socket/bind/send/recv/close │
├──────────┬──────────┬───────────────┤
│ POSIX    │ Winsock  │ Stub/Custom  │
│ backend  │ backend  │ backend      │
└──────────┴──────────┴───────────────┘
```

## Frame-Batched IO Model

The library operates on a frame loop. Each frame has three phases that run on the main thread, with worker threads active only during the work phase.

```
Frame N:
  Phase 1: collectInbound()     [main thread]
    - Accept new TCP connections from all listeners
    - Non-blocking recv on all open TCP connections into inbound rings
    - Non-blocking recvfrom on all open UDP connections into inbound rings
    - Check connecting sockets for completion

  Phase 2: Worker threads run   [worker threads]
    - Each worker reads from assigned connection inbound rings
    - Each worker writes to assigned connection outbound rings
    - Workers do not call any NetIO lifecycle functions

  Phase 3: flushOutbound()      [main thread]
    - Non-blocking send from all outbound rings to the platform
    - Close draining connections whose outbound rings are empty

  Phase 4: processControl()     [main thread]
    - Close connections that have not received data within timeout_frames
```

### Thread Safety Contract

The design requires no locks or atomics. Safety is guaranteed by temporal separation.

- `collectInbound`, `flushOutbound`, `processControl`, `listenTcp`, `connectTcp`, `bindUdp`, `requestClose`, `forceClose` run only on the main thread between frames.
- `readInbound`, `writeOutbound`, `peekInbound`, `advanceInbound`, `inboundReadable`, `outboundWritable`, `getConnection` are callable from worker threads during the work phase.
- Each connection index is assigned to exactly one worker per frame. No two workers access the same connection.
- Ring buffers are single-producer single-consumer by this convention. The inbound ring producer is `collectInbound` (main thread) and the consumer is the assigned worker. The outbound ring producer is the assigned worker and the consumer is `flushOutbound` (main thread). These never overlap in time.

## Module Reference

### address.zig

Defines the `Address` struct for IPv4 and IPv6 socket addresses.

- `AddressFamily` enum: `ipv4`, `ipv6`
- `Address` struct fields: `family`, `ip4` (4 bytes), `ip6` (16 bytes), `port`
- `initIp4(a, b, c, d, port)` — construct from octets
- `initLoopback(port)` — 127.0.0.1
- `initAny(port)` — 0.0.0.0
- `parseIp4(text)` — parse dotted-decimal string, returns `error{InvalidAddress}`
- `parsePort(text)` — parse decimal port string, returns `error{InvalidPort}`
- `parseUrl(url)` — parse `http://host:port/path` into `UrlParts`, returns `error{InvalidUrl}`
- `formatBuf(buf)` — write `a.b.c.d:port` into buffer, returns `error{BufferTooSmall}`
- `eql(other)` — compare two addresses

`UrlParts` struct: `host`, `port`, `path`, `default_port`. All slices reference the input string.

### ring_buffer.zig

Generic fixed-capacity single-producer single-consumer byte ring buffer. Parameterized by `comptime capacity: u32` which must be a power of two. Usable capacity is `capacity - 1` bytes.

- `readable()` — bytes available to read
- `writable()` — bytes available to write
- `isEmpty()`, `isFull()`
- `peekContiguous()` — returns a contiguous readable slice (may not cover all readable data if wrapped)
- `writeSlice()` — returns a contiguous writable slice
- `advanceHead(n)` — advance read position
- `advanceTail(n)` — advance write position
- `push(src)` — copy bytes in, returns count written
- `pull(dst)` — copy bytes out, returns count read
- `peekAt(offset)` — peek one byte at offset from head without consuming
- `discard(n)` — drop bytes from read side without copying
- `clear()` — reset to empty

No allocations. No atomics. The power-of-two constraint enables bitmask modulo.

### backend.zig

Defines the platform abstraction layer as a vtable struct.

`PlatformBackend` struct: contains `ptr: *anyopaque` and function pointers for each operation. Convenience methods forward to the function pointers.

Operations:
- `socket(family, sock_type)` — create a socket, returns fd or negative error
- `setNonblocking(fd)` — set non-blocking mode
- `bind(fd, addr)` — bind to address
- `listenOn(fd, backlog)` — start listening
- `accept(listen_fd)` — non-blocking accept, returns `AcceptResult` with fd and remote address
- `connect(fd, addr)` — non-blocking connect, returns 0 (done), 1 (in progress), or negative (error)
- `send(fd, buf)` — non-blocking send, returns `SendResult`
- `recv(fd, buf)` — non-blocking recv, returns `RecvResult`
- `sendTo(fd, buf, dest)` — non-blocking UDP send
- `recvFrom(fd, buf)` — non-blocking UDP recv, returns data and sender address
- `close(fd)` — close socket

`SocketType` enum: `tcp`, `udp`, `raw`

Result structs: `SendResult`, `RecvResult`, `AcceptResult`, `SendToResult`, `RecvFromResult`. Negative `bytes_sent` or `bytes_received` indicates error. Zero indicates would-block.

### connection.zig

Defines per-connection state.

- `ConnectionState` enum: `free`, `connecting`, `open`, `draining`, `closed`
- `ConnectionKind` enum: `tcp`, `udp`, `raw`
- `Connection` struct fields: `fd`, `state`, `kind`, `inbound` (RingBuffer 16384), `outbound` (RingBuffer 16384), `remote` (Address), `local_port`, `last_recv_frame`, `last_send_frame`, `user_data`
- `reset()` — clear all fields to free state
- `canRead()` — true if open or draining
- `canWrite()` — true if open

Each connection occupies approximately 33 KB (two 16 KB ring buffers plus metadata). The connection table holds 1024 connections, totaling approximately 33 MB. This is heap-allocated.

### net_io.zig

The core module. Manages the connection table, free list, listeners, and frame loop.

Constants: `MAX_CONNECTIONS = 1024`, `MAX_LISTENERS = 16`

`NetIO` struct fields: `bk` (PlatformBackend), `connections` array, `free_list` array, `free_count`, `active_count`, `listeners` array, `listener_count`, `frame_counter`, `timeout_frames`, stats counters.

Setup methods:
- `initInPlace(self, bk)` — initialize an already-allocated NetIO in place (avoids stack copy)
- `listenTcp(addr)` — create a TCP listener, returns listener index
- `connectTcp(addr)` — create an outbound TCP connection, returns connection index
- `bindUdp(addr)` — bind a UDP socket, returns connection index

Frame boundary methods (main thread only):
- `collectInbound()` — accept + recv all
- `flushOutbound()` — send all + close drained
- `processControl()` — timeout cleanup

Thread-callable methods:
- `readInbound(conn_idx, dst)` — pull from inbound ring
- `writeOutbound(conn_idx, src)` — push to outbound ring
- `peekInbound(conn_idx)` — peek without consuming
- `advanceInbound(conn_idx, n)` — advance after peek
- `inboundReadable(conn_idx)` — bytes available
- `outboundWritable(conn_idx)` — space available
- `getConnection(conn_idx)` — pointer to connection struct
- `requestClose(conn_idx)` — graceful close (drain first)
- `forceClose(conn_idx)` — immediate close

Stats fields: `total_accepted`, `total_closed`, `total_bytes_in`, `total_bytes_out`.

### protocol.zig

Message framing over ring buffers.

`FrameMode` enum: `length_prefix_u32`, `length_prefix_u16`, `delimiter_lf`, `delimiter_crlf`, `raw`

- `frameReady(ring, mode)` — returns total frame length (including header/delimiter) if a complete frame is in the ring, 0 otherwise
- `writeFrame(ring, mode, payload)` — writes framed message, returns total bytes written or 0 if no space

UDP datagrams use `length_prefix_u16` internally for ring storage.

### http.zig

HTTP/1.1 request parser, response builder, and client request serializer. Zero-copy parsing: all slices reference the input buffer.

`HttpMethod` enum: `GET`, `POST`, `PUT`, `DELETE`, `PATCH`, `HEAD`, `OPTIONS`, `UNKNOWN`

`HttpHeader` struct: `name`, `value` (both slices into the parse buffer)

`HttpRequest` struct: `method`, `method_str`, `path`, `version`, `headers` (fixed array of 64), `header_count`, `body`, `content_length`, `total_len`
- `getHeader(name)` — case-insensitive header lookup

`HttpResponse` struct: `status_code`, `status_text`, `headers` (fixed array of 64), `header_count`, `body`
- `setHeader(name, value)`
- `setStatus(code, text)`

Functions:
- `parseRequest(buf)` — parse request, returns `error{Incomplete, BadRequest}`
- `parseResponse(buf)` — parse response (for client), returns `error{Incomplete, BadResponse}`
- `writeResponse(resp, buf)` — serialize response into buffer, returns bytes written
- `writeRequest(method, path, host, body, buf)` — serialize outbound request, returns bytes written
- `methodToString(method)` — enum to string

### http_router.zig

Method and path dispatch table.

`Router` struct: fixed array of 128 routes, `route_count`, `not_found_handler`

- `addRoute(method, path, handler)` — register a route
- `get(path, handler)`, `post(path, handler)`, `put(path, handler)`, `delete(path, handler)` — convenience
- `setNotFound(handler)` — custom 404 handler
- `dispatch(req, resp)` — match and call handler, generates 405 for wrong method on existing path

Path matching supports exact match and wildcard prefix (`/api/*` matches `/api/anything/here`).

Handler signature: `fn(req: *const HttpRequest, resp: *HttpResponse) void`

### http_client.zig

Outbound HTTP client using the frame-batched model.

`HttpClient` struct: holds a `*NetIO`, manages up to 64 pending requests.

- `init(net)` — create client
- `request(method, addr, host, path, body)` — submit request, returns slot index or -1
- `pollSlot(slot)` — returns bytes available for the response
- `readResponse(slot, buf)` — attempt to parse response, releases slot on success
- `cancel(slot)` — cancel and close connection

Usage pattern: call `request` in frame N. Call `pollSlot` or `readResponse` each subsequent frame until the response arrives. The request is sent on the next `flushOutbound` call.

### tcp.zig

Convenience wrappers for TCP operations over NetIO.

- `listen(net, addr)`, `listenOnPort(net, port)`
- `connect(net, addr)`
- `send(net, conn_idx, data)`, `recv(net, conn_idx, buf)`
- `peek(net, conn_idx)`, `consume(net, conn_idx, n)`
- `frameReady(net, conn_idx, mode)`, `sendFrame(net, conn_idx, mode, payload)`
- `close(net, conn_idx)`, `forceClose(net, conn_idx)`
- `isOpen(net, conn_idx)`, `isConnecting(net, conn_idx)`, `hasData(net, conn_idx)`
- `echoAll(net, conn_idx)` — copy inbound to outbound
- `sendAll(net, conn_idx, data)`, `recvAll(net, conn_idx, buf)`

### udp.zig

Convenience wrappers for UDP operations over NetIO. Datagrams are stored in rings with a 2-byte little-endian length prefix.

- `bind(net, addr)`, `bindOnPort(net, port)`
- `recvDatagram(net, conn_idx, dst)` — read one datagram, returns payload bytes
- `sendDatagram(net, conn_idx, data)` — queue one datagram, returns payload bytes
- `setRemote(net, conn_idx, addr)`, `getRemote(net, conn_idx)`
- `hasDatagram(net, conn_idx)` — check if a complete datagram is available
- `echoAll(net, conn_idx)` — echo all datagrams
- `close(net, conn_idx)`
- `inboundAvailable(net, conn_idx)`

### dns.zig

Minimal DNS resolver that builds and parses DNS packets. Does not perform network operations.

- `buildQuery(hostname, query_id, buf)` — build A record query, returns bytes written
- `buildQueryAAAA(hostname, query_id, buf)` — build AAAA record query
- `parseResponse(buf)` — extract first A or AAAA record, returns `Address` or `error{Malformed, NoRecord, TooShort}`
- `GOOGLE_DNS`, `CLOUDFLARE_DNS` — well-known resolver addresses

### icmp.zig

ICMP echo request/reply and traceroute packet handling. Does not perform network operations.

- `buildEchoRequest(id, seq, payload_size, buf)` — build ICMP echo request with checksum
- `parseEchoReply(buf)` — parse reply from raw IP packet, returns `EchoResult` (seq, id, ttl, payload_len)
- `parseTimeExceeded(buf)` — parse ICMP time exceeded or destination unreachable, returns `TracerouteHop` (hop_num, addr, reached_dest)
- `ttlOptionValue(ttl)` — encode TTL for setsockopt

### backend_posix.zig

POSIX backend implementation using `std.posix` syscalls. Supports Linux and macOS.

All socket operations are non-blocking. Uses `O_NONBLOCK` via `fcntl`. Sets `SO_REUSEADDR` on bind. Uses `MSG_NOSIGNAL` on send. Raw socket support for ICMP with `IPPROTO_ICMP`.

### backend_winsock.zig

Windows Winsock2 backend. Declares extern functions from `ws2_32.dll` with `callconv(.c)`. Calls `WSAStartup` on init. Uses `ioctlsocket(FIONBIO)` for non-blocking mode.

### backend_stub.zig

Loopback backend for testing without OS sockets. Maintains 64 internal ring buffers. `send` writes into the fd's buffer; `recv` reads from it. `accept` always returns -1.

- `inject(fd, data)` — inject data into an fd's buffer from the test harness
- `drain(fd, dst)` — read data from an fd's buffer from the test harness

## Platform Backend Implementation Guide

To support a new platform (a custom OS, embedded system, or bare-metal target), implement the `PlatformBackend` vtable. The implementation requires 11 function pointers:

1. `socket_fn` — allocate a socket descriptor
2. `set_nonblocking_fn` — configure the socket for non-blocking IO
3. `bind_fn` — bind to a local address
4. `listen_fn` — mark a TCP socket as a listener
5. `accept_fn` — accept a pending connection (return fd=-1 if none)
6. `connect_fn` — initiate an outbound connection (return 1 for in-progress)
7. `send_fn` — send bytes (return 0 for would-block)
8. `recv_fn` — receive bytes (return 0 for would-block, negative for closed/error)
9. `sendto_fn` — send a datagram to a specific address
10. `recvfrom_fn` — receive a datagram and the sender's address
11. `close_fn` — release the socket descriptor

All functions must return immediately. Blocking is not permitted. The frame loop polls on each frame.

## Memory Model

- The `NetIO` struct is approximately 33 MB and must be heap-allocated. Use `page_allocator.create(NetIO)` followed by `initInPlace`.
- Ring buffers are embedded in each connection. No separate allocation per connection.
- No allocations occur in the hot path (collectInbound, flushOutbound, processControl, readInbound, writeOutbound).
- The HTTP parser is zero-copy. All slices reference the input buffer.
- The HTTP router uses a fixed array of 128 routes. No allocation on dispatch.
- The DNS module operates on caller-provided buffers.
- The ICMP module operates on caller-provided buffers.

## Standalone Tool

The `netio-tool` executable provides six commands:

| Command | Description | Default Port |
|---------|-------------|-------------|
| `http-server` | HTTP/1.1 server with JSON endpoints | 8080 |
| `http-client` | Send a single HTTP request and print the response | — |
| `tcp-echo` | TCP echo server | 9000 |
| `udp-echo` | UDP echo server | 9001 |
| `ping` | ICMP echo request (requires root/admin) | — |
| `traceroute` | Trace route via ICMP with incrementing TTL (requires root/admin) | — |

### HTTP Server Endpoints

| Method | Path | Response |
|--------|------|----------|
| GET | `/` | `{"service":"netio-zig","version":"0.1","status":"running"}` |
| GET | `/health` | `{"status":"healthy"}` |
| GET/POST | `/echo` | Echoes request body |
| GET/POST/PUT/DELETE | `/api/*` | Echoes the request path |
| * | * | 404 Not Found |

### CLI Options

```
--addr, -a    Bind address (default: 0.0.0.0)
--port, -p    Port number (default: 8080)
--url, -u     URL for http-client
--method, -m  HTTP method (default: GET)
--body, -b    Request body
--count, -c   Number of pings (default: 4)
--ttl, -t     Max TTL for traceroute (default: 30)
--size, -s    Payload size in bytes (default: 56)
```

## Integration Guide

### Adding to an existing Zig project

1. Add to `build.zig.zon`:
```zig
.dependencies = .{
    .netio_zig = .{
        .path = "../netio-zig",
    },
},
```

2. Add to `build.zig`:
```zig
const netio_dep = b.dependency("netio_zig", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("netio", netio_dep.module("netio"));
```

3. Initialize in the application:
```zig
const netio = @import("netio");
var posix_bk = netio.backend_posix.PosixBackend.init();
var net = try std.heap.page_allocator.create(netio.NetIO);
net.initInPlace(posix_bk.platformBackend());
_ = try net.listenTcp(netio.Address.initAny(8080));
```

4. Add frame boundary calls to the main loop:
```zig
// Before thread dispatch
net.collectInbound();

// After thread work completes
net.flushOutbound();
net.processControl();
```

5. Worker threads read and write through connection indices:
```zig
const n = net.readInbound(conn_idx, &buf);
// process
_ = net.writeOutbound(conn_idx, &response);
```

## Build

```
zig build                                    # build library + tool
zig build -Doptimize=ReleaseFast             # optimized build
zig build run -- http-server -p 8080         # run HTTP server
zig build run -- ping 8.8.8.8 -c 4          # ping (requires root)
```

## File Listing

```
netio-zig/
├── build.zig
├── build.zig.zon
├── test.sh
├── docs/
│   └── tech_spec.md
├── src/
│   ├── root.zig
│   ├── address.zig
│   ├── ring_buffer.zig
│   ├── backend.zig
│   ├── backend_posix.zig
│   ├── backend_winsock.zig
│   ├── backend_stub.zig
│   ├── connection.zig
│   ├── net_io.zig
│   ├── protocol.zig
│   ├── http.zig
│   ├── http_router.zig
│   ├── http_client.zig
│   ├── tcp.zig
│   ├── udp.zig
│   ├── dns.zig
│   └── icmp.zig
├── standalone/
│   ├── main.zig
│   └── cli.zig
└── examples/
    └── thread_integration.zig
```

## Known Limitations

1. **UDP echo does not reply per-sender.** The `conn.remote` field is updated to the most recent sender. Multi-client UDP requires per-datagram address storage in the ring buffer (future enhancement).
2. **HTTP parser does not handle chunked transfer encoding.** Only Content-Length based bodies are supported.
3. **HTTP parser does not handle pipelining.** One request per read cycle per connection.
4. **DNS resolver supports A and AAAA records only.** No CNAME chasing, no SRV, no DNSSEC.
5. **No TLS.** The library handles plaintext TCP and UDP only. TLS can be layered above the ring buffers by an external implementation.
6. **No connection-per-datagram address tracking.** UDP connections store one remote address. For protocols requiring per-packet source tracking, the application must extend the framing.
7. **ICMP and traceroute require raw sockets.** On Linux this requires `CAP_NET_RAW` or root. On Windows this requires administrator privileges.
8. **IPv6 parsing is not implemented.** `Address.parseIp4` handles dotted-decimal IPv4 only. IPv6 address parsing is a future addition.
9. **Maximum 1024 concurrent connections.** The connection table is fixed-size. This can be increased by changing `MAX_CONNECTIONS` and accepting the proportional memory increase.
10. **Ring buffer size is 16 KB per direction.** Large HTTP responses or bulk transfers may require increasing `RING_SIZE` in `connection.zig`.
