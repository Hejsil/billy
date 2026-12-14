//! Where a run's blocks go, and the escape codes that decorate them: a style around the writer.

const std = @import("std");

const terminal_width = @import("width.zig");

const Writer = @This();

/// What a terminal takes of the decoration billy writes: nothing, or the codes every one knows.
pub const Style = enum {
    plain,
    ansi,

    pub fn detect(io: std.Io, file: std.Io.File) Style {
        const supported = file.supportsAnsiEscapeCodes(io) catch return .plain;
        return if (supported) .ansi else .plain;
    }
};

pub const Color = enum(u8) {
    red = 31,
    green = 32,
    yellow = 33,
    blue = 34,
    magenta = 35,
    cyan = 36,
};

style: Style = .plain,
/// Where the width comes from: asked when a block is drawn, since a resize leaves a kept one wrong.
source: terminal_width.Source = .{ .fixed = 0 },
out: *std.Io.Writer,

pub fn detect(file_writer: *std.Io.File.Writer) Writer {
    const style = Style.detect(file_writer.io, file_writer.file);
    return .{
        .style = style,
        .source = if (style == .ansi) .{ .terminal = file_writer.io } else .{ .fixed = 0 },
        .out = &file_writer.interface,
    };
}

/// Columns the terminal shows now, or zero when it cannot be asked: then nothing can be taken back.
pub fn width(writer: Writer) usize {
    return writer.source.columns();
}

pub fn write(writer: Writer, text: []const u8) !void {
    try writer.out.writeAll(text);
}

pub fn print(writer: Writer, comptime format: []const u8, args: anytype) !void {
    try writer.out.print(format, args);
}

pub fn flush(writer: Writer) !void {
    try writer.out.flush();
}

pub fn bold(writer: Writer) []const u8 {
    return writer.code("1");
}

pub fn dim(writer: Writer) []const u8 {
    return writer.code("2");
}

pub fn italic(writer: Writer) []const u8 {
    return writer.code("3");
}

pub fn strike(writer: Writer) []const u8 {
    return writer.code("9");
}

pub fn color(writer: Writer, hue: Color) []const u8 {
    return writer.hueCode(hue, .plain);
}

pub fn boldColor(writer: Writer, hue: Color) []const u8 {
    return writer.hueCode(hue, .bold);
}

pub fn reset(writer: Writer) []const u8 {
    return writer.code("0");
}

/// Brackets a burst of output so a terminal shows all of it at once, rather than the cleared space
/// before it. It is a private mode rather than a colour, so it does not end in `m`.
pub fn syncBegin(writer: Writer) []const u8 {
    return writer.ansiOnly("\x1b[?2026h");
}

pub fn syncEnd(writer: Writer) []const u8 {
    return writer.ansiOnly("\x1b[?2026l");
}

pub fn linkOpen(writer: Writer) []const u8 {
    return writer.ansiOnly("\x1b]8;;");
}

pub fn linkClose(writer: Writer) []const u8 {
    return writer.ansiOnly("\x1b\\");
}

pub fn notify(writer: Writer, comptime title: []const u8, comptime body: []const u8) []const u8 {
    return writer.ansiOnly("\x1b]777;notify;" ++ title ++ ";" ++ body ++ "\x07");
}

fn ansiOnly(writer: Writer, comptime bytes: []const u8) []const u8 {
    return switch (writer.style) {
        .plain => "",
        .ansi => bytes,
    };
}

fn code(writer: Writer, comptime codes: []const u8) []const u8 {
    return writer.ansiOnly("\x1b[" ++ codes ++ "m");
}

const Weight = enum { plain, bold };

fn hueCode(writer: Writer, hue: Color, comptime weight: Weight) []const u8 {
    return switch (hue) {
        inline else => |known| writer.ansiOnly(comptime std.fmt.comptimePrint("\x1b[" ++ (if (weight == .bold) "1;" else "") ++ "{d}m", .{@backingInt(known)})),
    };
}

/// Writes text a model or a tool produced: a control in it is an instruction, so it is dropped.
pub fn writeText(writer: Writer, bytes: []const u8) !void {
    try writer.writeFiltered(bytes, .body);
}

/// Writes one line the terminal lays out itself, so every control is dropped.
fn writeLine(writer: Writer, bytes: []const u8) !void {
    try writer.writeFiltered(bytes, .line);
}

const Keeping = enum { body, line };

fn writeFiltered(writer: Writer, bytes: []const u8, comptime keeping: Keeping) !void {
    var run: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const len: usize = std.unicode.utf8ByteSequenceLength(bytes[at]) catch 0;
        if (at + len > bytes.len) break;
        // zlinter-disable-next-line no_deprecated - std has no replacement yet
        const decoded: ?u21 = if (len == 0) null else std.unicode.utf8Decode(bytes[at..][0..len]) catch null;
        const step = if (decoded == null) 1 else len;
        const dropped = if (decoded) |codepoint|
            control(codepoint) and !(keeping == .body and (codepoint == '\n' or codepoint == '\t'))
        else
            true;
        if (dropped) {
            try writer.write(bytes[run..at]);
            run = at + step;
        }
        at += step;
    }
    try writer.write(bytes[run..at]);
}

fn control(codepoint: u21) bool {
    return codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f);
}

/// The mark a block header opens with: a glyph and a colour, so a block reads from its first byte.
pub const Mark = struct {
    glyph: []const u8,
    hue: Color,

    pub fn header(mark: Mark, name: []const u8, target: []const u8, writer: Writer) !void {
        try writer.print("{s}{s}{s} {s}", .{
            writer.color(mark.hue), mark.glyph, writer.reset(), writer.bold(),
        });
        try writer.writeLine(name);
        try writer.write(writer.reset());
        if (target.len > 0) {
            try writer.write(" ");
            try writer.write(writer.dim());
            try writer.writeLine(target);
            try writer.write(writer.reset());
        }
        try writer.write("\n");
    }
};

fn expectHeader(expected: []const u8, style: Style, name: []const u8, target: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const mark: Mark = .{ .glyph = "▸", .hue = .blue };
    try mark.header(name, target, .{ .style = style, .out = &out.writer });
    try std.testing.expectEqualStrings(expected, out.written());
}

fn expectText(expected: []const u8, style: Style, bytes: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const writer: Writer = .{ .style = style, .out = &out.writer };
    try writer.writeText(bytes);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "a plain writer names no decoration, so the text is the same without them" {
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).bold());
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).dim());
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).italic());
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).strike());
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).color(.red));
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).boldColor(.red));
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).reset());
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).linkOpen());
    try std.testing.expectEqualStrings("", (Writer{ .out = undefined }).linkClose());
}

test "an ansi writer names each decoration, and the text it prints is unchanged" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const ansi: Writer = .{ .style = .ansi, .out = &out.writer };
    try ansi.print("{s}bold{s} {s}red{s} {s}loud red{s}", .{
        ansi.bold(),          ansi.reset(),
        ansi.color(.red),     ansi.reset(),
        ansi.boldColor(.red), ansi.reset(),
    });
    try std.testing.expectEqualStrings(
        "\x1b[1mbold\x1b[0m \x1b[31mred\x1b[0m \x1b[1;31mloud red\x1b[0m",
        out.written(),
    );
}

test "a block header is the same text in either style" {
    try expectHeader("▸ read a.zig\n", .plain, "read", "a.zig");
    try expectHeader(
        "\x1b[34m▸\x1b[0m \x1b[1mread\x1b[0m \x1b[2ma.zig\x1b[0m\n",
        .ansi,
        "read",
        "a.zig",
    );
}

test "a notification goes to a terminal and not into a pipe" {
    const pipe: Writer = .{ .out = undefined };
    try std.testing.expectEqualStrings("", pipe.notify("billy", "done"));
    try std.testing.expectEqualStrings(
        "\x1b]777;notify;billy;done\x07",
        (Writer{ .style = .ansi, .out = undefined }).notify("billy", "done"),
    );
}

test "body text keeps its lines and drops every other control" {
    // A reply that names a title or a clipboard would otherwise be carried out by the terminal.
    try expectText(
        "a]0;titleb]52;c;c2VjcmV0c\n\td",
        .plain,
        "a\x1b]0;title\x07b\x1b]52;c;c2VjcmV0\x07c\n\td\x9b",
    );
}

test "a header writes what a model named as text, so none of it is an instruction" {
    try expectHeader(
        "\x1b[34m▸\x1b[0m \x1b[1mre[31mad\x1b[0m \x1b[2mabc\x1b[0m\n",
        .ansi,
        "re\x1b[31mad",
        "a\tb\x7fc",
    );

    // A control the terminal reads as one character in its own right, such as the C1 CSI, is a
    // control too, and is dropped where it is decoded rather than where its bytes happen to be.
    try expectHeader("▸ x2Jy\n", .plain, "x\u{9b}2Jy", "");

    // A byte that is not part of a character is not text either, and a terminal that read it as a
    // control would act on it.
    try expectHeader("▸ ab\n", .plain, "a\xffb", "");

    try expectHeader("▸ café 日本\n", .plain, "café", "日本");
}
