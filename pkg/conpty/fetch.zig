//! Build helper that obtains the pinned Microsoft ConPTY NuGet package,
//! verifies its SHA-256 and extracts it into the directory named by its only
//! argument.
//!
//! The download speaks HTTP/1.1 over std.crypto.tls itself instead of using
//! std.http.Client. Zig 0.17.1's client opens a CONNECT tunnel through an
//! http:// proxy and then sends the https request inside it without TLS,
//! which api.nuget.org answers with HTTP 400.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const HostName = Io.net.HostName;
const Uri = std.Uri;
const Head = std.http.Client.Response.Head;
const TlsClient = std.crypto.tls.Client;

// Official Microsoft.Windows.Console.ConPTY 1.25.260930003, including all
// supported architectures. Pin the complete signed NuGet archive.
const url = "https://api.nuget.org/v3-flatcontainer/microsoft.windows.console.conpty/1.25.260930003/microsoft.windows.console.conpty.1.25.260930003.nupkg";
const expected_sha256 = "02b07b349af66d801159bdf9e440d4a1ce78bb951f37fc8609731665afdae7ee";
const max_archive_bytes = 4 * 1024 * 1024;

/// Names a copy of the pinned package to use instead of downloading it. The
/// copy must pass the same SHA-256 check as a download.
const package_env_var = "GHOSTTY_CONPTY_NUPKG";

/// The variables std.http.Client.initDefaultProxies reads for https URLs, in
/// the same order. The first non-empty one decides.
const proxy_env_vars = [_][]const u8{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };

/// std.http.Client follows this many redirects by default.
const max_redirects = 3;
/// Largest accepted response head, as in std.http.Client.
const max_head_len = 8 * 1024;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.ExpectedOutputDirectory;

    const package_path = init.environ_map.get(package_env_var) orelse "";
    const archive = if (package_path.len != 0)
        try readPackage(io, arena, package_path)
    else
        try downloadPackage(io, arena, init.environ_map);

    const actual_sha256 = sha256Hex(archive);
    if (!std.mem.eql(u8, &actual_sha256, expected_sha256)) {
        std.log.err("Microsoft ConPTY archive SHA256 mismatch: expected {s}, got {s}", .{ expected_sha256, actual_sha256 });
        if (package_path.len != 0) {
            std.log.err("{s} names {s}, which is not the pinned package", .{ package_env_var, package_path });
        }
        return error.ConptyHashMismatch;
    }

    // Only verified archive bytes reach the extractor. The build runner
    // publishes the output directory in its cache after this tool succeeds.
    var output = try openEmptyDir(io, .cwd(), args[1]);
    defer output.close(io);
    const archive_name = ".conpty-package.zip";
    try output.writeFile(io, .{ .sub_path = archive_name, .data = archive });
    defer output.deleteFile(io, archive_name) catch {};
    const file = try output.openFile(io, archive_name, .{});
    defer file.close(io);
    var read_buffer: [16 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    try std.zip.extract(output, &reader, .{});
}

/// Open the output directory, emptied. The build runner hands a rerun of
/// this tool the directory of the run before it whenever the step's cache
/// manifest misses while that directory is still there: after a run that
/// failed part way, and after CI has restored the cache from an archive.
/// Extraction refuses to replace a file, so such a rerun would always fail.
fn openEmptyDir(io: Io, base: Io.Dir, sub_path: []const u8) !Io.Dir {
    try base.deleteTree(io, sub_path);
    return base.createDirPathOpen(io, sub_path, .{});
}

fn sha256Hex(bytes: []const u8) [2 * std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

fn readPackage(io: Io, arena: Allocator, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_archive_bytes)) catch |err| {
        std.log.err("reading {s}, named by {s}, failed: {t}", .{ path, package_env_var, err });
        return error.ConptyPackageUnreadable;
    };
}

fn downloadPackage(io: Io, arena: Allocator, environ_map: *const std.process.Environ.Map) ![]const u8 {
    const proxy = try findProxy(arena, environ_map);
    var archive: Io.Writer = .fixed(try arena.alloc(u8, max_archive_bytes));
    var diagnostics: Diagnostics = .{};
    download(io, arena, if (proxy) |p| p.uri else null, &archive, &diagnostics) catch |err| {
        if (diagnostics.status) |status| {
            if (diagnostics.from_proxy) {
                std.log.err("downloading Microsoft ConPTY failed: the proxy answered CONNECT with HTTP {d}", .{@backingInt(status)});
            } else {
                std.log.err("downloading Microsoft ConPTY failed: HTTP {d}", .{@backingInt(status)});
            }
        } else {
            std.log.err("downloading Microsoft ConPTY failed: {t}", .{err});
        }
        if (proxy) |p| {
            if (p.uri != null) {
                std.log.info("the download went through the proxy named by {s}", .{p.env_var});
            } else {
                std.log.info("{s} does not name an http:// proxy, so the download did not use it", .{p.env_var});
            }
        }
        std.log.info("to build without downloading, fetch {s} by other means and set {s} to the absolute path of that file; its SHA-256 must be {s}", .{ url, package_env_var, expected_sha256 });
        return error.ConptyDownloadFailed;
    };
    return archive.buffered();
}

const Proxy = struct {
    /// The variable that named the proxy, for messages. Its value is not
    /// printed because it may hold credentials.
    env_var: []const u8,
    /// Null when the value is not an http:// URL, which this helper cannot
    /// tunnel through. The download then connects directly.
    uri: ?Uri,
};

fn findProxy(arena: Allocator, environ_map: *const std.process.Environ.Map) Allocator.Error!?Proxy {
    for (proxy_env_vars) |name| {
        const value = environ_map.get(name) orelse continue;
        if (value.len == 0) continue;
        // Read a value without a scheme, such as host:port, as http.
        const text = if (std.mem.find(u8, value, "://") == null)
            try std.fmt.allocPrint(arena, "http://{s}", .{value})
        else
            value;
        const uri = Uri.parse(text) catch return .{ .env_var = name, .uri = null };
        const usable = std.ascii.eqlIgnoreCase(uri.scheme, "http") and uri.host != null;
        return .{ .env_var = name, .uri = if (usable) uri else null };
    }
    return null;
}

const Diagnostics = struct {
    /// Status of the reply that ended the download, if one did.
    status: ?std.http.Status = null,
    /// Whether that reply came from the proxy rather than from the server.
    from_proxy: bool = false,
};

/// The system's trusted certificates, loaded once for all connections.
const Trust = struct {
    lock: Io.RwLock = .init,
    bundle: std.crypto.Certificate.Bundle = .empty,
    now: Io.Timestamp,
};

fn download(io: Io, arena: Allocator, proxy: ?Uri, out: *Io.Writer, diagnostics: *Diagnostics) !void {
    var trust: Trust = .{ .now = Io.Clock.real.now(io) };
    try trust.bundle.rescan(arena, io, trust.now);

    var uri = try Uri.parse(url);
    var redirects: usize = 0;
    while (try get(io, arena, &trust, uri, proxy, out, diagnostics)) |location| {
        if (redirects == max_redirects) return error.TooManyHttpRedirects;
        redirects += 1;
        uri = try resolveRedirect(arena, uri, location);
    }
}

/// Requests `uri` on a new connection, through a CONNECT tunnel when `proxy`
/// is set. Writes the body of a 200 reply to `out` and returns null, or
/// returns the target of a redirect.
fn get(
    io: Io,
    arena: Allocator,
    trust: *Trust,
    uri: Uri,
    proxy: ?Uri,
    out: *Io.Writer,
    diagnostics: *Diagnostics,
) !?[]const u8 {
    var host_buffer: [HostName.max_len]u8 = undefined;
    const host = try HostName.fromUri(uri, &host_buffer);
    const port = uri.port orelse 443;

    const stream = if (proxy) |p| stream: {
        var proxy_host_buffer: [HostName.max_len]u8 = undefined;
        const proxy_host = try HostName.fromUri(p, &proxy_host_buffer);
        break :stream try proxy_host.connect(io, p.port orelse 80, .{ .mode = .stream });
    } else try host.connect(io, port, .{ .mode = .stream });
    defer stream.close(io);

    // TLS needs room for a whole record on both sides of the socket.
    var socket_reader = stream.reader(io, try arena.alloc(u8, TlsClient.min_buffer_len));
    var socket_writer = stream.writer(io, try arena.alloc(u8, TlsClient.min_buffer_len));

    if (proxy) |p| {
        openTunnel(&socket_reader.interface, &socket_writer.interface, p, host, port, diagnostics) catch |err| return switch (err) {
            error.ReadFailed => socket_reader.err orelse err,
            error.WriteFailed => socket_writer.err orelse err,
            else => err,
        };
    }

    // TLS starts here in both cases, so a tunnel carries only encrypted
    // traffic. The server certificate is verified against the system's
    // trusted certificates and the requested host name.
    var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    var tls = TlsClient.init(&socket_reader.interface, &socket_writer.interface, .{
        .host = .{ .explicit = host.bytes },
        .ca = .{ .bundle = .{
            .gpa = arena,
            .io = io,
            .lock = &trust.lock,
            .bundle = &trust.bundle,
        } },
        // The decrypted reader holds a whole record plus the response head.
        .read_buffer = try arena.alloc(u8, TlsClient.min_buffer_len + max_head_len),
        .write_buffer = try arena.alloc(u8, 1024),
        .entropy = &entropy,
        .realtime_now = trust.now,
        // readResponse rejects a body shorter than its Content-Length, and
        // the SHA-256 check rejects anything but the pinned archive.
        .allow_truncation_attacks = true,
    }) catch |err| return switch (err) {
        error.ReadFailed => socket_reader.err orelse err,
        error.WriteFailed => socket_writer.err orelse err,
        else => err,
    };

    writeRequest(&tls.writer, uri) catch |err| return socket_writer.err orelse err;
    socket_writer.interface.flush() catch |err| return socket_writer.err orelse err;

    return readResponse(&tls.reader, out, arena, diagnostics) catch |err| return switch (err) {
        error.ReadFailed => if (tls.read_err) |e| e else socket_reader.err orelse err,
        else => err,
    };
}

/// Asks an http:// proxy for a tunnel to `host:port`. On success the next
/// bytes in each direction belong to the tunnel.
fn openTunnel(
    in: *Io.Reader,
    out: *Io.Writer,
    proxy: Uri,
    host: HostName,
    port: u16,
    diagnostics: *Diagnostics,
) !void {
    try out.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ host.bytes, port, host.bytes, port });
    if (proxy.user != null or proxy.password != null) {
        var user_buffer: [256]u8 = undefined;
        var password_buffer: [256]u8 = undefined;
        var credentials_buffer: [user_buffer.len + 1 + password_buffer.len]u8 = undefined;
        const user = try (proxy.user orelse Uri.Component.empty).toRaw(&user_buffer);
        const password = try (proxy.password orelse Uri.Component.empty).toRaw(&password_buffer);
        const credentials = try std.fmt.bufPrint(&credentials_buffer, "{s}:{s}", .{ user, password });
        try out.print("Proxy-Authorization: Basic {b64}\r\n", .{credentials});
    }
    try out.writeAll("\r\n");
    try out.flush();

    // A successful reply to CONNECT has no body (RFC 9110, section 9.3.6).
    var reply: std.http.Reader = .{
        .in = in,
        .interface = undefined,
        .state = .ready,
        .max_head_len = max_head_len,
        .side = .response,
    };
    const head = try Head.parse(try reply.receiveHead());
    if (head.status.class() != .success) {
        diagnostics.* = .{ .status = head.status, .from_proxy = true };
        return error.ProxyRefusedTunnel;
    }
}

fn writeRequest(w: *Io.Writer, uri: Uri) Io.Writer.Error!void {
    try w.writeAll("GET ");
    try uri.writeToStream(w, .{ .path = true, .query = true });
    try w.writeAll(" HTTP/1.1\r\nHost: ");
    try uri.writeToStream(w, .{ .authority = true });
    try w.writeAll("\r\nUser-Agent: ghostty-fetch-conpty\r\n" ++
        "Accept-Encoding: identity\r\nConnection: close\r\n\r\n");
    try w.flush();
}

/// Reads one response from `in`. Writes the body of a 200 reply to `out`
/// and returns null, or returns the Location of a redirect.
fn readResponse(in: *Io.Reader, out: *Io.Writer, arena: Allocator, diagnostics: *Diagnostics) !?[]const u8 {
    var response: std.http.Reader = .{
        .in = in,
        .interface = undefined,
        .state = .ready,
        .max_head_len = max_head_len,
        .side = .response,
    };
    const head = try Head.parse(try response.receiveHead());
    if (head.status.class() == .redirect) {
        const location = head.location orelse return error.HttpRedirectLocationMissing;
        return try arena.dupe(u8, location);
    }
    if (head.status != .ok) {
        diagnostics.* = .{ .status = head.status };
        return error.HttpRequestFailed;
    }
    if (head.content_encoding != .identity) return error.HttpContentEncodingUnsupported;

    var transfer_buffer: [64]u8 = undefined;
    const body = response.bodyReader(&transfer_buffer, head.transfer_encoding, head.content_length);
    _ = body.streamRemaining(out) catch |err| return switch (err) {
        error.WriteFailed => error.ConptyArchiveTooLarge,
        error.ReadFailed => response.body_err orelse err,
    };
    // The Content-Length reader treats an early end of stream as the end of
    // the body, so check that all of it arrived.
    if (response.state == .body_remaining_content_length) return error.HttpBodyTruncated;
    return null;
}

/// Resolves a redirect target against the URI that returned it. Only https
/// targets are followed.
fn resolveRedirect(arena: Allocator, base: Uri, location: []const u8) !Uri {
    // resolveInPlace expects the location at the start of the buffer and
    // merges relative paths into the rest.
    var aux = try arena.alloc(u8, location.len + 2 * max_head_len);
    @memcpy(aux[0..location.len], location);
    const uri = try base.resolveInPlace(location.len, &aux);
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.HttpRedirectNotHttps;
    return uri;
}

const testing = std.testing;

test {
    // Analyze the network path too, which the other tests do not reach.
    _ = &main;
}

test "the output directory starts empty when an earlier run left files in it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "o/package/runtimes");
    try tmp.dir.writeFile(io, .{ .sub_path = "o/package/runtimes/conpty.dll", .data = "old" });

    for ([_][]const u8{ "o/package", "o/absent/package" }) |path| {
        var output = try openEmptyDir(io, tmp.dir, path);
        defer output.close(io);
        var listing = try tmp.dir.openDir(io, path, .{ .iterate = true });
        defer listing.close(io);
        var entries = listing.iterate();
        try testing.expect(try entries.next(io) == null);
        // The ZIP extractor creates each file and refuses one that exists.
        const file = try output.createFile(io, "conpty.dll", .{ .exclusive = true });
        file.close(io);
    }
}

test "proxy selection follows std.http.Client.initDefaultProxies" {
    // Windows compares variable names case-insensitively, so use names that
    // differ in more than case, and compare the reported name the same way.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ_map: std.process.Environ.Map = .init(testing.allocator);
    defer environ_map.deinit();
    try testing.expectEqual(null, try findProxy(arena, &environ_map));

    // A SOCKS proxy is not tunnelled through, and an empty variable is
    // skipped.
    try environ_map.put("ALL_PROXY", "socks5h://proxy.test:1080");
    try environ_map.put("https_proxy", "");
    var proxy = (try findProxy(arena, &environ_map)).?;
    try testing.expect(std.ascii.eqlIgnoreCase("ALL_PROXY", proxy.env_var));
    try testing.expectEqual(null, proxy.uri);

    // The https variable takes precedence over the catch-all.
    try environ_map.put("https_proxy", "http://proxy.test:3128");
    proxy = (try findProxy(arena, &environ_map)).?;
    try testing.expect(std.ascii.eqlIgnoreCase("https_proxy", proxy.env_var));
    try testing.expectEqualStrings("proxy.test", proxy.uri.?.host.?.percent_encoded);
    try testing.expectEqual(3128, proxy.uri.?.port.?);

    // A value without a scheme is an http proxy.
    try environ_map.put("https_proxy", "proxy.test:8080");
    proxy = (try findProxy(arena, &environ_map)).?;
    try testing.expectEqualStrings("http", proxy.uri.?.scheme);
    try testing.expectEqualStrings("proxy.test", proxy.uri.?.host.?.percent_encoded);
    try testing.expectEqual(8080, proxy.uri.?.port.?);

    // TLS to the proxy itself is not supported.
    try environ_map.put("https_proxy", "https://proxy.test:3128");
    try testing.expectEqual(null, (try findProxy(arena, &environ_map)).?.uri);
}

test "tunnel request carries credentials and leaves tunnel bytes unread" {
    const proxy = try Uri.parse("http://user%40corp:p%3Ass@proxy.test:3128");
    var request_buffer: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&request_buffer);
    var in: Io.Reader = .fixed("HTTP/1.1 200 Connection established\r\n\r\n\x16\x03\x03");
    var diagnostics: Diagnostics = .{};
    try openTunnel(&in, &out, proxy, .{ .bytes = "api.nuget.org" }, 443, &diagnostics);
    try testing.expectEqualStrings("CONNECT api.nuget.org:443 HTTP/1.1\r\n" ++
        "Host: api.nuget.org:443\r\n" ++
        // Base64 of "user@corp:p:ss".
        "Proxy-Authorization: Basic dXNlckBjb3JwOnA6c3M=\r\n\r\n", out.buffered());
    try testing.expectEqualStrings("\x16\x03\x03", in.buffered());
}

test "tunnel refusal reports the proxy status" {
    const proxy = try Uri.parse("http://proxy.test:3128");
    var request_buffer: [512]u8 = undefined;
    var out: Io.Writer = .fixed(&request_buffer);
    var in: Io.Reader = .fixed("HTTP/1.1 407 Proxy Authentication Required\r\n" ++
        "Proxy-Authenticate: Basic\r\nContent-Length: 0\r\n\r\n");
    var diagnostics: Diagnostics = .{};
    try testing.expectError(
        error.ProxyRefusedTunnel,
        openTunnel(&in, &out, proxy, .{ .bytes = "api.nuget.org" }, 443, &diagnostics),
    );
    try testing.expectEqualStrings("CONNECT api.nuget.org:443 HTTP/1.1\r\n" ++
        "Host: api.nuget.org:443\r\n\r\n", out.buffered());
    try testing.expectEqual(.proxy_auth_required, diagnostics.status.?);
    try testing.expect(diagnostics.from_proxy);
}

test "request head" {
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeRequest(&w, try Uri.parse(url));
    try testing.expectEqualStrings("GET /v3-flatcontainer/microsoft.windows.console.conpty/1.25.260930003/" ++
        "microsoft.windows.console.conpty.1.25.260930003.nupkg HTTP/1.1\r\n" ++
        "Host: api.nuget.org\r\nUser-Agent: ghostty-fetch-conpty\r\n" ++
        "Accept-Encoding: identity\r\nConnection: close\r\n\r\n", w.buffered());
}

test "response bodies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var body_buffer: [16]u8 = undefined;
    var diagnostics: Diagnostics = .{};

    var sized: Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    var out: Io.Writer = .fixed(&body_buffer);
    try testing.expectEqual(null, try readResponse(&sized, &out, arena, &diagnostics));
    try testing.expectEqualStrings("hello", out.buffered());

    var chunked: Io.Reader = .fixed("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "3\r\nhel\r\n2\r\nlo\r\n0\r\n\r\n");
    out = .fixed(&body_buffer);
    try testing.expectEqual(null, try readResponse(&chunked, &out, arena, &diagnostics));
    try testing.expectEqualStrings("hello", out.buffered());

    var truncated: Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nhello");
    out = .fixed(&body_buffer);
    try testing.expectError(error.HttpBodyTruncated, readResponse(&truncated, &out, arena, &diagnostics));

    var oversized: Io.Reader = .fixed("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    out = .fixed(body_buffer[0..4]);
    try testing.expectError(error.ConptyArchiveTooLarge, readResponse(&oversized, &out, arena, &diagnostics));

    try testing.expectEqual(null, diagnostics.status);
}

test "response status" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var body_buffer: [16]u8 = undefined;
    var out: Io.Writer = .fixed(&body_buffer);
    var diagnostics: Diagnostics = .{};

    var redirect: Io.Reader = .fixed("HTTP/1.1 302 Found\r\nLocation: /elsewhere.nupkg\r\n" ++
        "Content-Length: 0\r\n\r\n");
    const location = try readResponse(&redirect, &out, arena, &diagnostics);
    try testing.expectEqualStrings("/elsewhere.nupkg", location.?);

    var bad_request: Io.Reader = .fixed("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n");
    try testing.expectError(error.HttpRequestFailed, readResponse(&bad_request, &out, arena, &diagnostics));
    try testing.expectEqual(.bad_request, diagnostics.status.?);
    try testing.expect(!diagnostics.from_proxy);
    try testing.expectEqual(0, out.buffered().len);
}

test "redirects resolve against the previous URI and stay on https" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try Uri.parse(url);

    const relative = try resolveRedirect(arena, base, "/other/package.nupkg");
    try testing.expectEqualStrings(
        "https://api.nuget.org/other/package.nupkg",
        try std.fmt.allocPrint(arena, "{f}", .{relative}),
    );
    const absolute = try resolveRedirect(arena, relative, "https://cdn.test/package.nupkg?sig=1");
    try testing.expectEqualStrings(
        "https://cdn.test/package.nupkg?sig=1",
        try std.fmt.allocPrint(arena, "{f}", .{absolute}),
    );
    try testing.expectError(
        error.HttpRedirectNotHttps,
        resolveRedirect(arena, base, "http://cdn.test/package.nupkg"),
    );
}

test "archive digest" {
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &sha256Hex(""),
    );
}
