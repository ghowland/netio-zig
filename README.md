# netio-zig

A pure-Zig networking library and standalone tool for high-concurrency connection handling. Uses a frame-batched IO model with zero external dependencies. Runs on Linux, Windows, macOS, or any custom OS by swapping a thin backend vtable.

## Status

**v0.1 — Working**

| Feature | Status |
|---------|--------|
| TCP listen/accept/connect | ✓ |
| TCP send/recv via ring buffers | ✓ |
| UDP bind/sendto/recvfrom | ✓ |
| HTTP/1.1 request parser | ✓ |
| HTTP/1.1 response builder | ✓ |
| HTTP route dispatch | ✓ |
| HTTP client (outbound requests) | ✓ |
| DNS resolver (A/AAAA) | ✓ |
| ICMP ping | ✓ |
| Traceroute | ✓ |
| POSIX backend (Linux/macOS) | ✓ |
| Winsock backend (Windows) | ✓ |
| Stub backend (testing) | ✓ |
| Frame-batched thread safety | ✓ |
| TLS | Not implemented |
| HTTP chunked transfer | Not implemented |
| HTTP pipelining | Not implemented |
| IPv6 address parsing | Not implemented |

## Why

Most networking libraries depend on OS-specific async primitives (epoll, io_uring, kqueue, IOCP) or language runtime features (goroutines, async/await, coroutines). This creates tight coupling to one platform.

netio-zig takes a different approach. The entire networking stack is pure Zig. The only platform-specific code is a vtable with 11 function pointers (socket, bind, send, recv, etc). Everything else — connection management, ring buffers, HTTP parsing, protocol framing, DNS, ICMP — runs the same everywhere.

The library uses a frame-batched model instead of async or callbacks. Network data is collected at the start of each frame, workers process it, and results are flushed at the end. This fits naturally into game loops, DSP pipelines, and any system that processes work in discrete frames.

## How It Works

```
Frame N:
  1. net.collectInbound()     ← main thread: accept + recv all
  2. Workers run              ← threads read inbound, write outbound
  3. net.flushOutbound()      ← main thread: send all
  4. net.processControl()     ← main thread: timeout + cleanup
```

No locks, no atomics, no async. Thread safety comes from temporal separation: the main thread and workers never access the same ring buffer at the same time.

## Quick Start

### Build

Requires Zig 0.15.1.

```bash
zig build
zig build -Doptimize=ReleaseFast
```

### Run the standalone tool

```bash
# HTTP server
zig build run -- http-server -p 8080

# HTTP client
zig build run -- http-client -u http://127.0.0.1:8080/health

# TCP echo server
zig build run -- tcp-echo -p 9000

# UDP echo server
zig build run -- udp-echo -p 9001

# Ping (requires root/admin)
sudo zig build run -- ping 8.8.8.8 -c 4

# Traceroute (requires root/admin)
sudo zig build run -- traceroute 8.8.8.8
```

### Use as a library

Add to `build.zig.zon`:

```zig
.dependencies = .{
    .netio_zig = .{
        .path = "../netio-zig",
    },
},
```

Add to `build.zig`:

```zig
const netio_dep = b.dependency("netio_zig", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("netio", netio_dep.module("netio"));
```

Use in your code:

```zig
const std = @import("std");
const netio = @import("netio");

// Create backend and NetIO (heap-allocated, ~33 MB)
var posix_bk = netio.backend_posix.PosixBackend.init();
var net = try std.heap.page_allocator.create(netio.NetIO);
net.initInPlace(posix_bk.platformBackend());

// Start listening
_ = try net.listenTcp(netio.Address.initAny(8080));

// Frame loop
while (running) {
    net.collectInbound();

    // Process connections
    for (&net.connections, 0..) |*conn, i| {
        if (conn.state != .open) continue;
        const idx: u32 = @intCast(i);

        var buf: [4096]u8 = undefined;
        const n = net.readInbound(idx, &buf);
        if (n > 0) {
            // Handle data, write response
            _ = net.writeOutbound(idx, buf[0..n]);
        }
    }

    net.flushOutbound();
    net.processControl();
}
```

## Architecture

```
┌─────────────────────────────────────┐
│         Your Application            │
├─────────────────────────────────────┤
│  tcp.zig  │  udp.zig  │  http.zig  │
│  helpers  │  helpers  │  parse/rtr │
├───────────┴───────────┴────────────┤
│           net_io.zig                │
│   Frame loop, connection table      │
├─────────────────────────────────────┤
│         connection.zig              │
│   State + RingBuffer per conn       │
├─────────────────────────────────────┤
│         backend.zig (vtable)        │
├──────────┬──────────┬───────────────┤
│  POSIX   │ Winsock  │  Your OS     │
└──────────┴──────────┴───────────────┘
```

## Custom Backend

To run on a custom OS or bare-metal platform, implement the `PlatformBackend` vtable. You need 11 non-blocking functions:

```zig
const my_backend = netio.PlatformBackend{
    .ptr = @ptrCast(&my_state),
    .socket_fn = mySocket,
    .set_nonblocking_fn = mySetNonblocking,
    .bind_fn = myBind,
    .listen_fn = myListen,
    .accept_fn = myAccept,
    .connect_fn = myConnect,
    .send_fn = mySend,
    .recv_fn = myRecv,
    .sendto_fn = mySendTo,
    .recvfrom_fn = myRecvFrom,
    .close_fn = myClose,
};

var net = try allocator.create(netio.NetIO);
net.initInPlace(my_backend);
```

All functions must return immediately. The frame loop polls each frame.

## Thread Integration

netio-zig is designed to plug into existing thread orchestrators. The thread safety contract:

**Main thread only** (between frames):
- `collectInbound()`, `flushOutbound()`, `processControl()`
- `listenTcp()`, `connectTcp()`, `bindUdp()`
- `requestClose()`, `forceClose()`

**Worker threads** (during frame work):
- `readInbound()`, `writeOutbound()`
- `peekInbound()`, `advanceInbound()`
- `inboundReadable()`, `outboundWritable()`
- `getConnection()`

Each connection is assigned to exactly one worker per frame. No two workers access the same connection. See [examples/thread_integration.zig](examples/thread_integration.zig) for the full pattern.

## Testing

Run the test script (requires the HTTP server to not already be running on port 8080):

```bash
bash test.sh
```

The script starts all servers, tests each endpoint, and cleans up. Expected output:

```
=== Starting HTTP Server ===
HTTP server listening on port 8080
=== HTTP Server Tests ===
{"service":"netio-zig","version":"0.1","status":"running"}
{"status":"healthy"}
hello netio
/api/users
/api/items
/api/sessions
Not Found
=== TCP Echo Test ===
TCP echo server listening on port 9000
Sent: hello tcp
Recv: hello tcp
=== UDP Echo Test ===
UDP echo server listening on port 9001
Sent: hello udp
Recv: hello udp
=== HTTP Client Test ===
GET http://<ip>:8080/health
HTTP 200 OK
{"status":"healthy"}
=== Concurrent Burst ===
(20x) {"status":"healthy"}
=== All Tests Passed ===
```

### Benchmark Results

Single-threaded HTTP server on WSL2 (Windows 11, Zig 0.15.1 Debug build):

| Stage | Concurrent | Requests | RPS | p50 | p95 | p99 | Failed | Server |
|-------|-----------|----------|------|------|------|------|--------|--------|
| Warmup | 10 | 1,000 | 706 | 14ms | 17ms | 23ms | 0 | Alive |
| Light | 50 | 5,000 | 2,000 | 24ms | 35ms | 39ms | 2 | Alive |
| Moderate | 100 | 10,000 | 2,858 | 34ms | 42ms | 48ms | 5 | Alive |
| Heavy | 250 | 25,000 | 3,327 | 65ms | 81ms | 90ms | 6 | Alive |
| Stress | 500 | 50,000 | 3,340 | 111ms | 161ms | 1,994ms | 20 | Alive |

The server is single-threaded with a 100us poll loop. All failures are TCP-level `Length` errors (0.01-0.04% rate) where the client receives a truncated response due to connection recycling under load. The server itself produces correct responses for every request. These failures decrease with a ReleaseFast build and native (non-WSL) execution.

The server never crashed, stalled, or became unresponsive across all stages. The connection table, ring buffers, and frame loop handled sustained load without memory growth.

### Load testing

With the HTTP server running:

```bash
# wrk
wrk -t4 -c1000 -d30s http://localhost:8080/

# Apache Bench
ab -n 100000 -c 500 http://localhost:8080/health

# Keepalive
ab -n 100000 -c 200 -k http://localhost:8080/
```

## Documentation

- [Technical Specification](docs/tech_spec.md) — architecture, module design, memory model, thread safety contract
- [API Reference](docs/api.md) — complete function and type documentation for every module

## Project Structure

```
netio-zig/
├── build.zig              Build configuration
├── build.zig.zon          Package metadata
├── test.sh                Integration test script
├── docs/
│   ├── tech_spec.md       Technical specification
│   └── api.md             API reference
├── src/
│   ├── root.zig           Library entry, public exports
│   ├── address.zig         IP address and URL parsing
│   ├── ring_buffer.zig     Fixed-capacity SPSC ring buffer
│   ├── backend.zig         Platform backend vtable
│   ├── backend_posix.zig   Linux/macOS backend
│   ├── backend_winsock.zig Windows backend
│   ├── backend_stub.zig    Loopback test backend
│   ├── connection.zig      Per-connection state
│   ├── net_io.zig          Core frame loop and connection table
│   ├── protocol.zig        Message framing (length-prefix, delimiter)
│   ├── http.zig            HTTP/1.1 parser and serializer
│   ├── http_router.zig     Method+path route dispatch
│   ├── http_client.zig     Outbound HTTP client
│   ├── tcp.zig             TCP convenience wrappers
│   ├── udp.zig             UDP convenience wrappers
│   ├── dns.zig             DNS query builder and parser
│   └── icmp.zig            ICMP echo and traceroute packets
├── standalone/
│   ├── main.zig            CLI tool entry point
│   └── cli.zig             Argument parser
└── examples/
    └── thread_integration.zig  ThreadContext integration pattern
```

## Design Principles

1. **No OS concurrency dependencies.** The scheduler is your problem. netio-zig handles bytes, not threads.
2. **No async, no callbacks, no continuations.** Frame-batched pull model only. If data is not ready this frame, it may be ready next frame.
3. **No allocations in the hot path.** All buffers are pre-allocated. The connection table is fixed-size. HTTP parsing is zero-copy.
4. **Portable by construction.** To support a new platform, implement one struct with 11 function pointers. The rest of the library does not change.
5. **All errors are return values.** No catch, no panic in the core path.

## Requirements

- Zig 0.15.1
- Linux, Windows, or macOS (or any platform with a custom backend)
- Root/admin for ICMP ping and traceroute

## License

MIT
