# From make to zr

A small C program with a `Makefile`, and the `zr.toml` that takes its place.

## 1. What zr writes

`zr init --from-make` reads the `Makefile` and writes a `zr.toml`. With `--dry-run` it only shows what
would be in it:

```toml
# Made from Makefile by `zr init`
# Docs: https://github.com/yusa-imit/zr

[tasks.all]
deps = ["test"]

# It uses $(SOURCES:src/%.c=build/%.o).
[tasks.hello]
description = "Links the program"
cmd = "make hello"

[tasks.test]
description = "Looks at what the program says"
deps = ["hello"]
cmd = "./hello you | grep -q 'Hello, you!'"

[tasks.install]
deps = ["test"]
cmd = '''
install -d ${DESTDIR}/usr/local/bin &&
install hello ${DESTDIR}/usr/local/bin
'''

[tasks.clean]
cmd = "rm -rf build hello"
```

and what is left to do:

```text
5 tasks from Makefile.

These call make, because zr can't do them itself:
  hello    It uses $(SOURCES:src/%.c=build/%.o).

Not taken over:
  the rule "build/%.o: src/%.c src/greet.h", which stands for many files
```

Every task works at this point: `zr run test` builds the program with make, and then runs it with zr.

## 2. What you write yourself

zr has no rules with `%` and no functions such as `$(wildcard …)`. A shell and `sources` do the same here,
so two tasks replace the call of make:

```toml
[tasks.objects]
cmd = "mkdir -p build && cd build && cc -Wall -Wextra -O2 -c ../src/*.c"
sources = ["src/*.c", "src/*.h"]
generates = ["build/main.o", "build/greet.o"]

[tasks.hello]
description = "Links the program"
deps = ["objects"]
sources = ["build/*.o"]
generates = ["hello"]
cmd = "cc build/*.o -o hello"
```

One difference is left: make compiles only the files that changed, and this task all of them if one did. For
a large program, keep the call of make, or let zr call a build system such as ninja.

The [`zr.toml`](zr.toml) here is the result. It has the compiler in `[vars]` in addition, so that
`CC=clang zr run hello` works as it does with make.

## 3. Try it

```bash
zr run test       # builds the program and runs it
zr run test       # builds nothing the second time
zr run clean
```

[The guide](../../docs/guides/migration.md) says what zr takes over from make, just, Task and npm.
