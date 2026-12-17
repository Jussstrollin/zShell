# zShell

A bash-like-feel command runner for Zig. Wraps `std.process.spawn` with the
part every language makes you hand-roll: quoting, `$VAR` expansion, `~`,
globbing (`*.zig`), and stdio control (`.inherit` / `.pipe` / `.ignore`).

Made for scripting: `sh("gum spin --title \"x\" -- sleep 1")` just works,
parens and spaces in args stay literal, and you get a real exit status back.

due to my laziness, its not a full featured shell, cuz who really needs piping?
you do? well I dont.

you may ask "why do i need to use your Logger library?" its because i made it and your
gonna have to follow it liek a good boy. (fr tho, im feeling lazy to remove it)

## Usage

```zig
const std = @import("std");
const zsh = @import("zshell");

pub fn main(init: std.process.Init) !void {
    const shell = try zsh.Shell.init(
        init.io,
        init.minimal.environ,
        std.Io.Dir.cwd(),
        init.arena,            // *ArenaAllocator — all sh() allocations die with it
        logger.handle(),       
    );
    defer shell.end();

    const res = try shell.sh("echo $HOME/*.zig", .{}, .{});
    // res.isSuccess()      -> exited with code 0
    // res.getSignal()      -> ?SIG if killed/stopped
    // res.stdout / .stderr -> caller-owned slices ([] when stream is .inherit)
}
```

`sh(fmt, args, options)` — options are `ShOptions{ .stdin, .stdout, .stderr }`
as `SpawnOptions.StdIo`. Defaults: stdin+stderr inherit (feels like a real
shell), stdout piped into the result.

## Not a shell

No builtins (`cd`, `export`, `command` don't exist — spawn needs real
binaries), no `&&`/`;`/`|` separators yet, no stdin piping. It's "run a
command line the way a human would type it", not a REPL.

## Layout

- `src/zshell.zig` — the library (`Shell`, `ShellResult`, `ShOptions`, private `Parser`)
- `src/main.zig` — demo of `Shell.sh`
