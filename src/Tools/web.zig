//! The web tools, and the HTTP plumbing every provider they use shares.

const std = @import("std");

const brave = @import("web/provider/brave.zig");
const exa = @import("web/provider/exa.zig");
const Health = @import("../Health.zig");
const http = @import("../http.zig");
const searxng = @import("web/provider/searxng.zig");
const tavily = @import("web/provider/tavily.zig");
const Tools = @import("../Tools.zig");

pub const Fetch = @import("web/Fetch.zig");
pub const Search = @import("web/Search.zig");

pub const Answer = union(enum) {
    text: []const u8,
    retry_after_ms: i64,
};

pub const Provider = enum {
    tavily,
    exa,
    brave,
    searxng,
    raw,

    pub fn descriptor(provider: Provider) *const Descriptor {
        return &table[@backingInt(provider)];
    }

    pub fn searches(provider: Provider) bool {
        return provider.descriptor().search != null;
    }

    pub fn fetches(provider: Provider) bool {
        return provider.descriptor().fetch != null;
    }

    pub fn service(provider: Provider) ?[]const u8 {
        return provider.descriptor().service;
    }
};

pub const Backend = struct {
    provider: Provider,
    api_key: []const u8 = "",
    endpoint: ?[]const u8 = null,
};

/// What the configuration says about searching: the backends to try, and the results to ask for.
pub const SearchSettings = struct {
    providers: []const Provider = &.{},
    max_results: usize = 5,
    searxng: Searxng = .{},

    pub const Searxng = struct {
        url: ?[]const u8 = null,
    };
};

/// What the configuration says about fetching: the backends to try, in order.
pub const FetchSettings = struct {
    providers: []const Provider = &.{.raw},
};

/// How a provider is asked: the address billy knows it by, the header its key goes in, and what the
/// two web tools ask it.
pub const Descriptor = struct {
    provider: Provider,
    service: ?[]const u8 = null,
    search_endpoint: ?[]const u8 = null,
    fetch_endpoint: ?[]const u8 = null,
    auth: Auth = .none,
    accept_json: bool = false,
    search: ?SearchSpec = null,
    fetch: ?FetchSpec = null,
};

pub const Auth = enum { none, bearer, x_api_key, x_subscription_token };

/// What a search's GET carries after the query it was given: Brave takes a result count; SearXNG
/// wants `format=json` and takes no count.
pub const QueryTail = enum { count, format_json };

pub const SearchSpec = struct {
    configured_path: []const u8 = "",
    request: union(enum) {
        get: QueryTail,
        post: *const fn (gpa: std.mem.Allocator, query: []const u8, max_results: usize) anyerror![]const u8,
    },
    render: *const fn (gpa: std.mem.Allocator, reply: []const u8, max_results: usize) anyerror![]const u8,
};

pub const FetchSpec = struct {
    configured_path: []const u8 = "",
    own_url: bool = false,
    request: union(enum) {
        get,
        post: *const fn (gpa: std.mem.Allocator, url: []const u8) anyerror![]const u8,
    },
    render: ?*const fn (gpa: std.mem.Allocator, reply: []const u8) anyerror![]const u8 = null,
};

const table = [_]Descriptor{
    .{
        .provider = .tavily,
        .service = "tavily",
        .search_endpoint = "https://api.tavily.com/search",
        .fetch_endpoint = "https://api.tavily.com/extract",
        .auth = .bearer,
        .search = .{
            .request = .{ .post = tavily.searchBody },
            .render = tavily.renderSearch,
        },
        .fetch = .{
            .request = .{ .post = tavily.fetchBody },
            .render = tavily.renderFetch,
        },
    },
    .{
        .provider = .exa,
        .service = "exa",
        .search_endpoint = "https://api.exa.ai/search",
        .fetch_endpoint = "https://api.exa.ai/contents",
        .auth = .x_api_key,
        .search = .{
            .request = .{ .post = exa.searchBody },
            .render = exa.renderSearch,
        },
        .fetch = .{
            .request = .{ .post = exa.fetchBody },
            .render = exa.renderFetch,
        },
    },
    .{
        .provider = .brave,
        .service = "brave",
        .search_endpoint = "https://api.search.brave.com/res/v1/web/search",
        .auth = .x_subscription_token,
        .accept_json = true,
        .search = .{
            .request = .{ .get = .count },
            .render = brave.renderSearch,
        },
    },
    .{
        .provider = .searxng,
        .search = .{
            .configured_path = "/search",
            .request = .{ .get = .format_json },
            .render = searxng.renderSearch,
        },
    },
    .{
        .provider = .raw,
        .fetch = .{
            .own_url = true,
            .request = .get,
        },
    },
};

comptime {
    for (table, 0..) |descriptor, i| {
        if (@backingInt(descriptor.provider) != i)
            @compileError("the provider table must follow the order of Provider");
    }
}

/// The most backends one call asks, which is as many providers as billy knows.
pub const max_backends = @typeInfo(Provider).@"enum".field_names.len;

pub const Backends = struct {
    buffer: [max_backends]Backend = @splat(.{ .provider = .raw }),
    len: usize = 0,
    unusable: ?anyerror = null,

    pub fn items(backends: *const Backends) []const Backend {
        return backends.buffer[0..backends.len];
    }
};

/// Keys are read as the call is made, so one stored while billy runs is the one the next call uses.
pub fn collect(
    tools: Tools,
    what: []const u8,
    providers: []const Provider,
    comptime backendFor: fn (Tools, Provider) anyerror!Backend,
) Backends {
    var backends: Backends = .{};
    for (providers) |provider| {
        if (backends.len == max_backends) {
            std.log.warn("{s}: {d} backends named, which is more than billy knows", .{ what, providers.len });
            break;
        }
        backends.buffer[backends.len] = backendFor(tools, provider) catch |err| {
            std.log.warn("{s}: {t} cannot be asked: {t}, trying the next", .{ what, provider, err });
            backends.unusable = err;
            continue;
        };
        backends.len += 1;
    }
    return backends;
}

pub const Outcome = union(enum) {
    text: []const u8,
    failed: anyerror,
    unreadable,
    set_aside,
};

/// A backend that could not read the url has not failed, so its health is left alone.
pub fn failover(
    tools: Tools,
    what: []const u8,
    backends: []const Backend,
    context: anytype,
    comptime askOne: fn (@TypeOf(context), Tools, Backend) anyerror!Answer,
) Outcome {
    const health = tools.settings.health;
    const now_ms = std.Io.Clock.real.now(tools.http.io).toMilliseconds();
    var failed: ?anyerror = null;
    var unreadable = false;
    for (backends) |backend| {
        const name = @tagName(backend.provider);
        if (Health.isSetAside(health, name, now_ms)) continue;
        const value = askOne(context, tools, backend) catch |err| {
            if (err == error.UrlUnreadable) {
                std.log.warn("{s}: {t} could not read the url, trying the next", .{ what, backend.provider });
                unreadable = true;
                continue;
            }
            Health.recordFailure(health, name, null, now_ms);
            std.log.warn("{s}: {t} failed: {t}, trying the next", .{ what, backend.provider, err });
            failed = err;
            continue;
        };
        switch (value) {
            .text => |text| {
                Health.recordAnswer(health, name);
                return .{ .text = text };
            },
            .retry_after_ms => |ms| {
                Health.recordFailure(health, name, ms, now_ms);
                std.log.warn("{s}: {t} is set aside for {d}ms, trying the next", .{ what, backend.provider, ms });
            },
        }
    }
    if (failed) |err| return .{ .failed = err };
    if (unreadable) return .unreadable;
    return .set_aside;
}

/// The address one call goes to: the backend's own when a test names one, or the provider's, and a
/// configured instance's path under it.
pub fn address(gpa: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    if (path.len == 0) return try gpa.dupe(u8, base);
    return try gpa.print("{s}{s}", .{ std.mem.trimEnd(u8, base, "/"), path });
}

/// Sends one request to `descriptor`, with its key in the header the provider expects and JSON
/// asked for where it needs telling.
pub fn providerRequest(
    gpa: std.mem.Allocator,
    http_client: *std.http.Client,
    what: []const u8,
    descriptor: *const Descriptor,
    api_key: []const u8,
    method: std.http.Method,
    location: []const u8,
    payload: ?[]const u8,
) !Answer {
    var token: ?[]const u8 = null;
    defer if (token) |value| gpa.free(value);

    var headers: [2]std.http.Header = undefined;
    var count: usize = 0;
    switch (descriptor.auth) {
        .none => {},
        .bearer => {
            token = try gpa.print("Bearer {s}", .{api_key});
            headers[count] = .{ .name = "authorization", .value = token.? };
            count += 1;
        },
        .x_api_key => {
            headers[count] = .{ .name = "x-api-key", .value = api_key };
            count += 1;
        },
        .x_subscription_token => {
            headers[count] = .{ .name = "x-subscription-token", .value = api_key };
            count += 1;
        },
    }
    if (descriptor.accept_json) {
        headers[count] = .{ .name = "accept", .value = "application/json" };
        count += 1;
    }
    return request(gpa, http_client, method, location, payload, headers[0..count], what);
}

/// Does one request and returns its body, owned by `gpa`, or the wait the provider asked for.
pub fn request(
    gpa: std.mem.Allocator,
    http_client: *std.http.Client,
    method: std.http.Method,
    location: []const u8,
    payload: ?[]const u8,
    headers: []const std.http.Header,
    what: []const u8,
) !Answer {
    var req = try http.request(http_client, method, location, .{
        .headers = .{
            .content_type = if (payload) |_| .{ .override = "application/json" } else .default,
        },
        .extra_headers = headers,
    });
    defer req.deinit();

    if (payload) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var sending = try req.sendBodyUnflushed(&.{});
        try sending.writer.writeAll(body);
        try sending.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }

    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);

    const retry_after_ms = Health.retryAfterMs(response.head.bytes);

    if (response.head.status.class() != .success) {
        // A provider failing is a warning rather than an error: with more than one configured the
        // caller tries the next, and the failure is reported to the model as the result of the
        // call.
        std.log.warn("{s}: HTTP {d}", .{ what, @backingInt(response.head.status) });
        const discarded = response.reader(&.{});
        _ = discarded.discardRemaining() catch {
            // What is left of a response being thrown away is thrown away too.
        };
        if (retry_after_ms) |ms| return .{ .retry_after_ms = @intCast(@min(ms, max_retry_after_ms)) };
        return error.RequestFailed;
    }

    return .{ .text = try http.readBody(gpa, &response) };
}

/// A url carrying `query` as the `q` parameter, followed by `tail`, which is whatever else the
/// provider wants such as a result count.
pub fn queryUrl(
    gpa: std.mem.Allocator,
    base: []const u8,
    query: []const u8,
    comptime tail: []const u8,
    tail_args: anytype,
) ![]const u8 {
    var url: std.Io.Writer.Allocating = .init(gpa);
    defer url.deinit();
    try url.writer.print("{s}?q=", .{base});
    for (query) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try url.writer.writeByte(c),
        else => try url.writer.print("%{x:0>2}", .{c}),
    };
    try url.writer.print(tail, tail_args);
    return url.toOwnedSlice();
}

const max_retry_after_ms: u64 = @intCast(Health.max_wait_ms);

test "a query is percent-encoded into a url" {
    const gpa = std.testing.allocator;
    const url = try queryUrl(gpa, "https://x/search", "a b&c/dé", "&count={d}", .{3});
    defer gpa.free(url);
    try std.testing.expectEqualStrings("https://x/search?q=a%20b%26c%2fd%c3%a9&count=3", url);
}

test "the table names the credential and the jobs of each provider" {
    try std.testing.expectEqualStrings("tavily", Provider.tavily.service().?);
    try std.testing.expectEqualStrings("exa", Provider.exa.service().?);
    try std.testing.expectEqualStrings("brave", Provider.brave.service().?);
    try std.testing.expect(Provider.searxng.service() == null);
    try std.testing.expect(Provider.raw.service() == null);

    try std.testing.expect(Provider.tavily.searches());
    try std.testing.expect(Provider.tavily.fetches());
    try std.testing.expect(Provider.exa.searches());
    try std.testing.expect(Provider.exa.fetches());
    try std.testing.expect(Provider.brave.searches());
    try std.testing.expect(!Provider.brave.fetches());
    try std.testing.expect(Provider.searxng.searches());
    try std.testing.expect(!Provider.searxng.fetches());
    try std.testing.expect(!Provider.raw.searches());
    try std.testing.expect(Provider.raw.fetches());
}
