// http_router.zig

/// HTTP method+path dispatch table.
/// Fixed array of routes, matched in registration order.
/// No allocations.
const http = @import("http.zig");

pub const HttpMethod = http.HttpMethod;
pub const HttpRequest = http.HttpRequest;
pub const HttpResponse = http.HttpResponse;

pub const MAX_ROUTES: u32 = 128;

pub const HandlerFn = *const fn (req: *const HttpRequest, resp: *HttpResponse) void;

pub const Route = struct {
    method: HttpMethod = .GET,
    path: []const u8 = "",
    handler: HandlerFn = defaultHandler,
};

pub const Router = struct {
    routes: [MAX_ROUTES]Route = [_]Route{.{}} ** MAX_ROUTES,
    route_count: u32 = 0,
    not_found_handler: HandlerFn = notFoundHandler,

    /// Register a route. Returns the route index, or -1 if the table is full.
    pub fn addRoute(self: *Router, method: HttpMethod, path: []const u8, handler: HandlerFn) i32 {
        if (self.route_count >= MAX_ROUTES) return -1;
        const idx = self.route_count;
        self.routes[idx] = .{
            .method = method,
            .path = path,
            .handler = handler,
        };
        self.route_count += 1;
        return @intCast(idx);
    }

    /// Convenience: register GET route.
    pub fn get(self: *Router, path: []const u8, handler: HandlerFn) i32 {
        return self.addRoute(.GET, path, handler);
    }

    /// Convenience: register POST route.
    pub fn post(self: *Router, path: []const u8, handler: HandlerFn) i32 {
        return self.addRoute(.POST, path, handler);
    }

    /// Convenience: register PUT route.
    pub fn put(self: *Router, path: []const u8, handler: HandlerFn) i32 {
        return self.addRoute(.PUT, path, handler);
    }

    /// Convenience: register DELETE route.
    pub fn delete(self: *Router, path: []const u8, handler: HandlerFn) i32 {
        return self.addRoute(.DELETE, path, handler);
    }

    /// Set the handler called when no route matches.
    pub fn setNotFound(self: *Router, handler: HandlerFn) void {
        self.not_found_handler = handler;
    }

    /// Dispatch a request to the matching route handler.
    /// Returns the response built by the handler.
    pub fn dispatch(self: *Router, req: *const HttpRequest, resp: *HttpResponse) void {
        for (self.routes[0..self.route_count]) |route| {
            if (route.method == req.method and matchPath(route.path, req.path)) {
                route.handler(req, resp);
                return;
            }
        }

        // No route matched: check if path exists with different method
        var path_exists = false;
        for (self.routes[0..self.route_count]) |route| {
            if (matchPath(route.path, req.path)) {
                path_exists = true;
                break;
            }
        }

        if (path_exists) {
            // 405 Method Not Allowed
            resp.setStatus(405, "Method Not Allowed");
            resp.body = "Method Not Allowed";
            resp.setHeader("Content-Type", "text/plain");
        } else {
            self.not_found_handler(req, resp);
        }
    }
};

/// Match a route path pattern against a request path.
/// Supports exact match and wildcard prefix match (pattern ending with *).
fn matchPath(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0) return false;

    // Wildcard: "/api/*" matches "/api/anything/here"
    if (pattern[pattern.len - 1] == '*') {
        const prefix = pattern[0 .. pattern.len - 1];
        if (path.len < prefix.len) return false;
        return eqlSlice(path[0..prefix.len], prefix);
    }

    // Exact match
    return eqlSlice(pattern, path);
}

fn eqlSlice(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (ca != cb) return false;
    }
    return true;
}

fn defaultHandler(_: *const HttpRequest, resp: *HttpResponse) void {
    resp.setStatus(200, "OK");
    resp.body = "";
}

fn notFoundHandler(_: *const HttpRequest, resp: *HttpResponse) void {
    resp.setStatus(404, "Not Found");
    resp.body = "Not Found";
    resp.setHeader("Content-Type", "text/plain");
}
