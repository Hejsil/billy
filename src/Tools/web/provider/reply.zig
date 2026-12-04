//! Reading a provider's reply: the JSON whatever shape it has, under the options billy holds every
//! reply to.

const std = @import("std");

/// The body of a call that reads one url, which Tavily and Exa both take as a list of them.
pub fn urlsBody(gpa: std.mem.Allocator, url: []const u8) ![]const u8 {
    return try std.json.Stringify.valueAlloc(gpa, .{ .urls = &[_][]const u8{url} }, .{});
}

/// `bytes` parsed as `T`, or `BadReply` after saying which `provider` could not read it.
pub fn parse(comptime provider: []const u8, T: type, gpa: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(T) {
    return std.json.parseFromSlice(T, gpa, bytes, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| {
        std.log.warn("{s}: cannot read the reply: {t}", .{ provider, err });
        return error.BadReply;
    };
}
