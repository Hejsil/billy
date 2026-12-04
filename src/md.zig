//! The md4c binding: billy's contact with the C markdown parser and its renderers' callbacks.

const std = @import("std");

pub const c = @import("md4c");

/// The dialect billy reads, on top of plain CommonMark: the GitHub extensions a model reaches for
/// -- tables, strikethrough, task lists, links written as bare addresses -- and no raw HTML, so a
/// `<` in a reply is a `<` on the page.
pub const flags: c_uint = c.MD_FLAG_TABLES |
    c.MD_FLAG_STRIKETHROUGH |
    c.MD_FLAG_TASKLISTS |
    c.MD_FLAG_PERMISSIVEAUTOLINKS |
    c.MD_FLAG_NOHTMLBLOCKS |
    c.MD_FLAG_NOHTMLSPANS;

pub fn parse(text: []const u8, callbacks: *const c.MD_PARSER, userdata: ?*anyopaque) !void {
    if (c.md_parse(text.ptr, @intCast(text.len), callbacks, userdata) < 0)
        return error.MarkdownFailed;
}

/// Appends the character the entity `text` stands for to `value`: a number with its digits, or a
/// name looked up in the parser's table.
pub fn decodeEntity(gpa: std.mem.Allocator, text: []const u8, value: *std.ArrayList(u8)) !void {
    if (std.mem.startsWith(u8, text, "&#")) {
        var digits = text[2..];
        if (std.mem.endsWith(u8, digits, ";")) digits = digits[0 .. digits.len - 1];
        const base: u8 = if (digits.len > 0 and (digits[0] == 'x' or digits[0] == 'X')) blk: {
            digits = digits[1..];
            break :blk 16;
        } else 10;
        const codepoint = std.fmt.parseInt(u21, digits, base) catch
            return value.appendSlice(gpa, text);
        return appendCodepoint(value, gpa, codepoint);
    }
    const entity = c.entity_lookup(text.ptr, text.len);
    if (entity == null) return value.appendSlice(gpa, text);
    try appendCodepoint(value, gpa, @intCast(entity[0].codepoints[0]));
    if (entity[0].codepoints[1] != 0) try appendCodepoint(value, gpa, @intCast(entity[0].codepoints[1]));
}

/// Appends `codepoint` to `value` as UTF-8, or U+FFFD when it may not appear in text.
pub fn appendCodepoint(value: *std.ArrayList(u8), gpa: std.mem.Allocator, codepoint: u21) !void {
    var buffer: [4]u8 = undefined;
    const encoded = std.unicode.utf8Encode(codepoint, &buffer) catch
        return value.appendSlice(gpa, "\u{FFFD}");
    return value.appendSlice(gpa, buffer[0..encoded]);
}

/// The parser a renderer of type `T` is read with.
pub fn parser(T: type) c.MD_PARSER {
    return .{
        .abi_version = 0,
        .flags = flags,
        .enter_block = hook(T, "enterBlock", c.MD_BLOCKTYPE),
        .leave_block = hook(T, "leaveBlock", c.MD_BLOCKTYPE),
        .enter_span = hook(T, "enterSpan", c.MD_SPANTYPE),
        .leave_span = hook(T, "leaveSpan", c.MD_SPANTYPE),
        .text = writeText(T),
        .debug_log = null,
        .syntax = null,
    };
}

fn hook(T: type, comptime method: []const u8, Kind: type) *const fn (Kind, ?*anyopaque, ?*anyopaque) callconv(.c) c_int {
    return struct {
        fn callback(kind: Kind, detail: ?*anyopaque, userdata: ?*anyopaque) callconv(.c) c_int {
            const renderer: *T = @ptrCast(@alignCast(userdata.?));
            return @intFromBool(!@field(T, method)(renderer, kind, detail));
        }
    }.callback;
}

fn writeText(T: type) *const fn (c.MD_TEXTTYPE, [*c]const c.MD_CHAR, c.MD_SIZE, ?*anyopaque) callconv(.c) c_int {
    return struct {
        fn callback(
            text_type: c.MD_TEXTTYPE,
            text: [*c]const c.MD_CHAR,
            size: c.MD_SIZE,
            userdata: ?*anyopaque,
        ) callconv(.c) c_int {
            const renderer: *T = @ptrCast(@alignCast(userdata.?));
            return @intFromBool(!renderer.writeText(text_type, text[0..size]));
        }
    }.callback;
}
