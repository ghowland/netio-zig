// standalone/main.zig

const std = @import("std");
const netio = @import("netio");
const cli = @import("cli.zig");

const Address = netio.Address;
const NetIO = netio.NetIO;
const HttpMethod = netio.HttpMethod;
const HttpRequest = netio.HttpRequest;
const HttpResponse = netio.HttpResponse;
const Router = netio.Router;

const builtin = @import("builtin");

pub fn main() !void {
    const argv = try std.process.argsAlloc(std.heap.page_allocator);
    defer std.process.argsFree(std.heap.page_allocator, argv);

    const args = cli.parse(argv);

    switch (args.command) {
        .help, .none => {
            cli.printUsage();
        },
        .http_server => {
            try runHttpServer(args);
        },
        .http_client => {
            try runHttpClient(args);
        },
        .tcp_echo => {
            try runTcpEcho(args);
        },
        .udp_echo => {
            try runUdpEcho(args);
        },
        .ping => {
            try runPing(args);
        },
        .traceroute => {
            try runTraceroute(args);
        },
    }
}

// -----------------------------------------------------------------
// Backend selection
// -----------------------------------------------------------------

fn createBackend() PlatformBackendWrapper {
    if (builtin.os.tag == .windows) {
        const wb = netio.backend_winsock.WinsockBackend.init();
        return .{ .winsock = wb };
    } else {
        const pb = netio.backend_posix.PosixBackend.init();
        return .{ .posix = pb };
    }
}

const PlatformBackendWrapper = union {
    posix: netio.backend_posix.PosixBackend,
    winsock: netio.backend_winsock.WinsockBackend,
};

fn getBackend(wrapper: *PlatformBackendWrapper) netio.PlatformBackend {
    if (builtin.os.tag == .windows) {
        return wrapper.winsock.platformBackend();
    } else {
        return wrapper.posix.platformBackend();
    }
}

// -----------------------------------------------------------------
// HTTP Server
// -----------------------------------------------------------------

fn runHttpServer(args: cli.Args) !void {
    var wrapper = createBackend();
    const bk = getBackend(&wrapper);
    var net = try std.heap.page_allocator.create(NetIO);
    net.initInPlace(bk);

    const addr = Address.parseIp4(args.addr) catch Address.initAny(0);
    var listen_addr = addr;
    listen_addr.port = args.port;

    _ = net.listenTcp(listen_addr) catch {
        std.debug.print("Error: could not bind to port {}\n", .{args.port});
        return;
    };

    std.debug.print("HTTP server listening on port {}\n", .{args.port});

    // Set up router (heap-allocated, too large for default Windows stack)
    var router = try std.heap.page_allocator.create(Router);
    router.* = Router{};
    _ = router.get("/", handleIndex);
    _ = router.get("/health", handleHealth);
    _ = router.get("/echo", handleEcho);
    _ = router.post("/echo", handleEcho);
    _ = router.addRoute(.GET, "/api/*", handleApi);
    _ = router.addRoute(.POST, "/api/*", handleApi);
    _ = router.addRoute(.PUT, "/api/*", handleApi);
    _ = router.addRoute(.DELETE, "/api/*", handleApi);

    // Frame loop
    const running = true;
    while (running) {
        net.collectInbound();

        // Process each open connection
        for (&net.connections, 0..) |*conn, conn_i| {
            if (conn.state != .open) continue;
            if (conn.inbound.readable() == 0) continue;

            const conn_idx: u32 = @intCast(conn_i);
            processHttpConnection(net, router, conn_idx);
        }

        net.flushOutbound();
        net.processControl();

        // Yield to avoid busy-spinning when idle
        std.Thread.sleep(100_000); // 100us
    }

    // _ = running;
}

// Shared scratch buffers for HTTP processing, heap-allocated once.
var http_read_buf: ?[]u8 = null;
var http_write_buf: ?[]u8 = null;

fn responseHasHeader(resp: *const HttpResponse, name: []const u8) bool {
    for (resp.headers[0..resp.header_count]) |h| {
        if (std.mem.eql(u8, h.name, name)) return true;
    }
    return false;
}

fn ensureHttpBufs() void {
    if (http_read_buf == null) {
        http_read_buf = std.heap.page_allocator.alloc(u8, 16384) catch null;
    }
    if (http_write_buf == null) {
        http_write_buf = std.heap.page_allocator.alloc(u8, 65536) catch null;
    }
}

fn processHttpConnection(net: *NetIO, router: *Router, conn_idx: u32) void {
    ensureHttpBufs();
    const buf = http_read_buf orelse return;
    const wb = http_write_buf orelse return;
    var conn = net.getConnection(conn_idx);

    while (true) {
        const avail = conn.inbound.readable();
        if (avail == 0) return;

        // Peek at contiguous inbound data without consuming
        const peek_data = conn.inbound.peekContiguous();
        if (peek_data.len == 0) return;

        // Try to parse a request from the peeked data
        const req = netio.http.parseRequest(peek_data) catch |err| {
            switch (err) {
                error.Incomplete => {
                    // If we have more data wrapped around, copy to scratch and retry
                    if (avail > peek_data.len) {
                        const to_copy = @min(avail, @as(u32, @intCast(buf.len)));
                        const n = conn.inbound.pull(buf[0..to_copy]);
                        if (n == 0) return;

                        const req2 = netio.http.parseRequest(buf[0..n]) catch |err2| {
                            switch (err2) {
                                error.Incomplete => {
                                    // Put it all back — still incomplete
                                    conn.inbound.clear();
                                    _ = conn.inbound.push(buf[0..n]);
                                    return;
                                },
                                error.BadRequest => {
                                    sendBadRequest(net, conn_idx, wb);
                                    return;
                                },
                            }
                        };

                        // Advance past consumed bytes, push back remainder
                        const remainder2 = n - req2.total_len;
                        if (remainder2 > 0) {
                            conn.inbound.clear();
                            _ = conn.inbound.push(buf[req2.total_len..n]);
                        }

                        _ = dispatchAndRespond(net, conn_idx, router, &req2, wb);
                        if (checkClose(&req2, net, conn_idx)) return;
                        continue;
                    }
                    return; // truly incomplete, wait for next frame
                },
                error.BadRequest => {
                    // Consume the bad data
                    conn.inbound.advanceHead(@intCast(peek_data.len));
                    sendBadRequest(net, conn_idx, wb);
                    return;
                },
            }
        };

        // Advance inbound past the consumed request bytes
        conn.inbound.advanceHead(req.total_len);

        // Check outbound space before writing
        if (!dispatchAndRespond(net, conn_idx, router, &req, wb, checkCloseNeeded(&req))) return;
        if (shouldClose(&req)) {
            net.requestClose(conn_idx);
            return;
        }
    }
}

fn sendBadRequest(net: *NetIO, conn_idx: u32, wb: []u8) void {
    var resp = HttpResponse{};
    resp.setStatus(400, "Bad Request");
    resp.body = "Bad Request";
    resp.setHeader("Content-Type", "text/plain");
    const resp_len = netio.http.writeResponse(&resp, wb);
    _ = net.writeOutbound(conn_idx, wb[0..resp_len]);
    net.requestClose(conn_idx);
}

fn dispatchAndRespond(net: *NetIO, conn_idx: u32, router: *Router, req: *const HttpRequest, wb: []u8) bool {
    var resp = HttpResponse{};
    router.dispatch(req, &resp);
    resp.setHeader("Server", "netio-zig/0.1");
    if (!responseHasHeader(&resp, "Content-Type")) {
        resp.setHeader("Content-Type", "text/plain");
    }

    const resp_len = netio.http.writeResponse(&resp, wb);
    if (resp_len > 0) {
        if (net.outboundWritable(conn_idx) < resp_len) {
            return false; // outbound full, retry next frame
        }
        _ = net.writeOutbound(conn_idx, wb[0..resp_len]);
    }
    return true;
}

fn checkClose(req: *const HttpRequest, net: *NetIO, conn_idx: u32) bool {
    if (req.getHeader("Connection")) |conn_hdr| {
        if (std.mem.eql(u8, conn_hdr, "close")) {
            net.requestClose(conn_idx);
            return true;
        }
    }
    return false;
}

fn checkClose(req: *const HttpRequest, resp: *HttpResponse, net: *NetIO, conn_idx: u32) bool {
    if (req.getHeader("Connection")) |conn_hdr| {
        if (std.mem.eql(u8, conn_hdr, "close")) {
            resp.setHeader("Connection", "close");
            net.requestClose(conn_idx);
            return true;
        }
    }
    return false;
}

fn handleIndex(_: *const HttpRequest, resp: *HttpResponse) void {
    resp.setStatus(200, "OK");
    resp.body =
        \\{"service":"netio-zig","version":"0.1","status":"running"}
    ;
    resp.setHeader("Content-Type", "application/json");
}

fn handleHealth(_: *const HttpRequest, resp: *HttpResponse) void {
    resp.setStatus(200, "OK");
    resp.body =
        \\{"status":"healthy"}
    ;
    resp.setHeader("Content-Type", "application/json");
}

fn handleEcho(req: *const HttpRequest, resp: *HttpResponse) void {
    resp.setStatus(200, "OK");
    resp.body = req.body;
    resp.setHeader("Content-Type", "application/octet-stream");
}

fn handleApi(req: *const HttpRequest, resp: *HttpResponse) void {
    resp.setStatus(200, "OK");
    // Echo back method and path as JSON
    // We build a small static response since we cannot allocate
    const method_str = netio.http.methodToString(req.method);
    _ = method_str;
    resp.body = req.path;
    resp.setHeader("Content-Type", "text/plain");
}

// -----------------------------------------------------------------
// HTTP Client
// -----------------------------------------------------------------

fn runHttpClient(args: cli.Args) !void {
    if (args.url.len == 0) {
        std.debug.print("Error: --url is required for http-client\n", .{});
        return;
    }

    var wrapper = createBackend();
    const bk = getBackend(&wrapper);
    var net = try std.heap.page_allocator.create(NetIO);
    net.initInPlace(bk);

    // Parse URL
    const url_parts = Address.parseUrl(args.url) catch {
        std.debug.print("Error: invalid URL: {s}\n", .{args.url});
        return;
    };

    // Resolve host to IP
    // For now, try parsing as IP directly. DNS resolution would require
    // sending a UDP query and waiting for a response across frames.
    const target_addr_result = Address.parseIp4(url_parts.host);
    var target_addr: Address = undefined;
    if (target_addr_result) |addr| {
        target_addr = addr;
        target_addr.port = url_parts.port;
    } else |_| {
        // Not a raw IP. Try DNS resolution via system.
        std.debug.print("Resolving {s}...\n", .{url_parts.host});
        target_addr = try dnsResolve(net, url_parts.host);
        target_addr.port = url_parts.port;
    }

    // Parse method
    const method = parseMethodString(args.method);

    // Create HTTP client
    var client = netio.HttpClient.init(net);

    // Submit request
    const slot = client.request(method, target_addr, url_parts.host, url_parts.path, args.body);
    if (slot < 0) {
        std.debug.print("Error: could not create request\n", .{});
        return;
    }

    const slot_u: u32 = @intCast(slot);

    std.debug.print("{s} {s}\n", .{ args.method, args.url });

    // Frame loop until response arrives
    var frames: u32 = 0;
    const max_frames: u32 = 10000; // ~1 second at 100us sleep
    while (frames < max_frames) : (frames += 1) {
        net.collectInbound();
        net.flushOutbound();

        var resp_buf: [65536]u8 = undefined;
        if (client.readResponse(slot_u, &resp_buf)) |resp| {
            // Print status
            std.debug.print("HTTP {s} {s}\n", .{ resp.path, resp.method_str });

            // Print headers
            for (resp.headers[0..resp.header_count]) |h| {
                std.debug.print("{s}: {s}\n", .{ h.name, h.value });
            }

            // Print body
            if (resp.body.len > 0) {
                std.debug.print("\n{s}\n", .{resp.body});
            }

            net.processControl();
            return;
        }

        net.processControl();
        std.Thread.sleep(100_000); // 100us
    }

    std.debug.print("Error: request timed out\n", .{});
    client.cancel(slot_u);
}

fn dnsResolve(net: *NetIO, hostname: []const u8) !Address {
    // Bind a UDP socket for DNS
    const dns_conn = net.bindUdp(Address.initAny(0)) catch {
        return error.SocketFailed;
    };

    // Set remote to Google DNS
    net.getConnection(dns_conn).remote = netio.dns.GOOGLE_DNS;

    // Build DNS query
    var query_buf: [512]u8 = undefined;
    const query_len = netio.dns.buildQuery(hostname, 0xABCD, &query_buf);
    if (query_len == 0) return error.InvalidAddress;

    // Queue the query
    _ = netio.udp.sendDatagram(net, dns_conn, query_buf[0..query_len]);

    // Frame loop until we get a response
    var frames: u32 = 0;
    while (frames < 5000) : (frames += 1) {
        net.collectInbound();
        net.flushOutbound();

        var resp_buf: [512]u8 = undefined;
        const n = netio.udp.recvDatagram(net, dns_conn, &resp_buf);
        if (n > 0) {
            const addr = netio.dns.parseResponse(resp_buf[0..n]) catch {
                net.processControl();
                continue;
            };
            netio.udp.close(net, dns_conn);
            return addr;
        }

        net.processControl();
        std.Thread.sleep(100_000);
    }

    netio.udp.close(net, dns_conn);
    return error.InvalidAddress;
}

fn parseMethodString(s: []const u8) HttpMethod {
    if (std.mem.eql(u8, s, "GET")) return .GET;
    if (std.mem.eql(u8, s, "POST")) return .POST;
    if (std.mem.eql(u8, s, "PUT")) return .PUT;
    if (std.mem.eql(u8, s, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, s, "PATCH")) return .PATCH;
    if (std.mem.eql(u8, s, "HEAD")) return .HEAD;
    if (std.mem.eql(u8, s, "OPTIONS")) return .OPTIONS;
    return .GET;
}

// -----------------------------------------------------------------
// TCP Echo Server
// -----------------------------------------------------------------

fn runTcpEcho(args: cli.Args) !void {
    var wrapper = createBackend();
    const bk = getBackend(&wrapper);
    var net = try std.heap.page_allocator.create(NetIO);
    net.initInPlace(bk);

    const addr = Address.parseIp4(args.addr) catch Address.initAny(0);
    var listen_addr = addr;
    listen_addr.port = args.port;

    _ = netio.tcp.listenOnPort(net, args.port) catch {
        std.debug.print("Error: could not bind TCP on port {}\n", .{args.port});
        return;
    };

    std.debug.print("TCP echo server listening on port {}\n", .{args.port});

    while (true) {
        net.collectInbound();

        // Echo all data on every open connection
        for (&net.connections, 0..) |*conn, conn_i| {
            if (conn.state != .open) continue;
            if (conn.kind != .tcp) continue;
            if (conn.inbound.readable() == 0) continue;

            const conn_idx: u32 = @intCast(conn_i);
            const echoed = netio.tcp.echoAll(net, conn_idx);
            if (echoed > 0) {
                // Print stats periodically is optional; keep it quiet for benchmarks
            }
        }

        net.flushOutbound();
        net.processControl();

        std.Thread.sleep(10_000); // 10us -- tighter loop for echo
    }
}

// -----------------------------------------------------------------
// UDP Echo Server
// -----------------------------------------------------------------

fn runUdpEcho(args: cli.Args) !void {
    var wrapper = createBackend();
    const bk = getBackend(&wrapper);
    var net = try std.heap.page_allocator.create(NetIO);
    net.initInPlace(bk);

    const conn_idx = netio.udp.bindOnPort(net, args.port) catch {
        std.debug.print("Error: could not bind UDP on port {}\n", .{args.port});
        return;
    };

    std.debug.print("UDP echo server listening on port {}\n", .{args.port});

    while (true) {
        net.collectInbound();

        // Read each datagram and echo it back
        var buf: [65536]u8 = undefined;
        while (true) {
            const n = netio.udp.recvDatagram(net, conn_idx, &buf);
            if (n == 0) break;
            _ = netio.udp.sendDatagram(net, conn_idx, buf[0..n]);
        }

        net.flushOutbound();
        net.processControl();

        std.Thread.sleep(10_000); // 10us
    }
}

// -----------------------------------------------------------------
// Ping
// -----------------------------------------------------------------

fn runPing(args: cli.Args) !void {
    if (args.target.len == 0) {
        std.debug.print("Error: target address required. Usage: netio-tool ping <host>\n", .{});
        return;
    }

    var wrapper = createBackend();
    var bk = getBackend(&wrapper);

    // Parse target address
    const target = Address.parseIp4(args.target) catch {
        std.debug.print("Error: invalid target address: {s}\n", .{args.target});
        return;
    };

    // Create a raw socket
    const fd = bk.socket(.ipv4, .raw);
    if (fd < 0) {
        std.debug.print("Error: could not create raw socket (requires root/admin)\n", .{});
        return;
    }
    _ = bk.setNonblocking(fd);

    const ping_id: u16 = @intCast(@as(u32, @truncate(@as(u128, @bitCast(std.time.nanoTimestamp())))) & 0xFFFF);

    std.debug.print("PING {s} with {} bytes of data\n", .{ args.target, args.payload_size });

    var seq: u16 = 0;
    var sent: u32 = 0;
    var received: u32 = 0;
    var rtt_total: i64 = 0;
    var rtt_min: i64 = std.math.maxInt(i64);
    var rtt_max: i64 = 0;

    while (sent < args.count) {
        // Build and send echo request
        var pkt_buf: [1024]u8 = undefined;
        const pkt_len = netio.icmp.buildEchoRequest(ping_id, seq, args.payload_size, &pkt_buf);
        if (pkt_len == 0) {
            std.debug.print("Error: could not build ICMP packet\n", .{});
            return;
        }

        const send_time = std.time.nanoTimestamp();
        _ = bk.sendTo(fd, pkt_buf[0..pkt_len], target);
        sent += 1;

        // Wait for reply (up to 2 seconds)
        var got_reply = false;
        var wait_frames: u32 = 0;
        while (wait_frames < 20000) : (wait_frames += 1) { // 2s at 100us
            var recv_buf: [1024]u8 = undefined;
            const result = bk.recv(fd, &recv_buf);
            if (result.bytes_received > 0) {
                const recv_time = std.time.nanoTimestamp();
                const n: u32 = @intCast(result.bytes_received);

                const echo = netio.icmp.parseEchoReply(recv_buf[0..n]) catch {
                    // Not our echo reply, keep waiting
                    continue;
                };

                if (echo.id == ping_id and echo.seq == seq) {
                    const rtt_us: i64 = @intCast(@divTrunc(recv_time - send_time, 1000));
                    const rtt_ms = @divTrunc(rtt_us, 1000);
                    const rtt_frac = @mod(rtt_us, 1000);

                    std.debug.print("{} bytes from {s}: seq={} ttl={} time={}.{}ms\n", .{
                        echo.payload_len + 8,
                        args.target,
                        echo.seq,
                        echo.ttl,
                        rtt_ms,
                        rtt_frac,
                    });

                    received += 1;
                    rtt_total += rtt_us;
                    if (rtt_us < rtt_min) rtt_min = rtt_us;
                    if (rtt_us > rtt_max) rtt_max = rtt_us;
                    got_reply = true;
                    break;
                }
            }
            std.Thread.sleep(100_000);
        }

        if (!got_reply) {
            std.debug.print("Request timeout for seq {}\n", .{seq});
        }

        seq += 1;

        // Wait 1 second between pings
        if (sent < args.count) {
            std.Thread.sleep(1_000_000_000);
        }
    }

    // Print summary
    const loss_pct: u32 = if (sent > 0) ((sent - received) * 100) / sent else 0;
    std.debug.print("\n--- {s} ping statistics ---\n", .{args.target});
    std.debug.print("{} packets transmitted, {} received, {}% packet loss\n", .{ sent, received, loss_pct });

    if (received > 0) {
        const avg = @divTrunc(rtt_total, @as(i64, @intCast(received)));
        std.debug.print("rtt min/avg/max = {}/{}/{} us\n", .{ rtt_min, avg, rtt_max });
    }

    bk.close(fd);
}

// -----------------------------------------------------------------
// Traceroute
// -----------------------------------------------------------------

fn runTraceroute(args: cli.Args) !void {
    if (args.target.len == 0) {
        std.debug.print("Error: target address required. Usage: netio-tool traceroute <host>\n", .{});
        return;
    }

    var wrapper = createBackend();
    var bk = getBackend(&wrapper);

    const target = Address.parseIp4(args.target) catch {
        std.debug.print("Error: invalid target address: {s}\n", .{args.target});
        return;
    };

    // Create raw socket for sending ICMP echo requests
    const send_fd = bk.socket(.ipv4, .raw);
    if (send_fd < 0) {
        std.debug.print("Error: could not create raw socket (requires root/admin)\n", .{});
        return;
    }
    _ = bk.setNonblocking(send_fd);

    const ping_id: u16 = @intCast((@as(u32, @truncate(@as(u128, @bitCast(std.time.nanoTimestamp())))) + 1) & 0xFFFF);

    std.debug.print("traceroute to {s}, {} hops max\n", .{ args.target, args.ttl_max });

    var ttl: u8 = 1;
    while (ttl <= args.ttl_max) : (ttl += 1) {
        // Set TTL via IP_TTL socket option
        // On POSIX this is setsockopt(fd, IPPROTO_IP, IP_TTL, &ttl, sizeof(ttl))
        // We use the raw backend send with TTL set at the IP level.
        // For simplicity, we build ICMP echo with the seq as the TTL hop number.
        var pkt_buf: [64]u8 = undefined;
        const pkt_len = netio.icmp.buildEchoRequest(ping_id, ttl, 32, &pkt_buf);
        if (pkt_len == 0) continue;

        // Set TTL on the socket (platform-specific, using posix setsockopt directly)
        setSocketTtl(&bk, send_fd, ttl);

        const send_time = std.time.nanoTimestamp();
        _ = bk.sendTo(send_fd, pkt_buf[0..pkt_len], target);

        // Wait for ICMP response
        var got_response = false;
        var wait: u32 = 0;
        while (wait < 30000) : (wait += 1) { // 3s timeout
            var recv_buf: [1024]u8 = undefined;
            const result = bk.recv(send_fd, &recv_buf);
            if (result.bytes_received > 0) {
                const recv_time = std.time.nanoTimestamp();
                const n: u32 = @intCast(result.bytes_received);

                const hop = netio.icmp.parseTimeExceeded(recv_buf[0..n]) catch continue;

                const rtt_us: i64 = @intCast(@divTrunc(recv_time - send_time, 1000));
                var addr_buf: [64]u8 = undefined;
                const addr_str = hop.addr.formatBuf(&addr_buf) catch "???";

                std.debug.print("{:>2}  {s}  {} us\n", .{ ttl, addr_str, rtt_us });

                got_response = true;

                if (hop.reached_dest) {
                    std.debug.print("Reached destination.\n", .{});
                    bk.close(send_fd);
                    return;
                }
                break;
            }
            std.Thread.sleep(100_000);
        }

        if (!got_response) {
            std.debug.print("{:>2}  *  *  *\n", .{ttl});
        }
    }

    std.debug.print("Max TTL reached.\n", .{});
    bk.close(send_fd);
}

fn setSocketTtl(bk: *netio.PlatformBackend, fd: i32, ttl: u8) void {
    // Platform-specific TTL setting.
    // On POSIX: setsockopt(fd, IPPROTO_IP=0, IP_TTL=2, &ttl, 4)
    // We call through std.posix directly since the backend vtable
    // does not expose setsockopt.
    if (builtin.os.tag != .windows) {
        const IPPROTO_IP = 0;
        const IP_TTL = 2;
        const val: i32 = @intCast(ttl);
        const val_bytes: [*]const u8 = @ptrCast(&val);
        std.posix.setsockopt(@intCast(fd), IPPROTO_IP, IP_TTL, val_bytes[0..@sizeOf(i32)]) catch {};
    }
    _ = bk;
}
