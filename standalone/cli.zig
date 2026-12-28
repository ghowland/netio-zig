// standalone/cli.zig

/// Command-line argument parser for netio-tool.
/// No allocations. All slices reference the original argv strings.
const std = @import("std");

pub const Command = enum(i32) {
    none = 0,
    http_server = 1,
    http_client = 2,
    tcp_echo = 3,
    udp_echo = 4,
    ping = 5,
    traceroute = 6,
    help = 7,
};

pub const Args = struct {
    command: Command = .none,
    addr: []const u8 = "0.0.0.0",
    port: u16 = 8080,
    url: []const u8 = "",
    method: []const u8 = "GET",
    body: []const u8 = "",
    count: u32 = 4,
    ttl_max: u8 = 30,
    payload_size: u32 = 56,
    target: []const u8 = "", // host for ping/traceroute
};

pub fn parse(argv: []const [:0]const u8) Args {
    var args = Args{};

    if (argv.len < 2) {
        args.command = .help;
        return args;
    }

    // First positional arg is the command
    args.command = parseCommand(argv[1]);

    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        if (eql(arg, "--port") or eql(arg, "-p")) {
            i += 1;
            if (i < argv.len) {
                args.port = parseU16(argv[i]);
            }
        } else if (eql(arg, "--addr") or eql(arg, "-a")) {
            i += 1;
            if (i < argv.len) {
                args.addr = argv[i];
            }
        } else if (eql(arg, "--url") or eql(arg, "-u")) {
            i += 1;
            if (i < argv.len) {
                args.url = argv[i];
            }
        } else if (eql(arg, "--method") or eql(arg, "-m")) {
            i += 1;
            if (i < argv.len) {
                args.method = argv[i];
            }
        } else if (eql(arg, "--body") or eql(arg, "-b")) {
            i += 1;
            if (i < argv.len) {
                args.body = argv[i];
            }
        } else if (eql(arg, "--count") or eql(arg, "-c")) {
            i += 1;
            if (i < argv.len) {
                args.count = parseU32(argv[i]);
            }
        } else if (eql(arg, "--ttl") or eql(arg, "-t")) {
            i += 1;
            if (i < argv.len) {
                args.ttl_max = @intCast(parseU16(argv[i]));
            }
        } else if (eql(arg, "--size") or eql(arg, "-s")) {
            i += 1;
            if (i < argv.len) {
                args.payload_size = parseU32(argv[i]);
            }
        } else if (eql(arg, "--help") or eql(arg, "-h")) {
            args.command = .help;
        } else {
            // Positional: for ping/traceroute this is the target host
            if (args.target.len == 0) {
                args.target = arg;
            }
            // For http-client, bare positional is the URL
            if (args.command == .http_client and args.url.len == 0) {
                args.url = arg;
            }
        }
    }

    return args;
}

fn parseCommand(s: []const u8) Command {
    if (eql(s, "http-server") or eql(s, "http") or eql(s, "server")) return .http_server;
    if (eql(s, "http-client") or eql(s, "client") or eql(s, "fetch")) return .http_client;
    if (eql(s, "tcp-echo") or eql(s, "tcp")) return .tcp_echo;
    if (eql(s, "udp-echo") or eql(s, "udp")) return .udp_echo;
    if (eql(s, "ping")) return .ping;
    if (eql(s, "traceroute") or eql(s, "tracert")) return .traceroute;
    if (eql(s, "help") or eql(s, "--help") or eql(s, "-h")) return .help;
    return .none;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn parseU16(s: []const u8) u16 {
    var val: u32 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') break;
        val = val * 10 + (ch - '0');
        if (val > 65535) return 65535;
    }
    return @intCast(val);
}

fn parseU32(s: []const u8) u32 {
    var val: u64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') break;
        val = val * 10 + (ch - '0');
        if (val > 0xFFFFFFFF) return 0xFFFFFFFF;
    }
    return @intCast(val);
}

pub fn printUsage() void {
    std.debug.print(
        \\netio-tool -- standalone networking tool
        \\
        \\Usage: netio-tool <command> [options]
        \\
        \\Commands:
        \\  http-server   Start an HTTP/1.1 server
        \\  http-client   Send an HTTP request
        \\  tcp-echo      Start a TCP echo server
        \\  udp-echo      Start a UDP echo server
        \\  ping          Send ICMP echo requests
        \\  traceroute    Trace the route to a host
        \\
        \\Options:
        \\  --addr, -a    Bind address (default: 0.0.0.0)
        \\  --port, -p    Port number (default: 8080)
        \\  --url, -u     URL for http-client
        \\  --method, -m  HTTP method (default: GET)
        \\  --body, -b    Request body for http-client
        \\  --count, -c   Number of pings or requests (default: 4)
        \\  --ttl, -t     Max TTL for traceroute (default: 30)
        \\  --size, -s    Payload size in bytes (default: 56)
        \\  --help, -h    Show this help
        \\
        \\Examples:
        \\  netio-tool http-server -p 8080
        \\  netio-tool http-client -u http://example.com/api
        \\  netio-tool tcp-echo -p 9000
        \\  netio-tool udp-echo -p 9001
        \\  netio-tool ping 8.8.8.8 -c 10
        \\  netio-tool traceroute 8.8.8.8
        \\
    , .{});
}
