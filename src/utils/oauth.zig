const std = @import("std");
const root = @import("../zero.zig");

/// OAuth2 client-credentials token response (the subset this client uses).
pub const TokenResp = struct {
    access_token: []const u8,
    expires_in: u64 = 3600,
};

/// Result of `fetchToken`: the caller-owned access token and the actual
/// `expires_in` from the provider, so callers refresh on the real lifetime
/// instead of assuming 3600 seconds.
pub const TokenResult = struct {
    access_token: []const u8,
    expires_in: u64 = 3600,
};

/// Fetch an OAuth2 access token with the client-credentials grant. Return a
/// caller-owned token (free it with `allocator.free`) and its real `expires_in`.
/// Both the GCS file store and GCP Pub/Sub use this, so token-fetch logic lives
/// in one place.
pub fn fetchToken(
    allocator: std.mem.Allocator,
    io: std.Io,
    token_url: []const u8,
    client_id: []const u8,
    client_secret: []const u8,
    scope: []const u8,
) !TokenResult {
    var body = std.array_list.Managed(u8).init(allocator);
    defer body.deinit();
    try body.appendSlice("grant_type=client_credentials");
    try body.appendSlice("&client_id=");
    try body.appendSlice(client_id);
    try body.appendSlice("&client_secret=");
    try body.appendSlice(client_secret);
    try body.appendSlice("&scope=");
    try body.appendSlice(scope);

    var client = root.zul.http.Client.init(io, allocator);
    defer client.deinit();
    var req = try client.allocRequest(allocator, token_url);
    defer req.deinit();
    req.method = .POST;
    try req.header("content-type", "application/x-www-form-urlencoded");
    req.body(body.items);

    var res = try req.getResponse(.{});
    if (res.status < 200 or res.status > 299) return error.GcpTokenFetchFailed;

    var sb = try res.allocBody(allocator, .{ .max_size = 4096 });
    defer sb.deinit();
    const parsed = std.json.parseFromSlice(TokenResp, allocator, sb.string(), .{}) catch {
        return error.GcpTokenFetchFailed;
    };
    defer parsed.deinit();

    const tok = try allocator.dupe(u8, parsed.value.access_token);
    return .{ .access_token = tok, .expires_in = parsed.value.expires_in };
}
