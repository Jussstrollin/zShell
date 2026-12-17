const std = @import("std");

const lgr = @import("logger").Logger;


/// ==================================================================
/// Shell : owns a Parser + execution context (io/environ/cwd).
/// Lifecycle mirrors zLogger: init() -> *Shell, end() releases,
/// handle() lends a Handle to consumers (sh() only, no end()).
///
/// sh() runs a command LINE ("gum spin --title \"x\"") through the
/// full pipeline: DumbParse -> Flatten -> Expand -> spawn.
/// TODO: command separators (`&&`, `;`, `|`) are not handled yet —
/// they currently end up as literal DELIMETER chars inside words.
/// ==================================================================
pub const Shell = struct {
    io:              std.Io,
    environ:         std.process.Environ,
    cwd:             std.Io.Dir,
    allocator:       std.mem.Allocator,
    logger:          lgr.Handle,
    parser:          Parser,

    pub fn init(
        ioInstance:     std.Io,
        environment:    std.process.Environ,
        workingDir:     std.Io.Dir,
        arena:          *std.heap.ArenaAllocator,
        logger:         lgr.Handle,
    ) !*Shell {
        const s = try std.heap.page_allocator.create(Shell);
        errdefer std.heap.page_allocator.destroy(s);

        s.* = Shell {
            .io          = ioInstance,
            .environ     = environment,
            .cwd         = workingDir,
            .allocator   = arena.allocator(),
            .logger      = logger,
            .parser      = Parser{ .allocator = arena.allocator(), .logger = logger },
        };
        return s;
    }

    pub fn end(self: *Shell) void {
        std.heap.page_allocator.destroy(self);
    }

    /// Borrowed handle for consumers: sh() only, no lifecycle rights.
    pub const Handle = struct {
        s: *Shell,

        pub fn sh(self: Handle, comptime fmt: []const u8, args: anytype, options: ShOptions) !ShellResult {
            return self.s.sh(fmt, args, options);
        }
    };

    pub fn handle(self: *Shell) Handle {
        return .{ .s = self };
    }

    pub const ShOptions = struct {
        stdin:  std.process.SpawnOptions.StdIo = .inherit,
        stdout: std.process.SpawnOptions.StdIo = .pipe,
        stderr: std.process.SpawnOptions.StdIo = .inherit,
    };

    /// Result of a sh() call. terminalResult carries the exit status
    /// (exited code / signal / stopped); stdout/stderr are caller-owned
    /// slices — empty when the stream was set to .inherit.
    pub const ShellResult = struct {
        terminalResult:     std.process.Child.Term,
        stdout:             []const u8,
        stderr:             []const u8,

        pub fn isSuccess(self: *const ShellResult) bool {
            return self.terminalResult.success();
        }

        pub fn getSignal(self: *const ShellResult) ?std.posix.SIG {
            return switch (self.terminalResult) {
                .signal     => |sig| sig,
                .stopped    => |stoppedsig| stoppedsig,
                else        => null
            };
        }

        pub fn isStopped(self: *const ShellResult) bool {
            return switch (self.terminalResult) {
                .stopped    => true,
                else        => false,
            };
        }
    };

    /// Runs a command line through parse -> flatten -> expand -> spawn.
    /// Returns ShellResult: terminalResult + captured streams.
    /// Streams set to .inherit produce empty slices in the result.
    /// stdout/stderr are allocated with self.allocator — the caller owns them.
    pub fn sh(self: *Shell, comptime fmt: []const u8, args: anytype, options: ShOptions) !ShellResult {
        const line = try std.fmt.allocPrint(self.allocator, fmt, args);
        const dumb = try self.parser.DumbParse(line);
        const flat = try self.parser.Flatten(dumb);
        const argv = try self.parser.Expand(flat, self.io, self.environ, self.cwd);
        // TODO: PREFERRABLY GIVE A BETTER ERROR WITH COL
        if (argv.len == 0) return error.EmptyCommand;

        var child = try std.process.spawn(self.io, .{
            .argv = argv,
            .stdin = options.stdin,
            .stdout = options.stdout,
            .stderr = options.stderr,
        });
        defer child.kill(self.io);

        // piped stdin would block forever — close it so child sees EOF
        if (child.stdin) |f| f.close(self.io);

        var stdout_slice: []u8 = &.{};
        var stderr_slice: []u8 = &.{};

        const want_out = options.stdout == .pipe;
        const want_err = options.stderr == .pipe;

        if (want_out and want_err) {
            var buf: std.Io.File.MultiReader.Buffer(2) = undefined;
            var mr: std.Io.File.MultiReader = undefined;
            mr.init(self.allocator, self.io, buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
            defer mr.deinit();
            try drain(&mr);
            stdout_slice = try mr.toOwnedSlice(0);
            stderr_slice = try mr.toOwnedSlice(1);
        } else if (want_out or want_err) {
            const file = if (want_out) child.stdout.? else child.stderr.?;
            var buf: std.Io.File.MultiReader.Buffer(1) = undefined;
            var mr: std.Io.File.MultiReader = undefined;
            mr.init(self.allocator, self.io, buf.toStreams(), &.{file});
            defer mr.deinit();
            try drain(&mr);
            const slice = try mr.toOwnedSlice(0);
            if (want_out) stdout_slice = slice else stderr_slice = slice;
        }

        const term = try child.wait(self.io);

        return .{ .terminalResult = term, .stdout = stdout_slice, .stderr = stderr_slice };
    }

    fn drain(mr: *std.Io.File.MultiReader) !void {
        while (mr.fill(64, .none)) |_| {
        } else |err| switch (err) {
            error.EndOfStream => return,
            else => |e| return e,
        }
        try mr.checkAnyError();
    }
};

/// ==================================================================
/// for all the parsing needs, should output what the user expects as
/// if they are using a normal terminal
/// ==================================================================
const Parser = struct {
    allocator:      std.mem.Allocator,
    logger:         lgr.Handle,

    pub const ArgFlag = packed struct {
        string: bool            = false, // normal string.
        qoutedString: bool      = false, // takes prio over a normal string.
        literalString: bool     = false, // takes prio over both normal and qouted string.
        envVar: bool            = false, // $ consumes all string till delim
        globbing: bool          = false, // 
        expansion: bool         = false, // just ~ as its own
    };
    pub const RawArg = struct {
        content: []const u8,
        flags: ArgFlag = .{},
    };
    pub const FlattenError = error {
        MalformedDumbTokens,
    };

    const QuoteCtx = enum { none, double, single };

    pub fn Flatten(self: *const Parser, dumbTokens: []DumbToken) ![]RawArg {
        var args = std.ArrayList(RawArg).empty;

        const len = dumbTokens.len;
        var pos: usize = 0;
        var anchor: usize = 0;

        while (pos <= len) {
            const atSpace = pos < len and dumbTokens[pos].dumbToken == .SPACE;
            if (!atSpace and pos < len) {
                pos += 1;
                continue;
            }

            if (pos > anchor) {
                const arg = try self.flattenRange(dumbTokens[anchor..pos]);
                try args.append(self.allocator, arg);
            }

            pos += 1;
            anchor = pos;
        }

        return args.toOwnedSlice(self.allocator);
    }

    fn flattenRange(self: *const Parser, range: []DumbToken) !RawArg {
        var content = std.ArrayList(u8).empty;
        var flags = ArgFlag {};
        var quote: QuoteCtx = .none;
        var seenContent = false;

        for (range) |tok| {
            switch (tok.dumbToken) {
                .QOUTE => {
                    flags.qoutedString = true;
                    quote = if (quote == .double) .none else .double;
                },
                .SINGLE_QOUTE => {
                    flags.literalString = true;
                    quote = if (quote == .single) .none else .single;
                },
                .DELIMETER => {
                    const c = tok.content[0];
                    switch (c) {
                        '$' => {
                            if (quote != .single) flags.envVar = true;
                        },
                        '~' => {
                            if (!seenContent and quote == .none) flags.expansion = true;
                        },
                        '*' => {
                            if (quote == .none) flags.globbing = true;
                        },
                        else => {},
                    }
                    if (quote == .none) flags.string = true;
                    try content.appendSlice(self.allocator, tok.content);
                    seenContent = true;
                },
                .STRING => {
                    if (quote == .none) {
                        for (tok.content) |ch| {
                            if (ch == '?' or ch == '[') {
                                flags.globbing = true;
                                break;
                            }
                        }
                        flags.string = true;
                    } else if (quote == .double) {
                        flags.qoutedString = true;
                    }
                    try content.appendSlice(self.allocator, tok.content);
                    seenContent = true;
                },
                .SPACE => return FlattenError.MalformedDumbTokens,
            }
        }

        if (quote != .none) return FlattenError.MalformedDumbTokens;

        const result = try content.toOwnedSlice(self.allocator);

        return .{ .content = result, .flags = flags };
    }

    /// Applies env-var, tilde and glob expansion to flattened args.
    /// Globbing can turn one RawArg into many argv entries.
    pub fn Expand(
        self: *const Parser,
        args: []const RawArg,
        io: std.Io,
        environ: std.process.Environ,
        cwd: std.Io.Dir,
    ) ![][]const u8 {
        var out = std.ArrayList([]const u8).empty;

        for (args) |arg| {
            if (arg.flags.literalString) {
                try out.append(self.allocator, arg.content);
                continue;
            }

            var word = arg.content;

            if (arg.flags.expansion and word.len > 0 and word[0] == '~'
                and (word.len == 1 or word[1] == '/'))
            {
                if (std.process.Environ.getPosix(environ, "HOME")) |home| {
                    word = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ home, word[1..] });
                }
            }

            if (arg.flags.envVar) {
                word = try self.expandEnvVars(word, environ);
            }

            if (arg.flags.globbing and !arg.flags.qoutedString) {
                const matches = try self.globExpand(io, word, cwd);
                if (matches.len == 0) {
                    try out.append(self.allocator, word);
                } else {
                    for (matches) |m| try out.append(self.allocator, m);
                }
            } else {
                try out.append(self.allocator, word);
            }
        }

        return out.toOwnedSlice(self.allocator);
    }

    fn expandEnvVars(self: *const Parser, word: []const u8, environ: std.process.Environ) ![]const u8 {
        var out = std.ArrayList(u8).empty;
        var i: usize = 0;

        while (i < word.len) {
            if (word[i] != '$') {
                try out.append(self.allocator, word[i]);
                i += 1;
                continue;
            }

            var name: []const u8 = undefined;
            var next: usize = undefined;

            if (i + 1 < word.len and word[i + 1] == '{') {
                const close = std.mem.indexOfScalarPos(u8, word, i + 2, '}') orelse {
                    try out.append(self.allocator, '$');
                    i += 1;
                    continue;
                };
                name = word[i + 2 .. close];
                next = close + 1;
            } else {
                var j = i + 1;
                while (j < word.len and (std.ascii.isAlphanumeric(word[j]) or word[j] == '_')) j += 1;
                if (j == i + 1) {
                    try out.append(self.allocator, '$');
                    i += 1;
                    continue;
                }
                name = word[i + 1 .. j];
                next = j;
            }

            if (std.process.Environ.getPosix(environ, name)) |val| {
                try out.appendSlice(self.allocator, val);
            }
            i = next;
        }

        return out.toOwnedSlice(self.allocator);
    }

    /// Expands `*`/`?`/`[...]` in the last path component against `cwd`.
    /// Returns matches as paths relative to cwd. Empty slice = no match
    /// (caller falls back to the literal pattern, bash-style).
    fn globExpand(self: *const Parser, io: std.Io, pattern: []const u8, cwd: std.Io.Dir) ![][]const u8 {
        const file_pat = std.fs.path.basename(pattern);
        const dir_part = if (std.mem.lastIndexOfScalar(u8, pattern, '/')) |idx|
            pattern[0..idx]
        else
            ".";

        // Dir.cwd() is AT_FDCWD and can't be seeked for iteration —
        // always open a real fd, even for "."
        var dir = try cwd.openDir(io, dir_part, .{ .iterate = true });
        defer dir.close(io);

        var matches = std.ArrayList([]const u8).empty;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            if (globMatch(file_pat, entry.name)) {
                const full = if (std.mem.eql(u8, dir_part, "."))
                    try std.fmt.allocPrint(self.allocator, "{s}", .{entry.name})
                else
                    try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dir_part, entry.name });
                try matches.append(self.allocator, full);
            }
        }

        return matches.toOwnedSlice(self.allocator);
    }

    /// Escapes shell metachars in an arg for safe inclusion in a command
    /// string (e.g. when re-joining argv for `sh -c`). proc.run doesn't
    /// need this — argv goes straight to execve — but any path that
    /// rebuilds a command line does. `test(real)` -> `test\(real\)`
    pub fn escapeArg(self: *const Parser, arg: []const u8) ![]const u8 {
        var out = std.ArrayList(u8).empty;
        for (arg) |c| {
            switch (c) {
                ' ', '"', '\'', '\\', '(', ')', '$', '`', '*', '?', '[', ']', '{', '}', '|', '&', ';', '<', '>', '~', '#' => {
                    try out.append(self.allocator, '\\');
                    try out.append(self.allocator, c);
                },
                else => try out.append(self.allocator, c),
            }
        }
        return out.toOwnedSlice(self.allocator);
    }

    /// `*` = any run of chars, `?` = one char, `[...]` = class/range.
    /// Leading `.` in name requires literal `.` in pattern (dotfile rule).
    fn globMatch(pattern: []const u8, name: []const u8) bool {
        if (name.len > 0 and name[0] == '.' and pattern.len > 0 and pattern[0] != '.')
            return false;
        return globMatchAt(pattern, name);
    }

    fn globMatchAt(pattern: []const u8, name: []const u8) bool {
        if (pattern.len == 0) return name.len == 0;

        return switch (pattern[0]) {
            '*' => blk: {
                var rest = pattern[1..];
                while (rest.len > 0 and rest[0] == '*') rest = rest[1..];
                var i: usize = 0;
                while (true) : (i += 1) {
                    if (globMatchAt(rest, name[i..])) break :blk true;
                    if (i >= name.len) break :blk false;
                }
            },
            '?' => name.len > 0 and globMatchAt(pattern[1..], name[1..]),
            '[' => blk: {
                var j: usize = 1;
                var negate = false;
                if (j < pattern.len and (pattern[j] == '!' or pattern[j] == '^')) {
                    negate = true;
                    j += 1;
                }
                var matched = false;
                var first = true;
                while (j < pattern.len and (first or pattern[j] != ']')) {
                    first = false;
                    if (j + 2 < pattern.len and pattern[j + 1] == '-' and pattern[j + 2] != ']') {
                        if (name.len > 0 and name[0] >= pattern[j] and name[0] <= pattern[j + 2])
                            matched = true;
                        j += 3;
                    } else {
                        if (name.len > 0 and name[0] == pattern[j]) matched = true;
                        j += 1;
                    }
                }
                if (j >= pattern.len or name.len == 0) break :blk false;
                if (matched == negate) break :blk false;
                break :blk globMatchAt(pattern[j + 1 ..], name[1..]);
            },
            else => name.len > 0 and pattern[0] == name[0] and globMatchAt(pattern[1..], name[1..]),
        };
    }

    const DumbTokenType = enum { STRING, QOUTE, SINGLE_QOUTE, DELIMETER, SPACE};
    const DumbToken = struct {
        content:        []const u8,
        dumbToken:      DumbTokenType,
    };
    pub const DumbParseError = error {
        ObsoleteFrontSlash,
        UnknownDelimiter,

    };
    /// ==============================================
    /// parses a formattedLine to a slice of DumbToken
    /// ==============================================
    pub fn DumbParse(self: *const Parser, formattedLine: []const u8) ![]DumbToken {
        var dumbTokens = std.ArrayList(DumbToken).empty;
        var acc = std.ArrayList(u8).empty;

        const EOL = formattedLine.len;
        var pos: usize = 0;

        while (pos < EOL) {
            const chr = formattedLine[pos];
            if (isDelim(chr)) {

                if (acc.items.len != 0) {
                    const content = try acc.toOwnedSlice(self.allocator);
                    try dumbTokens.append(self.allocator,
                        .{
                            .content = content,
                            .dumbToken = .STRING,
                        }
                    );
                }

                const content = formattedLine[pos..][0..1];
                if (resolveDelimToDumbTokenType(chr)) |tok| {
                    try dumbTokens.append(self.allocator, 
                        .{
                            .content = content,
                            .dumbToken = tok,
                        }
                    );
                    pos += 1;
                    continue;
                } else {
                    return DumbParseError.UnknownDelimiter;
                }
            }

            try acc.append(self.allocator, chr);
            pos += 1;
        }

        if (acc.items.len != 0) {
            const content = try acc.toOwnedSlice(self.allocator);
            try dumbTokens.append(self.allocator,
                .{
                    .content = content,
                    .dumbToken = .STRING,
                }
            );
        }

        return dumbTokens.toOwnedSlice(self.allocator);
    }

    fn isDelim(chr: u8) bool {
        return switch (chr) {
            '"', '\'', '\\',
            '-', '~', '*',
            '$', ' ', '&',
            '%', '#', '@'   => true,
            else            => false,
        };
    }

    fn resolveDelimToDumbTokenType(delim: u8) ?DumbTokenType {
        return switch (delim) {
            '"'         => .QOUTE,
            '\''        => .SINGLE_QOUTE,
            ' '         => .SPACE,
            '~', '-',
            '*', '$',
            '&', '%',
            '#', '@'    => .DELIMETER,
            else        => null,
        };
    }

};
