//! The ADR-0015 rules for a ReviewBody image request. Pure: no I/O.
//! `StdHttpClient.fetchImage` sends only to a URI that these rules accept.

const std = @import("std");
const diagnostic = @import("../diagnostic.zig");

pub const ImageRequest = struct {
    /// The authored destination.
    url: []const u8,
    /// The `Authorization` value. Only a `bitbucket_image` hop on its origin gets it.
    credential: ?[]const u8 = null,
    allow_external: bool = false,
    max_body_bytes: usize = 10 * 1024 * 1024,
    /// The whole acquisition, every hop included.
    timeout: std.Io.Duration = .fromSeconds(20),
};

/// Holds no text except the image bytes, so no URL and no Credential can reach a record.
pub const ImageOutcome = union(enum) {
    /// Owned by the caller's allocator.
    loaded: []u8,
    blocked,
    open_in_browser,
    too_large,
    failed: Failed,

    pub const Failed = struct { phase: diagnostic.Phase, err: anyerror, status: ?u16 = null };
};

comptime {
    diagnostic.assertSafe(ImageOutcome.Failed);
}

pub const Redirect = union(enum) { follow: ImageTarget, open_in_browser, blocked, refused };

/// A URI that the ADR-0015 rules accept. Only `authored` and `redirect` build
/// one, so the fetch has no other way to get a URI.
pub const ImageTarget = struct {
    uri: std.Uri,
    kind: Kind,

    pub const Kind = enum { bitbucket_image, storage, external };

    /// Null when the rules block `url`.
    pub fn authored(url: []const u8, allow_external: bool) ?ImageTarget {
        const uri = transportable(std.Uri.parse(url) catch |err| switch (err) {
            error.UnexpectedCharacter, error.InvalidFormat, error.InvalidPort, error.InvalidHostName => return null,
        }) orelse return null;
        const host = hostOf(uri);
        if (inBitbucketFamily(host)) {
            if (std.ascii.eqlIgnoreCase(host, "bitbucket.org") and isImagePath(uri)) return .{ .uri = uri, .kind = .bitbucket_image };
            return null;
        }
        if (!allow_external or !isPublic(host)) return null;
        return .{ .uri = uri, .kind = .external };
    }

    /// Decides the hop to `next`, which a redirect from `from` names.
    pub fn redirect(from: ImageTarget, next: std.Uri) Redirect {
        const uri = transportable(next) orelse return if (from.kind == .external) .blocked else .refused;
        const host = hostOf(uri);
        if (isSignIn(host, uri)) return .open_in_browser;
        switch (from.kind) {
            .bitbucket_image => {
                if (std.ascii.eqlIgnoreCase(host, "bitbucket.org") and isImagePath(uri)) return .{ .follow = .{ .uri = uri, .kind = .bitbucket_image } };
                if (isStorage(host)) return .{ .follow = .{ .uri = uri, .kind = .storage } };
                return .refused;
            },
            .storage => return .refused,
            .external => {
                if (inBitbucketFamily(host)) return .refused;
                if (!isPublic(host)) return .blocked;
                return .{ .follow = .{ .uri = uri, .kind = .external } };
            },
        }
    }
};

/// `uri` with its scheme written `https`, or null when a rule common to every
/// target refuses it. std writes a percent-encoded component as it is, so a
/// control byte in the path or the query would reach the request head.
fn transportable(uri: std.Uri) ?std.Uri {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    if (uri.port) |port| if (port != 443) return null;
    if (uri.user != null or uri.password != null) return null;
    // `Uri.parse` does not validate the host, and `getHost` reaches an
    // `unreachable` for a long percent-encoded host, so check the bytes first.
    const host = componentBytes(uri.host orelse return null);
    for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '.') return null;
    std.Io.net.HostName.validate(host) catch |err| switch (err) {
        error.NameTooLong, error.InvalidHostName => return null,
    };
    if (host[host.len - 1] == '.') return null;
    if (hasControlByte(componentBytes(uri.path))) return null;
    if (uri.query) |query| if (hasControlByte(componentBytes(query))) return null;
    var checked = uri;
    checked.scheme = "https";
    return checked;
}

fn componentBytes(component: std.Uri.Component) []const u8 {
    return switch (component) {
        .raw, .percent_encoded => |bytes| bytes,
    };
}

/// Only for a URI that `transportable` accepted: its host bytes are the host name.
fn hostOf(uri: std.Uri) []const u8 {
    return componentBytes(uri.host.?);
}

fn hasControlByte(bytes: []const u8) bool {
    for (bytes) |byte| if (byte <= 0x20 or byte == 0x7f) return true;
    return false;
}

fn inBitbucketFamily(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "bitbucket.org") or std.ascii.endsWithIgnoreCase(host, ".bitbucket.org");
}

/// A DNS name whose last label starts with a letter. This refuses every
/// decimal, hex, and octal IPv4 form. The host characters refuse IPv6.
fn isPublic(host: []const u8) bool {
    const dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse return false;
    const last = host[dot + 1 ..];
    if (!std.ascii.isAlphabetic(last[0])) return false;
    for ([_][]const u8{ "localhost", "local", "internal" }) |private| if (std.ascii.eqlIgnoreCase(last, private)) return false;
    return true;
}

fn isStorage(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "api.media.atlassian.com")) return true;
    const prefix = "bbuseruploads.s3.";
    const suffix = "amazonaws.com";
    if (host.len < prefix.len + suffix.len or
        !std.ascii.startsWithIgnoreCase(host, prefix) or
        !std.ascii.endsWithIgnoreCase(host, suffix)) return false;
    const region = host[prefix.len .. host.len - suffix.len];
    if (region.len == 0) return true;
    return region.len > 1 and region[region.len - 1] == '.' and std.mem.indexOfScalar(u8, region[0 .. region.len - 1], '.') == null;
}

fn isSignIn(host: []const u8, uri: std.Uri) bool {
    if (std.ascii.eqlIgnoreCase(host, "id.atlassian.com") or std.ascii.eqlIgnoreCase(host, "auth.atlassian.com")) return true;
    if (!std.ascii.eqlIgnoreCase(host, "bitbucket.org")) return false;
    const path = componentBytes(uri.path);
    const trimmed = if (std.mem.endsWith(u8, path, "/")) path[0 .. path.len - 1] else path;
    return std.ascii.eqlIgnoreCase(trimmed, "/account/signin") or std.ascii.eqlIgnoreCase(trimmed, "/account/login");
}

/// `/repo/<hash>/images/<file>` or `/{}/{<uuid>}/images/<file>`, with no query.
fn isImagePath(uri: std.Uri) bool {
    if (uri.query != null) return false;
    var segments = std.mem.splitScalar(u8, componentBytes(uri.path), '/');
    if ((segments.next() orelse return false).len != 0) return false;
    var parts: [4][]const u8 = undefined;
    for (&parts) |*part| part.* = segments.next() orelse return false;
    if (segments.next() != null) return false;
    const owner = if (std.mem.eql(u8, parts[0], "repo"))
        isPlainSegment(parts[1])
    else if (unbrace(parts[0])) |empty|
        empty.len == 0 and isUuid(unbrace(parts[1]) orelse return false)
    else
        false;
    return owner and std.mem.eql(u8, parts[2], "images") and isPlainSegment(parts[3]);
}

/// The text between `{` and `}`, raw or encoded as `%7B` and `%7D` in any case.
fn unbrace(segment: []const u8) ?[]const u8 {
    var inner = segment;
    if (std.mem.startsWith(u8, inner, "{")) inner = inner[1..] else if (std.ascii.startsWithIgnoreCase(inner, "%7B")) inner = inner[3..] else return null;
    if (std.mem.endsWith(u8, inner, "}")) return inner[0 .. inner.len - 1];
    if (std.ascii.endsWithIgnoreCase(inner, "%7D")) return inner[0 .. inner.len - 3];
    return null;
}

fn isUuid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |byte, index| switch (index) {
        8, 13, 18, 23 => if (byte != '-') return false,
        else => if (!std.ascii.isHex(byte)) return false,
    };
    return true;
}

const max_segment_bytes = 1024;

/// A server could read a dot segment, a separator, a path parameter, or a
/// second decode as a step to another path, so each of them fails. A decoded
/// `%` refuses every double encoding.
fn isPlainSegment(segment: []const u8) bool {
    if (segment.len > max_segment_bytes) return false;
    var decoded: [max_segment_bytes]u8 = undefined;
    var len: usize = 0;
    var index: usize = 0;
    while (index < segment.len) : (len += 1) {
        if (segment[index] == '%') {
            if (index + 3 > segment.len or !std.ascii.isHex(segment[index + 1]) or !std.ascii.isHex(segment[index + 2])) return false;
            decoded[len] = std.fmt.parseInt(u8, segment[index + 1 .. index + 3], 16) catch |err| switch (err) {
                error.Overflow, error.InvalidCharacter => return false,
            };
            index += 3;
        } else {
            decoded[len] = segment[index];
            index += 1;
        }
        switch (decoded[len]) {
            '/', '\\', ';', '%', 0...0x1f, 0x7f => return false,
            else => {},
        }
    }
    const plain = decoded[0..len];
    if (plain.len == 0 or std.mem.eql(u8, plain, ".") or std.mem.eql(u8, plain, "..")) return false;
    return std.unicode.utf8ValidateSlice(plain);
}

const testing = std.testing;

const image_urls = [_][]const u8{
    "https://bitbucket.org/repo/a1b2c3d4e5/images/0f1e2d3c-shot.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/my%20shot.png",
    "https://bitbucket.org/{}/{12345678-abcd-4ef0-8123-456789abcdef}/images/shot.png",
    "https://bitbucket.org/{}/{12345678-ABCD-4EF0-8123-456789ABCDEF}/images/shot.png",
    "https://bitbucket.org/%7B%7D/%7B12345678-abcd-4ef0-8123-456789abcdef%7D/images/shot.png",
    "https://bitbucket.org/%7b%7d/%7b12345678-ABCD-4ef0-8123-456789abcdef%7d/images/shot.png",
    "https://BitBucket.ORG/repo/a1b2c3d4e5/images/shot.png",
    "HTTPS://bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "HttPs://bitbucket.org:443/repo/a1b2c3d4e5/images/shot.png",
};

const long_segment = "a" ** 1025;
const long_encoded_host = "%41" ** 100;

/// Blocked with `allow_external` false and true.
const blocked_urls = [_][]const u8{
    "https://api.bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://x.bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket.org./repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket%2Eorg/repo/a1b2c3d4e5/images/shot.png",
    "https://" ++ long_encoded_host ++ "/repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket.org:8443/repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket.org:80/repo/a1b2c3d4e5/images/shot.png",
    "http://bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot.png?",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot.png?a=b",
    "https://user@bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://user:secret@bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://@bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://:@bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket.org@evil.example/repo/a1b2c3d4e5/images/shot.png",
    "https://evil.example\\@bitbucket.org/repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket.org/repo/../images/shot.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/..",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/.",
    "https://bitbucket.org/repo/%2e%2e/images/shot.png",
    "https://bitbucket.org/repo/%2E%2E/images/shot.png",
    "https://bitbucket.org/repo/%252e%252e/images/shot.png",
    "https://bitbucket.org/repo/a1%2fb2/images/shot.png",
    "https://bitbucket.org/repo/a1%252fb2/images/shot.png",
    "https://bitbucket.org/repo/a1%5cb2/images/shot.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot%0d%0a.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot\r\nx-injected: 1.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot .png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot\x7f.png",
    "https://bitbucket.org/repo/a1;b2/images/shot.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot%ff.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot%zz.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot%4",
    "https://bitbucket.org/repo//images/shot.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot.png/",
    "https://bitbucket.org/repo/a1b2c3d4e5/images/shot.png/more",
    "https://bitbucket.org/repo/a1b2c3d4e5/x/images/shot.png",
    "https://bitbucket.org/repo/a1b2c3d4e5/files/shot.png",
    "https://bitbucket.org/Repo/a1b2c3d4e5/images/shot.png",
    "https://bitbucket.org/repo/" ++ long_segment ++ "/images/shot.png",
    "https://bitbucket.org/{}/{12345678-abcd-4ef0-8123-45678}/images/shot.png",
    "https://bitbucket.org/{}/12345678-abcd-4ef0-8123-456789abcdef/images/shot.png",
    "https://bitbucket.org/{x}/{12345678-abcd-4ef0-8123-456789abcdef}/images/shot.png",
    "https://bitbucket.org/{}/{12345678-abcd-4ef0-8123-456789abcdeg}/images/shot.png",
    "https://bitbucket.org/account/signin/",
    "https://bitbucket.org/workspace/repo/raw/main/shot.png",
    "https://127.0.0.1/shot.png",
    "https://2130706433/shot.png",
    "https://0x7f.0.0.1/shot.png",
    "https://0177.0.0.1/shot.png",
    "https://[::1]/shot.png",
    "https://localhost/shot.png",
    "https://images.localhost/shot.png",
    "https://intranet/shot.png",
    "https://printer.local/shot.png",
    "https://wiki.corp.internal/shot.png",
    "https://images.example.com./shot.png",
    "https://images.example.com:8443/shot.png",
    "http://images.example.com/shot.png",
    "https://user@images.example.com/shot.png",
    "https://images.example.com/shot\r\n.png",
    "https://images.exa_mple.com/shot.png",
    "mailto:someone@example.com",
    "/repo/a1b2c3d4e5/images/shot.png",
    "",
};

test "credential transport: image paths on bitbucket.org get the bitbucket_image kind" {
    for (image_urls) |url| for ([_]bool{ false, true }) |allow_external| {
        const target = ImageTarget.authored(url, allow_external) orelse {
            std.debug.print("refused image path {s}\n", .{url});
            return error.TestExpectedImagePath;
        };
        try testing.expectEqual(ImageTarget.Kind.bitbucket_image, target.kind);
        try testing.expectEqualStrings("https", target.uri.scheme);
    };
}

test "credential transport: image near forms stay blocked with external images on and off" {
    for (blocked_urls) |url| for ([_]bool{ false, true }) |allow_external| {
        if (ImageTarget.authored(url, allow_external)) |target| {
            std.debug.print("accepted {s} as {t} with allow_external={}\n", .{ url, target.kind, allow_external });
            return error.TestExpectedBlocked;
        }
    };
}

test "credential transport: image external hosts need the setting and a public name" {
    const external = [_][]const u8{
        "https://images.example.com/shot.png?w=640",
        "https://bitbucket.org.evil.example/repo/a1b2c3d4e5/images/shot.png",
        "https://bbuseruploads.s3.amazonaws.com/f0e1d2c3?Signature=fake",
        "https://cdn.example/x",
    };
    for (external) |url| {
        try testing.expect(ImageTarget.authored(url, false) == null);
        const target = ImageTarget.authored(url, true) orelse return error.TestExpectedExternal;
        try testing.expectEqual(ImageTarget.Kind.external, target.kind);
    }
}

fn expectRedirect(from_url: []const u8, allow_external: bool, next_url: []const u8, expected: std.meta.Tag(Redirect), kind: ?ImageTarget.Kind) !void {
    const from = ImageTarget.authored(from_url, allow_external).?;
    const result = ImageTarget.redirect(from, try std.Uri.parse(next_url));
    if (result != expected) {
        std.debug.print("{s} -> {s}: got {t}, expected {t}\n", .{ from_url, next_url, result, expected });
        return error.TestUnexpectedRedirect;
    }
    if (kind) |expected_kind| try testing.expectEqual(expected_kind, result.follow.kind);
}

const image_url = "https://bitbucket.org/repo/a1b2c3d4e5/images/shot.png";
const external_url = "https://images.example.com/shot.png";

test "credential transport: image redirects from an image path reach only image paths and storage" {
    for ([_]bool{ false, true }) |allow_external| {
        try expectRedirect(image_url, allow_external, "https://bitbucket.org/{}/{12345678-abcd-4ef0-8123-456789abcdef}/images/next.png", .follow, .bitbucket_image);
        try expectRedirect(image_url, allow_external, "https://bbuseruploads.s3.amazonaws.com/f0e1d2c3?Signature=fake&Expires=1", .follow, .storage);
        try expectRedirect(image_url, allow_external, "https://BBUserUploads.S3.eu-west-1.AmazonAWS.com/f0e1d2c3?X-Amz-Signature=fake", .follow, .storage);
        try expectRedirect(image_url, allow_external, "https://api.media.atlassian.com/file/f0e1d2c3/binary?token=fake", .follow, .storage);
        try expectRedirect(image_url, allow_external, "https://bbuseruploads.s3.eu.west.amazonaws.com/f0e1d2c3", .refused, null);
        try expectRedirect(image_url, allow_external, "https://bbuseruploads.s3..amazonaws.com/f0e1d2c3", .refused, null);
        try expectRedirect(image_url, allow_external, "https://evilbbuseruploads.s3.amazonaws.com/f0e1d2c3", .refused, null);
        try expectRedirect(image_url, allow_external, "https://bbuseruploads.s3.amazonaws.com:8443/f0e1d2c3", .refused, null);
        try expectRedirect(image_url, allow_external, "https://bbuseruploads.s3.amazonaws.com./f0e1d2c3", .refused, null);
        try expectRedirect(image_url, allow_external, "https://user@bbuseruploads.s3.amazonaws.com/f0e1d2c3", .refused, null);
        try expectRedirect(image_url, allow_external, "https://bitbucket.org/repo/a1b2c3d4e5/images/shot.png?x=1", .refused, null);
        try expectRedirect(image_url, allow_external, "https://bitbucket.org/workspace/repo", .refused, null);
        try expectRedirect(image_url, allow_external, "https://api.bitbucket.org/2.0/user", .refused, null);
        try expectRedirect(image_url, allow_external, external_url, .refused, null);
        try expectRedirect(image_url, allow_external, "https://127.0.0.1/shot.png", .refused, null);
    }
}

test "credential transport: image sign-in redirects open in the browser" {
    const sign_in = [_][]const u8{
        "https://bitbucket.org/account/signin",
        "https://bitbucket.org/account/signin/?next=/repo/a1b2c3d4e5/images/shot.png",
        "https://Bitbucket.org/account/login/",
        "https://id.atlassian.com/login?continue=fake",
        "https://AUTH.atlassian.com/authorize",
    };
    for (sign_in) |next| {
        try expectRedirect(image_url, false, next, .open_in_browser, null);
        try expectRedirect(external_url, true, next, .open_in_browser, null);
    }
    try expectRedirect(image_url, false, "https://bitbucket.org/account/signout", .refused, null);
}

test "credential transport: image redirects from storage are refused" {
    const from: ImageTarget = switch (ImageTarget.redirect(ImageTarget.authored(image_url, false).?, try std.Uri.parse("https://bbuseruploads.s3.amazonaws.com/f0e1d2c3?Signature=fake"))) {
        .follow => |target| target,
        else => return error.TestExpectedStorage,
    };
    try testing.expectEqual(Redirect.refused, ImageTarget.redirect(from, try std.Uri.parse("https://bbuseruploads.s3.amazonaws.com/other?Signature=fake")));
    try testing.expectEqual(Redirect.refused, ImageTarget.redirect(from, try std.Uri.parse(image_url)));
    try testing.expectEqual(Redirect.refused, ImageTarget.redirect(from, try std.Uri.parse(external_url)));
}

test "credential transport: image redirects from an external host reach only public hosts" {
    try expectRedirect(external_url, true, "https://cdn.example.net/shot.png?v=2", .follow, .external);
    for ([_][]const u8{
        "https://127.0.0.1/shot.png",
        "https://localhost/shot.png",
        "https://intranet/shot.png",
        "https://[::1]/shot.png",
        "https://printer.local/shot.png",
        "https://cdn.example.net:8443/shot.png",
        "https://cdn.example.net./shot.png",
        "https://user@cdn.example.net/shot.png",
    }) |next| try expectRedirect(external_url, true, next, .blocked, null);
    for ([_][]const u8{
        image_url,
        "https://bitbucket.org/workspace/repo",
        "https://api.bitbucket.org/2.0/user",
        "https://x.BITBUCKET.org/shot.png",
    }) |next| try expectRedirect(external_url, true, next, .refused, null);
}
