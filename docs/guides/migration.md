# From make, just, Task or npm

`zr init` reads the file of another tool and writes a `zr.toml`:

```bash
zr init --from-npm     # the scripts of package.json
zr init --from-make    # Makefile
zr init --from-just    # justfile
zr init --from-task    # Taskfile.yml
```

With `--dry-run` it only prints what it would write. It says at the end what it could not take over, and
`zr validate` finds tasks that are missing. Look at every task before you use it: zr reads the common part
of these files and not all of them.

| | What becomes a task | What you have to add |
|---|---|---|
| npm | Each script. `prebuild` runs before `build`, and scripts that it calls with `npm run` become `deps` | `npm run compile` in a command runs what stands in `deps` already, so write the command itself there |
| make | Each target, with what it needs in `deps` | Variables such as `$(CC)`, automatic ones such as `$<`, and rules with `%` |
| just | Each recipe, with what it needs in `deps` | Variables, and the parameters of a recipe |
| Task | Each task with its description and commands | `deps`, `dir`, `env`, variables and includes |

## The same in zr

| Elsewhere | In `zr.toml` |
|---|---|
| A target without a file, `.PHONY` | Every task |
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
