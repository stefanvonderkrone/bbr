//! The `HttpClient` seam: a ptr+vtable interface (idiomatic Zig, same shape as
//! `std.mem.Allocator` / `std.Io`) that the Bitbucket adapter talks to. Real
//! network access lives behind `StdHttpClient`; tests use `FakeHttpClient`.
//! Callers never see the `std.http.Client` shape.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The step of a request that failed, such as `connect`. A failed `send` leaves it at the last step it began.
pub const Phase = @import("../diagnostic.zig").Phase;

pub const Method = enum { GET, POST, PUT, DELETE };

/// The request headers bbr sends. The Credential is not one of them: it goes
/// in `Request.credential`, so only the transport decides where it is sent.
pub const HeaderName = enum {
    accept,
    content_type,

    pub fn wire(name: HeaderName) []const u8 {
        return switch (name) {
            .accept => "accept",
            .content_type => "content-type",
        };
    }
};

pub const Header = struct {
    name: HeaderName,
    value: []const u8,
};

pub const Request = struct {
    method: Method,
    /// Absolute URL.
    url: []const u8,
    /// The `Authorization` value. The transport sends it only to the origin
    /// of `url`, and only on a direct connection.
    credential: ?[]const u8 = null,
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
    /// When set, `send` writes each step here before it begins it.
    phase: ?*Phase = null,
};

pub const Response = struct {
    /// Raw HTTP status code (200, 401, …). The Bitbucket adapter classifies it.
    status: u16,
    /// Response body, owned by the allocator passed to `send`.
    body: []u8,
    /// Normalized Retry-After guidance. Raw response headers never cross this
    /// seam, and only definite 429/5xx responses may populate this field.
    retry_after_ms: ?u64 = null,
};

pub const HttpClient = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The returned `Response.body` is allocated with `allocator`; the caller frees it.
        send: *const fn (ptr: *anyopaque, allocator: Allocator, req: Request) anyerror!Response,
    };

    pub fn send(self: HttpClient, allocator: Allocator, req: Request) !Response {
        return self.vtable.send(self.ptr, allocator, req);
    }
};
