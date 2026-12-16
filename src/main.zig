const std = @import("std");

fn exitCode(t: std.process.Child.Term) u8 {
    return switch (t) {
        .exited => |code| code,
        else => 255,
    };
}

const lgr = @import("logger").Logger;
const zsh = @import("zshell");

pub fn main(init: std.process.Init) !void {
    const arena_alloctr = init.arena.allocator();

    const logger = try lgr.init(
        init.io,
        init.minimal.environ,
        std.Io.Dir.cwd(),
        "logout.log",
        .Overwrite,
        .{},
    );
    errdefer logger.end() catch {};

    try logger.Log(" < zShell Demo : Shell.sh > ", .{}, .Log);
    try logger.Log("    -> sh(\"...\") runs the full pipeline + spawn. term carries the exit code", .{}, .Log);

    const shell = try zsh.Shell.init(
        init.io,
        init.minimal.environ,
        std.Io.Dir.cwd(),
        arena_alloctr,
        logger.handle(),
    );
    defer shell.end();
    const sh = shell.handle();

    const r1 = try sh.sh("echo $HOME", .{}, .{});
    try logger.Log("    -> sh [echo $HOME]        => code={d} stdout=[{s}]", .{ exitCode(r1.term), r1.stdout }, .Log);

    const r2 = try sh.sh("echo hello(test)", .{}, .{});
    try logger.Log("    -> sh [echo hello(test)] => code={d} stdout=[{s}]", .{ exitCode(r2.term), r2.stdout }, .Log);

    const r3 = try sh.sh("echo *.zig", .{}, .{});
    try logger.Log("    -> sh [echo *.zig]       => code={d} stdout=[{s}]", .{ exitCode(r3.term), r3.stdout }, .Log);

    try logger.Log("    -> stderr inherits to terminal by default; .stderr = .pipe captures it", .{}, .Log);
    const r4 = try sh.sh("ls nonexistent_dir_xyz", .{}, .{ .stderr = .pipe });
    try logger.Log("    -> sh [ls bad_dir]       => code={d} stdout=[{s}] stderr=[{s}]", .{ exitCode(r4.term), r4.stdout, r4.stderr }, .Log);

    try logger.Log("    -> .stdout = .inherit lets the child write straight to the terminal", .{}, .Log);
    _ = try sh.sh("echo visible-on-terminal", .{}, .{ .stdout = .inherit });

    try logger.end();
}
