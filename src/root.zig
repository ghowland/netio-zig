// root.zig

pub const address = @import("address.zig");
pub const ring_buffer = @import("ring_buffer.zig");
pub const backend = @import("backend.zig");
pub const connection = @import("connection.zig");
pub const net_io = @import("net_io.zig");
pub const protocol = @import("protocol.zig");
pub const backend_stub = @import("backend_stub.zig");
pub const backend_posix = @import("backend_posix.zig");
pub const backend_winsock = @import("backend_winsock.zig");
pub const http = @import("http.zig");
pub const http_router = @import("http_router.zig");
pub const http_client = @import("http_client.zig");
pub const tcp = @import("tcp.zig");
pub const udp = @import("udp.zig");
pub const dns = @import("dns.zig");
pub const icmp = @import("icmp.zig");

pub const Address = address.Address;
pub const AddressFamily = address.AddressFamily;
pub const RingBuffer = ring_buffer.RingBuffer;
pub const PlatformBackend = backend.PlatformBackend;
pub const Connection = connection.Connection;
pub const ConnectionState = connection.ConnectionState;
pub const ConnectionKind = connection.ConnectionKind;
pub const NetIO = net_io.NetIO;
pub const FrameMode = protocol.FrameMode;
pub const PosixBackend = backend_posix.PosixBackend;
pub const WinsockBackend = backend_winsock.WinsockBackend;
pub const HttpMethod = http.HttpMethod;
pub const HttpRequest = http.HttpRequest;
pub const HttpResponse = http.HttpResponse;
pub const Router = http_router.Router;
pub const HttpClient = http_client.HttpClient;
pub const UrlParts = address.UrlParts;

// Re-export for standalone/main.zig convenience
pub const parseRequest = http.parseRequest;
pub const writeResponse = http.writeResponse;
pub const methodToString = http.methodToString;
