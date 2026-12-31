# zr

A task runner in one small program: name the commands of a project in `zr.toml`, and `zr` runs them
in the order they depend on each other, side by side where it can. It does the same across several Git
repositories. Written in Zig, for Linux, macOS and Windows.

[![CI](https://github.com/yusa-imit/zr/actions/workflows/ci.yml/badge.svg)](https://github.com/yusa-imit/zr/actions)

## Start

```toml
# zr.toml
[tasks.build]
cmd = "zig build"
description = "Build it"

[tasks.test]
cmd = "zig build test"
deps = ["build"]

[tasks.check]
cmd = "echo all good"
deps = ["test", "lint"]

[tasks.lint]
cmd = "zig fmt --check src"
```

```bash
zr run check          # build, then test, with lint next to them, then check
zr -n run check       # only show what would run
zr list               # the tasks and what they are for
zr graph              # what needs what
zr watch test src     # run again when a file changes
zr history            # what ran, and how long it took
```

`zr init` writes a first `zr.toml`. It can also read a Makefile, a justfile, a `Taskfile.yml` or the
scripts of a `package.json` (`zr init --from-make`, `--from-just`, `--from-task`, `--from-npm`).

## More than one step

```toml
[workflows.release]
description = "Test, then publish"

[[workflows.release.stages]]
name = "test"
tasks = ["check"]
fail_fast = true

[[workflows.release.stages]]
name = "publish"
tasks = ["upload"]
```

`zr workflow release` runs the stages one after another.

A task can also have `env`, `cwd`, `timeout`, `retry`, `condition`, `matrix`, `cache` and more. The
[guide to the configuration](docs/guides/configuration.md) has all of them.

## More than one repository

```toml
# zr-repos.toml
[repos.api]
url = "https://github.com/org/api.git"
path = "../api"
branch = "main"

[repos.web]
url = "https://github.com/org/web.git"
path = "../web"

[deps]
web = ["api"]
```

```bash
zr repo sync --clone-missing   # fetch the repositories that are not there yet
zr repo status                 # what is changed where
zr repo run test               # run one task in each of them
```

## Install

Version 1.114.0 is the newest release. It holds more commands than the source here, see below.

```bash
curl -fsSL https://raw.githubusercontent.com/yusa-imit/zr/main/install.sh | sh
```

```powershell
irm https://raw.githubusercontent.com/yusa-imit/zr/main/install.ps1 | iex
```

From source, with Zig 0.17.1: `zig build -Doptimize=small`, then `zig-out/bin/zr`.

## What is being removed

zr tried to be a task runner, a manager of toolchains, a build system for monorepos and a server for
editors at once. Only the first worked from end to end, so the rest goes, see
[ADR 0001](docs/adr/0001-zr-runs-tasks.md). Everything stays in the tag `v1.114.0`. Still to go:

- plugins and their registry
- `analytics`, `publish`, `version --bump`, `codeowners`, `conformance`, `lint`, `context`, `bench`,
  `ci`, `template`, `schedule`, `monitor`, `artifacts`, `secrets`, `estimate`
- the full-screen views: `interactive`, `live`, `interactive-run`, `add`, `edit`
- toolchains: `tools`, `deps`, `setup`, `doctor`, the `[tools]` section
- the remote cache, tasks on other machines, resource limits and checkpoints

## Work on it

```bash
zig build test               # unit tests and the lint
zig build integration-test   # runs the built program
```
