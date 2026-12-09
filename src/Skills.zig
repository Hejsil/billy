//! Skills: folders of instructions for one kind of task, each holding a SKILL.md whose header gives
//! the skill's name and description. The prompt lists only those two and the file's path, so the
//! model reads the rest when a task calls for it.

const std = @import("std");

const Pool = @import("Pool.zig");

const Skills = @This();

pub const Skill = struct {
    name: Pool.Index,
    description: Pool.Index,
    path: Pool.Index,
};

const file_name = "SKILL.md";
const max_file_len = 1 << 20;
const max_name_len = 64;
const max_description_len = 1024;

const intro =
    \\
    \\
    \\Skills follow: instructions for one kind of task, each kept in a SKILL.md
    \\file. When a task matches a skill's description, read its SKILL.md before
    \\you start and follow it. Paths it names are relative to its folder.
    \\
;

/// The skills found so far. One added under a name already taken is left out, so what is added
/// first wins.
pool: Pool = .{},
list: std.ArrayList(Skill) = .empty,

pub fn deinit(skills: *Skills, gpa: std.mem.Allocator) void {
    skills.pool.deinit(gpa);
    skills.list.deinit(gpa);
    skills.* = .{};
}

/// Adds the skill in each folder of `sub_path` under `dir`. A folder with no usable SKILL.md is
/// passed over, as is a missing `sub_path`.
pub fn addFrom(
    skills: *Skills,
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    sub_path: []const u8,
) !void {
    var skills_dir = dir.openDir(io, sub_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer skills_dir.close(io);

    var entries = skills_dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .file or skills.has(entry.name)) continue;
        try skills.add(io, gpa, skills_dir, entry.name);
    }
}

fn has(skills: *const Skills, name: []const u8) bool {
    for (skills.list.items) |skill| {
        if (std.mem.eql(u8, skills.pool.get(skill.name).?, name)) return true;
    }
    return false;
}

fn add(skills: *Skills, io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, folder: []const u8) !void {
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/" ++ file_name, .{folder}) catch return;
    const text = dir.readFileAlloc(io, path, gpa, .limited(max_file_len)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir, error.StreamTooLong => return,
        else => return err,
    };
    defer gpa.free(text);

    const header = parseHeader(text) orelse return;
    var name_buffer: [max_name_len]u8 = undefined;
    const name = oneLine(&name_buffer, header.name) orelse return;
    // The format asks the name to be the folder's, which also keeps two folders from one name.
    if (!std.mem.eql(u8, name, folder) or !validName(name)) return;
    var description_buffer: [max_description_len]u8 = undefined;
    const description = oneLine(&description_buffer, header.description) orelse return;
    if (description.len == 0) return;

    var real_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = try dir.realPathFile(io, path, &real_buffer);

    const start = skills.pool.strings.items.len;
    errdefer skills.pool.strings.shrinkRetainingCapacity(start);
    try skills.list.append(gpa, .{
        .name = try skills.pool.intern(gpa, name),
        .description = try skills.pool.intern(gpa, description),
        .path = try skills.pool.intern(gpa, real_buffer[0..real_len]),
    });
}

/// Writes the skills to the prompt, sorted by name so the prompt reads the same from one build to
/// the next. With no skills it writes nothing.
pub fn write(skills: *Skills, out: *std.Io.Writer) !void {
    if (skills.list.items.len == 0)
        return;
    std.mem.sort(Skill, skills.list.items, &skills.pool, byName);

    try out.writeAll(intro);
    for (skills.list.items) |skill| {
        try out.print("\n- {s}: {s} ({s})", .{
            skills.pool.get(skill.name).?,
            skills.pool.get(skill.description).?,
            skills.pool.get(skill.path).?,
        });
    }
}

fn byName(pool: *const Pool, a: Skill, b: Skill) bool {
    return std.mem.lessThan(u8, pool.get(a.name).?, pool.get(b.name).?);
}

/// A header's values as they stand in the file, each of which may run over several lines.
const Header = struct {
    name: []const u8,
    description: []const u8,
};

/// Reads `name` and `description` from the front matter between two `---` lines. Only top-level
/// `key: value` lines are read; a value may go on in indented lines.
fn parseHeader(text: []const u8) ?Header {
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), " \t\r"), "---"))
        return null;

    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "---")) return .{
            .name = name orelse return null,
            .description = description orelse return null,
        };
        if (line.len == 0 or indented(line) or line[0] == '#')
            continue;

        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const slot = if (std.mem.eql(u8, key, "name"))
            &name
        else if (std.mem.eql(u8, key, "description"))
            &description
        else
            continue;

        const first = std.mem.trim(u8, line[colon + 1 ..], " \t");

        // A block scalar's marker says how YAML keeps the lines, which a one-line listing has no
        // use for, so its value starts on the next line.
        const block = first.len > 0 and (first[0] == '>' or first[0] == '|');
        const start = if (block) offset(text, line) + line.len else offset(text, first);
        var end = if (block) start else start + first.len;
        while (lines.peek()) |next| {
            if (std.mem.trim(u8, next, " \t\r").len == 0 or !indented(next))
                break;

            _ = lines.next();
            end = offset(text, next) + next.len;
        }
        slot.* = text[start..end];
    }
    return null;
}

fn offset(text: []const u8, part: []const u8) usize {
    return @intFromPtr(part.ptr) - @intFromPtr(text.ptr);
}

fn indented(line: []const u8) bool {
    return line[0] == ' ' or line[0] == '\t';
}

/// `value`'s lines joined with spaces into `buffer`, unquoted, or null if they do not fit.
fn oneLine(buffer: []u8, value: []const u8) ?[]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    var lines = std.mem.tokenizeAny(u8, value, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0)
            continue;
        if (out.end > 0)
            out.writeByte(' ') catch return null;

        out.writeAll(line) catch return null;
    }
    return unquoted(out.buffered());
}

fn unquoted(value: []const u8) []const u8 {
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0])
        return value[1 .. value.len - 1];
    return value;
}

/// A name as the format allows it: lowercase letters, digits and single hyphens, neither starting
/// nor ending with a hyphen.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_len)
        return false;
    if (name[0] == '-' or name[name.len - 1] == '-')
        return false;
    if (std.mem.find(u8, name, "--") != null)
        return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

fn expectHeader(text: []const u8, expected: ?[2][]const u8) !void {
    const header = parseHeader(text) orelse return std.testing.expect(expected == null);
    const want = expected orelse return error.TestExpectedNull;
    var name_buffer: [max_name_len]u8 = undefined;
    var description_buffer: [max_description_len]u8 = undefined;
    try std.testing.expectEqualStrings(want[0], oneLine(&name_buffer, header.name).?);
    try std.testing.expectEqualStrings(want[1], oneLine(&description_buffer, header.description).?);
}

test "a header gives the name and description" {
    try expectHeader("---\nname: pdf\ndescription: Read PDF files.\n---\nbody", .{
        "pdf",
        "Read PDF files.",
    });
    try expectHeader("---\r\nname: 'pdf'\r\ndescription: \"Read: PDFs\"\r\n---\r\n", .{
        "pdf",
        "Read: PDFs",
    });
}

test "other keys and their nested lines are passed over" {
    try expectHeader(
        \\---
        \\# a comment
        \\name: pdf
        \\metadata:
        \\  name: nested
        \\license: MIT
        \\description: Read PDF files.
        \\---
    , .{ "pdf", "Read PDF files." });
}

test "a description on several lines is joined" {
    try expectHeader(
        \\---
        \\name: pdf
        \\description: >
        \\  Read PDF files,
        \\  and fill in forms.
        \\---
    , .{ "pdf", "Read PDF files, and fill in forms." });
    try expectHeader(
        \\---
        \\description: Read PDF files,
        \\  and fill in forms.
        \\name: pdf
        \\---
    , .{ "pdf", "Read PDF files, and fill in forms." });
}

test "a header that is missing, unclosed or incomplete gives nothing" {
    try expectHeader("name: pdf\ndescription: d\n", null);
    try expectHeader("---\nname: pdf\ndescription: d\n", null);
    try expectHeader("---\nname: pdf\n---\n", null);
    try expectHeader("---\ndescription: d\n---\n", null);
}

test "a value too long for its buffer does not fit" {
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualStrings("abcd", oneLine(&buffer, "abcd").?);
    try std.testing.expect(oneLine(&buffer, "ab\n  cd") == null);
}

test "a name is lowercase letters, digits and single hyphens" {
    try std.testing.expect(validName("pdf-forms2"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("PDF"));
    try std.testing.expect(!validName("-pdf"));
    try std.testing.expect(!validName("pdf-"));
    try std.testing.expect(!validName("pdf--forms"));
    try std.testing.expect(!validName("pdf forms"));
    const too_long: [max_name_len + 1]u8 = @splat('a');
    try std.testing.expect(!validName(&too_long));
}

fn writeSkill(dir: std.Io.Dir, folder: []const u8, header: []const u8) !void {
    const io = std.testing.io;
    var skill_dir = try dir.createDirPathOpen(io, folder, .{});
    defer skill_dir.close(io);
    try skill_dir.writeFile(io, .{ .sub_path = file_name, .data = header });
}

fn expectListed(expected: []const u8, skills: *Skills, dir: std.Io.Dir) !void {
    const gpa = std.testing.allocator;
    const root = try dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try skills.write(&out.writer);

    // The listing names each file by its absolute path, which the test cannot know before it runs.
    const want = try std.mem.replaceOwned(u8, gpa, expected, "ROOT", root);
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, out.written());
}

test "skills are listed by name with their paths" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeSkill(tmp.dir, "skills/zip", "---\nname: zip\ndescription: Pack files.\n---\n");
    try writeSkill(tmp.dir, "skills/pdf", "---\nname: pdf\ndescription: Read PDFs.\n---\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "skills/notes.txt", .data = "" });

    var skills: Skills = .{};
    defer skills.deinit(gpa);
    try skills.addFrom(io, gpa, tmp.dir, "skills");

    try expectListed(intro ++
        "\n- pdf: Read PDFs. (ROOT/skills/pdf/SKILL.md)" ++
        "\n- zip: Pack files. (ROOT/skills/zip/SKILL.md)", &skills, tmp.dir);
}

test "the first skill added under a name wins" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeSkill(tmp.dir, "near/pdf", "---\nname: pdf\ndescription: Near.\n---\n");
    try writeSkill(tmp.dir, "far/pdf", "---\nname: pdf\ndescription: Far.\n---\n");

    var skills: Skills = .{};
    defer skills.deinit(gpa);
    try skills.addFrom(io, gpa, tmp.dir, "near");
    try skills.addFrom(io, gpa, tmp.dir, "far");

    try expectListed(intro ++ "\n- pdf: Near. (ROOT/near/pdf/SKILL.md)", &skills, tmp.dir);
}

test "a skill that is unusable is passed over" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeSkill(tmp.dir, "skills/other", "---\nname: pdf\ndescription: Not its folder.\n---\n");
    try writeSkill(tmp.dir, "skills/bare", "no header\n");
    try writeSkill(tmp.dir, "skills/blank", "---\nname: blank\ndescription: ''\n---\n");

    const long: [max_description_len + 1]u8 = @splat('d');
    try writeSkill(tmp.dir, "skills/long", "---\nname: long\ndescription: " ++ long ++ "\n---\n");
    try tmp.dir.createDirPath(io, "skills/empty");

    var skills: Skills = .{};
    defer skills.deinit(gpa);
    try skills.addFrom(io, gpa, tmp.dir, "skills");
    try skills.addFrom(io, gpa, tmp.dir, "missing");

    try expectListed("", &skills, tmp.dir);
}
