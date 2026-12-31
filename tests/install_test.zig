//! `zr completion --install`: puts the script into the settings of a shell, in the home folder.

const io = @import("std").testing.io;
const Folder = @import("folder.zig").Folder;

test "a home without settings" {
    var folder: Folder = try .init(&.{
        .{ "x", "" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{
            .args = &.{ "completion", "--install", "bash" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .stdout = "Installed bash completion to ~/.bashrc\n",
        },
        .{
            .args = &.{ "completion", "--install", "zsh" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .stdout = "Installed zsh completion to ~/.zshrc\n",
        },
        .{
            .args = &.{ "completion", "--install", "fish" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .stdout = "Installed fish completion to ~/.config/fish/completions/zr.fish\n",
        },
        .{
            .args = &.{ "completion", "--install", "powershell" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .code = 1,
            .stderr =
            \\✗ completion --install: only for bash, zsh and fish
            \\
            \\  Hint: zr completion powershell >> $PROFILE
            \\
            ,
        },
        .{
            .args = &.{ "completion", "--install", "tcsh" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .code = 1,
            .stderr =
            \\✗ completion: unknown shell 'tcsh'
            \\
            \\  Hint: bash, zsh, fish or powershell
            \\
            ,
        },
        .{
            .args = &.{ "completion", "--install" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .code = 1,
            .stderr =
            \\✗ completion: missing shell
            \\
            \\  Hint: zr completion --help
            \\
            ,
        },
        .{
            .args = &.{ "completion", "--install", "bash" },
            .env = &.{.{ "HOME", "/none/there" }},
            .code = 1,
            .stderr = "✗ completion --install: /none/there: FileNotFound\n",
        },
        .{
            .args = &.{ "completion", "--install", "bash" },
            .env = &.{},
            .code = 1,
            .stderr = "✗ completion --install: there is no home folder, because HOME is not set\n",
        },
    });
    try folder.expectFile(".bashrc", "eval \"$(zr completion bash)\"\n");
    try folder.expectFile(".zshrc", "eval \"$(zr completion zsh)\"\n");
    try folder.tmp.dir.access(io, ".config/fish/completions/zr.fish", .{});
}

test "what stands in the settings stays" {
    var folder: Folder = try .init(&.{
        .{ ".bashrc", "export EDITOR=vim\n" },
    });
    defer folder.deinit();
    try folder.expectAll(&.{
        .{
            .args = &.{ "completion", "--install", "bash" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .stdout = "Installed bash completion to ~/.bashrc\n",
        },
        .{
            .args = &.{ "completion", "--install", "bash" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .stdout = "Already installed bash completion to ~/.bashrc\n",
        },
    });
    try folder.expectFile(".bashrc", "export EDITOR=vim\neval \"$(zr completion bash)\"\n");
}

// Longer than what zr 1.114.0 read of the file, and without a line feed at the end.
test "a long file" {
    var folder: Folder = try .init(&.{
        .{ "x", "" },
    });
    defer folder.deinit();
    const long: [70 * 1024]u8 = @splat('#');
    try folder.write(".zshrc", &long);
    try folder.expectAll(&.{
        .{
            .args = &.{ "completion", "--install", "zsh" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .stdout = "Installed zsh completion to ~/.zshrc\n",
        },
        .{
            .args = &.{ "completion", "--install", "zsh" },
            .env = &.{.{ "HOME", "FOLDER" }},
            .stdout = "Already installed zsh completion to ~/.zshrc\n",
        },
    });
    try folder.expectFile(".zshrc", long ++ "\neval \"$(zr completion zsh)\"\n");
}
