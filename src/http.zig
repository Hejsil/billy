//! The HTTP plumbing the client, the web tools and the catalog share.

const std = @import("std");

pub const user_agent = "billy/1.0";

/// Every request is named as billy: providers rate-limit or block the library's generic name.
pub fn request(
    client: *std.http.Client,
    method: std.http.Method,
    location: []const u8,
    options: std.http.Client.RequestOptions,
) !std.http.Client.Request {
    var named = options;
    named.headers.user_agent = .{ .override = user_agent };
    return client.request(method, try std.Uri.parse(location), named);
}

/// zstd's decoder asserts room for a block past its window, which std's `minBufferCapacity` omits.
pub fn decompressBuffer(gpa: std.mem.Allocator, encoding: std.http.ContentEncoding) ![]u8 {
    return switch (encoding) {
        .identity => &.{},
        .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
        .compress => error.UnsupportedCompressionMethod,
    };
}

pub fn readBody(gpa: std.mem.Allocator, response: *std.http.Client.Response) ![]u8 {
    const decompress_buffer = try decompressBuffer(gpa, response.head.content_encoding);
    defer gpa.free(decompress_buffer);

    var body: std.Io.Writer.Allocating = .init(gpa);
    errdefer body.deinit();

    var transfer_buffer: [64]u8 = undefined;
    // `readerDecompressing` fills this in before any read; there is no value to give it first.
    // zlinter-disable-next-line no_unsafe_undefined - filled in before it is read
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    _ = try reader.streamRemaining(&body.writer);
    return body.toOwnedSlice();
}
