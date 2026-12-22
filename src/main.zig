const std = @import("std");

const Billy = @import("Billy.zig");
const report = @import("report.zig");
const Server = @import("Server.zig");
const spaghet = @import("spaghet");
const Terminal = @import("Terminal.zig");

const billy_about = "A small fast AI agent that works in your terminal.";

const login_about =
    \\Store an API key for a service. With no service, list the services billy
    \\needs a key for and whether one is stored.
;

const ask_about =
    \\Ask one thing and print the answer, without the conversation the terminal
    \\keeps around it: the one-shot run a sub agent is. Every sub agent has a
    \\title, given with --title, which names its session instead of having a
    \\title written. The session it was asked in leads the answer, so naming
    \\it again with --session asks that agent more. A run that could not answer
    \\says why instead, beginning with `error:`. A session named that does not
    \\exist is an error rather than a new one.
;

const config_about =
    \\Set one setting in the configuration file, named by its dotted path, and
    \\write it back, so a setting can be changed without opening the file by
    \\hand; for example, `billy config tools.bash.timeout_s '300'`. A string is
    \\taken as it is, a number from its digits, and `null` clears a setting that
    \\has no value.
;

const serve_about =
    \\Run billy as a server with a web frontend instead of in the terminal.
    \\It listens on this machine only unless another address is asked for, and
    \\has no authentication: anything that can reach it can run commands as you,
    \\so only listen where that is meant.
;

const models_about =
    \\List every model the cached catalog holds, as `provider/model`, or fetch the
    \\catalog again from models.dev. The catalog is fetched automatically the first
    \\time a run needs it.
;

const resume_about =
    \\Continue a session: the one named, or with none named the one written to
    \\most recently in this directory that a sub agent did not start.
    \\`billy sessions` lists the sessions, with the id each is resumed by.
;

const sessions_about =
    \\List the sessions billy has kept, the one written to most recently first,
    \\one to a line: the id to resume it by, and the title it was given. A
    \\session that has not been named yet is listed by its id alone. A session
    \\started by a sub agent is left out.
;

const billy_commands =
    \\  resume [<session>]                             continue a session, or the latest one here
    \\  ask <prompt> --title <title> [--session <id>]  ask one thing and print the answer
    \\  login [<service>]                              store an API key, or list the services
    \\  config <setting> <value>                       set a configuration setting by its path
    \\  sessions                                       list the sessions, newest first
    \\  models [--refresh]                             list the models, or fetch the catalog again
    \\  serve                                          run the web frontend
;

const models_options =
    \\      --refresh   fetch the catalog from models.dev again
    \\  -h, --help      print this message
;

const command_options =
    \\  -h, --help  print this message
;

const ask_options =
    \\      --title <title>  the sub agent's title, required
    \\      --session <id>   continue the session with this id
    \\      --parent <id>    the session that started this one, so it is not listed
    \\      --no-agents      do not offer this run the agent tool
    \\  -h, --help           print this message
;

const serve_options =
    \\  -p, --port <port>  the port to listen on, by default 8787
    \\      --host <addr>  the address to listen on, by default 127.0.0.1;
    \\                     "localhost" and an address such as 0.0.0.0 or
    \\                     192.168.1.5 are taken; names are not resolved
    \\  -h, --help         print this message
;

/// One help message: how a command is named, what it is for, and what it takes.
const Help = struct {
    invocation: []const u8,
    description: []const u8,
    commands: ?[]const u8 = null,
    options: []const u8 = command_options,
};

const root_help: Help = .{
    .invocation = "billy [command] [options]",
    .description = billy_about,
    .commands = billy_commands,
};

const resume_help: Help = .{ .invocation = "billy resume [<session>]", .description = resume_about };

const ask_help: Help = .{
    .invocation = "billy ask <prompt> --title <title> [--session <id>] [--parent <id>] [--no-agents]",
    .description = ask_about,
    .options = ask_options,
};

const login_help: Help = .{ .invocation = "billy login [<service>]", .description = login_about };

const config_help: Help = .{ .invocation = "billy config <setting> <value>", .description = config_about };

const serve_help: Help = .{
    .invocation = "billy serve [--port <port>] [--host <addr>]",
    .description = serve_about,
    .options = serve_options,
};

const sessions_help: Help = .{ .invocation = "billy sessions", .description = sessions_about };

const models_help: Help = .{
    .invocation = "billy models [--refresh]",
    .description = models_about,
    .options = models_options,
};

fn printHelp(out: Terminal.Writer, help: Help) !void {
    try out.print("usage: {s}\n\n{s}\n", .{ help.invocation, help.description });
    if (help.commands) |list| try out.print("\nCommands:\n{s}\n", .{list});
    try out.print("\nOptions:\n{s}\n", .{help.options});
}

const Options = struct {
    help: bool = false,

    command: Command = .none,

    const Command = union(enum) {
        none,
        resume_session: Resume,
        ask: Ask,
        login: Login,
        config: Config,
        serve: Serve,
        sessions: Sessions,
        models: Models,
    };

    const Resume = struct {
        id: ?[]const u8 = null,
        help: bool = false,

        fn wanted(asked: Resume) Billy.Resume {
            const id = asked.id orelse return .{ .latest = {} };
            return .{ .id = id };
        }
    };

    const Ask = struct {
        prompt: ?[]const u8 = null,
        session: ?[]const u8 = null,
        title: ?[]const u8 = null,
        parent: ?[]const u8 = null,
        no_agents: bool = false,
        help: bool = false,
    };

    const Login = struct {
        service: ?[]const u8 = null,
        help: bool = false,
    };

    const Models = struct {
        refresh: bool = false,
        help: bool = false,
    };

    const Config = struct {
        path: ?[]const u8 = null,
        value: ?[]const u8 = null,
        help: bool = false,
    };

    const Serve = struct {
        host: []const u8 = Server.default_host,
        port: u16 = Server.default_port,
        help: bool = false,
    };

    const Sessions = struct {
        help: bool = false,
    };
};

/// Runs what the command line asked for, and returns the code the process exits with.
pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| fail(err);
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    const argv = try std.process.Args.toSlice(init.minimal.args, arena);
    const options = parseArgsSlice(argv[1..]) catch |err| switch (err) {
        error.InvalidArgument => {
            std.log.err("invalid arguments, try --help", .{});
            return report.Reported;
        },
    };

    // The writer is made once the command line is read, so the way out above has no buffer to push
    // out, and the buffer it does hold is pushed out below rather than from a `defer`: what a
    // command printed is on its way before the code the run ended with is answered.
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = Terminal.Writer.detect(&stdout_file_writer);

    const code = answer(init, out, options) catch |err| {
        if (err != error.WriteFailed) return err;
        return writeFailure(&stdout_file_writer, err);
    };
    stdout_file_writer.flush() catch |err| return writeFailure(&stdout_file_writer, err);
    return code;
}

fn writeFailure(stdout: *std.Io.File.Writer, err: anyerror) anyerror!u8 {
    const cause: anyerror = if (err == error.WriteFailed) stdout.err orelse err else err;
    if (cause == error.BrokenPipe) return 0;
    std.log.err("cannot write to stdout: {t}", .{cause});
    return report.Reported;
}

fn answer(init: std.process.Init, out: Terminal.Writer, options: Options) !u8 {
    // A usage is answered before anything is read, so it works even when billy's own files cannot
    // be: which of them asked is the command's own business, so it is printed here rather than in
    // each arm below.
    if (helpAsked(options)) |help| {
        try printHelp(out, help);
        return 0;
    }

    var billy = try Billy.open(init);
    defer billy.deinit();

    switch (options.command) {
        .none => try billy.run(out, null),
        .resume_session => |asked| try billy.run(out, asked.wanted()),
        .ask => |asked| try billy.ask(out, .{
            .prompt = asked.prompt.?,
            .title = asked.title.?,
            .session = asked.session,
            .parent = asked.parent,
            .sub_agents = !asked.no_agents,
        }),
        .serve => |serve| try billy.serve(serve.host, serve.port),
        .config => |config| try billy.configSet(out, config.path.?, config.value.?),
        .login => |login| try billy.login(out, login.service),
        .sessions => try billy.listSessions(out),
        .models => |models| try billy.showModels(out, models.refresh),
    }
    return 0;
}

fn fail(err: anyerror) u8 {
    if (err != report.Reported) {
        std.log.err("{t}", .{err});
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
    }
    return 1;
}

/// The help message `options` asks for: the root one, or the command's own.
fn helpAsked(options: Options) ?Help {
    if (options.help) return root_help;
    return switch (options.command) {
        .none => null,
        .resume_session => |asked| if (asked.help) resume_help else null,
        .ask => |asked| if (asked.help) ask_help else null,
        .login => |asked| if (asked.help) login_help else null,
        .config => |asked| if (asked.help) config_help else null,
        .serve => |asked| if (asked.help) serve_help else null,
        .sessions => |asked| if (asked.help) sessions_help else null,
        .models => |asked| if (asked.help) models_help else null,
    };
}

const ParseError = error{InvalidArgument};

const help_flags = [_][]const u8{ "-h", "--help" };

fn parseArgsSlice(slice: []const []const u8) ParseError!Options {
    var args = spaghet.Args.initSlice(slice);
    return try parseArgs(&args);
}

fn parseArgs(args: *spaghet.Args) ParseError!Options {
    var options: Options = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            options.help = true;
        if (args.positional()) |command|
            options.command = try parseCommand(args, command);
    }
    return options;
}

fn parseCommand(args: *spaghet.Args, command: []const u8) ParseError!Options.Command {
    if (std.mem.eql(u8, command, "resume"))
        return .{ .resume_session = try parseResume(args) };
    if (std.mem.eql(u8, command, "ask"))
        return .{ .ask = try parseAsk(args) };
    if (std.mem.eql(u8, command, "login"))
        return .{ .login = try parseLogin(args) };
    if (std.mem.eql(u8, command, "config"))
        return .{ .config = try parseConfig(args) };
    if (std.mem.eql(u8, command, "serve"))
        return .{ .serve = try parseServe(args) };
    if (std.mem.eql(u8, command, "sessions"))
        return .{ .sessions = try parseSessions(args) };
    if (std.mem.eql(u8, command, "models"))
        return .{ .models = try parseModels(args) };
    return error.InvalidArgument;
}

fn parseResume(args: *spaghet.Args) ParseError!Options.Resume {
    var asked: Options.Resume = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            asked.help = true;
        try takePositional(args, &asked.id);
    }
    return asked;
}

fn parseAsk(args: *spaghet.Args) ParseError!Options.Ask {
    var asked: Options.Ask = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            asked.help = true;
        if (args.option(&.{"--session"})) |id|
            asked.session = id;
        if (args.option(&.{"--title"})) |title|
            asked.title = title;
        if (args.option(&.{"--parent"})) |parent|
            asked.parent = parent;
        if (args.flag(&.{"--no-agents"}))
            asked.no_agents = true;
        if (asked.prompt == null)
            asked.prompt = args.positional();
        if (args.positional() != null)
            return error.InvalidArgument;
    }
    if (!asked.help and (asked.prompt == null or asked.title == null))
        return error.InvalidArgument;
    return asked;
}

fn parseLogin(args: *spaghet.Args) ParseError!Options.Login {
    var login: Options.Login = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            login.help = true;
        try takePositional(args, &login.service);
    }
    return login;
}

fn parseConfig(args: *spaghet.Args) ParseError!Options.Config {
    var setting: Options.Config = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            setting.help = true;
        // The first positional is the setting's path, the second its value, and a third is refused.
        try takePositional(args, if (setting.path == null) &setting.path else &setting.value);
    }
    if (!setting.help and (setting.path == null or setting.value == null)) {
        return error.InvalidArgument;
    }
    return setting;
}

/// Takes the next positional into `slot`, refusing one when the slot already holds something.
fn takePositional(args: *spaghet.Args, slot: *?[]const u8) ParseError!void {
    const argument = args.positional() orelse return;
    if (slot.* != null) return error.InvalidArgument;
    slot.* = argument;
}

fn parseServe(args: *spaghet.Args) ParseError!Options.Serve {
    var serve: Options.Serve = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            serve.help = true;
        if (args.option(&.{ "-p", "--port" })) |port|
            serve.port = std.fmt.parseInt(u16, port, 10) catch return error.InvalidArgument;
        if (args.option(&.{"--host"})) |host|
            serve.host = host;
        if (args.positional() != null) return error.InvalidArgument;
    }
    return serve;
}

fn parseModels(args: *spaghet.Args) ParseError!Options.Models {
    var models: Options.Models = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            models.help = true;
        if (args.flag(&.{"--refresh"}))
            models.refresh = true;
        if (args.positional() != null) return error.InvalidArgument;
    }
    return models;
}

fn parseSessions(args: *spaghet.Args) ParseError!Options.Sessions {
    var sessions: Options.Sessions = .{};
    while (args.next()) {
        if (args.flag(&help_flags))
            sessions.help = true;
        if (args.positional() != null) return error.InvalidArgument;
    }
    return sessions;
}

test "parseArgs" {
    const cases = [_]struct { argv: []const []const u8, expected: Options }{
        .{ .argv = &.{}, .expected = .{} },
        .{ .argv = &.{"--help"}, .expected = .{ .help = true } },
    };
    for (cases) |case| try expectOptions(case.expected, try parseArgsSlice(case.argv));

    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{"--nope"}));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{"extra"}));
    // Resuming is a subcommand, so the option it used to be names nothing.
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{"--resume"}));
}

test "parseArgs reads the resume subcommand on its own" {
    try expectOptions(.{ .command = .{ .resume_session = .{} } }, try parseArgsSlice(&.{"resume"}));
    try expectOptions(
        .{ .command = .{ .resume_session = .{ .id = "dev" } } },
        try parseArgsSlice(&.{ "resume", "dev" }),
    );
    try expectOptions(
        .{ .command = .{ .resume_session = .{ .help = true } } },
        try parseArgsSlice(&.{ "resume", "-h" }),
    );
    try expectOptions(
        .{ .command = .{ .resume_session = .{ .help = true } } },
        try parseArgsSlice(&.{ "resume", "--help" }),
    );
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "resume", "dev", "extra" }));
}

test "parseArgs reads the ask subcommand on its own" {
    try expectOptions(
        .{ .command = .{ .ask = .{ .prompt = "do the thing", .title = "Fix the parser" } } },
        try parseArgsSlice(&.{ "ask", "--title", "Fix the parser", "do the thing" }),
    );
    try expectOptions(
        .{ .command = .{ .ask = .{ .prompt = "do the thing", .title = "Fix the parser", .session = "dev" } } },
        try parseArgsSlice(&.{ "ask", "--title", "Fix the parser", "--session", "dev", "do the thing" }),
    );
    try expectOptions(
        .{ .command = .{ .ask = .{ .prompt = "do the thing", .title = "Fix the parser", .session = "dev" } } },
        try parseArgsSlice(&.{ "ask", "--title=Fix the parser", "--session=dev", "do the thing" }),
    );
    try expectOptions(
        .{ .command = .{ .ask = .{ .prompt = "do the thing", .title = "Fix the parser", .no_agents = true } } },
        try parseArgsSlice(&.{ "ask", "--title", "Fix the parser", "--no-agents", "do the thing" }),
    );
    try expectOptions(
        .{ .command = .{ .ask = .{
            .prompt = "do the thing",
            .title = "Fix the parser",
            .parent = "01PARENT000000000000000000",
        } } },
        try parseArgsSlice(&.{ "ask", "--title", "Fix the parser", "--parent", "01PARENT000000000000000000", "do the thing" }),
    );
    try expectOptions(
        .{ .command = .{ .ask = .{
            .prompt = "do the thing",
            .title = "Fix the parser",
            .parent = "01PARENT000000000000000000",
        } } },
        try parseArgsSlice(&.{ "ask", "--title=Fix the parser", "--parent=01PARENT000000000000000000", "do the thing" }),
    );
    try expectOptions(
        .{ .command = .{ .ask = .{ .prompt = "--session", .title = "Fix the parser", .no_agents = true } } },
        try parseArgsSlice(&.{ "ask", "--title", "Fix the parser", "--no-agents", "--", "--session" }),
    );
    try expectOptions(
        .{ .command = .{ .ask = .{ .help = true } } },
        try parseArgsSlice(&.{ "ask", "-h" }),
    );

    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{"ask"}));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "ask", "do the thing" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "ask", "--title", "Fix it" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "ask", "--title", "Fix it", "one", "two" }));
}

test "parseArgs reads the login subcommand on its own" {
    try expectOptions(.{ .command = .{ .login = .{} } }, try parseArgsSlice(&.{"login"}));
    try expectOptions(
        .{ .command = .{ .login = .{ .service = "tavily" } } },
        try parseArgsSlice(&.{ "login", "tavily" }),
    );
    try expectOptions(
        .{ .command = .{ .login = .{ .help = true } } },
        try parseArgsSlice(&.{ "login", "-h" }),
    );
    try expectOptions(
        .{ .command = .{ .login = .{ .help = true } } },
        try parseArgsSlice(&.{ "login", "--help" }),
    );
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "login", "tavily", "extra" }));
}

test "parseArgs reads the serve subcommand on its own" {
    try expectOptions(.{ .command = .{ .serve = .{} } }, try parseArgsSlice(&.{"serve"}));

    try expectServe(9000, try parseArgsSlice(&.{ "serve", "--port", "9000" }));
    try expectServe(9000, try parseArgsSlice(&.{ "serve", "-p", "9000" }));
    try expectServe(9000, try parseArgsSlice(&.{ "serve", "--port=9000" }));
    try expectServe(0, try parseArgsSlice(&.{ "serve", "--port", "0" }));

    try expectHost("0.0.0.0", try parseArgsSlice(&.{ "serve", "--host", "0.0.0.0" }));
    try expectHost("192.168.1.5", try parseArgsSlice(&.{ "serve", "--host=192.168.1.5" }));
    try expectHost("::1", try parseArgsSlice(&.{ "serve", "--host", "::1", "--port", "9" }));
    try expectHost("::1", try parseArgsSlice(&.{ "serve", "--port", "9", "--host", "::1" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "serve", "--host" }));
    try expectHost(Server.default_host, try parseArgsSlice(&.{"serve"}));

    try expectOptions(.{ .command = .{ .serve = .{ .help = true } } }, try parseArgsSlice(&.{ "serve", "-h" }));
    try expectOptions(.{ .command = .{ .serve = .{ .help = true } } }, try parseArgsSlice(&.{ "serve", "--help" }));

    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "serve", "--port" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "serve", "--port", "abc" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "serve", "--port", "70000" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "serve", "--port=-1" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "serve", "--nope", "x" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "serve", "extra" }));
}

fn expectServe(expected: u16, actual: Options) !void {
    try std.testing.expectEqual(expected, actual.command.serve.port);
}

fn expectHost(expected: []const u8, actual: Options) !void {
    try std.testing.expectEqualStrings(expected, actual.command.serve.host);
}

test "parseArgs reads the config subcommand on its own" {
    try expectOptions(
        .{ .command = .{ .config = .{ .path = "tools.bash.timeout_s", .value = "300" } } },
        try parseArgsSlice(&.{ "config", "tools.bash.timeout_s", "300" }),
    );
    try expectOptions(
        .{ .command = .{ .config = .{ .path = "tools.bash.timeout_s", .value = "--nope" } } },
        try parseArgsSlice(&.{ "config", "tools.bash.timeout_s", "--nope" }),
    );
    try expectOptions(
        .{ .command = .{ .config = .{ .path = "tools.web_search.searxng.url", .value = "" } } },
        try parseArgsSlice(&.{ "config", "tools.web_search.searxng.url", "" }),
    );
    try expectOptions(.{ .command = .{ .config = .{ .help = true } } }, try parseArgsSlice(&.{ "config", "-h" }));
    try expectOptions(.{ .command = .{ .config = .{ .help = true } } }, try parseArgsSlice(&.{ "config", "--help" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{"config"}));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "config", "max_turns" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "config", "max_turns", "1", "extra" }));
}

test "parseArgs reads the models subcommand on its own" {
    try expectOptions(.{ .command = .{ .models = .{} } }, try parseArgsSlice(&.{"models"}));
    try expectOptions(.{ .command = .{ .models = .{ .refresh = true } } }, try parseArgsSlice(&.{ "models", "--refresh" }));

    try expectOptions(.{ .command = .{ .models = .{ .help = true } } }, try parseArgsSlice(&.{ "models", "-h" }));
    try expectOptions(.{ .command = .{ .models = .{ .help = true } } }, try parseArgsSlice(&.{ "models", "--help" }));

    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "models", "extra" }));
}

test "parseArgs reads the sessions subcommand on its own" {
    try expectOptions(.{ .command = .{ .sessions = .{} } }, try parseArgsSlice(&.{"sessions"}));

    try expectOptions(.{ .command = .{ .sessions = .{ .help = true } } }, try parseArgsSlice(&.{ "sessions", "-h" }));
    try expectOptions(.{ .command = .{ .sessions = .{ .help = true } } }, try parseArgsSlice(&.{ "sessions", "--help" }));

    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "sessions", "extra" }));
    try std.testing.expectError(error.InvalidArgument, parseArgsSlice(&.{ "sessions", "--nope", "x" }));
}

fn expectOptions(expected: Options, actual: Options) !void {
    try std.testing.expectEqualDeep(expected, actual);
}

const help_messages = [_]Help{
    root_help,
    resume_help,
    ask_help,
    login_help,
    config_help,
    serve_help,
    sessions_help,
    models_help,
};

test "every help message reads the same way" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    for (help_messages) |message| {
        out.clearRetainingCapacity();
        try printHelp(.{ .out = &out.writer }, message);
        const text = out.written();

        const usage_at = std.mem.find(u8, text, "usage: ").?;
        const description_at = std.mem.find(u8, text, message.description).?;
        const options_at = std.mem.find(u8, text, "Options:").?;
        try std.testing.expect(usage_at < description_at);
        try std.testing.expect(description_at < options_at);
        if (message.commands) |commands| {
            const commands_at = std.mem.find(u8, text, "Commands:").?;
            try std.testing.expect(description_at < commands_at);
            try std.testing.expect(commands_at < options_at);
            try std.testing.expect(std.mem.find(u8, text, "\n\nCommands:\n") != null);
            try std.testing.expect(std.mem.find(u8, text, "\n\nOptions:\n") != null);
            try std.testing.expect(std.mem.find(u8, text, commands) != null);
        } else {
            try std.testing.expect(std.mem.find(u8, text, "Commands:") == null);
            try std.testing.expect(std.mem.find(u8, text, "\n\nOptions:\n") != null);
        }

        try std.testing.expect(std.mem.find(u8, text, message.invocation) != null);
        try std.testing.expectEqualStrings(
            message.options,
            std.mem.trimEnd(u8, text[options_at + "Options:\n".len ..], "\n"),
        );
    }
}

test "a failure a command has reported exits non-zero and is not said again" {
    // This passes only because nothing is logged: the test runner counts an error line against the
    // test that caused it, which is the property wanted here.
    try std.testing.expectEqual(@as(u8, 1), fail(report.Reported));
}

// Every module with tests is named here so that one `zig build test` run collects them all.
test {
    _ = @import("Agent.zig");
    _ = @import("Billy.zig");
    _ = @import("Config.zig");
    _ = @import("Credentials.zig");
    _ = @import("Health.zig");
    _ = @import("LineEditor.zig");
    _ = @import("Server.zig");
    _ = @import("Session.zig");
    _ = @import("Terminal.zig");
    _ = @import("Terminal/Answer.zig");
    _ = @import("Terminal/Markdown.zig");
    _ = @import("Terminal/Writer.zig");
    _ = @import("Terminal/tool.zig");
    _ = @import("Terminal/width.zig");
    _ = @import("Tools.zig");
    _ = @import("Tools/Bash.zig");
    _ = @import("Tools/Edit.zig");
    _ = @import("Tools/Read.zig");
    _ = @import("Tools/SubAgent.zig");
    _ = @import("Tools/web.zig");
    _ = @import("Tools/web/Fetch.zig");
    _ = @import("Tools/web/Search.zig");
    _ = @import("Tools/web/Search/Result.zig");
    _ = @import("Tools/web/provider/brave.zig");
    _ = @import("Tools/web/provider/exa.zig");
    _ = @import("Tools/web/provider/searxng.zig");
    _ = @import("Tools/web/provider/tavily.zig");
    _ = @import("diff.zig");
    _ = @import("fmt.zig");
    _ = @import("html.zig");
    _ = @import("Skills.zig");
    _ = @import("http.zig");
    _ = @import("llm.zig");
    _ = @import("models.zig");
    _ = @import("Pool.zig");
    _ = @import("ulid.zig");
    _ = @import("xdg.zig");
    _ = @import("rules/test.zig");
}
