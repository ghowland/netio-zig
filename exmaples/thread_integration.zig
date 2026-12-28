/// Example: how to integrate NetIO into a frame-batched thread orchestrator.
///
/// This file demonstrates the pattern. It does not compile standalone
/// because it references ThreadContext from the host project.
/// Copy and adapt the relevant sections into your orchestrator.
///
/// The key rule: only the main thread calls collectInbound, flushOutbound,
/// and processControl. Worker threads only call readInbound and writeOutbound
/// with their assigned connection indices.

const std = @import("std");
const netio = @import("netio");

const NetIO = netio.NetIO;
const Address = netio.Address;

/// Add a *NetIO field to your ThreadContext or pass it alongside.
///
/// pub const ThreadContext = struct {
///     // ... existing fields ...
///     net: ?*NetIO = null,
///     assigned_connections: []u32 = &.{},
/// };

/// In your main orchestrator loop, add NetIO frame boundary calls.
///
/// This is the frame loop skeleton showing where NetIO calls go:
///
///   pub fn runFrame(net: *NetIO, ...) void {
///       // 1. Collect all inbound network data before dispatching work
///       net.collectInbound();
///
///       // 2. Assign connections to worker threads.
///       //    Each connection index goes to exactly one worker.
///       //    Workers read from inbound and write to outbound.
///       //    Example: round-robin assignment:
///       var conn_assignments: [MAX_WORKERS][64]u32 = undefined;
///       var conn_counts: [MAX_WORKERS]u32 = .{0} ** MAX_WORKERS;
///       var worker_idx: u32 = 0;
///
///       for (&net.connections, 0..) |*conn, i| {
///           if (conn.state != .open) continue;
///           const w = worker_idx % worker_count;
///           const c = conn_counts[w];
///           if (c < 64) {
///               conn_assignments[w][c] = @intCast(i);
///               conn_counts[w] = c + 1;
///           }
///           worker_idx += 1;
///       }
///
///       // 3. Dispatch thread work
///       //    Pass net pointer and assigned connection list to each worker.
///       //    for (0..worker_count) |w| {
///       //        const tc = getWorkerContext(w);
///       //        tc.net = net;
///       //        tc.assigned_connections = conn_assignments[w][0..conn_counts[w]];
///       //        dispatch(tc);
///       //    }
///
///       // 4. Wait for all workers to complete
///       //    barrier.wait();
///
///       // 5. Flush all outbound data to the network
///       net.flushOutbound();
///
///       // 6. Handle connection lifecycle (timeouts, cleanup)
///       net.processControl();
///   }

/// Example worker function that processes HTTP requests on assigned connections.
///
///   pub fn workerProcessHttp(tc: *ThreadContext) void {
///       const net = tc.net orelse return;
///
///       for (tc.assigned_connections) |conn_idx| {
///           var buf: [16384]u8 = undefined;
///           const n = net.readInbound(conn_idx, &buf);
///           if (n == 0) continue;
///
///           // Parse HTTP request
///           const req = netio.http.parseRequest(buf[0..n]) catch continue;
///
///           // Build response
///           var resp = netio.HttpResponse{};
///           resp.setStatus(200, "OK");
///           resp.body = "Hello from worker thread";
///           resp.setHeader("Content-Type", "text/plain");
///
///           // Serialize and queue for sending
///           var resp_buf: [4096]u8 = undefined;
///           const resp_len = netio.http.writeResponse(&resp, &resp_buf);
///           if (resp_len > 0) {
///               _ = net.writeOutbound(conn_idx, resp_buf[0..resp_len]);
///           }
///       }
///   }

/// Thread safety contract:
///
///   MAIN THREAD ONLY (between frames):
///     net.collectInbound()
///     net.flushOutbound()
///     net.processControl()
///     net.listenTcp()
///     net.connectTcp()
///     net.bindUdp()
///     net.requestClose()
///     net.forceClose()
///
///   WORKER THREADS (during frame work):
///     net.readInbound(conn_idx, buf)   -- reads from inbound ring
///     net.writeOutbound(conn_idx, buf) -- writes to outbound ring
///     net.peekInbound(conn_idx)        -- peeks inbound ring
///     net.advanceInbound(conn_idx, n)  -- advances read position
///     net.inboundReadable(conn_idx)    -- checks available bytes
///     net.outboundWritable(conn_idx)   -- checks writable space
///     net.getConnection(conn_idx)      -- read connection state
///
///   Safety holds because:
///     - collectInbound (main) and readInbound (worker) never run concurrently
///     - flushOutbound (main) and writeOutbound (worker) never run concurrently
///     - Each connection is assigned to exactly one worker per frame
///     - Ring buffers are single-producer single-consumer by this convention

/// To add NetIO to your existing project:
///
/// 1. Add netio-zig as a dependency in build.zig.zon:
///
///    .dependencies = .{
///        .netio_zig = .{
///            .path = "../netio-zig",
///        },
///    },
///
/// 2. In build.zig, import the module:
///
///    const netio_dep = b.dependency("netio_zig", .{
///        .target = target,
///        .optimize = optimize,
///    });
///    exe.root_module.addImport("netio", netio_dep.module("netio"));
///
/// 3. In your orchestrator init, create the backend and NetIO:
///
///    const backend_posix = @import("netio").backend_posix;
///    var posix_bk = backend_posix.PosixBackend.init();
///    var net = netio.NetIO.init(posix_bk.platformBackend());
///
/// 4. Start a listener:
///
///    _ = net.listenTcp(netio.Address.initAny(8080)) catch |err| {
///        // handle error
///    };
///
/// 5. Add the frame boundary calls as shown above.

// This file is documentation-only. It does not contain executable code.
// The patterns above are copy-paste ready for integration.

