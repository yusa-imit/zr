# From make, just, Task or npm

`zr init` reads the file of another tool and writes a `zr.toml`:

```bash
zr init --from-npm     # the scripts of package.json
zr init --from-make    # Makefile
zr init --from-just    # justfile
zr init --from-task    # Taskfile.yml
```

The new file does what the old one did. Where zr has nothing for a part of a task, the task calls the other
tool, `cmd = "make docs"`, and a comment above it says why. So you can use zr at once and replace these
calls one by one, and until then the other tool has to stay. `zr init` lists them, and also what is not in
the new file at all. With `--dry-run` it prints the file and makes none.

| | What zr takes over | What still calls the other tool |
|---|---|---|
| npm | Each script. `prebuild` and `postbuild` run with `build`. Scripts that it calls first with `npm run`, `run-s` or `run-p` are `deps_serial` or `deps`. Programs of `node_modules/.bin` are found, also those of the workspace above | `npm run` in another place, or with options, and a script that uses `$npm_…` or `$INIT_CWD` |
| make | Each target with a name, and what it needs. `sources` and `generates`, if it is a file. Variables, `$@`, `$<`, `$^`, `$(shell …)`, `export`, and a text after `##` as `description` | Functions such as `$(wildcard …)`, `ifeq`, `::`, a variable for one target only, and a target that needs one from a rule with `%` |
| just | Each recipe with its parameters, comment, dependencies, aliases, `[private]` and `[confirm]`. Variables, also with a command between backticks | Functions, conditions, recipes that are a script (`#!`), `+names`, and dependencies with values |
| Task | Each task with `desc`, `cmds`, `deps`, `dir`, `env`, `vars`, `dotenv`, `sources`, `generates`, `aliases`, `internal`, `prompt`, `requires` and `ignore_error`. `{{.NAME}}`, `{{.NAME \| default "x"}}` and `{{.CLI_ARGS}}` | `status`, `preconditions`, `for`, `defer`, `platforms`, other functions, and calls of a task with `vars` |

Not in the new file are the rules with `%` of make, the files that another file includes, and tasks with
`*` in the name.

Five things differ:

- zr runs all commands with `sh`. A file that asks for another shell is named at the end.
- Each task runs once, also if several others call it.
- A variable in `env` of a Taskfile gives way to one of the environment. In zr the file wins.
- zr skips a task that has `sources` only if it has `generates` too, and Task also without.
- npm puts what stands after `--` at the end of the script. In zr the command says where,
  `cmd = "jest $ZR_ARGS"`.

[An example](../../examples/migration-from-make/README.md) goes from a `Makefile` to a `zr.toml` without make.

## The same in zr

| Elsewhere | In `zr.toml` |
|---|---|
| A target without a file, `.PHONY` | Every task |
| `$(MAKE) other`, `task: other` | `deps`, or `deps_serial` for one after the other |
| A target that is newer than its files | `sources` and `generates`, see [when it runs](configuration.md#when-it-runs) |
| `make -j4` | Tasks run side by side without an option, and `zr run --jobs=4` limits them |
| `VAR = value` in a Makefile, `vars` in Task | `[vars]`, and `{{VAR}}` in a command, see [values that change](configuration.md#values-that-change) |
| The parameters of a recipe in just | `params`, and `zr run greet name=you` |
| `include` | `include`, see [other files](configuration.md#other-files) |
| `run-p` and `run-s` | `deps` and `deps_serial` |
| `lerna run build` | `zr workspace run build`, see [workspaces](configuration.md#workspaces) |

```toml
[vars]
cc = "gcc"

[tasks.objects]
cmd = "mkdir -p build && cd build && {{cc}} -c ../src/*.c"
sources = ["src/**/*.c"]
generates = ["build/main.o"]

[tasks.build]
cmd = "{{cc}} build/*.o -o app"
deps = ["objects"]
```
