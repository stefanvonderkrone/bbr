//! `HttpClient` backed by `std.http.Client` (Zig 0.16). Owns the std client and
//! its TLS/connection state. Proxy config is read from the environment via
//! `initDefaultProxies`. This is the only file that touches `std.http`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const client = @import("client.zig");
const diagnostics = @import("../diagnostics.zig");
const image = @import("image.zig");
const ImageOutcome = image.ImageOutcome;
const ImageTarget = image.ImageTarget;
const HttpClient = client.HttpClient;
const Request = client.Request;
const Response = client.Response;

pub const StdHttpClient = struct {
    inner: http.Client,
    max_connection_count: std.atomic.Value(usize) = .init(0),
    track_connection_count: bool = false,

    /// `gpa` must be thread-safe (std.http.Client requires it). `io` is the
    /// runtime's `Io` (the default is backed by `std.Io.Threaded`).
    pub fn init(gpa: Allocator, io: Io) StdHttpClient {
        return .{ .inner = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(self: *StdHttpClient) void {
        self.inner.deinit();
    }

    /// Read `http_proxy` / `https_proxy` (and `ALL_PROXY`, …) from the environment.
    /// `arena` must outlive the client — the proxy structs are allocated in it.
    pub fn initDefaultProxies(
        self: *StdHttpClient,
        arena: Allocator,
        environ_map: *const std.process.Environ.Map,
    ) !void {
        try validateProxyEnvironment(environ_map);
        try self.inner.initDefaultProxies(arena, environ_map);
    }

    pub fn httpClient(self: *StdHttpClient) HttpClient {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn maxConnectionCount(self: *StdHttpClient) usize {
        return self.max_connection_count.load(.acquire);
    }

    /// Enable Zig-internal pool inspection for the opt-in acquisition check.
    pub fn enableConnectionCountTracking(self: *StdHttpClient) void {
        self.track_connection_count = true;
    }

    const vtable: HttpClient.VTable = .{ .send = send };

    /// The redirect hops `send` follows for a request without a body, as std did before.
    const max_redirects = 3;

    fn send(ptr: *anyopaque, allocator: Allocator, req: Request) anyerror!Response {
        const self: *StdHttpClient = @ptrCast(@alignCast(ptr));
        var unused: client.Phase = .prepare;
        const phase = req.phase orelse &unused;
        phase.* = .prepare;
        // Translate our headers into std's borrowed-header slice. The last
        // slot holds the Credential on a hop that may carry it.
        const extra = try allocator.alloc(http.Header, req.headers.len + 1);
        defer allocator.free(extra);
        for (req.headers, extra[0..req.headers.len]) |h, *out| out.* = .{ .name = h.name.wire(), .value = h.value };
        phase.* = .uri;
        const origin = try std.Uri.parse(req.url);
        var uri = origin;
        var method = toStdMethod(req.method);
        var credential = req.credential;
        var redirects: usize = 0;
        var location_buffer: [8 * 1024]u8 = undefined;
        var unused_location: []u8 = &location_buffer;
        while (true) {
            var request = try self.openHop(phase, method, uri, origin, &credential, extra, .{ .accept_encoding = .omit }, true);
            defer request.deinit();
            phase.* = .send_body;
            if (req.body) |payload| {
                request.transfer_encoding = .{ .content_length = payload.len };
                var request_body = try request.sendBodyUnflushed(&.{});
                try request_body.writer.writeAll(payload);
                try request_body.end();
                try request.connection.?.flush();
            } else if (method.requestHasBody()) {
                // POST/PUT with no payload (resolve, approve): std.http refuses a
                // bodiless request for these methods, so send an empty body with
                // an explicit zero length instead.
                request.transfer_encoding = .{ .content_length = 0 };
                var request_body = try request.sendBodyUnflushed(&.{});
                try request_body.end();
                try request.connection.?.flush();
            } else {
                try request.sendBodiless();
            }

            phase.* = .receive_head;
            var response = try request.receiveHead(&.{});
            const status: u16 = @intFromEnum(response.head.status);
            if (isRedirect(status) and !method.requestHasBody() and req.body == null) {
                // The redirect body is not needed, so the connection is not reused.
                request.connection.?.closing = true;
                const location = response.head.location orelse return error.HttpRedirectLocationMissing;
                if (redirects == max_redirects) return error.TooManyHttpRedirects;
                const next = try redirectTarget(uri, location, &unused_location);
                if (status == 303) method = .GET;
                uri = next;
                redirects += 1;
                continue;
            }
            const retry_after_ms = if (status == 429 or status >= 500 and status <= 599)
                retryAfterFromHead(response.head, Io.Clock.real.now(self.inner.io).toSeconds())
            else
                null;

            var body: Io.Writer.Allocating = .init(allocator);
            errdefer body.deinit();
            // 1xx/204/304 never carry a body (RFC 9110 §15): std's reader keys
            // off the request method, so it would wait on a keep-alive
            // connection for bytes that never come. Skip the read entirely, and
            // retire the connection: Request.deinit would otherwise drain the
            // (absent) body the same way before pooling it.
            const has_body = !(status == 204 or status == 304 or (status >= 100 and status < 200));
            if (!has_body) request.connection.?.closing = true;
            if (has_body) {
                phase.* = .receive_body;
                var transfer_buffer: [64]u8 = undefined;
                const reader = response.reader(&transfer_buffer);
                _ = reader.streamRemaining(&body.writer) catch |err| switch (err) {
                    error.ReadFailed => return @as(anyerror!Response, response.bodyErr().?),
                    else => |e| return @as(anyerror!Response, e),
                };
            }

            const response_body = try body.toOwnedSlice();

            return .{
                .status = status,
                .body = response_body,
                .retry_after_ms = retry_after_ms,
            };
        }
    }

    /// Fetch one ReviewBody image under the ADR-0015 rules. Every failure is an
    /// outcome, and the outcome holds no URL and no Credential.
    pub fn fetchImage(self: *StdHttpClient, allocator: Allocator, req: image.ImageRequest) error{ Canceled, OutOfMemory }!ImageOutcome {
        return self.fetchImageVia(Direct, .{}, allocator, req);
    }

    /// Production dials the URI that the rules checked.
    const Direct = struct {
        fn dial(_: Direct, uri: std.Uri) error{}!std.Uri {
            return uri;
        }
    };

    /// `route` maps a checked URI to the URI that bbr dials. Only a test dials another one.
    fn fetchImageVia(self: *StdHttpClient, comptime Route: type, route: Route, allocator: Allocator, req: image.ImageRequest) error{ Canceled, OutOfMemory }!ImageOutcome {
        const first = ImageTarget.authored(req.url, req.allow_external) orelse return .blocked;
        const Fetch = struct {
            fn run(transport: *StdHttpClient, hop_route: Route, gpa: Allocator, request: image.ImageRequest, target: ImageTarget, phase: *client.Phase) error{ Canceled, OutOfMemory }!ImageOutcome {
                return transport.imageHops(hop_route, gpa, request, target, phase) catch |err| switch (err) {
                    error.Canceled => error.Canceled,
                    error.OutOfMemory => error.OutOfMemory,
                    else => .{ .failed = .{ .phase = phase.*, .err = err } },
                };
            }
        };
        const Race = union(enum) {
            fetched: error{ Canceled, OutOfMemory }!ImageOutcome,
            expired: Io.Cancelable!void,
        };
        var phase: client.Phase = .prepare;
        var buffer: [2]Race = undefined;
        var select: Io.Select(Race) = .init(self.inner.io, &buffer);
        defer while (select.cancel()) |late| freeLate(allocator, late);
        diagnostics.selectConcurrent(&select, .fetched, Fetch.run, .{ self, route, allocator, req, first, &phase }) catch |err|
            return .{ .failed = .{ .phase = .prepare, .err = err } };
        diagnostics.selectConcurrent(&select, .expired, Io.sleep, .{ self.inner.io, req.timeout, .awake }) catch |err|
            return .{ .failed = .{ .phase = .prepare, .err = err } };
        switch (try select.await()) {
            .fetched => |result| return result,
            .expired => |result| {
                try result;
                while (select.cancel()) |late| freeLate(allocator, late);
                return .{ .failed = .{ .phase = phase, .err = error.Timeout } };
            },
        }
    }

    fn freeLate(allocator: Allocator, late: anytype) void {
        switch (late) {
            .fetched => |result| if (result) |outcome| switch (outcome) {
                .loaded => |bytes| allocator.free(bytes),
                else => {},
            } else |_| {},
            .expired => {},
        }
    }

    fn imageHops(self: *StdHttpClient, route: anytype, allocator: Allocator, req: image.ImageRequest, first: ImageTarget, phase: *client.Phase) !ImageOutcome {
        phase.* = .uri;
        const origin = try route.dial(first.uri);
        var target = first;
        var credential = req.credential;
        var extra: [1]http.Header = undefined;
        var redirects: usize = 0;
        var location_buffer: [8 * 1024]u8 = undefined;
        var unused_location: []u8 = &location_buffer;
        while (true) {
            if (target.kind != .bitbucket_image) credential = null;
            phase.* = .uri;
            const uri = try route.dial(target.uri);
            var request = try self.openHop(phase, .GET, uri, origin, &credential, &extra, .{ .accept_encoding = .{ .override = "identity" } }, false);
            defer request.deinit();
            // No image connection goes back to the pool, also after a failed
            // write, and `Request.deinit` drains nothing.
            request.connection.?.closing = true;
            phase.* = .send_body;
            try request.sendBodiless();
            phase.* = .receive_head;
            var response = try request.receiveHead(&.{});
            const status: u16 = @intFromEnum(response.head.status);
            if (isRedirect(status)) {
                const location = response.head.location orelse return error.HttpRedirectLocationMissing;
                switch (ImageTarget.redirect(target, try redirectTarget(target.uri, location, &unused_location))) {
                    .follow => |next| {
                        if (redirects == max_redirects) return error.TooManyHttpRedirects;
                        target = next;
                    },
                    .open_in_browser => return .open_in_browser,
                    .blocked => return .blocked,
                    .refused => return error.ImageRedirectRefused,
                }
                redirects += 1;
                continue;
            }
            if (status != 200) return .{ .failed = .{ .phase = .receive_head, .err = error.ImageStatusRejected, .status = status } };
            if (response.head.content_length) |length| if (length > req.max_body_bytes) return .too_large;
            phase.* = .receive_body;
            var transfer_buffer: [64]u8 = undefined;
            const body = readCapped(allocator, response.reader(&transfer_buffer), req.max_body_bytes) catch |err| switch (err) {
                error.StreamTooLong => return .too_large,
                error.ReadFailed => return response.bodyErr() orelse err,
                error.OutOfMemory => return err,
            };
            // std ends a Content-Length body at the end of the stream without an error.
            if (response.head.content_length) |length| if (body.len != length) {
                allocator.free(body);
                return error.HttpBodyTruncated;
            };
            return .{ .loaded = body };
        }
    }

    /// Open one hop with identity encoding only. `extra` ends with one free
    /// slot for the Credential. std keeps `extra_headers` on a redirect to
    /// another host, so bbr follows each hop itself. Once a hop leaves the
    /// origin, `credential` stays null for every later hop.
    fn openHop(
        self: *StdHttpClient,
        phase: *client.Phase,
        method: http.Method,
        uri: std.Uri,
        origin: std.Uri,
        credential: *?[]const u8,
        extra: []http.Header,
        std_headers: http.Client.Request.Headers,
        keep_alive: bool,
    ) !http.Client.Request {
        if (!try client.sameOrigin(uri, origin)) credential.* = null;
        const headers = if (credential.*) |value| headers: {
            extra[extra.len - 1] = .{ .name = "authorization", .value = value };
            break :headers extra;
        } else extra[0 .. extra.len - 1];
        phase.* = .connect;
        try self.refuseProxy(uri, credential.* != null);
        var request = try self.inner.request(method, uri, .{
            .extra_headers = headers,
            .headers = std_headers,
            .keep_alive = keep_alive,
            .redirect_behavior = .unhandled,
        });
        if (self.track_connection_count) self.recordConnectionCount();
        request.accept_encoding = @splat(false);
        request.accept_encoding[@intFromEnum(http.ContentEncoding.identity)] = true;
        return request;
    }

    /// Fail before bbr connects when a proxy could read the request. Zig 0.16
    /// never starts TLS to the origin inside a CONNECT tunnel, and after a
    /// refused `CONNECT` it sends the whole request to the proxy in plain
    /// text. So an `https` request and a Credential request never use a proxy.
    fn refuseProxy(self: *StdHttpClient, uri: std.Uri, carries_credential: bool) error{InsecureProxy}!void {
        const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
        const proxy = if (https) self.inner.https_proxy else self.inner.http_proxy;
        if (proxy != null and (https or carries_credential)) return error.InsecureProxy;
    }

    /// Resolve `location` against `current` in `unused`, which keeps the URI
    /// bytes. A hop from `https` to any other scheme fails.
    fn redirectTarget(current: std.Uri, location: []const u8, unused: *[]u8) !std.Uri {
        if (location.len > unused.len) return error.HttpRedirectLocationOversize;
        @memcpy(unused.*[0..location.len], location);
        const next = current.resolveInPlace(location.len, unused) catch |err| switch (err) {
            error.NoSpaceLeft => return error.HttpRedirectLocationOversize,
            error.UnexpectedCharacter, error.InvalidFormat, error.InvalidPort, error.InvalidHostName => return error.HttpRedirectLocationInvalid,
        };
        if (std.ascii.eqlIgnoreCase(current.scheme, "https") and !std.ascii.eqlIgnoreCase(next.scheme, "https"))
            return error.InsecureRedirect;
        return next;
    }

    fn isRedirect(status: u16) bool {
        return switch (status) {
            301, 302, 303, 307, 308 => true,
            else => false,
        };
    }

    fn toStdMethod(m: client.Method) http.Method {
        return switch (m) {
            .GET => .GET,
            .POST => .POST,
            .PUT => .PUT,
            .DELETE => .DELETE,
        };
    }

    fn recordConnectionCount(self: *StdHttpClient) void {
        const pool = &self.inner.connection_pool;
        pool.mutex.lockUncancelable(self.inner.io);
        defer pool.mutex.unlock(self.inner.io);
        var count = pool.free_len;
        var node = pool.used.first;
        while (node) |current| : (node = current.next) count += 1;
        const previous = self.max_connection_count.load(.monotonic);
        if (count > previous) self.max_connection_count.store(count, .release);
    }
};

/// The rest of `reader`, at most `max_bytes`. It fails with `error.StreamTooLong`
/// at byte `max_bytes + 1` and never reads past it.
pub fn readCapped(allocator: Allocator, reader: *Io.Reader, max_bytes: usize) Io.Reader.LimitedAllocError![]u8 {
    return reader.allocRemaining(allocator, .limited(max_bytes + 1));
}

fn validateProxyEnvironment(environ_map: *const std.process.Environ.Map) !void {
    const proxy_names = [_][]const u8{
        "http_proxy",
        "HTTP_PROXY",
        "https_proxy",
        "HTTPS_PROXY",
        "all_proxy",
        "ALL_PROXY",
    };
    var proxy_configured = false;
    for (proxy_names) |name| {
        const value = environ_map.get(name) orelse continue;
        if (value.len == 0) continue;
        proxy_configured = true;
        const uri = std.Uri.parse(value) catch std.Uri.parseAfterScheme("http", value) catch
            return error.InvalidProxyConfiguration;
        if (uri.host == null or
            !(std.mem.eql(u8, uri.scheme, "http") or std.mem.eql(u8, uri.scheme, "https")))
            return error.InvalidProxyConfiguration;
    }
    const bypass_names = [_][]const u8{ "no_proxy", "NO_PROXY" };
    for (bypass_names) |name| {
        if (environ_map.get(name)) |value| {
            if (proxy_configured and value.len != 0) return error.InvalidProxyConfiguration;
        }
    }
}

fn retryAfterFromHead(head: http.Client.Response.Head, now_seconds: i64) ?u64 {
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after"))
            return parseRetryAfter(header.value, now_seconds);
    }
    return null;
}

/// Parse the two Retry-After wire forms from RFC 9110. `now_seconds` is passed
/// in so parsing remains deterministic and the HTTP adapter is the only clock
/// reader. Expired dates and values that cannot be represented in milliseconds
/// are deliberately ignored.
pub fn parseRetryAfter(value: []const u8, now_seconds: i64) ?u64 {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    if (std.fmt.parseInt(u64, trimmed, 10)) |seconds| {
        const milliseconds = std.math.mul(u64, seconds, std.time.ms_per_s) catch |err| switch (err) {
            error.Overflow => return null,
        };
        return if (milliseconds <= std.math.maxInt(i64)) milliseconds else null;
    } else |_| {}

    const target = parseHttpDate(trimmed) orelse return null;
    if (target <= now_seconds) return null;
    const delay: u64 = @intCast(target - now_seconds);
    const milliseconds = std.math.mul(u64, delay, std.time.ms_per_s) catch |err| switch (err) {
        error.Overflow => return null,
    };
    return if (milliseconds <= std.math.maxInt(i64)) milliseconds else null;
}

fn parseHttpDate(value: []const u8) ?i64 {
    // IMF-fixdate: Sun, 06 Nov 1994 08:49:37 GMT
    if (value.len != 29 or !std.mem.eql(u8, value[3..5], ", ") or
        value[7] != ' ' or value[11] != ' ' or value[16] != ' ' or
        value[19] != ':' or value[22] != ':' or !std.mem.eql(u8, value[25..], " GMT")) return null;
    const weekday = parseWeekday(value[0..3]) orelse return null;
    const day = std.fmt.parseInt(u8, value[5..7], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };
    const month = parseMonth(value[8..11]) orelse return null;
    const year = std.fmt.parseInt(u16, value[12..16], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };
    const hour = std.fmt.parseInt(u8, value[17..19], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };
    const minute = std.fmt.parseInt(u8, value[20..22], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };
    const second = std.fmt.parseInt(u8, value[23..25], 10) catch |err| switch (err) {
        error.InvalidCharacter, error.Overflow => return null,
    };
    if (year < 1970 or day == 0 or day > daysInMonth(year, month) or hour > 23 or minute > 59 or second > 59) return null;

    var days: i64 = 0;
    var current_year: u16 = 1970;
    while (current_year < year) : (current_year += 1) days += if (isLeap(current_year)) 366 else 365;
    var current_month: u8 = 1;
    while (current_month < month) : (current_month += 1) days += daysInMonth(year, current_month);
    days += day - 1;
    if (@as(u8, @intCast(@mod(days + 4, 7))) != weekday) return null;
    return days * std.time.s_per_day + @as(i64, hour) * std.time.s_per_hour + @as(i64, minute) * std.time.s_per_min + second;
}

fn parseWeekday(value: []const u8) ?u8 {
    const names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    for (names, 0..) |name, weekday| if (std.mem.eql(u8, value, name)) return @intCast(weekday);
    return null;
}

fn parseMonth(value: []const u8) ?u8 {
    const names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    for (names, 1..) |name, month| if (std.mem.eql(u8, value, name)) return @intCast(month);
    return null;
}

fn isLeap(year: u16) bool {
    return year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
}

fn daysInMonth(year: u16, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeap(year)) 29 else 28,
        else => 0,
    };
}

test "Retry-After parses delay-seconds and HTTP-date forms" {
    const testing = std.testing;
    try testing.expectEqual(@as(?u64, 12_000), parseRetryAfter("12", 0));
    const now = parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT").?;
    try testing.expectEqual(@as(?u64, 3_000), parseRetryAfter("Sun, 06 Nov 1994 08:49:40 GMT", now));
}

test "Retry-After rejects malformed overflowing and expired guidance" {
    const testing = std.testing;
    const now = parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT").?;
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("-1", now));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("18446744073709551615", now));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", now));
    try testing.expectEqual(@as(?u64, null), parseRetryAfter("tomorrow", now));
}

test "Retry-After header matching is case-insensitive" {
    const head = try http.Client.Response.Head.parse(
        "HTTP/1.1 503 Service Unavailable\r\nrEtRy-AfTeR: 7\r\ncontent-length: 0\r\n\r\n",
    );
    try std.testing.expectEqual(@as(?u64, 7_000), retryAfterFromHead(head, 0));
}

test "default proxies load lowercase and uppercase standard variables" {
    const testing = std.testing;
    const cases = [_]struct { name: []const u8, http: bool, https: bool }{
        .{ .name = "http_proxy", .http = true, .https = false },
        .{ .name = "HTTP_PROXY", .http = true, .https = false },
        .{ .name = "https_proxy", .http = false, .https = true },
        .{ .name = "HTTPS_PROXY", .http = false, .https = true },
        .{ .name = "all_proxy", .http = true, .https = true },
        .{ .name = "ALL_PROXY", .http = true, .https = true },
    };
    for (cases) |case| {
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        try environment.put(case.name, "http://proxy.example:8080");
        var transport = StdHttpClient.init(testing.allocator, testing.io);
        defer transport.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        try transport.initDefaultProxies(arena.allocator(), &environment);

        try testing.expectEqual(case.http, transport.inner.http_proxy != null);
        try testing.expectEqual(case.https, transport.inner.https_proxy != null);
        if (transport.inner.http_proxy) |proxy|
            try testing.expectEqualStrings("proxy.example", proxy.host.bytes);
        if (transport.inner.https_proxy) |proxy|
            try testing.expectEqualStrings("proxy.example", proxy.host.bytes);
    }
}

test "invalid and unsupported proxy configuration stops without a direct fallback" {
    const testing = std.testing;
    const cases = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "HTTP_PROXY", .value = "ftp://proxy.example" },
        .{ .name = "https_proxy", .value = "http://[" },
    };
    for (cases) |case| {
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        try environment.put(case.name, case.value);
        var transport = StdHttpClient.init(testing.allocator, testing.io);
        defer transport.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        try testing.expectError(
            error.InvalidProxyConfiguration,
            transport.initDefaultProxies(arena.allocator(), &environment),
        );
        try testing.expect(transport.inner.http_proxy == null);
        try testing.expect(transport.inner.https_proxy == null);
    }
}

test "bypass-only proxy environment permits direct access" {
    const testing = std.testing;
    for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |name| {
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        try environment.put(name, "localhost,127.0.0.1");
        var transport = StdHttpClient.init(testing.allocator, testing.io);
        defer transport.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        try transport.initDefaultProxies(arena.allocator(), &environment);
        try testing.expect(transport.inner.http_proxy == null);
        try testing.expect(transport.inner.https_proxy == null);
    }
}

test "proxy with unsupported bypass list stops without a direct fallback" {
    const testing = std.testing;
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    try environment.put("HTTP_PROXY", "http://proxy.example:8080");
    try environment.put("NO_PROXY", "api.bitbucket.org");
    var transport = StdHttpClient.init(testing.allocator, testing.io);
    defer transport.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(
        error.InvalidProxyConfiguration,
        transport.initDefaultProxies(arena.allocator(), &environment),
    );
    try testing.expect(transport.inner.http_proxy == null);
    try testing.expect(transport.inner.https_proxy == null);
}

test "one StdHttpClient overlaps two local requests and cleans up" {
    const net = std.Io.net;
    var address = try net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    var release: std.atomic.Value(bool) = .init(false);
    var accepted: std.atomic.Value(usize) = .init(0);
    var server_future = try std.testing.io.concurrent(serveTwo, .{ &server, &release, &accepted, std.testing.io });
    defer server_future.await(std.testing.io) catch {};

    var transport = StdHttpClient.init(std.testing.allocator, std.testing.io);
    defer transport.deinit();
    transport.enableConnectionCountTracking();
    const port = server.socket.address.getPort();
    const first_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/first", .{port});
    defer std.testing.allocator.free(first_url);
    const second_url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/second", .{port});
    defer std.testing.allocator.free(second_url);
    const http_client = transport.httpClient();
    var first = try std.testing.io.concurrent(localGet, .{ http_client, first_url });
    defer first.await(std.testing.io) catch {};
    var second = try std.testing.io.concurrent(localGet, .{ http_client, second_url });
    defer second.await(std.testing.io) catch {};
    defer release.store(true, .release);

    try spinUntilAtLeast(&accepted, 2);
    release.store(true, .release);
    try first.await(std.testing.io);
    try second.await(std.testing.io);
    try server_future.await(std.testing.io);
    try std.testing.expectEqual(@as(usize, 2), transport.maxConnectionCount());
}

test "cancelation ends a request to a server that never answers" {
    const io = std.testing.io;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var transport = StdHttpClient.init(std.testing.allocator, io);
    defer transport.deinit();
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/stalled", .{server.socket.address.getPort()});
    defer std.testing.allocator.free(url);
    var request = try io.concurrent(localGet, .{ transport.httpClient(), url });
    const stream = try server.accept(io);
    defer stream.close(io);
    // A Session load timeout depends on this: only cancelation ends the request.
    if (request.cancel(io)) |_| return error.TestUnexpectedResult else |_| {}
}

fn localGet(http_client: HttpClient, url: []const u8) !void {
    const response = try http_client.send(std.heap.page_allocator, .{ .method = .GET, .url = url });
    defer std.heap.page_allocator.free(response.body);
    if (response.status != 200) return error.UnexpectedStatus;
}

fn spinUntilAtLeast(value: *std.atomic.Value(usize), minimum: usize) !void {
    for (0..100_000_000) |_| {
        if (value.load(.acquire) >= minimum) return;
        std.atomic.spinLoopHint();
    }
    return error.TestTimeout;
}

fn serveTwo(server: *std.Io.net.Server, release: *std.atomic.Value(bool), accepted: *std.atomic.Value(usize), io: Io) !void {
    var first = try diagnostics.concurrent(io, serveOne, .{ try server.accept(io), release, accepted, io });
    var second = try diagnostics.concurrent(io, serveOne, .{ try server.accept(io), release, accepted, io });
    try first.await(io);
    try second.await(io);
}

fn serveOne(stream: std.Io.net.Stream, release: *std.atomic.Value(bool), accepted: *std.atomic.Value(usize), io: Io) !void {
    defer stream.close(io);
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
    }
    _ = accepted.fetchAdd(1, .release);
    while (!release.load(.acquire)) std.atomic.spinLoopHint();
    var write_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok");
    try writer.interface.flush();
}

const credential_value = "Basic Y3JlZGVudGlhbC1tYXJrZXI=";
const credential_marker = "Y3JlZGVudGlhbC1tYXJrZXI";

/// One accepted connection of a fake peer. The peer answers the Nth request
/// head on the connection with `replies[N]` and records every byte it reads.
/// A cancel does not reliably end a blocked `accept`, so `finishPeer` ends it.
const PeerConnection = struct {
    replies: []const []const u8,
    received: [8192]u8 = undefined,
    received_len: usize = 0,

    fn bytes(self: *const PeerConnection) []const u8 {
        return self.received[0..self.received_len];
    }
};

fn servePeer(server: *std.Io.net.Server, connections: []PeerConnection, io: Io) !void {
    for (connections) |*connection| {
        const stream = try server.accept(io);
        defer stream.close(io);
        var read_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var write_buffer: [256]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        var answered: usize = 0;
        while (answered < connection.replies.len) {
            // The client closes a connection that it refuses before it writes.
            const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream, error.ReadFailed => break,
                error.StreamTooLong => return err,
            };
            const free = connection.received.len - connection.received_len;
            const kept = @min(free, line.len);
            @memcpy(connection.received[connection.received_len..][0..kept], line[0..kept]);
            connection.received_len += kept;
            if (!std.mem.eql(u8, line, "\r\n")) continue;
            try writer.interface.writeAll(connection.replies[answered]);
            try writer.interface.flush();
            answered += 1;
        }
    }
}

/// Wait for a peer after the client returns. The client opened its
/// connections already, so one empty connection per listed connection ends
/// each `accept` that the client did not reach. Spare ones stay unaccepted.
fn finishPeer(peer: anytype, server: *std.Io.net.Server, connections: usize) !void {
    const io = std.testing.io;
    for (0..connections) |_| {
        const stream = try server.socket.address.connect(io, .{ .mode = .stream });
        stream.close(io);
    }
    try peer.await(io);
}

fn credentialGet(http_client: HttpClient, url: []const u8) anyerror!Response {
    return http_client.send(std.testing.allocator, .{ .method = .GET, .url = url, .credential = credential_value });
}

fn credentialSend(transport: *StdHttpClient, url: []const u8) anyerror!void {
    const response = try credentialGet(transport.httpClient(), url);
    std.testing.allocator.free(response.body);
}

const ok_close = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok";
const tunnel_open = "HTTP/1.1 200 Connection established\r\n\r\n";

fn expectCredentialProxyRefusal(variable: []const u8, proxy_scheme: []const u8, url: []const u8, connections: []PeerConnection, comptime request: fn (*StdHttpClient, []const u8) anyerror!void) !void {
    const io = std.testing.io;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const proxy_url = try std.fmt.allocPrint(std.testing.allocator, "{s}://127.0.0.1:{d}", .{ proxy_scheme, server.socket.address.getPort() });
    defer std.testing.allocator.free(proxy_url);
    try environment.put(variable, proxy_url);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var transport = StdHttpClient.init(std.testing.allocator, io);
    defer transport.deinit();
    try transport.initDefaultProxies(arena.allocator(), &environment);
    // A set clock skips the system certificate scan, so the test reads no host state.
    transport.inner.now = Io.Clock.real.now(io);

    var peer = try diagnostics.concurrent(io, servePeer, .{ &server, connections, io });
    const result = request(&transport, url);
    try finishPeer(&peer, &server, connections.len);
    for (connections) |connection|
        try std.testing.expect(std.mem.indexOf(u8, connection.bytes(), credential_marker) == null);
    try std.testing.expectError(error.InsecureProxy, result);
}

test "credential transport: a proxy that refuses CONNECT never receives the Credential" {
    // std opens a second connection for its plain proxy fallback.
    var connections = [_]PeerConnection{
        .{ .replies = &.{"HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n"} },
        .{ .replies = &.{ok_close} },
    };
    try expectCredentialProxyRefusal("https_proxy", "http", "https://api.bitbucket.org/2.0/user", &connections, credentialSend);
}

test "credential transport: a CONNECT tunnel without TLS never carries the Credential" {
    var connections = [_]PeerConnection{.{ .replies = &.{ tunnel_open, ok_close } }};
    try expectCredentialProxyRefusal("https_proxy", "http", "https://api.bitbucket.org/2.0/user", &connections, credentialSend);
}

test "credential transport: an https proxy never receives the Credential" {
    // std ends TLS at the proxy and never starts TLS to the origin inside the tunnel.
    // bbr refuses before it connects, so the peer gets only the empty connection of finishPeer.
    var connections = [_]PeerConnection{.{ .replies = &.{} }};
    try expectCredentialProxyRefusal("https_proxy", "https", "https://api.bitbucket.org/2.0/user", &connections, credentialSend);
}

test "credential transport: an http proxy never receives the Credential of an http request" {
    var connections = [_]PeerConnection{.{ .replies = &.{ tunnel_open, ok_close } }};
    try expectCredentialProxyRefusal("http_proxy", "http", "http://bitbucket.test/2.0/user", &connections, credentialSend);
}

fn redirectTo(allocator: Allocator, port: u16, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1:{d}{s}\r\ncontent-length: 0\r\nconnection: close\r\n\r\n", .{ port, path });
}

test "credential transport: a redirect to another origin gets no Credential" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var origin = try address.listen(io, .{});
    defer origin.deinit(io);
    var other = try address.listen(io, .{});
    defer other.deinit(io);
    const redirect = try redirectTo(allocator, other.socket.address.getPort(), "/next");
    defer allocator.free(redirect);
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/start", .{origin.socket.address.getPort()});
    defer allocator.free(url);
    var transport = StdHttpClient.init(allocator, io);
    defer transport.deinit();

    var origin_connections = [_]PeerConnection{.{ .replies = &.{redirect} }};
    var other_connections = [_]PeerConnection{.{ .replies = &.{ok_close} }};
    var origin_peer = try diagnostics.concurrent(io, servePeer, .{ &origin, &origin_connections, io });
    var other_peer = try diagnostics.concurrent(io, servePeer, .{ &other, &other_connections, io });
    const result = credentialGet(transport.httpClient(), url);
    try finishPeer(&origin_peer, &origin, origin_connections.len);
    try finishPeer(&other_peer, &other, other_connections.len);
    const response = try result;
    defer allocator.free(response.body);

    try std.testing.expect(std.mem.indexOf(u8, origin_connections[0].bytes(), "authorization: " ++ credential_value ++ "\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, other_connections[0].bytes(), "GET /next ") != null);
    try std.testing.expect(std.mem.indexOf(u8, other_connections[0].bytes(), credential_marker) == null);
    try std.testing.expectEqual(@as(u16, 200), response.status);
}

test "credential transport: a redirect on the same origin keeps the Credential" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var origin = try address.listen(io, .{});
    defer origin.deinit(io);
    const port = origin.socket.address.getPort();
    const redirect = try redirectTo(allocator, port, "/next");
    defer allocator.free(redirect);
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/start", .{port});
    defer allocator.free(url);
    var transport = StdHttpClient.init(allocator, io);
    defer transport.deinit();

    var connections = [_]PeerConnection{ .{ .replies = &.{redirect} }, .{ .replies = &.{ok_close} } };
    var peer = try diagnostics.concurrent(io, servePeer, .{ &origin, &connections, io });
    const result = credentialGet(transport.httpClient(), url);
    try finishPeer(&peer, &origin, connections.len);
    const response = try result;
    defer allocator.free(response.body);

    try std.testing.expect(std.mem.indexOf(u8, connections[1].bytes(), "GET /next ") != null);
    try std.testing.expect(std.mem.indexOf(u8, connections[1].bytes(), "authorization: " ++ credential_value ++ "\r\n") != null);
    try std.testing.expectEqual(@as(u16, 200), response.status);
}

test "credential transport: a redirect with no Location retires its connection" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var origin = try address.listen(io, .{});
    defer origin.deinit(io);
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/start", .{origin.socket.address.getPort()});
    defer allocator.free(url);
    var transport = StdHttpClient.init(allocator, io);
    defer transport.deinit();

    var connections = [_]PeerConnection{.{ .replies = &.{"HTTP/1.1 302 Found\r\ncontent-length: 0\r\n\r\n"} }};
    var peer = try diagnostics.concurrent(io, servePeer, .{ &origin, &connections, io });
    const result = credentialGet(transport.httpClient(), url);
    try finishPeer(&peer, &origin, connections.len);

    try std.testing.expectError(error.HttpRedirectLocationMissing, result);
    try std.testing.expectEqual(@as(usize, 0), transport.inner.connection_pool.free_len);
}

test "credential transport: a redirect from https to http fails" {
    var buffer: [256]u8 = undefined;
    var unused: []u8 = &buffer;
    const current = try std.Uri.parse("https://api.bitbucket.org/2.0/user");
    try std.testing.expectError(error.InsecureRedirect, StdHttpClient.redirectTarget(current, "http://api.bitbucket.org/2.0/user", &unused));
    const next = try StdHttpClient.redirectTarget(current, "/2.0/users/me", &unused);
    try std.testing.expectEqualStrings("https", next.scheme);
    try std.testing.expectEqualStrings("/2.0/users/me", next.path.percent_encoded);
}

test "credential transport: an origin is the scheme, the host, and the port" {
    const origin = try std.Uri.parse("https://api.bitbucket.org/2.0/user");
    const cases = [_]struct { url: []const u8, same: bool }{
        .{ .url = "https://API.bitbucket.org:443/2.0/repositories", .same = true },
        .{ .url = "https://api.bitbucket.org:8443/2.0/user", .same = false },
        .{ .url = "https://bitbucket.org/2.0/user", .same = false },
        .{ .url = "http://api.bitbucket.org/2.0/user", .same = false },
    };
    for (cases) |case|
        try std.testing.expectEqual(case.same, try client.sameOrigin(origin, try std.Uri.parse(case.url)));
}

/// Dials each listed host at a loopback port over plain http, so the rules
/// still see the real `https` URI. An unrouted host fails.
const TestRoute = struct {
    hosts: []const Entry,

    const Entry = struct { host: []const u8, port: u16 };

    fn dial(route: TestRoute, uri: std.Uri) !std.Uri {
        const host = switch (uri.host.?) {
            .raw, .percent_encoded => |bytes| bytes,
        };
        for (route.hosts) |entry| if (std.ascii.eqlIgnoreCase(entry.host, host))
            return .{ .scheme = "http", .host = .{ .raw = "127.0.0.1" }, .port = entry.port, .path = uri.path, .query = uri.query };
        return error.UnroutedHost;
    }
};

const ImageHost = struct {
    name: []const u8,
    connections: []PeerConnection,
};

const max_image_hosts = 3;

fn fetchImageLoopback(hosts: []const ImageHost, req: image.ImageRequest) !ImageOutcome {
    const io = std.testing.io;
    var transport = StdHttpClient.init(std.testing.allocator, io);
    defer transport.deinit();
    var servers: [max_image_hosts]std.Io.net.Server = undefined;
    var entries: [max_image_hosts]TestRoute.Entry = undefined;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    for (hosts, 0..) |host, index| {
        servers[index] = try address.listen(io, .{});
        entries[index] = .{ .host = host.name, .port = servers[index].socket.address.getPort() };
    }
    defer for (servers[0..hosts.len]) |*server| server.deinit(io);
    var peers: [max_image_hosts]std.Io.Future(@typeInfo(@TypeOf(servePeer)).@"fn".return_type.?) = undefined;
    for (hosts, 0..) |host, index| peers[index] = try diagnostics.concurrent(io, servePeer, .{ &servers[index], host.connections, io });
    const outcome = try transport.fetchImageVia(TestRoute, .{ .hosts = entries[0..hosts.len] }, std.testing.allocator, req);
    for (hosts, 0..) |host, index| try finishPeer(&peers[index], &servers[index], host.connections.len);
    return outcome;
}

fn expectFailed(outcome: ImageOutcome, err: anyerror) !void {
    switch (outcome) {
        .failed => |failed| try std.testing.expectEqual(err, failed.err),
        else => {
            std.debug.print("expected failed {t}, got {any}\n", .{ err, outcome });
            return error.TestExpectedFailed;
        },
    }
}

fn expectLoaded(outcome: ImageOutcome, body: []const u8) !void {
    switch (outcome) {
        .loaded => |bytes| {
            defer std.testing.allocator.free(bytes);
            try std.testing.expectEqualStrings(body, bytes);
        },
        else => {
            std.debug.print("expected loaded, got {any}\n", .{outcome});
            return error.TestExpectedLoaded;
        },
    }
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const test_image_url = "https://bitbucket.org/repo/a1b2c3d4e5/images/shot.png";
const test_image_path = "/repo/a1b2c3d4e5/images/shot.png";
const storage_url = "https://bbuseruploads.s3.amazonaws.com/f0e1d2c3?Signature=fake-signature";
const image_ok = "HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\npng";
const authorization_line = "authorization: " ++ credential_value ++ "\r\n";

fn found(comptime location: []const u8) []const u8 {
    return "HTTP/1.1 302 Found\r\nlocation: " ++ location ++ "\r\ncontent-length: 0\r\n\r\n";
}

test "credential transport: image the Bitbucket image hop gets the Credential and storage gets none" {
    var bitbucket = [_]PeerConnection{.{ .replies = &.{found(storage_url)} }};
    var storage = [_]PeerConnection{.{ .replies = &.{image_ok} }};
    const outcome = try fetchImageLoopback(&.{
        .{ .name = "bitbucket.org", .connections = &bitbucket },
        .{ .name = "bbuseruploads.s3.amazonaws.com", .connections = &storage },
    }, .{ .url = test_image_url, .credential = credential_value });
    try expectLoaded(outcome, "png");
    try std.testing.expect(contains(bitbucket[0].bytes(), "GET " ++ test_image_path ++ " "));
    try std.testing.expect(contains(bitbucket[0].bytes(), authorization_line));
    try std.testing.expect(contains(bitbucket[0].bytes(), "accept-encoding: identity\r\n"));
    try std.testing.expect(contains(bitbucket[0].bytes(), "connection: close\r\n"));
    try std.testing.expect(contains(storage[0].bytes(), "GET /f0e1d2c3?Signature=fake-signature "));
    try std.testing.expect(!contains(storage[0].bytes(), credential_marker));
}

test "credential transport: image a second storage hop is refused with no request" {
    var bitbucket = [_]PeerConnection{.{ .replies = &.{found(storage_url)} }};
    var storage = [_]PeerConnection{ .{ .replies = &.{found("https://bbuseruploads.s3.amazonaws.com/other?Signature=fake")} }, .{ .replies = &.{image_ok} } };
    const outcome = try fetchImageLoopback(&.{
        .{ .name = "bitbucket.org", .connections = &bitbucket },
        .{ .name = "bbuseruploads.s3.amazonaws.com", .connections = &storage },
    }, .{ .url = test_image_url, .credential = credential_value });
    try expectFailed(outcome, error.ImageRedirectRefused);
    try std.testing.expect(!contains(storage[0].bytes(), credential_marker));
    try std.testing.expectEqual(@as(usize, 0), storage[1].bytes().len);
}

test "credential transport: image a storage host as the authored URL sends nothing with external off" {
    var storage = [_]PeerConnection{.{ .replies = &.{image_ok} }};
    const outcome = try fetchImageLoopback(&.{.{ .name = "bbuseruploads.s3.amazonaws.com", .connections = &storage }}, .{ .url = storage_url, .credential = credential_value });
    try std.testing.expectEqual(ImageOutcome.blocked, outcome);
    try std.testing.expectEqual(@as(usize, 0), storage[0].bytes().len);
}

test "credential transport: image an external host after an image path gets no request" {
    var bitbucket = [_]PeerConnection{.{ .replies = &.{found("https://images.example.com/shot.png")} }};
    var external = [_]PeerConnection{.{ .replies = &.{image_ok} }};
    const outcome = try fetchImageLoopback(&.{
        .{ .name = "bitbucket.org", .connections = &bitbucket },
        .{ .name = "images.example.com", .connections = &external },
    }, .{ .url = test_image_url, .credential = credential_value, .allow_external = true });
    try expectFailed(outcome, error.ImageRedirectRefused);
    try std.testing.expectEqual(@as(usize, 0), external[0].bytes().len);
}

test "credential transport: image sign-in redirects open in the browser with no request" {
    for ([_][]const u8{
        found("https://bitbucket.org/account/signin/?next=/repo/a1b2c3d4e5/images/shot.png"),
        found("/account/login"),
        found("https://id.atlassian.com/login"),
        found("https://auth.atlassian.com/authorize"),
    }) |reply| {
        var bitbucket = [_]PeerConnection{ .{ .replies = &.{reply} }, .{ .replies = &.{image_ok} } };
        const outcome = try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &bitbucket }}, .{ .url = test_image_url, .credential = credential_value });
        try std.testing.expectEqual(ImageOutcome.open_in_browser, outcome);
        try std.testing.expectEqual(@as(usize, 0), bitbucket[1].bytes().len);
    }
}

test "credential transport: image three redirects load and a fourth fails" {
    const next = found("/repo/a1b2c3d4e5/images/next.png");
    var three = [_]PeerConnection{ .{ .replies = &.{next} }, .{ .replies = &.{next} }, .{ .replies = &.{next} }, .{ .replies = &.{image_ok} } };
    try expectLoaded(try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &three }}, .{ .url = test_image_url, .credential = credential_value }), "png");
    try std.testing.expect(contains(three[3].bytes(), "GET /repo/a1b2c3d4e5/images/next.png "));
    try std.testing.expect(contains(three[3].bytes(), authorization_line));

    var four = [_]PeerConnection{ .{ .replies = &.{next} }, .{ .replies = &.{next} }, .{ .replies = &.{next} }, .{ .replies = &.{next} }, .{ .replies = &.{image_ok} } };
    try expectFailed(try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &four }}, .{ .url = test_image_url }), error.TooManyHttpRedirects);
    try std.testing.expectEqual(@as(usize, 0), four[4].bytes().len);
}

test "credential transport: image a sign-in redirect after three redirects opens in the browser" {
    const next = found("/repo/a1b2c3d4e5/images/next.png");
    var bitbucket = [_]PeerConnection{ .{ .replies = &.{next} }, .{ .replies = &.{next} }, .{ .replies = &.{next} }, .{ .replies = &.{found("/account/signin/")} } };
    const outcome = try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &bitbucket }}, .{ .url = test_image_url, .credential = credential_value });
    try std.testing.expectEqual(ImageOutcome.open_in_browser, outcome);
}

test "credential transport: image a redirect from https to http fails" {
    var bitbucket = [_]PeerConnection{ .{ .replies = &.{found("http://bitbucket.org/repo/a1b2c3d4e5/images/next.png")} }, .{ .replies = &.{image_ok} } };
    const outcome = try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &bitbucket }}, .{ .url = test_image_url, .credential = credential_value });
    try expectFailed(outcome, error.InsecureRedirect);
    try std.testing.expectEqual(@as(usize, 0), bitbucket[1].bytes().len);
}

test "credential transport: image external hosts open no connection while the setting is off" {
    var external = [_]PeerConnection{.{ .replies = &.{image_ok} }};
    const outcome = try fetchImageLoopback(&.{.{ .name = "images.example.com", .connections = &external }}, .{ .url = "https://images.example.com/shot.png", .credential = credential_value });
    try std.testing.expectEqual(ImageOutcome.blocked, outcome);
    try std.testing.expectEqual(@as(usize, 0), external[0].bytes().len);
}

test "credential transport: image an external host never gets the Credential" {
    var external = [_]PeerConnection{.{ .replies = &.{image_ok} }};
    const outcome = try fetchImageLoopback(&.{.{ .name = "images.example.com", .connections = &external }}, .{ .url = "https://images.example.com/shot.png?w=1", .credential = credential_value, .allow_external = true });
    try expectLoaded(outcome, "png");
    try std.testing.expect(contains(external[0].bytes(), "GET /shot.png?w=1 "));
    try std.testing.expect(!contains(external[0].bytes(), credential_marker));
}

test "credential transport: image an external redirect to a private host is blocked with no connection" {
    for ([_][]const u8{
        found("https://127.0.0.1/shot.png"),
        found("https://localhost/shot.png"),
        found("https://intranet/shot.png"),
        found("https://images.example.com:8443/shot.png"),
    }) |reply| {
        var external = [_]PeerConnection{ .{ .replies = &.{reply} }, .{ .replies = &.{image_ok} } };
        const outcome = try fetchImageLoopback(&.{.{ .name = "images.example.com", .connections = &external }}, .{ .url = "https://images.example.com/shot.png", .allow_external = true });
        try std.testing.expectEqual(ImageOutcome.blocked, outcome);
        try std.testing.expectEqual(@as(usize, 0), external[1].bytes().len);
    }
    // std refuses the IPv6 literal while it resolves the Location, before the rules see it.
    var external = [_]PeerConnection{ .{ .replies = &.{found("https://[::1]/shot.png")} }, .{ .replies = &.{image_ok} } };
    const outcome = try fetchImageLoopback(&.{.{ .name = "images.example.com", .connections = &external }}, .{ .url = "https://images.example.com/shot.png", .allow_external = true });
    try expectFailed(outcome, error.HttpRedirectLocationInvalid);
    try std.testing.expectEqual(@as(usize, 0), external[1].bytes().len);
}

test "credential transport: image a proxy that refuses CONNECT never receives the Credential" {
    var connections = [_]PeerConnection{
        .{ .replies = &.{"HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n"} },
        .{ .replies = &.{ok_close} },
    };
    try expectCredentialProxyRefusal("https_proxy", "http", test_image_url, &connections, credentialImage);
}

fn credentialImage(transport: *StdHttpClient, url: []const u8) anyerror!void {
    switch (try transport.fetchImage(std.testing.allocator, .{ .url = url, .credential = credential_value })) {
        .loaded => |bytes| std.testing.allocator.free(bytes),
        .failed => |failed| return failed.err,
        else => {},
    }
}

test "image transport: the default limits are 10 MiB and 20 s" {
    const defaults: image.ImageRequest = .{ .url = test_image_url };
    try std.testing.expectEqual(@as(usize, 10 * 1024 * 1024), defaults.max_body_bytes);
    try std.testing.expectEqual(Io.Duration.fromSeconds(20), defaults.timeout);
}

fn fetchOne(reply: []const u8, max_body_bytes: usize) !ImageOutcome {
    // A second reply that never comes keeps the peer reading, so the peer never closes first.
    var bitbucket = [_]PeerConnection{.{ .replies = &.{ reply, "" } }};
    return fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &bitbucket }}, .{
        .url = test_image_url,
        .max_body_bytes = max_body_bytes,
        .timeout = .fromSeconds(5),
    });
}

test "image transport: a Content-Length above the limit is too large before any body byte" {
    try std.testing.expectEqual(ImageOutcome.too_large, try fetchOne("HTTP/1.1 200 OK\r\ncontent-length: 17\r\n\r\n", 16));
}

test "image transport: a chunked body of exactly the limit loads" {
    try expectLoaded(try fetchOne("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n10\r\n0123456789abcdef\r\n0\r\n\r\n", 16), "0123456789abcdef");
}

test "image transport: a chunked body one byte above the limit stops the read" {
    try std.testing.expectEqual(ImageOutcome.too_large, try fetchOne("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n11\r\n0123456789abcdefg\r\n", 16));
}

test "image transport: a compressed body fails" {
    try expectFailed(try fetchOne("HTTP/1.1 200 OK\r\ncontent-encoding: gzip\r\ncontent-length: 3\r\n\r\npng", 16), error.HttpContentEncodingUnsupported);
}

test "image transport: a body shorter than its Content-Length fails" {
    var bitbucket = [_]PeerConnection{.{ .replies = &.{"HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\npng"} }};
    const outcome = try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &bitbucket }}, .{ .url = test_image_url, .timeout = .fromSeconds(5) });
    switch (outcome) {
        .failed => |failed| try std.testing.expectEqual(client.Phase.receive_body, failed.phase),
        else => {
            std.debug.print("expected failed, got {any}\n", .{outcome});
            return error.TestExpectedFailed;
        },
    }
}

test "image transport: a status other than 200 fails with the status" {
    const outcome = try fetchOne("HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n", 16);
    try expectFailed(outcome, error.ImageStatusRejected);
    try std.testing.expectEqual(@as(?u16, 404), outcome.failed.status);
}

/// Accepts one connection, reads until the client closes it, and never answers.
fn serveSilent(server: *std.Io.net.Server, accepted: *std.atomic.Value(usize), io: Io) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    _ = accepted.fetchAdd(1, .release);
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    _ = reader.interface.discardRemaining() catch |err| switch (err) {
        error.ReadFailed => {},
    };
}

/// Ends the `accept` of `serveSilent` when the client never connected, then waits for the peer.
fn finishSilent(peer: anytype, server: *std.Io.net.Server, accepted: *std.atomic.Value(usize)) !void {
    if (accepted.load(.acquire) == 0) (try server.socket.address.connect(std.testing.io, .{ .mode = .stream })).close(std.testing.io);
    try peer.await(std.testing.io);
}

test "image transport: the time limit ends a fetch from a peer that never answers" {
    const io = std.testing.io;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var accepted: std.atomic.Value(usize) = .init(0);
    var peer = try diagnostics.concurrent(io, serveSilent, .{ &server, &accepted, io });
    var transport = StdHttpClient.init(std.testing.allocator, io);
    defer transport.deinit();
    const route: TestRoute = .{ .hosts = &.{.{ .host = "bitbucket.org", .port = server.socket.address.getPort() }} };
    const outcome = transport.fetchImageVia(TestRoute, route, std.testing.allocator, .{ .url = test_image_url, .timeout = .fromMilliseconds(200) });
    try finishSilent(&peer, &server, &accepted);
    const failed = switch (try outcome) {
        .failed => |failed| failed,
        else => |other| {
            std.debug.print("expected failed, got {any}\n", .{other});
            return error.TestExpectedFailed;
        },
    };
    try std.testing.expectEqual(ImageOutcome.Failed{ .phase = .receive_head, .err = error.Timeout }, failed);
}

test "image transport: the time limit ends a fetch that stalls in the body" {
    const stalled = "HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\npng";
    var bitbucket = [_]PeerConnection{.{ .replies = &.{ stalled, "" } }};
    const outcome = try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &bitbucket }}, .{ .url = test_image_url, .timeout = .fromMilliseconds(200) });
    try std.testing.expectEqual(ImageOutcome.Failed{ .phase = .receive_body, .err = error.Timeout }, outcome.failed);
}

fn fetchRouted(transport: *StdHttpClient, route: TestRoute) error{ Canceled, OutOfMemory }!ImageOutcome {
    return transport.fetchImageVia(TestRoute, route, std.testing.allocator, .{ .url = test_image_url });
}

test "image transport: a cancel of the caller returns error.Canceled" {
    const io = std.testing.io;
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var accepted: std.atomic.Value(usize) = .init(0);
    var peer = try diagnostics.concurrent(io, serveSilent, .{ &server, &accepted, io });
    var transport = StdHttpClient.init(std.testing.allocator, io);
    defer transport.deinit();
    const route: TestRoute = .{ .hosts = &.{.{ .host = "bitbucket.org", .port = server.socket.address.getPort() }} };
    var fetch = try diagnostics.concurrent(io, fetchRouted, .{ &transport, route });
    const reached = spinUntilAtLeast(&accepted, 1);
    const result = fetch.cancel(io);
    try finishSilent(&peer, &server, &accepted);
    try reached;
    if (result) |outcome| {
        std.debug.print("expected error.Canceled, got {any}\n", .{outcome});
        if (outcome == .loaded) std.testing.allocator.free(outcome.loaded);
        return error.TestExpectedCanceled;
    } else |err| try std.testing.expectEqual(error.Canceled, err);
}

test "credential transport: image outcomes and records hold no URL and no Credential" {
    const sentinels = [_][]const u8{ "SentinelHash", "SentinelFile", "SentinelSignature", credential_marker };
    const authored = "https://bitbucket.org/repo/SentinelHash/images/SentinelFile.png";
    const signed = found("https://bbuseruploads.s3.amazonaws.com/x?Signature=SentinelSignature");
    var not_found = [_]PeerConnection{.{ .replies = &.{signed} }};
    var not_found_storage = [_]PeerConnection{.{ .replies = &.{"HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\n\r\n"} }};
    var refused = [_]PeerConnection{.{ .replies = &.{signed} }};
    var refused_storage = [_]PeerConnection{.{ .replies = &.{found("https://bbuseruploads.s3.amazonaws.com/y?Signature=SentinelSignature")} }};
    var insecure = [_]PeerConnection{.{ .replies = &.{found("http://bitbucket.org/repo/SentinelHash/images/SentinelFile.png")} }};
    var sign_in = [_]PeerConnection{.{ .replies = &.{found("https://bitbucket.org/account/signin/?next=SentinelFile")} }};
    const req: image.ImageRequest = .{ .url = authored, .credential = credential_value, .timeout = .fromSeconds(5) };
    const outcomes = [_]ImageOutcome{
        try fetchImageLoopback(&.{ .{ .name = "bitbucket.org", .connections = &not_found }, .{ .name = "bbuseruploads.s3.amazonaws.com", .connections = &not_found_storage } }, req),
        try fetchImageLoopback(&.{ .{ .name = "bitbucket.org", .connections = &refused }, .{ .name = "bbuseruploads.s3.amazonaws.com", .connections = &refused_storage } }, req),
        try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &insecure }}, req),
        try fetchImageLoopback(&.{.{ .name = "bitbucket.org", .connections = &sign_in }}, req),
        try fetchImageLoopback(&.{}, .{ .url = "https://api.bitbucket.org/SentinelHash/SentinelFile", .credential = credential_value }),
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(state_home);
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("XDG_STATE_HOME", state_home);
    var sink = diagnostics.Sink.init(std.testing.allocator, std.testing.io, &environment);
    defer sink.deinit();
    try std.testing.expect(sink.setEnabled(true) == .on);
    var printed: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer printed.deinit();
    var failures: usize = 0;
    for (outcomes) |outcome| {
        try printed.writer.print("{any}\n", .{outcome});
        switch (outcome) {
            .failed => |failed| {
                failures += 1;
                const cause: diagnostics.Cause = if (failed.status) |status| .{ .http = .{ .status = status, .classification = .not_found } } else .{ .zig = failed.err };
                _ = sink.handle(.http, .{}).failure(failed.phase, cause, @src());
            },
            .loaded => return error.TestUnexpectedLoaded,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 3), failures);
    _ = sink.setEnabled(false);
    var dir = try tmp.dir.openDir(std.testing.io, "bbr/diagnostics", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var iterator = dir.iterate();
    const entry = (try iterator.next(std.testing.io)).?;
    const record = try dir.readFileAlloc(std.testing.io, entry.name, std.testing.allocator, .limited(8192));
    defer std.testing.allocator.free(record);
    try std.testing.expect(contains(record, "cause=http status=404"));
    try std.testing.expect(contains(record, "error=ImageRedirectRefused"));
    try std.testing.expect(contains(record, "error=InsecureRedirect"));
    for (sentinels) |sentinel| {
        try std.testing.expect(!contains(record, sentinel));
        try std.testing.expect(!contains(printed.written(), sentinel));
    }
}
