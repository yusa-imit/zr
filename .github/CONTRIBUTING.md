# How to contribute to zr

zr runs tasks, in one repository or in several, and nothing else: [ADR 0001](../docs/adr/0001-zr-runs-tasks.md)
says what was taken out and why. For something larger than a fix, open an
[issue](https://github.com/yusa-imit/zr/issues) first and say what you want to do with it.

## Build and test

You need Git and [Zig 0.17.1](https://ziglang.org/download/).

```bash
git clone https://github.com/yusa-imit/zr.git && cd zr
zig build                                    # zig-out/bin/zr
zig build test                               # unit tests and the lint
zig build integration-test                   # runs the built program
zig build integration-test -Dtest-filter=retry   # only the tests with "retry" in their name
```

## Where things are

| Folder | What is in it |
|---|---|
| `src/cli` | one file for each command; `options.zig` reads the options of all of them |
| `src/config` | reads `zr.toml`, with the TOML reader of [sigil](https://github.com/yusa-imit/sigil) |
| `src/exec` | runs tasks: order, conditions, variables, output, results that are kept |
| `src/graph` | the graph of dependencies |
| `src/history` | what ran when, and how long it took |
| `src/lang` | what `zr init` finds in a folder of a known language |
| `src/migrate` | turns a Makefile, justfile or Taskfile into a `zr.toml` |
| `src/multirepo` | commands for several repositories |
| `src/output` | colors and progress, with [sailor](https://github.com/yusa-imit/sailor) |
| `src/watch` | finds changed files |
| `src/util` | processes, files, the home folder: everything that differs between systems |
| `tests` | tests that run the built program, all named in `tests/integration.zig` |
| `examples` | projects with a `zr.toml`, which the tests load |

## Rules for a change

- **A test first.** For a bug, a test that fails without the fix. Unit tests stand at the end of the
  file that they test. Tests of a command run the program:

  ```zig
  test "run: a simple task" {
      const allocator = std.testing.allocator;
      var tmp = std.testing.tmpDir(.{});
      defer tmp.cleanup();
      const config = try helpers.writeTmpConfig(allocator, tmp.dir, helpers.HELLO_TOML);
      defer allocator.free(config);

      var result = try helpers.runZr(allocator, &.{ "--config", config, "run", "hello" }, null);
      defer result.deinit();
      try std.testing.expectEqual(@as(u8, 0), result.exit_code);
      try std.testing.expect(std.mem.find(u8, result.stdout, "hello") != null);
  }
  ```

- **The lint.** `zig build test` checks that functions have at most 70 lines and lines at most 100
  columns, that nothing prints with `std.debug.print`, and that each `catch unreachable` has a
  comment `// proof:`. What was there before stands in `tidy_baseline.txt`, which only gets shorter.
- **Windows.** CI builds zr for Linux, macOS and Windows, each for x86-64 and ARM. What differs
  between them belongs into `src/util`.
- **The documents.** The tests load every `zr.toml` in the [guides](../docs/README.md) and ask zr
  whether it knows each command and option there, so a change of a setting or a command changes its
  guide too. `CHANGELOG.md` gets a line under `Unreleased`.
- **One change, one pull request.** Name the branch `feat/…`, `fix/…`, `docs/…` or the like. Say in
  the text what zr did before, what it does now, and how you checked it. Every check of CI has to
  pass.

## Conduct

- Be respectful, assume good faith, and give feedback that helps.
- Harassment, discrimination, personal attacks, trolling and publishing private information are not
  accepted.
- Report a violation to the maintainers.

## License

By contributing to zr, you agree that your contributions will be licensed under the MIT License.
