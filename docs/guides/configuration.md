# Settings

zr reads the `zr.toml` of the folder where it starts or of the nearest one above, or the file that
`--config` names. It works in the folder of that file, so every path in it counts from there. The file
is [TOML 1.0](https://toml.io/en/v1.0.0). Whatever zr does not know in it is an error with its place:

```text
error: zr.toml:3:1: tasks.test: unknown field "timeuot"
```

`zr validate` reads the file, looks for tasks that do not exist and for circles, and runs nothing.
The tests of zr read every example on this page.

- [Tasks](#tasks): [what runs before](#what-runs-before), [environment](#environment),
  [when it runs](#when-it-runs), [cache](#cache), [time and retries](#time-and-retries), [output](#output),
  [hooks](#hooks), [questions](#questions), [watch](#watch)
- [Values that change](#values-that-change): variables, parameters, matrix
- [Less to repeat](#less-to-repeat): groups, mixins, templates, other files
- [Profiles](#profiles)
- [Workflows](#workflows)
- [Workspaces](#workspaces)
- [Several repositories](#several-repositories)
- [Settings of a project](#settings-of-a-project)
- [Expressions](#expressions)

## Tasks

A task is a table with a command for the shell.

```toml
[tasks.build]
description = "Build the program"
cmd = "zig build"

[tasks.test]
cmd = "zig build test"
deps = ["build"]
cwd = "server"
tags = ["ci"]
```

| Setting | What it is |
|---|---|
| `cmd` | The command. `sh -c` runs it, and `cmd.exe /C` on Windows. A task without one only stands for its dependencies |
| `cwd` | The folder where it runs. Otherwise it is the one of `zr.toml` |
| `description` | A text, or a table with `short` and `long`. `zr list` shows the short one |
| `aliases` | Other names for `zr run` |
| `tags` | Words for `zr list --tags` and `zr run --tag` |
| `internal` | `true` leaves the task out of `zr list`, unless you ask with `--all` |
| `examples`, `see_also`, `outputs` | For `zr help` and `zr man`: commands to show, other tasks, and a table that says which files it makes |

A name with a dot, a colon or a space needs quotes: `[tasks."build:prod"]`. Without quotes,
`[tasks.build.prod]` is the task `build.prod`, see [groups](#groups).

### What runs before

```toml
[tasks.release]
cmd = "./release.sh"
deps = ["lint", "test"]
deps_serial = ["backup", "migrate"]
deps_optional = ["sign"]
deps_if = [{ task = "notes", condition = "env.CI == 'true'" }]
```

| Setting | What it is |
|---|---|
| `deps` | Tasks that run first, at the same time |
| `deps_serial` | Tasks that run first, one after another |
| `deps_optional` | As `deps`, and nothing happens if there is no such task |
| `deps_if` | As `deps`, if the [expression](#expressions) in `condition` is true |

Each task runs once, however many need it.

### Environment

```toml
[tasks.server]
cmd = "node server.js"
env = { PORT = 3000, NODE_ENV = "development" }
env_file = [".env.shared", ".env.local"]
required_env = ["DATABASE_URL"]
secrets = ["API_KEY"]
```

| Setting | What it is |
|---|---|
| `env` | Variables for the command |
| `env_file` | A [file with variables](#files-with-variables), or several. The later one wins |
| `required_env` | The task fails before it starts if one of these is not set |
| `secrets` | As `required_env`, and their values are `***` in all that zr shows or keeps of the output |
| `redact` | The values of these are `***` too, but they need not be set |

If a variable is in several places, the first of these wins: `zr run --env`, `--env-file`, the `env` of the
[profile](#profiles) that counts, the one of the task, `env_file`, the file `.env` beside `zr.toml`,
the one of the [workspace](#workspaces), and the environment of zr. `load_dotenv = false` on top of the
file leaves `.env` out. `zr env --task server` shows what a task gets, and from where.

A value can name another variable:

```toml
[tasks.lint]
cmd = "eslint ."
env_file = ".env.lint"
env = { PATH = "node_modules/.bin:${PATH}", REPORT = "http://${LINT_HOST}/report" }
```

`${NAME}` is the value that the task gets for `NAME`, or nothing if it gets none. In the value of the
same variable it is the one that the task would get otherwise, so `PATH` keeps what it has, and what a
mixin puts in front. A backslash before the `$` keeps the text. In `cwd` it can name what is in `env`, in
`.env` and in the environment of zr.

In `PATH`, a folder such as `node_modules/.bin` counts from the one in which the task starts, also after a
`cd` in the command.

In a file of `env_file` or `--env-file`, `$NAME` does the same, `$$` is a `$`, and the text stays if there
is no such variable. What `--env-file` gives is the same for all tasks, so its values can only name others
of this file, those of `--env` and the environment of zr.
In `cmd` zr changes nothing: the shell puts the values in, also those of variables that the command sets
itself.

#### Files with variables

`.env`, the files of `env_file` and the one of `zr run --env-file` have the same form:

```sh
# A comment
PORT=3000
export NAME=two words   # a space before the # makes it a comment
PASSWORD=ab#c
MESSAGE="two\nlines"
PATTERN='\d+ # no comment'
```

In double quotes, `\n`, `\r`, `\t`, `\"` and `\\` have their usual meaning. In single quotes and without
quotes they are only text. `${NAME}` is replaced with any quotes.

### When it runs

```toml
[tasks.deploy]
cmd = "./deploy.sh"
condition = "git.branch == 'main'"

[tasks.format]
cmd = "prettier --write ."
skip_if = "env.CI == 'true'"

[tasks.bundle]
cmd = "npm run build"
sources = ["src/**/*.ts", "package.json"]
generates = ["dist/app.js"]
```

| Setting | What it is |
|---|---|
| `condition` | The task is skipped if this [expression](#expressions) is false |
| `skip_if` | The task is skipped if this expression is true |
| `sources`, `generates` | The task is skipped if all files that it makes exist and are newer than the sources |
| `priority` | Among tasks that could start now, the one with the higher number does. 0 if there is none |
| `max_concurrent` | How many of this task may run at once, for example from a matrix |
| `concurrency_group` | The task counts for the limit of a group |

In a pattern `*` stands for a part of a name and `**` for any number of folders. A folder means all files
in it. `zr run --force` runs what would be skipped because of `sources`. A task also runs if one that it
needs had something to do.

`zr run --dry-run` names the tasks that would be skipped, and why. In `zr list --status`, `✓` is for those
that are up to date, `✗` for those that are not, and `?` for those that don't say what they make.

```toml
[concurrency_groups.gpu]
max_workers = 2

[tasks.train]
cmd = "python train.py"
concurrency_group = "gpu"
```

### Cache

```toml
[tasks.lint]
cmd = "eslint . --format json --output-file lint.json"
sources = ["src", ".eslintrc.json"]
generates = ["lint.json"]
cache = true
```

With `cache = true`, zr keeps what the task printed and the files of `generates`. If the command, its
parameters and variables, the contents of `sources` and what the tasks before it make are as they were
once, the result comes back and the command does not run. So a branch that you go back to needs no new
run. Without `sources` nothing is kept.

zr keeps the last ten results of a task in `.zr/cache`. `zr cache clear lint` deletes those of one task,
and `zr cache clear` all.

```toml
[cache]
enabled = false
```

This turns the cache off for the whole project.

### Time and retries

```toml
[tasks.fetch]
cmd = "curl -f https://example.com/data"
timeout = "30s"

[tasks.fetch.retry]
max = 5
delay = "1s"
backoff = "exponential"
max_backoff = "20s"
jitter = true
on_codes = [22, 28]
on_patterns = ["timed out"]
```

| Setting | What it is |
|---|---|
| `timeout` | The command is stopped after this time, with all that it has started, and has failed with the exit code 124. Times are texts such as `"500ms"`, `"30s"`, `"5m"` and `"2h"` |
| `allow_failure` | `true` goes on with the tasks after it even if it fails |
| `retry.max` | How many times to try again |
| `retry.delay` | How long to wait before that |
| `retry.backoff` | `"exponential"` doubles the wait each time |
| `retry.backoff_multiplier` | Multiplies it by another number, such as `1.5` |
| `retry.max_backoff` | The longest wait. Without it a wait gets no longer than a minute, or than `delay` |
| `retry.jitter` | `true` makes each wait up to a quarter longer or shorter |
| `retry.on_codes` | Try again only after these exit codes |
| `retry.on_patterns` | Try again only if one of these texts is in the output |

Each time can be a number of milliseconds instead, with another name: `timeout_ms`, `delay_ms`,
`max_backoff_ms`.

### Output

| Setting | What it is |
|---|---|
| `silent` | `true` shows the output only if the task fails |
| `output_if` | The output is shown only if this [expression](#expressions) is true |
| `output_file` | The output goes to this file, counted from the folder of `zr.toml`, and is not shown |
| `output_mode` | `"buffer"` is the same as `silent`, `"discard"` never shows the output, and `"stream"` is what `output_file` does anyway |
| `share_output` | `true` lets later tasks have it, see below |
| `notify` | `true` shows a notification of the system when the task is done, with `notify-send` on Linux and `osascript` on macOS. There is none on Windows |
| `notify_on` | `"success"`, `"failure"` or `"always"` |
| `notify_title` | The title of that notification |

```toml
[tasks.version]
cmd = "git describe --tags"
share_output = true

[tasks.image]
cmd = "docker build -t app:{{output.version}} ."
deps = ["version"]
```

A command finds the same text in the variable `ZR_OUTPUT_VERSION`. In the name of a variable, `_` stands
for all but letters and digits.

### Hooks

Commands for certain moments of a task.

```toml
[tasks.deploy]
cmd = "./deploy.sh"

[[tasks.deploy.hooks]]
point = "before"
cmd = "./check-access.sh"
failure_strategy = "abort_task"

[[tasks.deploy.hooks]]
point = "failure"
cmd = "./roll-back.sh"
working_dir = "ops"
env = { REASON = "deploy" }
```

`point` is `before`, `after`, `success`, `failure` or `timeout`. `after` is for every end of the task, and
comes first. After a `timeout` the ones for `timeout` run and then the ones for `failure`.

With [retries](#time-and-retries) they run before the first try and after the last one. A hook runs in the
folder of the project, or in `working_dir`. It has the variables of the task and those of its own `env`, and
`{{name}}` works as in `cmd`. In addition it gets `ZR_TASK_NAME` and, once the task has ended, `ZR_EXIT_CODE`,
`ZR_DURATION_MS` and, after a failure, `ZR_ERROR_MESSAGE`. The secrets of the task are hidden in what it
prints. A hook for `before` may write an `env_file` of the task.

If a hook fails, zr says so and the task goes on. With `failure_strategy = "abort_task"` a hook for `before`
ends the task instead.

### Questions

```toml
[tasks.drop]
cmd = "dropdb app"
confirm = "Really delete the database?"
confirm_if = "env.STAGE == 'production'"

[tasks.tag]
cmd = "git tag {{version}}"
input_prompt = [{ name = "version", prompt = "Which version?", default = "patch" }]
```

`confirm` is `true` or a question of your own, and `confirm_if` asks it only sometimes. `zr run --yes`
answers yes, and `--non-interactive` leaves the task out. Without a yes, the tasks that need this one are
left out too.

An `input_prompt` has a `name`, and may have `prompt`, `default`, `description`, `choices`, a `type`
(`"string"`, `"number"`, `"bool"`) and `secret = true`. `--input version=1.2.0` answers it beforehand, and
with `--non-interactive` the default counts.

### Watch

`zr watch TASK` runs a task again whenever a file of the project changes.

```toml
[tasks.test]
cmd = "zig build test"

[tasks.test.watch]
debounce = "200ms"
patterns = ["**/*.zig"]
exclude_patterns = ["zig-out/**"]
```

`debounce` is how long nothing may change before the task runs, 300 ms if there is none. `patterns` names
the files that count, and `exclude_patterns` those that do not. Both work as in `sources`, from the folder of
the task. Hidden folders, `node_modules`, `zig-out` and what git ignores never count, except for a folder or
file that a pattern names: with `patterns = ["dist/*.js"]` the files in `dist` count although git ignores
them. `zr.toml` always counts.

What the task writes is no reason to run it again: the files in `generates`, new ones, and those with the
same content as after the run before. One that is there before zr starts and is another one after each run is
better in `generates` or `exclude_patterns`. Without that, zr runs the task three times and then says that it
looks at the file no more. Whatever else changes during a run starts the next one.

A server does not end by itself, so a change has to end it: `restart = true`, or `zr watch --restart dev`.

```toml
[tasks.dev]
cmd = "node src/server.js"
watch = { patterns = ["src/**"], restart = true }
```

zr ends the task with all that it has started, by the signal `TERM`, kills what is still there after five
seconds, and starts it again. The tasks that it needs run again too, or are up to date. The run that has ended
is no failure: it is not in `zr history`, and of the tasks in `[settings]` only those of `after_all` run. While
such a task runs zr does not know who writes a file, so each one that counts starts it again. What the task
writes itself belongs in `generates` or `exclude_patterns`, unless git ignores it.

## Values that change

`{{name}}` in `cmd`, `cwd` and `env` stands for a value. It comes from the parameters of the task, or
else from `[vars]`.

```toml
[vars]
out = "dist"
commit = { cmd = "git rev-parse --short HEAD" }

[tasks.build]
cmd = "npm run build -- --out {{out}}"
env = { COMMIT = "{{commit}}" }

[tasks.greet]
cmd = "echo Hello {{name}}"
params = [{ name = "name", default = "world", description = "Whom to greet" }]
```

- A variable with `cmd` has what that command prints. If it fails the variable is empty, or with
  `on_error = "fail"` the file is wrong.
- A parameter has a `name`, and may have a `default`, a `description` and a `type` (`"string"`,
  `"number"`, `"bool"`). Without a default it has to be given: `zr run greet name=you`, or
  `--param name=you`.
- What a task needs gets the values of the task too. A dependency of several tasks runs once, or once
  for each value that they have for its parameters.
- What comes after `--` is in the variable `ZR_ARGS`. With `cmd = "jest $ZR_ARGS"`, `zr run test -- --watch`
  runs `jest --watch`. A word with a space in it, or another character that a shell knows, has quotes
  around it, and `eval "jest $ZR_ARGS"` takes them away.

### Matrix

A task for each combination of values:

```toml
[tasks.test]
cmd = "cargo test --target ${matrix.arch} --features ${matrix.features}"

[tasks.test.matrix]
arch = ["x86_64", "aarch64"]
features = ["default", "full"]
exclude = [{ arch = "aarch64", features = "full" }]
```

This makes `test:arch=x86_64:features=default` and two more. `zr run test` runs them all.
`{{matrix.arch}}` is the same as `${matrix.arch}`.

## Less to repeat

### Groups

`[tasks.db]` without a command gives its `env`, `cwd` and `timeout` to all tasks below it.

```toml
[tasks.db]
cwd = "database"
env = { PGHOST = "localhost" }

[tasks.db.migrate]
cmd = "./migrate.sh"

[tasks.db.seed]
cmd = "./seed.sh"
deps = ["db.migrate"]
```

### Mixins

Settings that several tasks take. A task can have more than one, and a mixin can have mixins itself.

```toml
[mixins.docker]
env = { DOCKER_BUILDKIT = 1 }
deps = ["login"]
tags = ["docker"]

[mixins.patient]
timeout = "10m"
retry = { max = 3, delay = "5s" }

[tasks.push]
cmd = "docker push app"
mixins = ["docker", "patient"]
```

A mixin can have `env`, `cmd`, `cwd`, `description`, `deps`, `deps_serial`, `deps_optional`, `deps_if`,
`tags`, `timeout`, `retry`, `hooks` and `mixins`. If two mixins say the same the later one counts, and what
the task says itself comes before both. Lists and `env` are put together.

### Templates

A task with gaps. `params` names them, and each task fills them in.

```toml
[templates.service]
params = ["name", "port"]
cmd = "docker run -p ${port}:${port} ${name}"
env = { SERVICE = "${name}" }

[tasks.api]
template = "service"
params = { name = "api", port = 3000 }
```

### Other files

```toml
include = ["ci/tasks.toml", "docker/tasks.toml"]
```

All that is in these files is there too, and each file can use the templates and mixins of the others. If
something is in several, the one of the file that includes counts. Paths in all of them count from the
folder of `zr.toml`.

## Profiles

Another environment, with `zr run build --profile production` or `ZR_PROFILE=production`.

```toml
[vars]
host = "localhost"

[tasks.deploy]
cmd = "./deploy.sh {{host}}"

[profiles.production]
description = "The real thing"
env = { NODE_ENV = "production" }
vars = { host = "example.com" }

[profiles.production.tasks.deploy]
cmd = "./deploy.sh --careful {{host}}"
```

A profile gives `env` and `vars` to all tasks, and can give a task another `cmd`, `cwd` and `env`.

## Workflows

Steps, one after another, with `zr workflow release`. The tasks of a stage run at the same time.

```toml
[workflows.release]
description = "Test, build and publish"
retry_budget = 5

[[workflows.release.stages]]
name = "check"
tasks = ["lint", "test"]
fail_fast = true

[[workflows.release.stages]]
name = "publish"
tasks = [{ name = "upload", params = { target = "store" } }]
condition = "git.branch == 'main'"
approval = true
on_failure = "tell-everyone"
```

| Setting of a stage | What it is |
|---|---|
| `tasks` | Names, or tables with a `name` and the `params` for it |
| `name` | `stage-1` and so on if there is none |
| `parallel` | `false` runs the tasks one after another, in the order of `tasks` |
| `fail_fast` | `true` ends the workflow if the stage fails. Otherwise the next stage runs |
| `condition` | The stage is skipped if this [expression](#expressions) is false. A stage that was skipped has not succeeded |
| `approval` | `true` asks before the stage runs. Without an answer it is skipped |
| `on_failure` | A task that runs if the stage fails |

`retry_budget` is how many retries all tasks of the workflow have together, in all stages. The
`params` are for that task and for what it needs, so two tasks of a stage can have different values for
one name. They run one after another then.

Tasks ask their [questions](#questions) in a workflow too, before their stage starts, and an answer
counts for all stages. `zr workflow release --yes` says yes to them and to `approval`, and with
`--non-interactive` whatever needs a yes is left out.

A workflow can have a `matrix` as a [task](#matrix) can. Its stages run once for each combination, one
combination after another. A task has the values as `${matrix.NAME}` and in the variables `MATRIX_NAME`.

## Workspaces

Several projects in one repository, each with a `zr.toml` of its own. The one on top names them:

```toml
[workspace]
members = ["packages/*", "apps/*"]
ignore = ["packages/old"]

[workspace.shared_tasks.lint]
cmd = "eslint ."
```

Each member has the shared tasks, unless it has one with the same name, and can use the templates and
mixins of the one on top. A member can say which others it needs:

```toml
[workspace]
dependencies = ["packages/core"]

[tasks.build]
cmd = "npm run build"
```

`zr workspace run build` runs a task in all members that have it, each in its own folder, and first in
those that others need. `zr affected build --base origin/main` does so only in those that have changed since, and `--include-dependents` adds
those that need them. A task asks its [questions](#questions) in each member. An answer to an
`input_prompt` counts for all of them.

## Several repositories

`zr-repos.toml` names repositories that belong together. `zr repo sync` updates them, and with
`--clone-missing` it gets those that are not there. `zr repo status` shows what is changed in them,
`zr repo graph` which needs which, and `zr repo run TASK` runs a task in each that has it, those that
others need first. Paths count from the folder of `zr-repos.toml`.

```toml
[workspace]
name = "shop"

[repos.core]
url = "https://github.com/example/core.git"
path = "../core"

[repos.web]
url = "https://github.com/example/web.git"
path = "../web"
branch = "develop"
tags = ["frontend"]

[deps]
web = ["core"]
```

## Settings of a project

```toml
[settings]
default_profile = "dev"
jobs = 4
default_timeout = 600
before_all = ["check-tools"]
on_success = ["celebrate"]
on_error = ["collect-logs"]
after_all = ["clean-up"]

[profiles.dev]
env = { DEBUG = "1" }
```

| Setting | What it is |
|---|---|
| `default_profile` | The profile if neither `--profile` nor `ZR_PROFILE` names one |
| `jobs` | How many tasks run at once if there is no `--jobs`. As many as the machine has processors otherwise |
| `default_timeout` | The time in seconds for tasks without a `timeout` |
| `before_all` | Tasks that run before all others with `zr run`. If one fails or gets no yes, nothing else runs |
| `on_success`, `on_error` | Tasks that run afterwards, if all went well or if something failed |
| `after_all` | Tasks that run at the end in any case |

## Expressions

For `condition`, `skip_if`, `output_if`, `confirm_if` and `deps_if`, and for the `condition` of a stage.

| Expression | True if |
|---|---|
| `env.NAME` | the variable is set and not empty |
| `params.NAME` | the parameter has a value that is neither empty nor `false` |
| `{{NAME}}` | the same for a parameter, an answer to a question or a variable of `[vars]` |
| `platform == 'linux'`, `arch == 'x86_64'` | zr runs on this system. The others are `'darwin'` and `'windows'`, and `'aarch64'` |
| `platform.is_linux`, `platform.is_macos`, `platform.is_windows` | the same |
| `arch.is_x86_64`, `arch.is_aarch64` | the same |
| `has_tag('ci')` | the task has this tag |
| `file.exists('path')` | there is such a file or folder |
| `file.changed('src/')` | git sees a change there that is not committed, or a new file |
| `file.newer('a', 'b')` | the first one is newer. For a folder, its newest file counts |
| `git.branch == 'main'`, `git.branch != 'release/*'` | the branch has this name, or not. `*` stands for anything |
| `git.tag == 'v*'` | the commit has such a tag |
| `git.dirty` | something is not committed |
| `semver.gte('1.4.0', '1.2.0')` | the first version is the same or newer |
| `shell('command -v docker')` | the command ends with 0 |
| `stages['check'].success` | this stage of the workflow went well |
| `tasks['test'].success` | this task went well |
| `tasks['test'].duration < 60` | this task took less than so many seconds |
| `true`, `false` | always, never |

`==` and `!=` compare one of these with a text in quotes, with a word such as `3000`, or with another
`env.NAME`, `params.NAME` or `{{NAME}}`. A duration also takes `<`, `<=`, `>` and `>=`. A text in
quotes can have `{{NAME}}` in it, and `${matrix.NAME}` where there is a matrix.

`!`, `&&` and `||` put expressions together, and `&&` comes before `||`. Parentheses change that:
`(env.CI || params.full) && !git.dirty`.

Paths count from the folder of `zr.toml`, and commands run there. A wrong expression is an error as any
other mistake in the file: `tasks.build.condition: there is no "platfrom", and a text needs quotes`.
