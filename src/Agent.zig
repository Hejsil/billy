//! The agent loop: ask the model, run the tools it asks for, and repeat until it answers with text.
const builtin = @import("builtin");
const std = @import("std");

const Config = @import("Config.zig");
const Credentials = @import("Credentials.zig");
const llm = @import("llm.zig");
const Mock = @import("Mock.zig");
const models = @import("models.zig");
const report = @import("report.zig");
const Session = @import("Session.zig");
const Skills = @import("Skills.zig");
const Terminal = @import("Terminal.zig");
const Tools = @import("Tools.zig");

const Agent = @This();

const Command = union(enum) {
    model: ?[]const u8,
    cwd: ?[]const u8,

    pub fn of(text: []const u8) ?Command {
        const spaces = " \t\r\n";

        var it = std.mem.tokenizeAny(u8, text, spaces);
        const command = it.next() orelse return null;
        const argument = std.mem.trimEnd(u8, it.rest(), spaces);

        const name = std.mem.cutPrefix(u8, command, "/") orelse return null;

        const fields = @typeInfo(Command).@"union";
        inline for (fields.field_names, fields.field_types) |field_name, argument_type| {
            if (std.mem.eql(u8, name, field_name)) {
                return switch (argument_type) {
                    void => if (argument.len == 0) @unionInit(Command, field_name, {}) else null,
                    ?[]const u8 => @unionInit(Command, field_name, if (argument.len == 0) null else argument),
                    else => @compileError("a command takes no argument or one optional one"),
                };
            }
        }
        return null;
    }
};

/// What a run is given, in one value: what each turn's target is resolved from, what its tools run
/// with, and the directory outside the session its instructions are read from.
pub const Options = struct {
    config: *const Config,
    credentials: *const Credentials,
    catalog: *const models.Catalog,
    tools: Tools.Settings,
    instructions: ?std.Io.Dir = null,
    /// The user's home, where skills shared with other coding agents are kept.
    home: ?[]const u8 = null,
    /// Billy's cache, where each session gets a folder for the files it makes for its own use.
    cache: std.Io.Dir,
};

/// One unit of what a run shows: the pieces a conversation is made of, in the order they happened.
pub const Block = union(enum) {
    prompt: []const u8,
    answer: []const u8,
    tool_begin: Tools.Call,
    tool_end: Tool,
    compacted: Compacted,
    notice: []const u8,
    hidden: usize,

    pub const Tool = struct {
        call: Tools.Call,
        result: []const u8,
    };

    pub const Compacted = struct {
        prompt: []const u8,
        summary: []const u8,
    };
};

/// A fragment of an answer as the model writes it, on its way to the `answer` block that carries
/// the whole of it.
pub const Delta = struct {
    content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
};

pub const Emitter = struct {
    vtable: *const VTable,
    shown: usize = 0,

    pub const VTable = struct {
        block: *const fn (emitter: *Emitter, block: Block) anyerror!void,
        delta: ?*const fn (emitter: *Emitter, delta: Delta) anyerror!void = null,
    };

    pub fn show(emitter: *Emitter, block: Block) !void {
        try emitter.vtable.block(emitter, block);
        emitter.shown += 1;
    }

    pub fn showDelta(emitter: *Emitter, delta: Delta) !void {
        const show_delta = emitter.vtable.delta orelse return;
        try show_delta(emitter, delta);
        emitter.shown += 1;
    }
};

const instruction_files = [_][]const u8{ "AGENTS.md", "CLAUDE.md" };
const max_instructions_len = 1 << 20;

fn instructionsIn(
    io: std.Io,
    out: *std.Io.Writer,
    dir: std.Io.Dir,
    names: []const []const u8,
    what: []const u8,
) !bool {
    for (names) |name| {
        var file = dir.openFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer file.close(io);

        // A file with no bytes is nothing to say, so the search carries on rather than putting a
        // blank heading in the prompt.
        const size = try file.length(io);
        if (size == 0) continue;

        try out.print("\n\n{s} instructions follow, read from {s}.\n\n", .{ what, name });
        var buffer: [4096]u8 = undefined;
        var file_reader = file.reader(io, &buffer);
        try file_reader.interface.streamExact(out, @intCast(@min(size, max_instructions_len)));
        return true;
    }
    return false;
}

fn projectInstructions(io: std.Io, out: *std.Io.Writer, dir: std.Io.Dir) !bool {
    var ancestors: Ancestors = .{ .io = io, .current = dir };
    defer ancestors.deinit();
    while (try ancestors.next()) |current| {
        if (try instructionsIn(io, out, current, &instruction_files, "The project's"))
            return true;
    }
    return false;
}

/// The directories from `current` up to the repository root, or the filesystem's, nearest first.
const Ancestors = struct {
    io: std.Io,
    current: std.Io.Dir,
    owned: bool = false,
    started: bool = false,

    fn next(ancestors: *Ancestors) !?std.Io.Dir {
        const io = ancestors.io;
        if (!ancestors.started) {
            ancestors.started = true;
            return ancestors.current;
        }
        if (holds(io, ancestors.current, ".git"))
            return null;

        // The parent is opened rather than derived from a path, so the walk keeps no path string
        // and follows the filesystem's own notion of a parent.
        const parent = ancestors.current.openDir(io, "..", .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return err,
        };
        if (sameDir(io, ancestors.current, parent)) {
            parent.close(io);
            return null;
        }
        if (ancestors.owned)
            ancestors.current.close(io);

        ancestors.current = parent;
        ancestors.owned = true;
        return parent;
    }

    fn deinit(ancestors: *Ancestors) void {
        if (ancestors.owned)
            ancestors.current.close(ancestors.io);
    }
};

/// Billy's own folder, the one coding agents share, then Claude Code's, so others' skills are found.
const project_skill_dirs = [_][]const u8{ ".billy/skills", ".agents/skills", ".claude/skills" };

const home_skill_dirs = [_][]const u8{ ".agents/skills", ".claude/skills" };

/// Where the prompt's instructions and skills are read from.
const Sources = struct {
    project: std.Io.Dir,
    config: ?std.Io.Dir = null,
    home: ?[]const u8 = null,
    cache: std.Io.Dir,
    session_id: []const u8,
};

fn sourcesOf(agent: *const Agent, session: *const Session) Sources {
    return .{
        .project = agent.tools.dir,
        .config = agent.instructions,
        .home = agent.home,
        .cache = agent.cache,
        .session_id = session.id(),
    };
}

/// The clock's seconds, for the day a prompt names; a clock set before 1970 counts as the epoch.
fn nowSeconds(io: std.Io) u64 {
    return @intCast(@max(std.Io.Clock.real.now(io).toSeconds(), 0));
}

/// Lists the project's skills, nearest first, then the user's for billy, then those in their home.
fn writeSkills(io: std.Io, gpa: std.mem.Allocator, out: *std.Io.Writer, sources: Sources) !void {
    var skills: Skills = .{};
    defer skills.deinit(gpa);

    var ancestors: Ancestors = .{ .io = io, .current = sources.project };
    defer ancestors.deinit();
    while (try ancestors.next()) |current| {
        for (project_skill_dirs) |sub_path|
            try skills.addFrom(io, gpa, current, sub_path);
    }

    if (sources.config) |config_dir|
        try skills.addFrom(io, gpa, config_dir, "skills");

    if (sources.home) |home| {
        var home_dir = std.Io.Dir.openDirAbsolute(io, home, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return skills.write(out),
            else => return err,
        };
        defer home_dir.close(io);

        for (home_skill_dirs) |sub_path|
            try skills.addFrom(io, gpa, home_dir, sub_path);
    }
    try skills.write(out);
}

fn globalInstructions(io: std.Io, out: *std.Io.Writer, dir: std.Io.Dir) !bool {
    return try instructionsIn(io, out, dir, &instruction_files, "The user's");
}

fn holds(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    _ = dir.statFile(io, name, .{}) catch return false;
    return true;
}

fn sameDir(io: std.Io, a: std.Io.Dir, b: std.Io.Dir) bool {
    const one = a.statFile(io, ".", .{}) catch return false;
    const two = b.statFile(io, ".", .{}) catch return false;
    return one.inode == two.inode;
}

io: std.Io,
gpa: std.mem.Allocator,
config: *const Config,
catalog: *const models.Catalog,
credentials: *const Credentials,
http: *std.http.Client,
target_state: std.heap.ArenaAllocator,
instructions: ?std.Io.Dir = null,
home: ?[]const u8 = null,
cache: std.Io.Dir,
tools: Tools,

pub fn init(
    io: std.Io,
    gpa: std.mem.Allocator,
    options: Options,
    cwd: []const u8,
    http_client: *std.http.Client,
) !Agent {
    const work_dir = std.Io.Dir.openDirAbsolute(io, cwd, .{}) catch |err| {
        std.log.err("cannot work in {s}: {t}", .{ cwd, err });
        return report.Reported;
    };
    errdefer work_dir.close(io);

    const tools = Tools.init(io, work_dir, gpa, http_client, options.tools);

    return .{
        .io = io,
        .gpa = gpa,
        .config = options.config,
        .credentials = options.credentials,
        .catalog = options.catalog,
        .http = http_client,
        .target_state = std.heap.ArenaAllocator.init(gpa),
        .instructions = options.instructions,
        .home = options.home,
        .cache = options.cache,
        .tools = tools,
    };
}

pub fn deinit(agent: *Agent) void {
    agent.target_state.deinit();
    agent.tools.dir.close(agent.io);
}

pub fn prepare(agent: *Agent, session: *Session) !void {
    if (session.messages.items.len == 0 and session.systemPrompt() == null) {
        const prompt_text = try leadPrompt(agent.io, agent.gpa, agent.sourcesOf(session), nowSeconds(agent.io));
        defer agent.gpa.free(prompt_text);
        try session.setSystemPrompt(prompt_text);
    }
    try session.ensureTools(agent.tools.definitions());
}

/// A model as a header shows it: the choice as it was written, and what is known of its window.
pub const Model = struct {
    choice: []const u8,
    info: ?models.Metadata,
};

pub fn modelOf(choice: []const u8, catalog: *const models.Catalog) Model {
    const halves = models.Choice{ .text = choice };
    return .{
        .choice = choice,
        .info = catalog.metadata(halves.provider(), halves.model()),
    };
}

fn completionsUrl(arena: std.mem.Allocator, base_url: []const u8) ![]u8 {
    return try arena.print("{s}/chat/completions", .{
        std.mem.trimEnd(u8, base_url, "/"),
    });
}

fn baseUrlOf(providers: Config.Providers, catalog: *const models.Catalog, provider: []const u8) ?[]const u8 {
    if (providers.get(provider)) |base_url| return base_url;
    const result = catalog.find(provider) orelse return null;
    return catalog.baseUrl(result);
}

pub fn unreachableModel(buffer: []u8, err: anyerror, choice: []const u8) []const u8 {
    const provider = (models.Choice{ .text = choice }).provider();
    return switch (err) {
        error.MissingApiKey => std.mem.print(
            buffer,
            "the model {s} cannot be reached: no key is stored for '{s}' — run `billy login {s}` to store one",
            .{ choice, provider, provider },
        ) catch "the model cannot be reached: no key is stored for the provider it names",
        else => std.mem.print(
            buffer,
            "the model {s} cannot be reached: name its address under `providers` in the configuration," ++
                " or run `billy models --refresh`",
            .{choice},
        ) catch "the model cannot be reached: no address is known for the provider it names",
    };
}

/// The client a request in `session` is sent with: its endpoint, its key and its model. It holds
/// until the next call, which reuses the memory its strings are in.
fn clientFor(agent: *Agent, session: *Session) !llm.Client {
    const choice = session.modelChoice(agent.config.stored.model);
    if (session.model() == null)
        try session.setModel(choice);

    const halves = models.Choice{ .text = choice };
    const base_url = baseUrlOf(agent.config.stored.providers, agent.catalog, halves.provider()) orelse
        return error.UnknownProvider;
    _ = agent.target_state.reset(.retain_capacity);
    const arena = agent.target_state.allocator();

    return .{
        .gpa = agent.gpa,
        .io = agent.io,
        .api_key = agent.credentials.get(halves.provider()) orelse return error.MissingApiKey,
        .url = try completionsUrl(arena, base_url),
        // The model is copied out rather than sliced from `choice`: the choice a session passes is
        // a slice of its own string pool, and a pointer into that pool survives no write to it, so
        // the next intern would leave the client naming freed bytes.
        .model = try arena.dupe(u8, halves.model()),
        .http = agent.http,
    };
}

pub fn modelChoice(agent: *const Agent, session: *const Session) Model {
    return sessionModelChoice(agent.catalog, session, agent.config.stored.model);
}

pub fn sessionModelChoice(catalog: *const models.Catalog, session: *const Session, fallback: []const u8) Model {
    return modelOf(session.modelChoice(fallback), catalog);
}

pub const Waiting = union(enum) {
    prompt: Prompt,
    ran,

    pub const Prompt = struct {
        text: []const u8,
        title: ?[]const u8,
    };
};

/// Takes a line typed into `session` and does what it asks for, except asking the model, which is
/// left to `ask`.
pub fn take(agent: *Agent, emitter: *Emitter, session: *Session, line: []const u8) !Waiting {
    // A command is run rather than asked, and before any client is made: a session on a model that
    // cannot be reached is exactly the one `/model` has to be able to move.
    if (Command.of(line)) |cmd| {
        switch (cmd) {
            .model => |choice| try agent.selectModel(emitter, session, choice),
            .cwd => |path| try agent.changeCwd(emitter, session, path),
        }
        return .ran;
    }

    const named = try nameFromPrompt(session, line);
    if (session.messages.items.len == 0)
        try agent.prepare(session);

    return .{
        .prompt = .{
            .text = line,
            .title = if (named) session.title() else null,
        },
    };
}

fn resolvedClient(agent: *Agent, emitter: *Emitter, session: *Session) !?llm.Client {
    return agent.clientFor(session) catch |err| switch (err) {
        error.MissingApiKey, error.UnknownProvider => {
            const model = agent.modelChoice(session);

            var notice: [256]u8 = undefined;
            try emitter.show(.{ .notice = unreachableModel(&notice, err, model.choice) });
            return null;
        },
        else => |other| return other,
    };
}

fn selectModel(agent: *Agent, emitter: *Emitter, session: *Session, choice: ?[]const u8) !void {
    var notice: [256]u8 = undefined;
    const asked = choice orelse {
        const current = session.modelChoice(agent.config.stored.model);
        return emitter.show(.{ .notice = std.mem.print(
            &notice,
            "the model is {s}; use /model <provider>/<model> to change it",
            .{current},
        ) catch "use /model <provider>/<model> to change the model" });
    };

    if (!(models.Choice{ .text = asked }).isComplete()) {
        return emitter.show(.{ .notice = "a model is named as <provider>/<model>, such as /model deepseek/deepseek-flash" });
    }

    try session.setModel(asked);
    // A session that has messages is a file already, and the model it goes to is part of it, so the
    // move is written down now rather than at the next turn.
    if (session.messages.items.len > 0) session.save() catch |err|
        std.log.warn("could not write the session: {t}", .{err});

    return emitter.show(.{ .notice = std.mem.print(&notice, "the model is now {s}", .{asked}) catch
        "the model is set" });
}

fn changeCwd(agent: *Agent, emitter: *Emitter, session: *Session, asked: ?[]const u8) !void {
    var notice: [std.Io.Dir.max_path_bytes]u8 = undefined;

    const wanted = asked orelse {
        const current = session.cwd();
        return emitter.show(.{ .notice = std.mem.print(
            &notice,
            "the session works in {s}; use /cwd <directory> to move it",
            .{current},
        ) catch "use /cwd <directory> to move the session" });
    };

    // Read from the directory the session works in now, so `/cwd ..` is the parent of where it was
    // moved to rather than of where billy was started, and recorded as the filesystem names it, so
    // the header, a resume and `pwd` agree.
    const path = agent.tools.dir.realPathFileAlloc(agent.io, wanted, agent.gpa) catch |err|
        return cwdNotice(emitter, &notice, wanted, err);
    defer agent.gpa.free(path);

    // Opened before the old one is let go, so a directory that cannot be opened leaves the session
    // working where it was.
    const moved = std.Io.Dir.openDirAbsolute(agent.io, path, .{}) catch |err|
        return cwdNotice(emitter, &notice, wanted, err);

    agent.tools.dir.close(agent.io);
    agent.tools.dir = moved;
    try session.setCwd(path);

    // A session with a prompt read it from the directory it worked in, so it is read again, which
    // also writes out the move. A web session has one before its first message.
    if (session.systemPrompt() != null) agent.refresh(session);

    return emitter.show(.{ .notice = std.mem.print(
        &notice,
        "the session works in {s}",
        .{path},
    ) catch "the session works in the new directory" });
}

fn cwdNotice(emitter: *Emitter, buffer: []u8, path: []const u8, err: anyerror) !void {
    return emitter.show(.{ .notice = std.mem.print(
        buffer,
        "cannot work in {s}: {t}",
        .{ path, err },
    ) catch "cannot work in that directory" });
}

fn refresh(agent: *Agent, session: *Session) void {
    agent.refreshLead(agent.tools.definitions(), session) catch |err|
        return std.log.warn("could not refresh the prompt and tools: {t}", .{err});
    session.save() catch |err| std.log.warn("could not save the refreshed prompt and tools: {t}", .{err});
}

/// Asks `session` one thing and shows how the answer is reached: the prompt, the tool calls it
/// makes, and the reply.
pub fn ask(agent: *Agent, emitter: *Emitter, session: *Session, text: []const u8) !void {
    return try agent.askWithTitle(emitter, session, text, null);
}

/// Asks `session` one thing, using `title` when given rather than naming it from the prompt.
pub fn askWithTitle(
    agent: *Agent,
    emitter: *Emitter,
    session: *Session,
    text: []const u8,
    title: ?[]const u8,
) !void {
    if (title) |given| {
        try session.setTitle(given);
    } else {
        _ = try nameFromPrompt(session, text);
    }

    var client = (try agent.resolvedClient(emitter, session)) orelse return;

    const first_turn = session.messages.items.len == 0;

    try session.append(.{ .role = .user, .content = text });
    try emitter.show(.{ .prompt = text });

    // A turn that failed is shown where the answer would have been, so the loss is visible in the
    // conversation rather than only in a log.
    const shown_before = emitter.shown;
    agent.turn(emitter, session, &client) catch |err| {
        std.log.err("a request failed: {t}", .{err});
        var notice: [256]u8 = undefined;
        return emitter.show(.{ .notice = failureNotice(&notice, err, emitter.shown > shown_before) });
    };

    if (title == null and first_turn and agent.config.stored.title) {
        agent.titleSession(session, &client) catch |err|
            std.log.warn("could not title the session: {t}", .{err});
    }
}

fn failureNotice(buffer: []u8, err: anyerror, shown: bool) []const u8 {
    const outcome = if (shown) "the turn stopped partway" else "nothing was sent";
    return std.mem.print(buffer, "the request failed: {t} — {s}, try again", .{ err, outcome }) catch
        (if (shown)
            "the request failed, and the turn stopped partway — try again"
        else
            "the request failed — nothing was sent, try again");
}

/// Replays a stored conversation through `emitter`, its last `blocks` of it and no more, so each
/// frontend shows what an earlier run said in its own way.
pub fn walk(gpa: std.mem.Allocator, session: *const Session, blocks: usize, emitter: *Emitter) !void {
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const trim = transcriptTrim(session, blocks);
    if (trim.hidden > 0) try emitter.show(.{ .hidden = trim.hidden });

    for (session.messages.items[trim.index..], trim.index..) |message, index| {
        const skip = if (index == trim.index) trim.skip else 0;
        try emitMessage(scratch, session, index, message, skip, emitter);
        _ = scratch_state.reset(.retain_capacity);
    }
}

fn emitMessage(
    arena: std.mem.Allocator,
    session: *const Session,
    index: usize,
    message: Session.Message,
    skip: usize,
    emitter: *Emitter,
) !void {
    if (session.isCompaction(index)) {
        const asked = if (index > 0) session.messages.items[index - 1] else null;
        return emitter.show(.{ .compacted = .{
            .prompt = if (asked) |before| session.contentOf(before) orelse "" else "",
            .summary = session.contentOf(message) orelse "",
        } });
    }
    if (session.isCompaction(index + 1)) return;

    if (message.role == .user) {
        return emitter.show(.{ .prompt = session.contentOf(message) orelse "" });
    }
    if (message.role != .assistant) return;

    const calls = message.tool_calls.len;
    if (calls == 0)
        return emitter.show(.{ .answer = session.contentOf(message) orelse "" });

    for (skip..calls) |i| {
        const call = session.callAt(message, i);
        const parsed = Tools.parse(arena, call);
        const result = session.toolResult(index + 1, call.id);
        try emitter.show(.{ .tool_begin = parsed });
        try emitter.show(.{ .tool_end = .{ .call = parsed, .result = result } });
    }
}

const Trim = struct {
    index: usize,
    skip: usize,
    hidden: usize,
};

fn transcriptTrim(session: *const Session, blocks: usize) Trim {
    if (blocks == 0) return .{ .index = 0, .skip = 0, .hidden = 0 };

    const messages = session.messages.items;
    var index = messages.len;
    var skip: usize = 0;
    var remaining = blocks;
    while (index > 0 and remaining > 0) {
        index -= 1;
        const count = blocksIn(session, messages, index);
        if (count <= remaining) {
            remaining -= count;
        } else {
            skip = count - remaining;
            remaining = 0;
        }
    }

    var hidden = skip;
    for (0..index) |earlier| hidden += blocksIn(session, messages, earlier);
    return .{ .index = index, .skip = skip, .hidden = hidden };
}

fn blocksIn(session: *const Session, messages: []const Session.Message, index: usize) usize {
    if (session.isCompaction(index)) return 1;
    if (session.isCompaction(index + 1)) return 0;
    const message = messages[index];
    if (message.role == .user) return 1;
    if (message.role != .assistant) return 0;
    const calls = message.tool_calls.len;
    return if (calls == 0) 1 else calls;
}

fn showDeltaText(emitter: *Emitter, delta: llm.Delta) !void {
    if (delta.reasoning) |text| try emitter.showDelta(.{ .reasoning = text });
    if (delta.content) |text| try emitter.showDelta(.{ .content = text });
}

const max_retries: usize = 3;

fn turn(agent: *Agent, emitter: *Emitter, session: *Session, client: *llm.Client) !void {
    var scratch_state = std.heap.ArenaAllocator.init(agent.tools.gpa);
    defer scratch_state.deinit();

    // The second bound on the loop: how many replies in a row may say nothing before the turn stops
    // asking.
    var retries: usize = max_retries;
    var remaining: usize = agent.config.stored.max_turns;
    while (remaining > 0 and retries > 0) : (remaining -= 1) {
        if (agent.shouldCompact(session)) {
            agent.summarize(emitter, session, client) catch |err| {
                std.log.warn("compaction failed: {t}", .{err});
                retries -= 1;
                continue;
            };
        }

        var stream = try client.complete(
            agent.gpa,
            session.id(),
            session.conversation(&.{}),
            session.toolSet(),
        );
        defer stream.deinit();

        while (try stream.next()) |delta|
            try showDeltaText(emitter, delta);

        const message = try stream.message();
        const calls = message.tool_calls orelse &.{};

        if (calls.len == 0 and message.content == null) {
            retries -= 1;
            continue;
        }

        // This reply said something, so the silence before it is behind the turn rather than in
        // front of it: the next one may be asked again as often as the first was.
        retries = max_retries;

        session.recordUsage(stream.usage());
        try session.append(message);

        if (calls.len == 0) return emitter.show(.{ .answer = message.content orelse "" });

        try runCalls(&agent.tools, emitter, &scratch_state, session, calls);
    }
    var buffer: [96]u8 = undefined;
    // Which bound stopped the loop says what went wrong.
    if (retries == 0) {
        const silent = std.mem.print(
            &buffer,
            "stopped after {d} replies in a row that said nothing",
            .{max_retries},
        ) catch "stopped with nothing to show";
        return emitter.show(.{ .notice = silent });
    }
    const stopped = std.mem.print(
        &buffer,
        "stopped after {d} turns without a final answer",
        .{agent.config.stored.max_turns},
    ) catch "stopped without a final answer";
    try emitter.show(.{ .notice = stopped });
}

fn runCalls(
    tools: *Tools,
    emitter: *Emitter,
    scratch_state: *std.heap.ArenaAllocator,
    session: *Session,
    calls: []const llm.ToolCall,
) !void {
    const Run = struct {
        parsed: Tools.Call,
        result: std.Io.Writer.Allocating,
        failure: anyerror!void = {},

        // A group's tasks answer nothing, so what one of them fails with is kept for the check
        // after the group is awaited.
        fn runTool(run: *@This(), set: *Tools) void {
            run.failure = set.run(run.parsed, &run.result.writer);
        }
    };

    // The session a tool runs for is the parent of any sub agent it starts.
    const previous_parent = tools.settings.parent_session;
    tools.settings.parent_session = session.id();
    defer tools.settings.parent_session = previous_parent;

    // Every call is parsed before any of them runs, so the arena the arguments sit in lasts until
    // the batch's results have been shown rather than being reset under a call still using it.
    defer _ = scratch_state.reset(.retain_capacity);

    const arena = scratch_state.allocator();
    const runs = try arena.alloc(Run, calls.len);

    for (calls, runs) |call, *run| {
        run.* = .{
            .parsed = Tools.parse(arena, call),
            .result = .init(arena),
        };
    }

    for (runs) |run|
        try emitter.show(.{ .tool_begin = run.parsed });

    var group: std.Io.Group = .init;
    for (runs) |*run|
        group.async(tools.io, Run.runTool, .{ run, tools });
    try group.await(tools.io);

    // The group is awaited before any result is shown, so no task is still running if appending a
    // result or showing it fails and the turn returns.
    for (runs) |run|
        try run.failure;

    // Appended in the order the model gave them, where the API expects them, even though the calls
    // themselves ran together.
    for (calls, runs) |call, *run| {
        try session.append(.{
            .role = .tool,
            .tool_call_id = call.id,
            .content = run.result.written(),
        });
        // Shown as the session kept it, the way a replay reads it: the pool replaces NULs and
        // bytes that are not valid UTF-8, and the web frontend carries its blocks in JSON, which
        // holds only valid UTF-8.
        const stored = session.messages.items.len - 1;
        try emitter.show(.{ .tool_end = .{
            .call = run.parsed,
            .result = session.toolResult(stored, call.id),
        } });
    }
}

const base_prompt =
    \\You are billy, a helpful assistant. Answer the user's questions directly.
    \\Use the tools when they help with the task: read or change files, run a
    \\command, or search the web. Inspect the code before you change it, and
    \\reply in plain text when the work is done.
    \\
    \\Use no em dashes, and do not open with "here is what I found": say what
    \\you found. Do not say a thing is worth the reader's attention, or call
    \\your own statement honest. Avoid "load-bearing" and "the shape of" for
    \\how code works.
;

fn leadPrompt(io: std.Io, gpa: std.mem.Allocator, sources: Sources, now: u64) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(gpa);
    errdefer text.deinit();

    try text.writer.writeAll(base_prompt);
    try writeDate(&text.writer, now);
    try text.writer.print(platform_line, .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
    try writePlaces(io, &text.writer, sources);
    if (sources.config) |config_dir|
        _ = try globalInstructions(io, &text.writer, config_dir);
    _ = try projectInstructions(io, &text.writer, sources.project);

    try writeSkills(io, gpa, &text.writer, sources);
    return text.toOwnedSlice();
}

/// Names the day: the model otherwise answers what today's date is from what it was trained on, and
/// gets the year wrong. The clock gives seconds in UTC, so the day is UTC too.
fn writeDate(out: *std.Io.Writer, seconds: u64) !void {
    const epoch_day = (std.time.epoch.EpochSeconds{ .secs = seconds }).getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    try out.print(date_line, .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
    });
}

/// Names the work directory and the session's scratch directory: otherwise the skills' paths are the
/// only ones the model sees, and it writes beside them, or into `/tmp` where sessions collide.
fn writePlaces(io: std.Io, out: *std.Io.Writer, sources: Sources) !void {
    var project_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const project_len = try sources.project.realPathFile(io, ".", &project_buffer);
    const project_path = project_buffer[0..project_len];
    try out.print(work_dir_line, .{project_path});

    var sub_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const sub_path = scratchPath(&sub_buffer, sources.session_id, project_path) orelse return;
    var scratch = sources.cache.createDirPathOpen(io, sub_path, .{}) catch |err| {
        std.log.warn("cannot make a scratch directory: {t}", .{err});
        return;
    };
    defer scratch.close(io);

    var scratch_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const scratch_len = try scratch.realPathFile(io, ".", &scratch_buffer);
    try out.print(scratch_line, .{scratch_buffer[0..scratch_len]});
}

/// `scratch/<session>/<project>`, with a dash for each separator in the project's path; null if too long.
fn scratchPath(buffer: []u8, session_id: []const u8, project_path: []const u8) ?[]u8 {
    const path = std.mem.print(buffer, "scratch/{s}/{s}", .{ session_id, project_path }) catch return null;
    std.mem.replaceScalar(u8, path[path.len - project_path.len ..], '/', '-');
    return path;
}

const date_line = "\n\nToday is {d:0>4}-{d:0>2}-{d:0>2} (UTC).";

const platform_line = "\n\nYou work on {s} ({s}).";

const work_dir_line = "\n\nYou work in {s}: a relative path is read from there, and a new file goes there unless " ++
    "the user says otherwise.";

const scratch_line = "\n\nPut the files you make for your own use, such as scripts, test programs and copies to " ++
    "compare against, in {s}. They are kept after the session.";

fn refreshLead(
    agent: *const Agent,
    definitions: []const Session.Definition,
    session: *Session,
) !void {
    const prompt_text = try leadPrompt(agent.io, agent.gpa, agent.sourcesOf(session), nowSeconds(agent.io));
    defer agent.gpa.free(prompt_text);
    try session.setSystemPrompt(prompt_text);
    try session.setTools(definitions);
}

const title_prompt =
    \\The conversation above is the start of a session. Write a short title for
    \\it, so the user can find it again in a list: a few words, no more than
    \\about eight, naming what the session is about. Reply with the title alone,
    \\as plain text, with no quotes, no trailing punctuation and no explanation.
;

fn titleSession(agent: *Agent, session: *Session, client: *llm.Client) !void {
    const raw = try agent.askWith(session, client, title_prompt);
    defer agent.gpa.free(raw);

    const title = titleFrom(raw) orelse return;
    try session.setTitle(title);
    try session.save();
}

/// The title `text` gives: its first line with the space around it off, and null when that line is
/// empty. A title the model wrote and the first line of a prompt are taken the same way.
fn titleFrom(text: []const u8) ?[]const u8 {
    const line = std.mem.sliceTo(text, '\n');
    const trimmed = std.mem.trim(u8, line, " \t\r");
    return if (trimmed.len == 0) null else trimmed;
}

fn nameFromPrompt(session: *Session, text: []const u8) !bool {
    if (session.title() != null) return false;
    const title = titleFrom(text) orelse return false;
    try session.setTitle(title);
    return true;
}

const compact_prompt =
    \\The conversation above is being compacted to free room in the context
    \\window. Write a summary of it that lets the work continue as if the
    \\earlier messages were still here. Cover the user's goals, what was decided
    \\and why, the files and functions that were changed and their current
    \\state, anything that was tried and did not work, and what is still to be
    \\done. Be specific: name the files, the functions and the commands. Reply
    \\with the summary alone, as plain text.
;

fn compactThreshold(agent: *const Agent, session: *const Session) usize {
    if (agent.config.stored.compact_at == 0) return 0;
    const info = agent.modelChoice(session).info orelse return 0;
    return info.context_window * agent.config.stored.compact_at / 100;
}

fn shouldCompact(agent: *const Agent, session: *const Session) bool {
    const threshold = agent.compactThreshold(session);
    return threshold > 0 and session.context_tokens >= threshold;
}

fn summarize(agent: *Agent, emitter: *Emitter, session: *Session, client: *llm.Client) !void {
    const summary = try agent.askWith(session, client, compact_prompt);
    defer agent.gpa.free(summary);

    session.context_tokens = 0;
    agent.refreshLead(agent.tools.definitions(), session) catch |err|
        std.log.warn("could not refresh the prompt and tools: {t}", .{err});
    try session.appendCompaction(compact_prompt, summary);
    try emitter.show(.{ .compacted = .{ .prompt = compact_prompt, .summary = summary } });
}

fn askWith(agent: *Agent, session: *Session, client: *llm.Client, question: []const u8) ![]u8 {
    const extra = [_]llm.Message{.{ .role = .user, .content = question }};
    var stream = try client.complete(
        agent.gpa,
        session.id(),
        session.conversation(&extra),
        session.toolSet(),
    );
    defer stream.deinit();

    while (try stream.next()) |_| {}
    const content = (try stream.message()).content orelse "";
    return try agent.gpa.dupe(u8, content);
}

fn testAgent(io: std.Io, gpa: std.mem.Allocator, setup: TestSetup, http_client: ?*std.http.Client) !Agent {
    const work_dir = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(work_dir);
    return testAgentIn(io, gpa, setup, work_dir, http_client);
}

fn testAgentIn(
    io: std.Io,
    gpa: std.mem.Allocator,
    setup: TestSetup,
    work_dir: []const u8,
    http_client: ?*std.http.Client,
) !Agent {
    var unused: std.http.Client = undefined;
    return try Agent.init(io, gpa, setup.options(), work_dir, http_client orelse &unused);
}

const TestSetup = struct {
    arena: std.heap.ArenaAllocator,
    config: *Config,
    credentials: *Credentials,
    entries: []Config.Providers.Entry,
    catalog: *const models.Catalog = &models.test_catalog,
    instructions: ?std.Io.Dir = null,
    cache: std.testing.TmpDir,

    fn init(gpa: std.mem.Allocator, model: []const u8) !TestSetup {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        const credentials = try arena.create(Credentials);
        credentials.* = .{};
        try credentials.put(arena, "test", "k");
        try credentials.put(arena, "other", "k");

        const config = try arena.create(Config);
        config.* = Config.init(gpa);
        errdefer config.deinit();
        config.stored.model = try arena.print("test/{s}", .{model});
        // A closed port, so a request that went somewhere a test did not mean it to fails rather
        // than waiting for an answer that never comes.
        const entries = try arena.dupe(Config.Providers.Entry, &.{
            .{ .name = "test", .base_url = "http://127.0.0.1:1" },
            .{ .name = "other", .base_url = "http://127.0.0.1:1" },
        });
        config.stored.providers = .{ .entries = entries };

        return .{
            .arena = arena_state,
            .config = config,
            .credentials = credentials,
            .entries = entries,
            .cache = std.testing.tmpDir(.{}),
        };
    }

    fn deinit(setup: *TestSetup) void {
        setup.cache.cleanup();
        setup.config.deinit();
        setup.arena.deinit();
    }

    fn pointAt(setup: *TestSetup, name: []const u8, url: []const u8) void {
        for (setup.entries) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) entry.base_url = url;
        }
    }

    fn options(setup: TestSetup) Options {
        return .{
            .config = setup.config,
            .credentials = setup.credentials,
            .catalog = setup.catalog,
            .tools = .{ .bash_timeout_s = 120, .keys = setup.credentials },
            .instructions = setup.instructions,
            .cache = setup.cache.dir,
        };
    }
};

fn testTerminal(writer: Terminal.Writer) Terminal {
    return .{ .writer = writer, .io = std.testing.io, .scratch = std.testing.allocator };
}

test "a model that cannot be resolved is a notice, and asks nothing" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var setup = try TestSetup.init(gpa, "m");
    defer setup.deinit();
    setup.config.stored.providers = .{ .entries = try setup.arena.allocator().dupe(
        Config.Providers.Entry,
        &.{.{ .name = "nokey", .base_url = "http://127.0.0.1:1" }},
    ) };

    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();

    var agent = try testAgent(io, gpa, setup, null);
    defer agent.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });
    defer terminal.deinit();
    const emitter = terminal.emitter();

    try session.setModel("nokey/m");
    // The line is taken first, the way both frontends do it; the model is only reached for when it
    // is asked, and that is where a model that cannot be reached is answered.
    _ = try agent.take(emitter, &session, "hi");
    try agent.ask(emitter, &session, "hi");
    try std.testing.expect(std.mem.find(u8, out.written(), "the model nokey/m cannot be reached") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "billy login nokey") != null);
    try std.testing.expectEqual(@as(usize, 0), session.messages.items.len);

    // A provider neither the configuration nor the catalog names says where an address comes from
    // instead.
    out.clearRetainingCapacity();
    try session.setModel("who-knows/m");
    try agent.ask(emitter, &session, "hi");
    try std.testing.expect(std.mem.find(u8, out.written(), "the model who-knows/m cannot be reached") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "billy models --refresh") != null);

    // And the way out of that state still answers: `/model` is read before any client is made, so
    // it works on the session that cannot be asked.
    out.clearRetainingCapacity();
    try std.testing.expect((try agent.take(emitter, &session, "/model other/m")) == .ran);
    try std.testing.expectEqualStrings("other/m", session.model().?);
    try std.testing.expectEqual(@as(usize, 0), session.messages.items.len);
}

test "a header names the model the session goes to, not the one billy is pointed at" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try Session.open(std.testing.io, tmp.dir, gpa, null, "/work");
    defer session.deinit();
    try session.setModel("opencode-go/kimi-k2.7-code");

    const recorded = sessionModelChoice(&models.test_catalog, &session, "");
    try std.testing.expectEqualStrings("opencode-go/kimi-k2.7-code", recorded.choice);
    try std.testing.expectEqual(@as(usize, 262_144), recorded.info.?.context_window);

    // A session that recorded none is sent where the configuration points, so that is what its
    // header names.
    var older = try Session.open(std.testing.io, tmp.dir, gpa, null, "/work");
    defer older.deinit();
    const configured = sessionModelChoice(&models.test_catalog, &older, "deepseek/deepseek-flash");
    try std.testing.expectEqualStrings("deepseek/deepseek-flash", configured.choice);
    try std.testing.expectEqual(@as(usize, 1_000_000), configured.info.?.context_window);
}

fn expectInstructions(expected: []const u8, read: anytype, dir: std.Io.Dir) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try read(std.testing.io, &out.writer, dir));
    try std.testing.expectEqualStrings(expected, out.written());
}

fn expectNoInstructions(read: anytype, dir: std.Io.Dir) !void {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(!try read(std.testing.io, &out.writer, dir));
}

test "the project's instructions are read from the working directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = "Write tests.\n" });

    try expectInstructions(
        "\n\nThe project's instructions follow, read from AGENTS.md.\n\nWrite tests.\n",
        projectInstructions,
        tmp.dir,
    );
}

test "AGENTS.md is read before CLAUDE.md" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "agents" });
    try tmp.dir.writeFile(io, .{ .sub_path = "CLAUDE.md", .data = "claude" });

    try expectInstructions(
        "\n\nThe project's instructions follow, read from AGENTS.md.\n\nagents",
        projectInstructions,
        tmp.dir,
    );

    try tmp.dir.deleteFile(io, "AGENTS.md");
    try expectInstructions(
        "\n\nThe project's instructions follow, read from CLAUDE.md.\n\nclaude",
        projectInstructions,
        tmp.dir,
    );
}

test "the instructions are found in a parent up to the repository root" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "root rules" });
    try tmp.dir.createDirPath(io, "a/b");

    var deep = try tmp.dir.openDir(io, "a/b", .{});
    defer deep.close(io);
    try expectInstructions(
        "\n\nThe project's instructions follow, read from AGENTS.md.\n\nroot rules",
        projectInstructions,
        deep,
    );
}

test "a project with no instructions has none" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".git");

    try expectNoInstructions(projectInstructions, tmp.dir);
}

test "an empty instructions file is not used" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "" });

    try expectNoInstructions(projectInstructions, tmp.dir);
}

test "the nearest instructions win over an ancestor's" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "outer" });
    try tmp.dir.createDirPath(io, "inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "inner/AGENTS.md", .data = "inner" });

    var inner = try tmp.dir.openDir(io, "inner", .{});
    defer inner.close(io);

    try expectInstructions(
        "\n\nThe project's instructions follow, read from AGENTS.md.\n\ninner",
        projectInstructions,
        inner,
    );
}

test "the user's instructions are read from the configuration directory" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "Be terse.\n" });

    // The heading names the user rather than the project, so the two sections of a prompt read
    // apart, and the file is carried through as it was written.
    try expectInstructions(
        "\n\nThe user's instructions follow, read from AGENTS.md.\n\nBe terse.\n",
        globalInstructions,
        tmp.dir,
    );
}

test "the user's instructions are read from the directory alone, not above it" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "outer" });
    try tmp.dir.createDirPath(io, "nested");
    var nested = try tmp.dir.openDir(io, "nested", .{});
    defer nested.close(io);

    try expectNoInstructions(globalInstructions, nested);
}

fn writeTestSkill(dir: std.Io.Dir, folder: []const u8, name: []const u8, description: []const u8) !void {
    const io = std.testing.io;

    var buffer: [256]u8 = undefined;
    const path = try std.mem.print(&buffer, "{s}/{s}", .{ folder, name });

    var skill_dir = try dir.createDirPathOpen(io, path, .{});
    defer skill_dir.close(io);

    const text = try std.mem.print(&buffer, "---\nname: {s}\ndescription: {s}\n---\n", .{
        name, description,
    });
    try skill_dir.writeFile(io, .{ .sub_path = "SKILL.md", .data = text });
}

test "skills are found in the project, then billy's configuration, then the home" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");

    try writeTestSkill(tmp.dir, ".claude/skills", "pdf", "Root.");
    try writeTestSkill(tmp.dir, "app/.billy/skills", "pdf", "Billy's.");
    try writeTestSkill(tmp.dir, "app/.agents/skills", "pdf", "Shared.");
    try writeTestSkill(tmp.dir, "config/skills", "zip", "Configured.");
    try writeTestSkill(tmp.dir, "home/.agents/skills", "zip", "Home's.");
    try writeTestSkill(tmp.dir, "home/.agents/skills", "sql", "Shared at home.");
    try writeTestSkill(tmp.dir, "home/.claude/skills", "sql", "Claude's at home.");
    try writeTestSkill(tmp.dir, "home/.claude/skills", "csv", "Claude's.");

    var app = try tmp.dir.openDir(io, "app", .{});
    defer app.close(io);
    var config = try tmp.dir.openDir(io, "config", .{});
    defer config.close(io);
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const home = try std.Io.Dir.path.join(gpa, &.{ root, "home" });
    defer gpa.free(home);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try writeSkills(io, gpa, &out.writer, .{
        .project = app,
        .config = config,
        .home = home,
        .cache = tmp.dir,
        .session_id = "S1",
    });

    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    for ([_][3][]const u8{
        .{ "csv", "Claude's.", "home/.claude/skills" },
        .{ "pdf", "Billy's.", "app/.billy/skills" },
        .{ "sql", "Shared at home.", "home/.agents/skills" },
        .{ "zip", "Configured.", "config/skills" },
    }) |skill| {
        try expected.writer.print("\n- {s}: {s} ({s}/{s}/{s}/SKILL.md)", .{
            skill[0], skill[1], root, skill[2], skill[0],
        });
    }
    try std.testing.expect(std.mem.endsWith(u8, out.written(), expected.written()));
}

test "a user's instructions file that is missing or empty is not used" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try expectNoInstructions(globalInstructions, tmp.dir);

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "" });
    try expectNoInstructions(globalInstructions, tmp.dir);
}

test "a large instructions file is streamed whole" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file_text: std.Io.Writer.Allocating = .init(gpa);
    defer file_text.deinit();
    const long_text: [5000]u8 = @splat('x');
    try file_text.writer.writeAll(&long_text);
    try file_text.writer.writeAll("\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = file_text.written() });

    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    try expected.writer.writeAll("\n\nThe project's instructions follow, read from AGENTS.md.\n\n");
    try expected.writer.writeAll(&long_text);
    try expected.writer.writeAll("\n");

    try expectInstructions(expected.written(), projectInstructions, tmp.dir);
}

test "the prompt is billy's own, the user's instructions, then the project's" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var config = std.testing.tmpDir(.{});
    defer config.cleanup();
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.createDirPath(io, ".git");
    var cache = std.testing.tmpDir(.{});
    defer cache.cleanup();

    const now = 1_798_761_599;
    const with_config: Sources = .{
        .project = project.dir,
        .config = config.dir,
        .cache = cache.dir,
        .session_id = "S1",
    };
    var without_config = with_config;
    without_config.config = null;

    var own_text: std.Io.Writer.Allocating = .init(gpa);
    defer own_text.deinit();
    try own_text.writer.writeAll(base_prompt);
    try own_text.writer.writeAll("\n\nToday is 2026-12-31 (UTC).");
    try own_text.writer.print(platform_line, .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
    try writePlaces(io, &own_text.writer, with_config);
    const own = own_text.written();

    {
        const text = try leadPrompt(io, gpa, with_config, now);
        defer gpa.free(text);
        try std.testing.expectEqualStrings(own, text);
    }

    try config.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "USER RULES" });
    {
        const text = try leadPrompt(io, gpa, with_config, now);
        defer gpa.free(text);
        const expected = try gpa.print("{s}\n\nThe user's instructions follow, read from AGENTS.md.\n\nUSER RULES", .{own});
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, text);
    }

    try project.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "PROJECT RULES" });
    {
        const text = try leadPrompt(io, gpa, with_config, now);
        defer gpa.free(text);
        const user = std.mem.find(u8, text, "USER RULES") orelse return error.TestUnexpectedResult;
        const local = std.mem.find(u8, text, "PROJECT RULES") orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.find(u8, text, base_prompt) != null);
        try std.testing.expect(user < local);
    }

    try config.dir.deleteFile(io, "AGENTS.md");
    {
        const text = try leadPrompt(io, gpa, without_config, now);
        defer gpa.free(text);
        try std.testing.expect(std.mem.find(u8, text, "PROJECT RULES") != null);
        try std.testing.expect(std.mem.find(u8, text, "USER RULES") == null);
    }
}

test "the prompt names a scratch directory per session and project, and makes it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var cache = std.testing.tmpDir(.{});
    defer cache.cleanup();
    var project = std.testing.tmpDir(.{});
    defer project.cleanup();
    try project.dir.createDirPath(io, ".git");

    const text = try leadPrompt(io, gpa, .{
        .project = project.dir,
        .cache = cache.dir,
        .session_id = "S1",
    }, 1_798_761_599);
    defer gpa.free(text);

    const project_path = try project.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(project_path);
    const project_name = try gpa.dupe(u8, project_path);
    defer gpa.free(project_name);
    std.mem.replaceScalar(u8, project_name, '/', '-');
    const cache_path = try cache.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(cache_path);
    const scratch = try gpa.print("{s}/scratch/S1/{s}", .{ cache_path, project_name });
    defer gpa.free(scratch);

    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    try expected.writer.writeAll(base_prompt);
    try expected.writer.writeAll("\n\nToday is 2026-12-31 (UTC).");
    try expected.writer.print(platform_line, .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
    try expected.writer.print(work_dir_line ++ scratch_line, .{ project_path, scratch });
    try std.testing.expectEqualStrings(expected.written(), text);

    var made = try std.Io.Dir.openDirAbsolute(io, scratch, .{});
    made.close(io);
}

test "the date line names the day the clock's seconds fall on" {
    try expectDate(0, "\n\nToday is 1970-01-01 (UTC).");
    try expectDate(951_782_400, "\n\nToday is 2000-02-29 (UTC).");
    try expectDate(1_709_164_800, "\n\nToday is 2024-02-29 (UTC).");
    try expectDate(1_798_761_599, "\n\nToday is 2026-12-31 (UTC).");
    try expectDate(1_798_761_600, "\n\nToday is 2027-01-01 (UTC).");
}

fn expectDate(seconds: u64, expected: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try writeDate(&out, seconds);
    try std.testing.expectEqualStrings(expected, out.buffered());
}

test "sameDir tells a directory from its parent and root from itself" {
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b");
    var deep = try tmp.dir.openDir(io, "a/b", .{});
    defer deep.close(io);
    var up = try deep.openDir(io, "..", .{});
    defer up.close(io);
    try std.testing.expect(!sameDir(io, deep, up));

    var root = try std.Io.Dir.openDirAbsolute(io, "/", .{});
    defer root.close(io);
    var root_up = try root.openDir(io, "..", .{});
    defer root_up.close(io);
    try std.testing.expect(sameDir(io, root, root_up));
}

test "the compaction threshold is the configured share of the window, or off" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();

    var unknown_setup = try TestSetup.init(gpa, "m");
    defer unknown_setup.deinit();
    var unknown = try testAgent(io, gpa, unknown_setup, null);
    defer unknown.deinit();
    try session.setModel("test/m");
    try std.testing.expectEqual(0, unknown.compactThreshold(&session));

    var setup = try TestSetup.init(gpa, "deepseek-flash");
    defer setup.deinit();
    var agent = try testAgent(io, gpa, setup, null);
    defer agent.deinit();
    try session.setModel("test/deepseek-flash");

    try std.testing.expectEqual(800_000, agent.compactThreshold(&session));

    setup.config.stored.compact_at = 0;
    try std.testing.expectEqual(0, agent.compactThreshold(&session));

    setup.config.stored.compact_at = 50;
    try std.testing.expectEqual(500_000, agent.compactThreshold(&session));
    setup.config.stored.compact_at = 33;
    try std.testing.expectEqual(330_000, agent.compactThreshold(&session));
}

test "a conversation that has filled the window is summarized in place of itself" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();
    try session.setSystemPrompt("be terse");
    try session.append(.{ .role = .user, .content = "OLDPROMPT" });
    try session.append(.{ .role = .assistant, .tool_calls = &.{.{
        .id = "call_x",
        .function = .{ .name = "bash", .arguments = "{}" },
    }} });
    try session.append(.{ .role = .tool, .tool_call_id = "call_x", .content = "OLDTOOLOUTPUT" });
    try session.append(.{ .role = .assistant, .content = "OLDANSWER" });

    var setup = try TestSetup.init(gpa, "deepseek-flash");
    defer setup.deinit();
    setup.config.stored.compact_at = 80;
    session.context_tokens = 900_000;

    var mock = try Mock.start("/chat/completions", 1, Mock.completion("the summary"));
    defer mock.deinit();
    try mock.serve();

    var http_client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer http_client.deinit();
    setup.pointAt("test", mock.url);

    var agent = try testAgent(io, gpa, setup, &http_client);
    defer agent.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });
    var client = try agent.clientFor(&session);
    try std.testing.expect(agent.shouldCompact(&session));
    try agent.summarize(terminal.emitter(), &session, &client);

    try mock.await();

    const body = mock.bodies.items[0];
    try std.testing.expect(std.mem.find(u8, body, "OLDPROMPT") != null);
    try std.testing.expect(std.mem.find(u8, body, "call_x") != null);
    try std.testing.expect(std.mem.find(u8, body, "OLDTOOLOUTPUT") != null);
    try std.testing.expect(std.mem.find(u8, body, "OLDANSWER") != null);
    try std.testing.expect(std.mem.find(u8, body, "free room in the context") != null);

    try std.testing.expectEqual(6, session.messages.items.len);
    try std.testing.expectEqualStrings("user", session.messages.items[4].role.name());
    try std.testing.expectEqualStrings("user", session.messages.items[5].role.name());
    try std.testing.expectEqualStrings("the summary", session.contentOf(session.messages.items[5]).?);
    try std.testing.expectEqual(5, session.sentFrom());
    try std.testing.expect(session.isCompaction(5));

    try std.testing.expectEqual(0, session.context_tokens);

    try std.testing.expectEqualStrings("⊟ compacted\n\n", out.written());
}

test "compaction is due only once the conversation is over the threshold" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();
    try session.setSystemPrompt("s");
    try session.append(.{ .role = .user, .content = "hello" });

    var setup = try TestSetup.init(gpa, "deepseek-flash");
    defer setup.deinit();
    var agent = try testAgent(io, gpa, setup, null);
    defer agent.deinit();
    try session.setModel("test/deepseek-flash");

    // Eighty per cent of the million-column window the model has, which is where it compacts.
    session.context_tokens = 799_999;
    try std.testing.expect(!agent.shouldCompact(&session));
    session.context_tokens = 800_000;
    try std.testing.expect(agent.shouldCompact(&session));

    setup.config.stored.compact_at = 0;
    try std.testing.expect(!agent.shouldCompact(&session));

    // A model the catalog says nothing about has no window, so no line to cross.
    setup.config.stored.compact_at = 80;
    try session.setModel("test/m");
    try std.testing.expect(!agent.shouldCompact(&session));
}

test "a summary is written into the conversation and announced" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();
    try session.setSystemPrompt("s");
    try session.append(.{ .role = .user, .content = "hello" });
    try session.append(.{ .role = .assistant, .content = "hi" });

    var setup = try TestSetup.init(gpa, "m");
    defer setup.deinit();
    // Summarizing asks nothing of how full the conversation is: whoever asks for it decides that.
    setup.config.stored.compact_at = 0;

    var mock = try Mock.start("/chat/completions", 1, Mock.completion("the summary"));
    defer mock.deinit();
    try mock.serve();

    var http_client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer http_client.deinit();
    setup.pointAt("test", mock.url);

    var agent = try testAgent(io, gpa, setup, &http_client);
    defer agent.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });
    var client = try agent.clientFor(&session);
    try agent.summarize(terminal.emitter(), &session, &client);
    try mock.await();

    // The prompt that asked and the summary it produced, which is where a request starts from now.
    try std.testing.expectEqual(4, session.messages.items.len);
    try std.testing.expectEqualStrings("the summary", session.contentOf(session.messages.items[3]).?);
    try std.testing.expectEqual(3, session.sentFrom());
    try std.testing.expect(session.isCompaction(3));
    try std.testing.expectEqual(0, session.context_tokens);
    try std.testing.expect(std.mem.find(u8, out.written(), "compacted") != null);
}

fn expectCommand(text: []const u8, expected: ?Command) !void {
    try std.testing.expectEqualDeep(expected, Command.of(text));
}

test "a command is read from the whole line, and takes its argument with it" {
    try expectCommand("/model deepseek/deepseek-flash", .{ .model = "deepseek/deepseek-flash" });
    try expectCommand("  /model  deepseek/deepseek-flash \n", .{ .model = "deepseek/deepseek-flash" });
    try expectCommand("/model", .{ .model = null });
    try expectCommand("/model   ", .{ .model = null });
    try expectCommand("/cwd /tmp", .{ .cwd = "/tmp" });
    try expectCommand("/cwd", .{ .cwd = null });
    try expectCommand("/compact this", null);
    try expectCommand("/modelling it", null);
    try expectCommand("/modeler", null);
    try expectCommand("//model x", null);
    try expectCommand("/", null);
    try expectCommand("hello", null);
    try expectCommand("/chat", null);
}

test "refreshLead replaces the prompt, the project instructions and the tools" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "PROJECT RULES" });

    const old_tools = [_]Session.Definition{.{
        .name = "old",
        .description = "A tool from when the session started.",
        .parameters = "{}",
    }};
    const new_tools = [_]Session.Definition{
        .{ .name = "read", .description = "Read a file.", .parameters = "{}" },
        .{ .name = "bash", .description = "Run a command.", .parameters = "{}" },
    };

    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();
    try session.setSystemPrompt("OLD PROMPT");
    try session.setTools(&old_tools);

    const work_dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(work_dir);
    var setup = try TestSetup.init(gpa, "m");
    defer setup.deinit();
    var agent = try testAgentIn(io, gpa, setup, work_dir, null);
    defer agent.deinit();

    try agent.refreshLead(&new_tools, &session);
    try session.save();

    const prompt_text = session.systemPrompt().?;
    try std.testing.expect(std.mem.find(u8, prompt_text, base_prompt) != null);
    try std.testing.expect(std.mem.find(u8, prompt_text, "PROJECT RULES") != null);
    try std.testing.expect(std.mem.find(u8, prompt_text, "OLD PROMPT") == null);

    var tools: std.Io.Writer.Allocating = .init(gpa);
    defer tools.deinit();
    try std.json.Stringify.value(session.toolSet(), .{}, &tools.writer);
    try std.testing.expect(std.mem.find(u8, tools.written(), "\"name\":\"read\"") != null);
    try std.testing.expect(std.mem.find(u8, tools.written(), "\"name\":\"bash\"") != null);
    try std.testing.expect(std.mem.find(u8, tools.written(), "\"name\":\"old\"") == null);

    var resumed = try Session.open(io, tmp.dir, gpa, session.id(), "/work");
    defer resumed.deinit();
    try std.testing.expectEqualStrings(prompt_text, resumed.systemPrompt().?);
    try std.testing.expectEqual(2, resumed.tools.items.len);
}

test "prepare gives a fresh session the user's instructions from the configuration" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var config_dir = std.testing.tmpDir(.{});
    defer config_dir.cleanup();
    try config_dir.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "USER RULES" });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();

    var setup = try TestSetup.init(gpa, "m");
    defer setup.deinit();
    setup.instructions = config_dir.dir;
    var agent = try testAgent(io, gpa, setup, null);
    defer agent.deinit();

    try agent.prepare(&session);

    try std.testing.expect(std.mem.find(u8, session.systemPrompt().?, base_prompt) != null);
    try std.testing.expect(std.mem.find(u8, session.systemPrompt().?, "USER RULES") != null);
}

test "a first prompt gives the session its prompt and tools, and is asked as typed" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });
    const waiting = try harness.agent.take(terminal.emitter(), &harness.session, "do the thing");

    try std.testing.expectEqualStrings("do the thing", waiting.prompt.text);
    try std.testing.expectEqualStrings("do the thing", waiting.prompt.title.?);
    try std.testing.expectEqualStrings("do the thing", harness.session.title().?);
    try std.testing.expect(harness.session.systemPrompt() != null);
    try std.testing.expect(harness.session.tools.items.len > 0);
}

test "a prompt after the first leaves the session as it was set up" {
    const gpa = std.testing.allocator;

    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    _ = try harness.agent.take(terminal.emitter(), &harness.session, "the first thing");
    const prompt_text = try gpa.dupe(u8, harness.session.systemPrompt().?);
    defer gpa.free(prompt_text);
    try harness.session.append(.{ .role = .assistant, .content = "done" });

    const later = try harness.agent.take(terminal.emitter(), &harness.session, "/chat is this a command?");
    try std.testing.expectEqualStrings("/chat is this a command?", later.prompt.text);
    try std.testing.expect(later.prompt.title == null);
    try std.testing.expectEqualStrings(prompt_text, harness.session.systemPrompt().?);
}

test "the model command says where the session is sent, and moves it there" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    const asked = try harness.agent.take(terminal.emitter(), &harness.session, "/model");
    try std.testing.expect(asked == .ran);
    try std.testing.expect(std.mem.find(u8, out.written(), "the model is test/m") != null);
    try std.testing.expect(harness.session.model() == null);

    const moved = try harness.agent.take(terminal.emitter(), &harness.session, "/model other/other-model");
    try std.testing.expect(moved == .ran);
    try std.testing.expectEqualStrings("other/other-model", harness.session.model().?);
    try std.testing.expect(std.mem.find(u8, out.written(), "the model is now other/other-model") != null);

    const refused = try harness.agent.take(terminal.emitter(), &harness.session, "/model other-model");
    try std.testing.expect(refused == .ran);
    try std.testing.expect(std.mem.find(u8, out.written(), "a model is named as <provider>/<model>") != null);
    try std.testing.expectEqualStrings("other/other-model", harness.session.model().?);
}

test "a model chosen mid-session is the one the session is resumed with" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try harness.session.append(.{ .role = .user, .content = "hello" });

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    const moved = try harness.agent.take(terminal.emitter(), &harness.session, "/model other/other-model");
    try std.testing.expect(moved == .ran);

    const id = try gpa.dupe(u8, harness.session.id());
    defer gpa.free(id);
    var resumed = try Session.open(io, harness.tmp.dir, gpa, id, "/work");
    defer resumed.deinit();
    try std.testing.expectEqualStrings("other/other-model", resumed.model().?);
}

test "the cwd command moves the session, its tools and its prompt" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "ROOT RULES" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/AGENTS.md", .data = "SUB RULES" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const sub = try tmp.dir.realPathFileAlloc(io, "sub", gpa);
    defer gpa.free(sub);

    var session = try Session.open(io, tmp.dir, gpa, null, root);
    defer session.deinit();

    var setup = try TestSetup.init(gpa, "m");
    defer setup.deinit();
    var agent = try testAgentIn(io, gpa, setup, root, null);
    defer agent.deinit();

    try agent.prepare(&session);
    try std.testing.expect(std.mem.find(u8, session.systemPrompt().?, "ROOT RULES") != null);
    try session.append(.{ .role = .user, .content = "hello" });

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    const asked = try agent.take(terminal.emitter(), &session, "/cwd");
    try std.testing.expect(asked == .ran);
    try std.testing.expect(std.mem.find(u8, out.written(), root) != null);

    const moved = try agent.take(terminal.emitter(), &session, "/cwd sub");
    try std.testing.expect(moved == .ran);
    try std.testing.expectEqualStrings(sub, session.cwd());
    try std.testing.expect(std.mem.find(u8, out.written(), sub) != null);

    try std.testing.expect(std.mem.find(u8, session.systemPrompt().?, "SUB RULES") != null);
    try std.testing.expect(std.mem.find(u8, session.systemPrompt().?, "ROOT RULES") == null);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var written: std.Io.Writer.Allocating = .init(gpa);
    defer written.deinit();
    try agent.tools.run(
        Tools.parseCallNamed(arena_state.allocator(), "write", "{\"path\":\"note.txt\",\"content\":\"hi\"}"),
        &written.writer,
    );
    const note = try tmp.dir.readFileAlloc(io, "sub/note.txt", gpa, .unlimited);
    defer gpa.free(note);
    try std.testing.expectEqualStrings("hi", note);
    try std.testing.expectError(error.FileNotFound, tmp.dir.readFileAlloc(io, "note.txt", gpa, .unlimited));

    const id = try gpa.dupe(u8, session.id());
    defer gpa.free(id);
    var resumed = try Session.open(io, tmp.dir, gpa, id, "/elsewhere");
    defer resumed.deinit();
    try std.testing.expectEqualStrings(sub, resumed.cwd());

    const missing = try agent.take(terminal.emitter(), &session, "/cwd nowhere");
    try std.testing.expect(missing == .ran);
    try std.testing.expectEqualStrings(sub, session.cwd());
    try std.testing.expect(std.mem.find(u8, out.written(), "cannot work in nowhere") != null);
}

test "the cwd command reads the prompt again for a session prepared before its first message" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "ROOT RULES" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/AGENTS.md", .data = "SUB RULES" });

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);

    var session = try Session.open(io, tmp.dir, gpa, null, root);
    defer session.deinit();
    var setup = try TestSetup.init(gpa, "m");
    defer setup.deinit();
    var agent = try testAgentIn(io, gpa, setup, root, null);
    defer agent.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    try agent.prepare(&session);
    try std.testing.expect(try agent.take(terminal.emitter(), &session, "/cwd sub") == .ran);

    try std.testing.expect(std.mem.find(u8, session.systemPrompt().?, "SUB RULES") != null);
    try std.testing.expect(std.mem.find(u8, session.systemPrompt().?, "ROOT RULES") == null);
}

test "the cwd command writes no session that has not been asked anything" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");

    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const sub = try tmp.dir.realPathFileAlloc(io, "sub", gpa);
    defer gpa.free(sub);

    var session = try Session.open(io, tmp.dir, gpa, null, root);
    defer session.deinit();
    var setup = try TestSetup.init(gpa, "m");
    defer setup.deinit();
    var agent = try testAgentIn(io, gpa, setup, root, null);
    defer agent.deinit();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    const moved = try agent.take(terminal.emitter(), &session, "/cwd sub");
    try std.testing.expect(moved == .ran);
    try std.testing.expectEqualStrings(sub, session.cwd());

    // The session is named by its id alone, so a file under that name is one that was written.
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, session.id(), .{}));
}

test "the model command can move a session off a model that cannot be reached" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    // A model neither the configuration nor the catalog names, so a turn for it has no endpoint to
    // be resolved to: the command that moves the session off it cannot be one that needs a target
    // itself.
    try harness.session.setModel("who-knows/m");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    const asked = try harness.agent.take(terminal.emitter(), &harness.session, "/model");
    try std.testing.expect(asked == .ran);
    try std.testing.expect(std.mem.find(u8, out.written(), "the model is who-knows/m") != null);

    const moved = try harness.agent.take(terminal.emitter(), &harness.session, "/model test/m");
    try std.testing.expect(moved == .ran);
    try std.testing.expectEqualStrings("test/m", harness.session.model().?);
}

test "the terminal shows a tool call the way a replay does" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var call_state = std.heap.ArenaAllocator.init(gpa);
    defer call_state.deinit();

    var http_client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer http_client.deinit();
    var tools = Tools.init(io, std.Io.Dir.cwd(), gpa, &http_client, Tools.test_settings);

    const call: llm.ToolCall = .{ .id = "1", .function = .{
        .name = "bash",
        .arguments = "{\"command\":\"echo hi\"}",
    } };

    var live: std.Io.Writer.Allocating = .init(gpa);
    defer live.deinit();
    var terminal = testTerminal(.{ .out = &live.writer });
    const emitter = terminal.emitter();

    const parsed = Tools.parse(call_state.allocator(), call);
    try emitter.show(.{ .tool_begin = parsed });
    var result: std.Io.Writer.Allocating = .init(gpa);
    defer result.deinit();
    try tools.run(parsed, &result.writer);
    try emitter.show(.{ .tool_end = .{ .call = parsed, .result = result.written() } });

    var replayed: std.Io.Writer.Allocating = .init(gpa);
    defer replayed.deinit();
    try Terminal.tool.describe(gpa, parsed, result.written(), .{ .out = &replayed.writer });

    try std.testing.expectEqualStrings("❯ bash echo hi\necho hi\n✓ exit 0\n▾ stdout\nhi\n\n", live.written());
    try std.testing.expectEqualStrings(replayed.written(), live.written());
}

const Recorder = struct {
    gpa: std.mem.Allocator,
    seen: std.ArrayList(Seen) = .empty,
    deltas: std.ArrayList(Fragment) = .empty,
    reasonings: std.ArrayList(Fragment) = .empty,
    interface: Emitter = .{ .vtable = &vtable },

    const Seen = union(enum) {
        prompt: []const u8,
        answer: []const u8,
        tool_begin: []const u8,
        tool_end: struct { name: []const u8, result: []const u8 },
        compacted: Block.Compacted,
        notice: []const u8,
        hidden: usize,
    };

    const Fragment = struct { text: []const u8 };

    const vtable: Emitter.VTable = .{ .block = show, .delta = showDelta };

    fn emitter(self: *Recorder) *Emitter {
        return &self.interface;
    }

    fn show(e: *Emitter, block: Block) anyerror!void {
        const self = selfOf(e);
        const seen: Seen = switch (block) {
            .prompt => |text| .{ .prompt = try self.keeper(text) },
            .answer => |text| .{ .answer = try self.keeper(text) },
            .tool_begin => |call| .{ .tool_begin = try self.keeper(Tools.callName(call)) },
            .tool_end => |tool| .{ .tool_end = .{
                .name = try self.keeper(Tools.callName(tool.call)),
                .result = try self.keeper(tool.result),
            } },
            .compacted => |compaction| .{ .compacted = .{
                .prompt = try self.keeper(compaction.prompt),
                .summary = try self.keeper(compaction.summary),
            } },
            .notice => |text| .{ .notice = try self.keeper(text) },
            .hidden => |count| .{ .hidden = count },
        };
        try self.seen.append(self.gpa, seen);
    }

    fn showDelta(e: *Emitter, delta: Delta) anyerror!void {
        const self = selfOf(e);
        if (delta.reasoning) |text| try self.reasonings.append(self.gpa, .{
            .text = try self.keeper(text),
        });
        if (delta.content) |text| try self.deltas.append(self.gpa, .{
            .text = try self.keeper(text),
        });
    }

    fn keeper(self: *Recorder, text: []const u8) ![]const u8 {
        return try self.gpa.dupe(u8, text);
    }

    fn selfOf(e: *Emitter) *Recorder {
        return @alignCast(@fieldParentPtr("interface", e));
    }
};

/// A session, an agent and a recorder against a mock, closed in reverse order, besides a temp dir.
const Harness = struct {
    tmp: std.testing.TmpDir,
    recorder_state: std.heap.ArenaAllocator,
    http_client: std.http.Client,
    setup: TestSetup,
    session: Session,
    agent: Agent,
    recorder: Recorder,

    fn init(harness: *Harness) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;

        harness.tmp = std.testing.tmpDir(.{});
        errdefer harness.tmp.cleanup();

        harness.recorder_state = std.heap.ArenaAllocator.init(gpa);
        errdefer harness.recorder_state.deinit();

        harness.http_client = .{ .allocator = gpa, .io = io };
        errdefer harness.http_client.deinit();

        harness.setup = try TestSetup.init(gpa, "m");
        errdefer harness.setup.deinit();

        harness.session = try Session.open(io, harness.tmp.dir, gpa, null, "/work");
        errdefer harness.session.deinit();

        harness.agent = try testAgent(io, gpa, harness.setup, &harness.http_client);
        errdefer harness.agent.deinit();

        harness.recorder = .{ .gpa = harness.recorder_state.allocator() };
    }

    fn deinit(harness: *Harness) void {
        harness.agent.deinit();
        harness.session.deinit();
        harness.setup.deinit();
        harness.http_client.deinit();
        harness.recorder_state.deinit();
        harness.tmp.cleanup();
    }

    fn run(harness: *Harness) !void {
        var client = try harness.agent.clientFor(&harness.session);
        try harness.agent.turn(harness.recorder.emitter(), &harness.session, &client);
    }
};

fn expectSeen(recorder: *const Recorder, expected: []const Recorder.Seen) !void {
    try std.testing.expectEqual(expected.len, recorder.seen.items.len);
    for (expected, recorder.seen.items) |want, got| try std.testing.expectEqualDeep(want, got);
}

fn expectFragments(fragments: []const Recorder.Fragment, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, fragments.len);
    for (expected, fragments) |want, got| try std.testing.expectEqualStrings(want, got.text);
}

test "a turn shows the tool it runs and then the answer" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.session.setSystemPrompt("be terse");

    const answering = struct {
        fn answer(_: usize, body: []const u8) Mock.Answer {
            if (std.mem.find(u8, body, "\"tool\"") != null) {
                return .{
                    .body = "data: {\"choices\":[{\"delta\":{\"content\":\"all \"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{\"content\":\"done\"}}]}\n\n" ++
                        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":2,\"total_tokens\":22}}\n\n" ++
                        "data: [DONE]\n\n",
                    .content_type = "text/event-stream",
                };
            }
            return .{
                .body = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"I should run the command.\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\"," ++
                    "\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":" ++
                    "\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]}}]," ++
                    "\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}}\n\n" ++
                    "data: [DONE]\n\n",
                .content_type = "text/event-stream",
            };
        }
    }.answer;
    var mock = try Mock.start("/chat/completions", 2, answering);
    defer mock.deinit();
    try mock.serve();
    harness.setup.pointAt("test", mock.url);

    try harness.run();
    try mock.await();

    try std.testing.expectEqual(@as(usize, 2), mock.bodies.items.len);
    try std.testing.expect(std.mem.find(
        u8,
        mock.bodies.items[1],
        "\"reasoning_content\":\"I should run the command.\"",
    ) != null);

    try expectSeen(&harness.recorder, &.{
        .{ .tool_begin = "bash" },
        .{ .tool_end = .{ .name = "bash", .result = "exit code: 0\nhi\n" } },
        .{ .answer = "all done" },
    });
    try expectFragments(harness.recorder.reasonings.items, &.{"I should run the command."});
    try expectFragments(harness.recorder.deltas.items, &.{ "all ", "done" });

    try std.testing.expectEqualStrings(
        "exit code: 0\nhi\n",
        harness.session.contentOf(harness.session.messages.items[harness.session.messages.items.len - 2]).?,
    );
    try std.testing.expectEqualStrings(
        "all done",
        harness.session.contentOf(harness.session.messages.items[harness.session.messages.items.len - 1]).?,
    );
}

test "a batch of calls runs together and answers in the order it was asked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The arena the calls are parsed in is reset when the batch ends, so the recorder keeps what
    // it saw in one of its own.
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    var recorder_state = std.heap.ArenaAllocator.init(gpa);
    defer recorder_state.deinit();

    var http_client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer http_client.deinit();
    var tools = Tools.init(io, tmp.dir, gpa, &http_client, .{
        .bash_timeout_s = 30,
        .keys = &Credentials.empty,
    });

    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();

    // The first command waits for a file only the second command writes, so it finishes only if
    // the two run together. One after the other, it waits out its loop and reports the failure.
    const calls = [_]llm.ToolCall{
        .{ .id = "call_1", .function = .{
            .name = "bash",
            .arguments = "{\"command\":\"for i in {1..300}; do [ -e second.done ] && break; sleep 0.01; done; test -e second.done && echo first\"}",
        } },
        .{ .id = "call_2", .function = .{
            .name = "bash",
            .arguments = "{\"command\":\"touch second.done; echo second\"}",
        } },
    };
    try session.append(.{ .role = .assistant, .tool_calls = &calls });

    var recorder = Recorder{ .gpa = recorder_state.allocator() };
    tools.settings.parent_session = "keep";
    try runCalls(&tools, recorder.emitter(), &scratch_state, &session, &calls);
    try std.testing.expectEqualStrings("keep", tools.settings.parent_session.?);

    try std.testing.expectEqual(@as(usize, 4), recorder.seen.items.len);
    try std.testing.expectEqualStrings("bash", recorder.seen.items[0].tool_begin);
    try std.testing.expectEqualStrings("bash", recorder.seen.items[1].tool_begin);
    try std.testing.expectEqualStrings("exit code: 0\nfirst\n", recorder.seen.items[2].tool_end.result);
    try std.testing.expectEqualStrings("exit code: 0\nsecond\n", recorder.seen.items[3].tool_end.result);

    // Each result is kept against the call that asked for it, in the order the model gave them.
    try std.testing.expectEqualStrings("exit code: 0\nfirst\n", session.toolResult(1, "call_1"));
    try std.testing.expectEqualStrings("exit code: 0\nsecond\n", session.toolResult(1, "call_2"));
}

fn expectShownResults(commands: []const []const u8, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    var recorder_state = std.heap.ArenaAllocator.init(gpa);
    defer recorder_state.deinit();
    var calls_state = std.heap.ArenaAllocator.init(gpa);
    defer calls_state.deinit();

    var http_client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer http_client.deinit();
    var tools = Tools.init(io, tmp.dir, gpa, &http_client, .{
        .bash_timeout_s = 30,
        .keys = &Credentials.empty,
    });

    var session = try Session.open(io, tmp.dir, gpa, null, "/work");
    defer session.deinit();

    const arena = calls_state.allocator();
    const calls = try arena.alloc(llm.ToolCall, commands.len);
    for (commands, calls, 0..) |command, *call, i| {
        call.* = .{
            .id = try arena.print("call_{d}", .{i}),
            .function = .{
                .name = "bash",
                .arguments = try arena.print("{{\"command\":{f}}}", .{std.json.fmt(command, .{})}),
            },
        };
    }
    try session.append(.{ .role = .assistant, .tool_calls = calls });

    var recorder = Recorder{ .gpa = recorder_state.allocator() };
    try runCalls(&tools, recorder.emitter(), &scratch_state, &session, calls);

    var seen: std.ArrayList(Recorder.Seen) = .empty;
    defer seen.deinit(gpa);
    for (commands) |_| try seen.append(gpa, .{ .tool_begin = "bash" });
    for (expected) |result| try seen.append(gpa, .{ .tool_end = .{ .name = "bash", .result = result } });
    try expectSeen(&recorder, seen.items);

    for (expected, calls) |result, call|
        try std.testing.expectEqualStrings(result, session.toolResult(1, call.id));
}

test "a tool result is shown as the session keeps it, with NULs and bytes that are not UTF-8 repaired" {
    try expectShownResults(
        &.{
            "printf 'a\\377b'",
            "printf 'a\\000b'",
            "printf 'a\\342\\202'",
            "printf 'caf\\303\\251'",
        },
        &.{
            "exit code: 0\na\u{FFFD}b",
            "exit code: 0\na\u{FFFD}b",
            "exit code: 0\na\u{FFFD}",
            "exit code: 0\ncaf\u{e9}",
        },
    );
}

fn expectNotice(expected: []const u8, err: anyerror, shown: bool) !void {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(expected, failureNotice(&buffer, err, shown));
}

test "a failure notice says whether the answer had started" {
    try expectNotice(
        "the request failed: ApiError — the turn stopped partway, try again",
        error.ApiError,
        true,
    );
    try expectNotice(
        "the request failed: HttpStatus — nothing was sent, try again",
        error.HttpStatus,
        false,
    );
}

test "an emitter counts what it shows, and not a delta it drops" {
    const silent = struct {
        fn show(_: *Emitter, _: Block) anyerror!void {
            // Writes nothing, which is what a frontend that only counts does.
        }
    };
    var emitter: Emitter = .{ .vtable = &.{ .block = silent.show } };

    try emitter.showDelta(.{ .content = "half an answer" });
    try std.testing.expectEqual(@as(usize, 0), emitter.shown);

    try emitter.show(.{ .notice = "something" });
    try std.testing.expectEqual(@as(usize, 1), emitter.shown);
}

test "a turn that fails mid-answer has shown something" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var mock = try Mock.start("/chat/completions", 1, Mock.eventStream(
        "data: {\"choices\":[{\"delta\":{\"content\":\"half an answer\"}}]}\n\n" ++
            "data: {\"error\":{\"message\":\"the rest failed\"}}\n\n",
    ));
    defer mock.deinit();
    try mock.serve();
    harness.setup.pointAt("test", mock.url);

    try std.testing.expectError(error.ApiError, harness.run());
    try mock.await();

    try std.testing.expectEqual(@as(usize, 1), harness.recorder.interface.shown);
    try expectFragments(harness.recorder.deltas.items, &.{"half an answer"});
}

test "a turn that fails before showing anything has shown nothing" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    const refusing = struct {
        fn answer(_: usize, _: []const u8) Mock.Answer {
            return .{ .body = "no", .status = .bad_request };
        }
    }.answer;
    var mock = try Mock.start("/chat/completions", 1, refusing);
    defer mock.deinit();
    try mock.serve();
    harness.setup.pointAt("test", mock.url);

    try std.testing.expectError(error.HttpStatus, harness.run());
    try mock.await();

    try std.testing.expectEqual(@as(usize, 0), harness.recorder.interface.shown);
    try expectFragments(harness.recorder.deltas.items, &.{});
}

test "a reply with nothing is not kept, and the turn is asked again" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.session.setSystemPrompt("be terse");
    try harness.session.append(.{ .role = .user, .content = "first" });

    const answering = struct {
        fn answer(number: usize, _: []const u8) Mock.Answer {
            if (number == 1) {
                return .{
                    .body = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"thinking it over\"}}]}\n\n" ++
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: [DONE]\n\n",
                    .content_type = "text/event-stream",
                };
            }
            return .{
                .body = "data: {\"choices\":[{\"delta\":{\"content\":\"all done\"}}]," ++
                    "\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":1,\"total_tokens\":13}}\n\n" ++
                    "data: [DONE]\n\n",
                .content_type = "text/event-stream",
            };
        }
    }.answer;
    var mock = try Mock.start("/chat/completions", 2, answering);
    defer mock.deinit();
    try mock.serve();
    harness.setup.pointAt("test", mock.url);

    try harness.run();
    try mock.await();

    try expectSeen(&harness.recorder, &.{.{ .answer = "all done" }});
    try expectFragments(harness.recorder.reasonings.items, &.{"thinking it over"});
    try expectFragments(harness.recorder.deltas.items, &.{"all done"});

    try std.testing.expectEqualStrings(mock.bodies.items[0], mock.bodies.items[1]);
    try std.testing.expect(std.mem.find(u8, mock.bodies.items[1], "\"assistant\"") == null);

    try std.testing.expectEqual(@as(usize, 2), harness.session.messages.items.len);
    try std.testing.expectEqualStrings("assistant", harness.session.messages.items[1].role.name());
    try std.testing.expectEqualStrings("all done", harness.session.contentOf(harness.session.messages.items[1]).?);
}

test "a provider that keeps saying nothing ends the turn" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.session.setSystemPrompt("be terse");
    try harness.session.append(.{ .role = .user, .content = "first" });

    // Every reply says nothing, which is a provider that is not answering rather than a model that
    // thought and stopped: the next ask gets the same nothing.
    var mock = try Mock.start("/chat/completions", harness.setup.config.stored.max_turns, Mock.eventStream(
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"thinking it over\"}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
            "data: [DONE]\n\n",
    ));
    defer mock.deinit();
    try mock.serve();
    harness.setup.pointAt("test", mock.url);

    try harness.run();

    // Stopped rather than waited on, since a turn that stops asking leaves the mock waiting for the
    // requests it was started for.
    try mock.stop();

    // What the turn ends with is a notice saying the model kept saying nothing, which is not the
    // notice a turn that ran out of turns shows: the model was asked and did not answer, rather
    // than getting as far as it was allowed.
    var expected: [96]u8 = undefined;
    const notice = try std.mem.print(&expected, "stopped after {d} replies in a row that said nothing", .{max_retries});
    try expectSeen(&harness.recorder, &.{.{ .notice = notice }});
    try std.testing.expectEqual(max_retries, harness.recorder.reasonings.items.len);
    for (harness.recorder.reasonings.items) |fragment|
        try std.testing.expectEqualStrings("thinking it over", fragment.text);

    try std.testing.expectEqual(@as(usize, 1), harness.session.messages.items.len);
    try std.testing.expectEqual(@as(usize, max_retries), mock.bodies.items.len);
    for (mock.bodies.items[1..]) |body| try std.testing.expectEqualStrings(mock.bodies.items[0], body);
}

test "a reply that says something starts the run of silence over" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.session.setSystemPrompt("be terse");
    try harness.session.append(.{ .role = .user, .content = "first" });

    // Silence, then a call, then silence again, then the answer: more replies that say nothing than
    // the turn may take in a row, and a call in the middle of them.
    const answering = struct {
        fn answer(number: usize, _: []const u8) Mock.Answer {
            if (number == 2) {
                return .{
                    .body = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\"," ++
                        "\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":" ++
                        "\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]}}]}\n\n" ++
                        "data: [DONE]\n\n",
                    .content_type = "text/event-stream",
                };
            }
            if (number == 5) {
                return .{
                    .body = "data: {\"choices\":[{\"delta\":{\"content\":\"all done\"}}]}\n\n" ++
                        "data: [DONE]\n\n",
                    .content_type = "text/event-stream",
                };
            }
            return .{
                .body = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"thinking it over\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n",
                .content_type = "text/event-stream",
            };
        }
    }.answer;
    var mock = try Mock.start("/chat/completions", 5, answering);
    defer mock.deinit();
    try mock.serve();
    harness.setup.pointAt("test", mock.url);

    try harness.run();

    // Stopped rather than waited on: the mock is answering the request that carries the answer, and
    // a turn that stopped before reaching it would leave the mock waiting for one that is not
    // coming.
    try mock.stop();

    try expectSeen(&harness.recorder, &.{
        .{ .tool_begin = "bash" },
        .{ .tool_end = .{ .name = "bash", .result = "exit code: 0\nhi\n" } },
        .{ .answer = "all done" },
    });
    try std.testing.expectEqual(3, harness.recorder.reasonings.items.len);
    try std.testing.expectEqual(@as(usize, 5), mock.bodies.items.len);
}

test "a turn that runs out of turns says so" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.session.setSystemPrompt("be terse");
    try harness.session.append(.{ .role = .user, .content = "first" });
    harness.setup.config.stored.max_turns = 2;

    // A model that keeps calling a tool never reaches an answer, so the turn limit ends the turn.
    var mock = try Mock.start("/chat/completions", 2, Mock.eventStream(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\"," ++
            "\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":" ++
            "\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]}}]}\n\n" ++
            "data: [DONE]\n\n",
    ));
    defer mock.deinit();
    try mock.serve();
    harness.setup.pointAt("test", mock.url);

    try harness.run();

    try mock.stop();

    try std.testing.expectEqual(@as(usize, 2), mock.bodies.items.len);
    try expectSeen(&harness.recorder, &.{
        .{ .tool_begin = "bash" },
        .{ .tool_end = .{ .name = "bash", .result = "exit code: 0\nhi\n" } },
        .{ .tool_begin = "bash" },
        .{ .tool_end = .{ .name = "bash", .result = "exit code: 0\nhi\n" } },
        .{ .notice = "stopped after 2 turns without a final answer" },
    });
}

test "the first turn names the session, and the naming is not part of it" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.session.setSystemPrompt("be terse");

    const answering = struct {
        fn answer(_: usize, body: []const u8) Mock.Answer {
            if (std.mem.find(u8, body, "short title") != null) {
                return .{
                    .body = "data: {\"choices\":[{\"delta\":{\"content\":\"Fix the flaky test\"}}]," ++
                        "\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}}\n\n" ++
                        "data: [DONE]\n\n",
                    .content_type = "text/event-stream",
                };
            }
            return .{
                .body = "data: {\"choices\":[{\"delta\":{\"content\":\"all done\"}}]," ++
                    "\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":1,\"total_tokens\":11}}\n\n" ++
                    "data: [DONE]\n\n",
                .content_type = "text/event-stream",
            };
        }
    }.answer;
    var mock = try Mock.start("/chat/completions", 2, answering);
    defer mock.deinit();
    try mock.serve();

    harness.setup.config.stored.title = true;
    harness.setup.pointAt("test", mock.url);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });
    try harness.agent.ask(terminal.emitter(), &harness.session, "the flaky test keeps failing, please fix it");

    try mock.await();

    try std.testing.expectEqualStrings("Fix the flaky test", harness.session.title().?);
    var resumed = try Session.open(std.testing.io, harness.tmp.dir, std.testing.allocator, harness.session.id(), "/work");
    defer resumed.deinit();
    try std.testing.expectEqualStrings("Fix the flaky test", resumed.title().?);

    try std.testing.expectEqual(@as(usize, 2), harness.session.messages.items.len);
    try std.testing.expectEqualStrings("user", harness.session.messages.items[0].role.name());
    try std.testing.expectEqualStrings("assistant", harness.session.messages.items[1].role.name());
    for (harness.session.messages.items) |message| {
        const text = harness.session.contentOf(message) orelse "";
        try std.testing.expect(std.mem.find(u8, text, "short title") == null);
    }
}

test "an asked title is the session's, and no title is written" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.session.setSystemPrompt("be terse");

    var mock = try Mock.start("/chat/completions", 1, Mock.completion("all done"));
    defer mock.deinit();
    try mock.serve();

    harness.setup.config.stored.title = true;
    harness.setup.pointAt("test", mock.url);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });
    try harness.agent.askWithTitle(terminal.emitter(), &harness.session, "do the thing", "Fix the parser");

    try mock.await();
    try std.testing.expectEqual(@as(usize, 1), mock.served);
    try std.testing.expectEqualStrings("Fix the parser", harness.session.title().?);

    var resumed = try Session.open(std.testing.io, harness.tmp.dir, std.testing.allocator, harness.session.id(), "/work");
    defer resumed.deinit();
    try std.testing.expectEqualStrings("Fix the parser", resumed.title().?);
}

test "a title is the first line of what was written, or nothing when there is none" {
    try std.testing.expectEqualStrings("Fix the parser", titleFrom("Fix the parser\nand more").?);
    try std.testing.expectEqualStrings("just one line", titleFrom("just one line\nextra").?);
    try std.testing.expectEqualStrings("short", titleFrom("   short   ").?);
    try std.testing.expectEqualStrings(
        "add a title to sessions",
        titleFrom("add a title to sessions\nand lots of detail follows").?,
    );

    try std.testing.expect(titleFrom("") == null);
    try std.testing.expect(titleFrom("   \n  ") == null);

    const too_long: [200]u8 = @splat('x');
    try std.testing.expectEqual(@as(usize, 200), titleFrom(&too_long).?.len);
}

test "a turn is sent to the model the session records when it begins" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var deepseek = try Mock.start("/chat/completions", 1, Mock.completion("from the deepseek model"));
    defer deepseek.deinit();
    try deepseek.serve();
    var opencode = try Mock.start("/chat/completions", 1, Mock.completion("from the opencode model"));
    defer opencode.deinit();
    try opencode.serve();

    harness.setup.config.stored.title = false;
    harness.setup.pointAt("test", deepseek.url);
    harness.setup.pointAt("other", opencode.url);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });

    try harness.session.setModel("test/deepseek/deepseek-flash");
    try harness.agent.ask(terminal.emitter(), &harness.session, "the first question");

    try harness.session.setModel("other/kimi-k2.7-code");
    try harness.agent.ask(terminal.emitter(), &harness.session, "the second question");

    try deepseek.await();
    try opencode.await();

    try std.testing.expectEqual(@as(usize, 1), deepseek.served);
    try std.testing.expectEqual(@as(usize, 1), opencode.served);
}

test "a session is sent where the choice it recorded points, not the configuration" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    // The configuration names an endpoint nothing listens on, so a request that went there would
    // fail rather than quietly answering.
    var chosen = try Mock.start("/chat/completions", 1, Mock.completion("chosen"));
    defer chosen.deinit();
    try chosen.serve();

    // Only the provider the session records is pointed at a server; the one the configuration names
    // is left at a closed port, so a turn that went there would fail rather than answer.
    harness.setup.config.stored.title = false;
    harness.setup.pointAt("other", chosen.url);

    try harness.session.setModel("other/kimi-k2.7-code");

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var terminal = testTerminal(.{ .out = &out.writer });
    try harness.agent.ask(terminal.emitter(), &harness.session, "a question");

    try chosen.await();
    try std.testing.expectEqual(@as(usize, 1), chosen.served);
    try std.testing.expect(std.mem.find(u8, chosen.bodies.items[0], "\"model\":\"kimi-k2.7-code\"") != null);
}

test "a client carries the address, the key and the model of the choice it names" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    // The addresses the catalog knows, so the ones the providers really have.
    harness.setup.config.stored.providers = .{};
    try harness.setup.credentials.put(harness.setup.arena.allocator(), "deepseek", "k");
    try harness.setup.credentials.put(harness.setup.arena.allocator(), "opencode-go", "k");

    try harness.session.setModel("deepseek/deepseek-flash");
    const flash = try harness.agent.clientFor(&harness.session);
    try std.testing.expectEqualStrings("https://api.deepseek.com/chat/completions", flash.url);
    try std.testing.expectEqualStrings("k", flash.api_key);
    try std.testing.expectEqualStrings("deepseek-flash", flash.model);

    try harness.session.setModel("opencode-go/kimi-k2.7-code");
    const kimi = try harness.agent.clientFor(&harness.session);
    try std.testing.expectEqualStrings("https://opencode.ai/zen/go/v1/chat/completions", kimi.url);
    try std.testing.expectEqualStrings("kimi-k2.7-code", kimi.model);
}

test "a client is made for a provider the configuration defines itself" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    // `test` is a provider the catalog does not have, so its address is the one the file gives it.
    harness.setup.pointAt("test", "http://localhost:8080/v1");

    try harness.session.setModel("test/qwen3-coder:30b");
    const client = try harness.agent.clientFor(&harness.session);
    try std.testing.expectEqualStrings("http://localhost:8080/v1/chat/completions", client.url);
    try std.testing.expectEqualStrings("qwen3-coder:30b", client.model);
}

fn expectModel(choice: []const u8, expected: ?usize) !void {
    const shown = modelOf(choice, &models.test_catalog);
    try std.testing.expectEqualStrings(choice, shown.choice);
    if (expected) |window| {
        try std.testing.expectEqual(window, shown.info.?.context_window);
    } else {
        try std.testing.expect(shown.info == null);
    }
}

fn expectBaseUrl(providers: Config.Providers, provider: []const u8, expected: ?[]const u8) !void {
    const found = baseUrlOf(providers, &models.test_catalog, provider);
    if (expected) |want| {
        try std.testing.expect(found != null);
        try std.testing.expectEqualStrings(want, found.?);
    } else {
        try std.testing.expect(found == null);
    }
}

fn expectCompletions(base: []const u8, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(expected, try completionsUrl(arena_state.allocator(), base));
}

fn expectUnreachable(err: anyerror, choice: []const u8, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(expected, unreachableModel(&buffer, err, choice));
}

test "a model as a header shows it carries the choice and the window of its model" {
    try expectModel("opencode-go/kimi-k2.7-code", 262_144);
    try expectModel("kimi-k2.7-code", 262_144);
    try expectModel("test/m", null);
}
test "the endpoint comes from the provider the file or the catalog names" {
    const none: Config.Providers = .{};
    try expectBaseUrl(none, "deepseek", "https://api.deepseek.com");
    try expectBaseUrl(none, "opencode-go", "https://opencode.ai/zen/go/v1");

    const defined: Config.Providers = .{ .entries = &.{
        .{ .name = "mock", .base_url = "http://127.0.0.1:8901/v1" },
    } };
    try expectBaseUrl(defined, "mock", "http://127.0.0.1:8901/v1");

    const overriding: Config.Providers = .{ .entries = &.{
        .{ .name = "deepseek", .base_url = "http://127.0.0.1:9/v1" },
    } };
    try expectBaseUrl(overriding, "deepseek", "http://127.0.0.1:9/v1");
}
test "a provider the configuration does not name is refused, not defaulted" {
    const none: Config.Providers = .{};
    // A typo would otherwise send the conversation to whichever endpoint billy fell back on, which
    // is worse than failing: the request would go somewhere the user did not name.
    try expectBaseUrl(none, "who-knows", null);
    // A choice with no provider part names no provider, which is no address either.
    try expectBaseUrl(none, "", null);

    const defined: Config.Providers = .{ .entries = &.{
        .{ .name = "who-knows", .base_url = "http://127.0.0.1:8901/v1" },
    } };
    try expectBaseUrl(defined, "who-knows", "http://127.0.0.1:8901/v1");
}
test "the completions path is appended once, whatever the base carries" {
    try expectCompletions("https://api.deepseek.com", "https://api.deepseek.com/chat/completions");
    try expectCompletions("https://api.deepseek.com/", "https://api.deepseek.com/chat/completions");
    try expectCompletions("http://127.0.0.1:8901/v1", "http://127.0.0.1:8901/v1/chat/completions");
}
test "what is wrong with a model is said with what to do about it" {
    try expectUnreachable(
        error.MissingApiKey,
        "deepseek/deepseek-flash",
        "the model deepseek/deepseek-flash cannot be reached: no key is stored for 'deepseek'" ++
            " — run `billy login deepseek` to store one",
    );
    try expectUnreachable(
        error.UnknownProvider,
        "who-knows/m",
        "the model who-knows/m cannot be reached: name its address under `providers`" ++
            " in the configuration, or run `billy models --refresh`",
    );

    // A buffer too small for the sentence loses it rather than the message: what is shown still
    // says the model cannot be reached.
    var small: [8]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, unreachableModel(&small, error.MissingApiKey, "a/b"), "the model cannot be reached"));
}
test "a client names bytes of its own, not a slice of the session's pool" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    harness.setup.config.stored.providers = .{};
    try harness.setup.credentials.put(harness.setup.arena.allocator(), "opencode-go", "k");
    try harness.session.setModel("opencode-go/glm-5.3-flash");

    const client = try harness.agent.clientFor(&harness.session);
    // The model the session recorded is interned in its string pool, and a pointer into that pool
    // survives no write to it.
    try std.testing.expectEqualStrings("glm-5.3-flash", client.model);
    for (0..40) |i| {
        var buffer: [64]u8 = undefined;
        const filler = try std.mem.print(&buffer, "filler {d} padding padding padding padding", .{i});
        try harness.session.append(.{ .role = .user, .content = filler });
    }
    try std.testing.expectEqualStrings("glm-5.3-flash", client.model);
    try std.testing.expectEqualStrings("https://opencode.ai/zen/go/v1/chat/completions", client.url);
}
